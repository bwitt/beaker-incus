# frozen_string_literal: true

require 'spec_helper'

# Beaker::Incus unit tests
module Beaker
  describe Incus do
    let(:hosts) do
      the_hosts = make_hosts
      the_hosts.each { |host| host['incus_image'] = 'images:debian/13/cloud' }
      the_hosts
    end

    let(:logger) do
      logger = instance_double(Logger)
      allow(logger).to receive(:debug)
      allow(logger).to receive(:info)
      allow(logger).to receive(:warn)
      allow(logger).to receive(:notify)
      logger
    end

    let(:options) do
      {
        logger: logger,
        incus_helper: incus_helper,
        hosts_file: 'spec/acceptance/nodesets/default.yml',
        provision: true,
      }
    end

    let(:incus_helper) do
      helper = instance_double(IncusHelper)
      allow(helper).to receive_messages(launch: true, wait_for_boot: true, restart: true, wait_for_output: true,
                                        delete: true)
      allow(helper).to receive(:ipv4) { |name| "10.0.0.#{name[/vm(\d)/, 1]}" }
      helper
    end

    let(:incus) do
      hypervisor = described_class.new(hosts, options)
      allow(hypervisor).to receive(:hack_etc_hosts)
      hypervisor
    end

    # EL8's shim crashes in UEFI unless OVMF drops the memory attribute protocol
    let(:el8_config) { { 'raw.qemu' => '-fw_cfg name=opt/org.tianocore/UninstallMemAttrProtocol,string=y' } }

    let(:state_dir) { File.join(Dir.pwd, '.beaker-incus', 'beaker_default.yml') }
    let(:state_file) { File.join(state_dir, 'state.json') }

    # beaker's spec_helper runs every example in FakeFS, so ssh-keygen only pretends
    before do
      allow(Open3).to receive(:capture3).with('ssh-keygen', any_args) do |*args|
        key_file = args.last
        File.write(key_file, "private key\n")
        File.write("#{key_file}.pub", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFake beaker-incus\n")
        ['', '', instance_double(Process::Status, success?: true, exitstatus: 0)]
      end
    end

    def state
      JSON.parse(File.read(state_file))
    end

    def cloud_config(user_data)
      YAML.safe_load(user_data)
    end

    describe '#provision' do
      it 'launches each host with its image and the default limits' do
        incus.provision

        hosts.each do |host|
          expect(incus_helper).to have_received(:launch)
            .with(state[host.name], 'images:debian/13/cloud',
                  hash_including(cpus: 2, memory: '2GiB', disk: '20GiB', config: {}))
        end
      end

      it 'uses per-host limits and config when set' do
        hosts[0]['incus_cpus'] = 4
        hosts[0]['incus_memory'] = '4GiB'
        hosts[0]['incus_disk'] = '40GiB'
        hosts[0]['incus_config'] = { 'security.secureboot' => false }

        incus.provision

        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], 'images:debian/13/cloud',
                hash_including(cpus: 4, memory: '4GiB', disk: '40GiB',
                               config: { 'security.secureboot' => false }))
      end

      it 'sets up SSH as root with the generated key' do
        incus.provision

        hosts.each do |host|
          expect(host['ip']).to eq "10.0.0.#{host.name[/\d/]}"
          expect(host['user']).to eq 'root'
          expect(host['ssh'][:user]).to eq 'root'
          expect(host['ssh'][:keys]).to eq [File.join(state_dir, 'id_ed25519')]
        end
        expect(File).to exist(File.join(state_dir, 'id_ed25519'))
        expect(incus).to have_received(:hack_etc_hosts).with(hosts, options)
      end

      it 'works around the EL8 shim crash and Arch Linux unsigned boot only there' do
        hosts[0]['platform'] = Beaker::Platform.new('el-8-x86_64')
        hosts[1]['platform'] = Beaker::Platform.new('archlinux-rolling-x64')

        incus.provision

        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything, hash_including(config: el8_config))
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[1].name], anything, hash_including(config: { 'security.secureboot' => 'false' }))
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[2].name], anything, hash_including(config: {}))
      end

      it 'lets incus_config replace the EL8 raw.qemu' do
        hosts[0]['platform'] = Beaker::Platform.new('el-8-x86_64')
        hosts[0]['incus_config'] = { 'raw.qemu' => '-smp 1' }

        incus.provision

        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything, hash_including(config: { 'raw.qemu' => '-smp 1' }))
      end

      it 'passes cloud-init user-data with the hostname and public key' do
        incus.provision

        public_key = File.read(File.join(state_dir, 'id_ed25519.pub')).strip
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything,
                hash_including(user_data: a_string_starting_with("#cloud-config\n")
                                            .and(including("hostname: #{hosts[0].name}"))
                                            .and(including(public_key))))
      end

      it 'installs and starts sshd and installs wget, which the images do not ship' do
        incus.provision

        sshd_and_wget = satisfy { |data| cloud_config(data)['packages'].first(2) == %w[openssh-server wget] }
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything,
                hash_including(user_data: sshd_and_wget.and(including('systemctl enable --now sshd.service'))))
      end

      it 'does not create the default user, whose groups break packages such as network-manager' do
        incus.provision

        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything, hash_including(user_data: including("\nusers: []\n")))
      end

      it 'installs the SELinux policy on EL, which the images do not ship' do
        incus.provision

        policy = satisfy { |data| cloud_config(data)['packages'].include?('selinux-policy-targeted') }
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything,
                hash_including(user_data: policy.and(including('selinuxenabled || touch /.autorelabel'))))
      end

      it 'lets the incus agent run under SELinux on EL, where its binary in /run would be denied vsock' do
        user_data = nil
        allow(incus_helper).to receive(:launch) { |*, **opts| user_data ||= opts[:user_data] }

        incus.provision

        expect(YAML.safe_load(user_data)['write_files']).to include(
          'path' => '/etc/systemd/system/incus-agent.service.d/selinux.conf',
          'content' => "[Service]\nExecStartPre=-/usr/bin/chcon -t bin_t /run/incus_agent/incus-agent\n",
        )
      end

      it 'relabels EL hosts in permissive mode, then enforces, so SELinux is enforcing from the start' do
        calls = []
        %i[wait_for_boot restart ipv4].each do |method|
          allow(incus_helper).to receive(method) { |name| calls << [method, name] }
        end
        allow(incus_helper).to receive(:wait_for_output) { |name, *args| calls << [:wait_for_output, name, *args] }

        incus.provision

        instance = state[hosts[0].name]
        enforce = "setenforce 1 && sed -i 's/^SELINUX=.*/SELINUX=enforcing/' /etc/selinux/config && getenforce"
        expect(calls.select { |call| call[1] == instance }).to eq(
          [
            [:wait_for_boot, instance],
            [:restart, instance],
            [:wait_for_output, instance, ['sh', '-c', 'test ! -e /.autorelabel && getenforce'], 'Permissive'],
            [:wait_for_output, instance, ['sh', '-c', enforce], 'Enforcing'],
            [:wait_for_boot, instance],
            [:ipv4, instance],
          ],
        )
      end

      it 'leaves sshd_config to openssh-server, since EL cloud.cfg writes a bare one before it is installed' do
        user_data = nil
        allow(incus_helper).to receive(:launch) { |*, **opts| user_data ||= opts[:user_data] }

        incus.provision

        expect(YAML.safe_load(user_data)).to include('ssh_pwauth' => 'unchanged')
      end

      it 'renders user-data that parses as cloud-config' do
        user_data = nil
        allow(incus_helper).to receive(:launch) { |*, **opts| user_data ||= opts[:user_data] }

        incus.provision

        expect(YAML.safe_load(user_data)).to include(
          'users' => [],
          'packages' => %w[openssh-server wget selinux-policy-targeted],
          'runcmd' => ['systemctl enable --now sshd.service || systemctl enable --now ssh.service',
                       "sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config",
                       'selinuxenabled || touch /.autorelabel',],
        )
      end

      it 'sets the full host name as the hostname, as under vagrant' do
        hosts.replace([make_host('debian12-64-openvox8.example.com', { platform: 'debian-12-amd64' })])
        hosts[0]['incus_image'] = 'images:debian/12/cloud'
        user_data = nil
        allow(incus_helper).to receive(:launch) { |*, **opts| user_data = opts[:user_data] }

        incus.provision

        expect(YAML.safe_load(user_data)).to include(
          'hostname' => 'debian12-64-openvox8',
          'fqdn' => 'debian12-64-openvox8.example.com',
          'prefer_fqdn_over_hostname' => true,
        )
      end

      it 'does not install the SELinux policy on Debian' do
        hosts[0]['platform'] = Beaker::Platform.new('debian-12-amd64')

        incus.provision

        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything,
                hash_including(user_data: satisfy { |data| !data.include?('selinux') }))
        expect(incus_helper).not_to have_received(:restart).with(state[hosts[0].name])
      end

      it 'uses the Arch Linux package name for sshd and falls back between mirrors' do
        hosts[0]['platform'] = Beaker::Platform.new('archlinux-rolling-x64')

        incus.provision

        user_data = nil
        expect(incus_helper).to have_received(:launch)
          .with(state[hosts[0].name], anything, hash_including(user_data: satisfy { |data| user_data = data }))
        config = cloud_config(user_data)
        expect(config['packages']).to eq(%w[openssh wget])
        mirrorlist = config['write_files'].find { |file| file['path'] == '/etc/pacman.d/mirrorlist' }
        expect(mirrorlist['content'].scan(/^Server = https:/).size).to be > 1
      end

      it 'deletes instances left over from a previous run first' do
        FileUtils.mkdir_p(state_dir)
        File.write(state_file, { 'vm1' => 'beaker-vm1-old' }.to_json)

        incus.provision

        expect(incus_helper).to have_received(:delete).with('beaker-vm1-old')
        expect(state.values).not_to include('beaker-vm1-old')
      end

      it 'records instances before launching them so a later cleanup finds them after a failure' do
        options[:preserve_hosts] = 'onfail'
        allow(incus_helper).to receive(:launch).and_return(true, true)
        allow(incus_helper).to receive(:launch).with(satisfy { |n|
          n.start_with?("beaker-#{hosts[1].name}-")
        }, any_args)
                                               .and_raise(IncusHelper::IncusError, 'boom')

        expect { incus.provision }.to raise_error(IncusHelper::IncusError)
        expect(state.keys).to include(hosts[0].name, hosts[1].name)
      end

      context 'when a launch fails' do
        before do
          allow(incus_helper).to receive(:launch)
            .with(satisfy { |n| n.start_with?("beaker-#{hosts[1].name}-") }, any_args)
            .and_raise(IncusHelper::IncusError, 'boom')
        end

        it 'deletes the instances it created, since beaker cannot clean them up' do
          instances = []
          allow(incus_helper).to receive(:delete) { |name| instances << name }

          expect { incus.provision }.to raise_error(IncusHelper::IncusError, 'boom')
          expect(instances).to include(a_string_starting_with("beaker-#{hosts[0].name}-"))
        end

        it 'still raises the provision error when deleting fails too' do
          allow(incus_helper).to receive(:delete).and_raise(IncusHelper::IncusError, 'delete failed')

          expect { incus.provision }.to raise_error(IncusHelper::IncusError, 'boom')
        end

        it 'keeps them when preserve_hosts asks for it' do
          options[:preserve_hosts] = 'onfail'

          expect { incus.provision }.to raise_error(IncusHelper::IncusError, 'boom')
          expect(incus_helper).not_to have_received(:delete)
        end
      end

      it 'names instances after the host, sanitized for Incus' do
        hosts.replace([make_host('Foo_Bar.example', {}), make_host('h' * 70, {})])
        hosts.each { |host| host['incus_image'] = 'images:debian/13/cloud' }

        incus.provision

        expect(state['Foo_Bar.example']).to match(/\Abeaker-foo-bar-example-\h{6}\z/)
        expect(state['h' * 70].length).to be <= 63
        expect(state['h' * 70]).to match(/\Abeaker-h+-\h{6}\z/)
      end

      it 'raises naming the host when incus_image is missing' do
        hosts[1]['incus_image'] = nil

        expect { incus.provision }.to raise_error(ArgumentError, /#{hosts[1].name}/)
      end
    end

    describe '#configure' do
      let(:options) { super().merge(provision: false) }

      it 'reconnects to the instances recorded by a previous run' do
        FileUtils.mkdir_p(state_dir)
        File.write(state_file, hosts.to_h { |h| [h.name, "beaker-#{h.name}-abcdef"] }.to_json)
        allow(incus_helper).to receive(:ipv4).with("beaker-#{hosts[0].name}-abcdef").and_return('10.9.9.9')

        incus.configure

        expect(hosts[0]['ip']).to eq '10.9.9.9'
        expect(hosts[0]['ssh'][:keys]).to eq [File.join(state_dir, 'id_ed25519')]
      end

      it 'raises when there is no state to reconnect to' do
        expect do
          incus.configure
        end.to raise_error(RuntimeError, /provision = false but no state was found at #{state_file}/)
      end
    end

    describe '#cleanup' do
      it 'deletes every recorded instance and the state directory' do
        FileUtils.mkdir_p(state_dir)
        File.write(state_file, { 'vm1' => 'beaker-vm1-aaaaaa', 'vm2' => 'beaker-vm2-bbbbbb' }.to_json)

        incus.cleanup

        expect(incus_helper).to have_received(:delete).with('beaker-vm1-aaaaaa')
        expect(incus_helper).to have_received(:delete).with('beaker-vm2-bbbbbb')
        expect(File).not_to exist(state_dir)
      end

      it 'deletes the other instances when one fails, and keeps that one recorded for a later cleanup' do
        FileUtils.mkdir_p(state_dir)
        File.write(state_file, { 'vm1' => 'beaker-vm1-aaaaaa', 'vm2' => 'beaker-vm2-bbbbbb' }.to_json)
        allow(incus_helper).to receive(:delete).with('beaker-vm1-aaaaaa').and_raise(IncusHelper::IncusError, 'boom')

        expect { incus.cleanup }.to raise_error(IncusHelper::IncusError, /beaker-vm1-aaaaaa: boom/)

        expect(incus_helper).to have_received(:delete).with('beaker-vm2-bbbbbb')
        expect(state).to eq('vm1' => 'beaker-vm1-aaaaaa')
      end
    end

    describe '#hack_etc_hosts' do
      it 'maps each full host name, without the resolv.conf domain that leaves a trailing dot when empty' do
        hosts.replace([make_host('vm1.example.com', { ip: '10.0.0.1' }), make_host('vm2', { ip: '10.0.0.2' })])
        hypervisor = described_class.new(hosts, options)
        allow(hypervisor).to receive(:set_etc_hosts)

        hypervisor.hack_etc_hosts(hosts, options)

        hosts.each do |host|
          expect(hypervisor).to have_received(:set_etc_hosts)
            .with(host, "127.0.0.1\tlocalhost localhost.localdomain\n10.0.0.1\tvm1.example.com vm1\n10.0.0.2\tvm2\n")
        end
      end
    end

    describe '#connection_preference' do
      it 'connects by IP' do
        expect(incus.connection_preference(hosts[0])).to eq [:ip]
      end
    end
  end
end
