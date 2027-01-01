# frozen_string_literal: true

require 'spec_helper'

# Beaker::IncusHelper unit tests
module Beaker
  describe IncusHelper do
    let(:logger) do
      logger = instance_double(Logger)
      allow(logger).to receive(:debug)
      allow(logger).to receive(:warn)
      logger
    end

    let(:options) { { logger: logger, incus_timeout: 10 } }
    let(:helper) { described_class.new(options) }
    let(:success) { instance_double(Process::Status, success?: true, exitstatus: 0) }
    let(:failure) { instance_double(Process::Status, success?: false, exitstatus: 1) }
    let(:recoverable) { instance_double(Process::Status, success?: false, exitstatus: 2) }

    let(:list_json) do
      [{
        'name' => 'vm1',
        'state' => {
          'network' => {
            'lo' => { 'addresses' => [{ 'family' => 'inet', 'address' => '127.0.0.1', 'scope' => 'local' }] },
            'enp5s0' => {
              'addresses' => [
                { 'family' => 'inet6', 'address' => 'fe80::1', 'scope' => 'link' },
                { 'family' => 'inet', 'address' => '10.1.2.3', 'scope' => 'global' },
              ],
            },
          },
        },
      }].to_json
    end

    before do
      @now = 0.0
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { @now }
      allow(helper).to receive(:sleep) { |secs| @now += secs }
    end

    describe '#launch' do
      let(:expected_cmd) { ['incus', 'launch', 'images:debian/13/cloud', 'vm1', '--vm', '-d', 'root,size=20GiB'] }

      def launch
        helper.launch('vm1', 'images:debian/13/cloud',
                      cpus: 2, memory: '2GiB', disk: '20GiB',
                      config: { 'security.secureboot' => false, 'boot.autostart' => false },
                      user_data: "#cloud-config\n")
      end

      # Launch, returning the instance config passed on stdin
      def launched_instance
        stdin_data = nil
        allow(Open3).to receive(:capture3) do |*, **opts|
          stdin_data = opts[:stdin_data]
          ['', '', success]
        end
        launch
        YAML.safe_load(stdin_data)
      end

      it 'runs incus launch with the root disk size' do
        allow(Open3).to receive(:capture3).and_return(['', '', success])
        expect(launch).to be true
        expect(Open3).to have_received(:capture3).with(*expected_cmd, hash_including(:stdin_data))
      end

      it 'passes limits, config and user-data as instance config on stdin' do
        expect(launched_instance['config']).to eq(
          'limits.cpu' => '2',
          'limits.memory' => '2GiB',
          'security.secureboot' => 'false',
          'boot.autostart' => 'false',
          'cloud-init.user-data' => "#cloud-config\n",
        )
      end

      it 'adds the agent config disk that images without a built-in agent (EL) need' do
        expect(launched_instance['devices']).to eq('agent' => { 'type' => 'disk', 'source' => 'agent:config' })
      end

      it 'raises with the command and error on failure' do
        allow(Open3).to receive(:capture3).and_return(['', 'Error: boom', failure])
        expect { launch }.to raise_error(IncusHelper::IncusError) { |e|
          expect(e.message).to include('incus launch images:debian/13/cloud vm1 --vm -d root,size=20GiB')
          expect(e.message).to include('Error: boom')
          expect(e.message).not_to include('#cloud-config')
        }
      end
    end

    describe '#wait_for_boot' do
      # The guest side timeout bounds a cloud-init that never finishes
      let(:cmd) { %w[incus exec vm1 -- timeout 10 cloud-init status --wait --long] }
      let(:agent_down) { "Error: VM agent isn't currently running" }

      it 'retries until the VM agent is running' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(
          ['', agent_down, failure],
          ['', agent_down, failure],
          ["status: done\n", '', success],
        )
        expect(helper.wait_for_boot('vm1')).to be true
        expect(Open3).to have_received(:capture3).exactly(3).times
      end

      it 'accepts cloud-init finishing with recoverable errors' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(["status: degraded done\n", '', recoverable])
        expect(helper.wait_for_boot('vm1')).to be true
      end

      it 'raises with the errors when cloud-init fails' do
        long = "status: error\nerrors:\n\t('package_update_upgrade_install', RuntimeError('Failed to install'))\n"
        allow(Open3).to receive(:capture3).with(*cmd).and_return([long, '', failure])
        expect { helper.wait_for_boot('vm1') }.to raise_error(IncusHelper::IncusError, /Failed to install/)
      end

      it 'raises when cloud-init is still running at the timeout' do
        timed_out = instance_double(Process::Status, success?: false, exitstatus: 124)
        allow(Open3).to receive(:capture3).with(*cmd).and_return(['.....', '', timed_out])
        expect { helper.wait_for_boot('vm1') }.to raise_error(IncusHelper::IncusError, /Timed out after 10s/)
      end

      it 'raises at once when the image has no cloud-init' do
        missing = instance_double(Process::Status, success?: false, exitstatus: 127)
        allow(Open3).to receive(:capture3).with(*cmd)
                                          .and_return(['', "timeout: failed to run command 'cloud-init'", missing])
        expect { helper.wait_for_boot('vm1') }.to raise_error(IncusHelper::IncusError, /no cloud-init/)
        expect(Open3).to have_received(:capture3).once
      end

      it 'raises once incus_timeout has passed' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(['', agent_down, failure])
        expect { helper.wait_for_boot('vm1') }.to raise_error(IncusHelper::IncusError, /Timed out after 10s.*VM agent/)
      end
    end

    describe '#ipv4' do
      let(:cmd) { %w[incus list vm1 --format json] }

      it 'returns the global IPv4 address of the first non-loopback interface' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return([list_json, '', success])
        expect(helper.ipv4('vm1')).to eq '10.1.2.3'
      end

      it 'ignores other instances whose names start with the name' do
        address = { 'family' => 'inet', 'address' => '10.9.9.9', 'scope' => 'global' }
        others = [{ 'name' => 'vm10', 'state' => { 'network' => { 'enp5s0' => { 'addresses' => [address] } } } }]
        json = (others + JSON.parse(list_json)).to_json
        allow(Open3).to receive(:capture3).with(*cmd).and_return([json, '', success])
        expect(helper.ipv4('vm1')).to eq '10.1.2.3'
      end

      it 'prefers the interface Incus attached over ones created in the guest' do
        network = {
          'docker0' => { 'addresses' => [{ 'family' => 'inet', 'address' => '172.17.0.1', 'scope' => 'global' }] },
          'enp5s0' => { 'host_name' => 'tap1234',
                        'addresses' => [{ 'family' => 'inet', 'address' => '10.1.2.3', 'scope' => 'global' }], },
        }
        json = [{ 'name' => 'vm1', 'state' => { 'network' => network } }].to_json
        allow(Open3).to receive(:capture3).with(*cmd).and_return([json, '', success])
        expect(helper.ipv4('vm1')).to eq '10.1.2.3'
      end

      it 'retries while the network state is not known yet' do
        no_network = [{ 'name' => 'vm1', 'state' => { 'network' => nil } }].to_json
        allow(Open3).to receive(:capture3).with(*cmd).and_return([no_network, '', success], [list_json, '', success])
        expect(helper.ipv4('vm1')).to eq '10.1.2.3'
        expect(Open3).to have_received(:capture3).twice
      end

      it 'raises once incus_timeout has passed' do
        no_network = [{ 'name' => 'vm1', 'state' => { 'network' => nil } }].to_json
        allow(Open3).to receive(:capture3).with(*cmd).and_return([no_network, '', success])
        expect { helper.ipv4('vm1') }.to raise_error(IncusHelper::IncusError, /Timed out after 10s/)
      end
    end

    describe 'logging' do
      it 'falls back to a default logger when none is given' do
        allow(Open3).to receive(:capture3).and_return(['', '', success])
        expect { described_class.new(incus_timeout: 10).delete('vm1') }.not_to raise_error
      end
    end

    describe '#restart' do
      it 'restarts the instance' do
        allow(Open3).to receive(:capture3).and_return(['', '', success])
        expect(helper.restart('vm1')).to be true
        expect(Open3).to have_received(:capture3).with('incus', 'restart', 'vm1')
      end

      it 'raises on failure' do
        allow(Open3).to receive(:capture3).and_return(['', 'Error: boom', failure])
        expect { helper.restart('vm1') }.to raise_error(IncusHelper::IncusError, /boom/)
      end
    end

    describe '#wait_for_output' do
      let(:cmd) { %w[incus exec vm1 -- getenforce] }

      it 'retries until the command prints the expected output' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(
          ['', "Error: VM agent isn't currently running", failure],
          ["Permissive\n", '', success],
          ["Enforcing\n", '', success],
        )
        expect(helper.wait_for_output('vm1', ['getenforce'], 'Enforcing')).to be true
        expect(Open3).to have_received(:capture3).exactly(3).times
      end

      it 'raises once incus_timeout has passed' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(["Permissive\n", '', success])
        expect { helper.wait_for_output('vm1', ['getenforce'], 'Enforcing') }
          .to raise_error(IncusHelper::IncusError, /Timed out after 10s/)
      end
    end

    describe '#delete' do
      let(:cmd) { %w[incus delete --force vm1] }

      it 'deletes the instance' do
        allow(Open3).to receive(:capture3).and_return(['', '', success])
        expect(helper.delete('vm1')).to be true
        expect(Open3).to have_received(:capture3).with(*cmd)
      end

      it 'treats a missing instance as deleted' do
        not_found = 'Error: Failed checking instance exists "local:vm1": Instance not found'
        allow(Open3).to receive(:capture3).with(*cmd).and_return(['', not_found, failure])
        expect(helper.delete('vm1')).to be true
      end

      it 'raises on other errors' do
        allow(Open3).to receive(:capture3).with(*cmd).and_return(['', 'Error: permission denied', failure])
        expect { helper.delete('vm1') }.to raise_error(IncusHelper::IncusError, /permission denied/)
      end
    end
  end
end
