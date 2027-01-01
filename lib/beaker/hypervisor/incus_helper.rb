# frozen_string_literal: true

module Beaker
  # Beaker helper module to interact with the Incus CLI
  class IncusHelper
    class IncusError < StandardError
    end

    def initialize(options)
      require 'json'
      require 'open3'
      require 'yaml'

      @options = options
      @logger = options[:logger] || Beaker::Logger.new

      @incus = @options[:incus] || 'incus'
      @timeout = @options[:incus_timeout] || 300
    end

    def launch(name, image, cpus:, memory:, disk:, config:, user_data:)
      incus_cmd = [@incus, 'launch', image, name, '--vm', '-d', "root,size=#{disk}"]
      # incus launch reads the instance config from stdin. Unlike -d, it can add
      # devices, such as the agent config disk that images without a built-in
      # agent (EL) need.
      instance = {
        'config' => { 'limits.cpu' => cpus, 'limits.memory' => memory }
                 .merge(config)
                 .merge('cloud-init.user-data' => user_data)
                 .transform_keys(&:to_s)
                 .transform_values(&:to_s),
        'devices' => { 'agent' => { 'type' => 'disk', 'source' => 'agent:config' } },
      }

      _, stderr_str, status = run(incus_cmd, stdin_data: instance.to_yaml)
      raise IncusError, failure_message(incus_cmd, status, stderr_str) unless status.success?

      true
    end

    # Wait for the VM agent to come up and cloud-init to finish
    def wait_for_boot(name)
      # The guest side timeout bounds a cloud-init that never finishes
      incus_cmd = [@incus, 'exec', name, '--', 'timeout', @timeout.to_s, 'cloud-init', 'status', '--wait', '--long']
      retry_until_timeout(incus_cmd) do |stdout_str, stderr_str, status|
        # timeout exits 127 when the command does not exist
        if status.exitstatus == 127
          raise IncusError, "The image has no cloud-init, which beaker-incus needs: #{stderr_str}"
        end

        # The agent answered, so cloud-init ran: 2 means done with recoverable errors
        if stdout_str.include?('status:')
          return true if [0, 2].include?(status.exitstatus)

          raise IncusError, failure_message(incus_cmd, status, stdout_str + stderr_str)
        end
        false
      end
    end

    def ipv4(name)
      incus_cmd = [@incus, 'list', name, '--format', 'json']
      retry_until_timeout(incus_cmd) do |stdout_str, stderr_str, status|
        raise IncusError, failure_message(incus_cmd, status, stderr_str) unless status.success?

        # incus list matches instances whose names start with name
        address = global_ipv4(JSON.parse(stdout_str).find { |instance| instance['name'] == name })
        return address if address

        false
      end
    end

    def restart(name)
      incus_cmd = [@incus, 'restart', name]
      _, stderr_str, status = run(incus_cmd)
      raise IncusError, failure_message(incus_cmd, status, stderr_str) unless status.success?

      true
    end

    # Run cmd in the instance until it prints expected
    def wait_for_output(name, cmd, expected)
      incus_cmd = [@incus, 'exec', name, '--', *cmd]
      retry_until_timeout(incus_cmd) do |stdout_str, _stderr_str, status|
        status.success? && stdout_str.strip == expected
      end
    end

    def delete(name)
      incus_cmd = [@incus, 'delete', '--force', name]
      _, stderr_str, status = run(incus_cmd)
      return true if status.success? || stderr_str.include?('not found')

      raise IncusError, failure_message(incus_cmd, status, stderr_str)
    end

    private

    def run(incus_cmd, **)
      @logger.debug "running command #{incus_cmd.join(' ')}"
      Open3.capture3(*incus_cmd, **)
    end

    # Run incus_cmd until the block returns truthy or the timeout passes
    def retry_until_timeout(incus_cmd)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      loop do
        stdout_str, stderr_str, status = run(incus_cmd)
        result = yield stdout_str, stderr_str, status
        return result if result

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise IncusError, "Timed out after #{@timeout}s waiting for `#{incus_cmd.join(' ')}`: #{stderr_str}"
        end

        sleep 2
      end
    end

    # Prefer interfaces Incus attached, which have a host side name, over ones
    # created in the guest, such as docker0
    def global_ipv4(instance)
      network = instance&.dig('state', 'network') || {}
      interfaces = network.except('lo').values.sort_by { |data| data['host_name'].to_s.empty? ? 1 : 0 }
      interfaces.each do |data|
        address = (data['addresses'] || []).find { |a| a['family'] == 'inet' && a['scope'] == 'global' }
        return address['address'] if address
      end
      nil
    end

    def failure_message(incus_cmd, status, output)
      "`#{incus_cmd.join(' ')}` failed with status #{status.exitstatus}: #{output}"
    end
  end
end
