# frozen_string_literal: true

module Beaker
  # beaker extension to manage Incus VMs: https://linuxcontainers.org/incus/
  class Incus < Beaker::Hypervisor
    DEFAULT_CPUS = 2
    DEFAULT_MEMORY = '2GiB'
    DEFAULT_DISK = '20GiB'
    # EL8's shim crashes in UEFI unless OVMF drops the memory attribute protocol
    EL8_CONFIG = { 'raw.qemu' => '-fw_cfg name=opt/org.tianocore/UninstallMemAttrProtocol,string=y' }.freeze
    # Arch Linux boots unsigned, which incus refuses under secure boot
    ARCHLINUX_CONFIG = { 'security.secureboot' => 'false' }.freeze
    # The image has a single mirror, so pacman fails whenever that one does
    ARCHLINUX_MIRRORS = %w[
      https://geo.mirror.pkgbuild.com
      https://mirror.rackspace.com/archlinux
      https://mirror.csclub.uwaterloo.ca/archlinux
    ].freeze
    # Incus instance names are hostnames
    MAX_NAME_LENGTH = 63

    # @param [Host, Array<Host>, String, Symbol] hosts One or more hosts to act
    # upon, or a role (String or Symbol) that identifies one or more hosts.
    # @param [Hash{Symbol=>String}] options Options to pass on to the hypervisor
    def initialize(hosts, options)
      require 'beaker/hypervisor/incus_helper'
      require 'fileutils'
      require 'json'
      require 'open3'
      require 'securerandom'
      require 'yaml'

      super
      @logger = options[:logger] || Beaker::Logger.new
      @incushelper = options[:incus_helper] || IncusHelper.new(options)

      # Like beaker-vagrant, keep state per host set so a later run can reuse or destroy it
      state_directory = if options[:hosts_file_generated]
                          "beaker_hostgenerator_#{@hosts.map(&:name).join('-')}"
                        else
                          "beaker_#{File.basename(options[:hosts_file])}"
                        end
      @state_path = File.expand_path(File.join('.beaker-incus', state_directory))
      @state_file = File.join(@state_path, 'state.json')
      @key_file = File.join(@state_path, 'id_ed25519')
    end

    def provision
      @logger.notify 'Provisioning Incus'
      FileUtils.mkdir_p(@state_path)
      delete_instances
      generate_key

      instances = {}
      @hosts.each do |host|
        image = host['incus_image'] or raise ArgumentError, "No incus_image set for host #{host.name}"

        instances[host.name] = instance_name(host)
        write_state(instances)
        @logger.notify "provisioning #{host.name} as #{instances[host.name]}"
        @incushelper.launch(
          instances[host.name], image,
          cpus: host['incus_cpus'] || DEFAULT_CPUS,
          memory: host['incus_memory'] || DEFAULT_MEMORY,
          disk: host['incus_disk'] || DEFAULT_DISK,
          config: default_config(host).merge(host['incus_config'] || {}),
          user_data: user_data(host)
        )
      end

      # Launch all VMs before waiting, so they boot in parallel
      @hosts.each do |host| # rubocop:disable Style/CombinableLoops
        @incushelper.wait_for_boot(instances[host.name])
        reboot_into_selinux(instances[host.name]) if selinux?(host)
        set_ssh(host, @incushelper.ipv4(instances[host.name]))
        @logger.debug "node available at #{host['ip']}"
      end
      hack_etc_hosts @hosts, @options
    rescue StandardError
      # Beaker only keeps the hypervisor, and so can only clean up, once provision returns
      unless %w[always onfail].include?(@options[:preserve_hosts])
        begin
          delete_instances
        rescue IncusHelper::IncusError => e
          @logger.warn "Could not delete all instances: #{e.message}"
        end
      end
      raise
    end

    def configure(opts = {})
      unless @options[:provision]
        unless File.file?(@state_file)
          raise "Beaker is configured with provision = false but no state was found at #{@state_file}. " \
                'You need to enable provision'
        end

        instances = read_state
        @hosts.each { |host| set_ssh(host, @incushelper.ipv4(instances.fetch(host.name))) }
      end
      super
    end

    def cleanup
      @logger.notify 'Cleaning up Incus'
      delete_instances
      FileUtils.rm_rf(@state_path)
    end

    def connection_preference(_host)
      [:ip]
    end

    # Hosts are already named by their full host name. Beaker appends the
    # resolv.conf domain, which leaves a trailing dot when there is none, as on
    # Ubuntu 26.04; hostname -f then returns it and postfix refuses to start.
    def hack_etc_hosts(hosts, _opts)
      entries = hosts.map { |host| "#{host['ip']}\t#{[host.name, host.name.split('.').first].uniq.join(' ')}\n" }
      etc_hosts = "127.0.0.1\tlocalhost localhost.localdomain\n#{entries.join}"
      hosts.each { |host| set_etc_hosts(host, etc_hosts) }
    end

    private

    def read_state
      File.file?(@state_file) ? JSON.parse(File.read(@state_file)) : {}
    end

    def write_state(instances)
      File.write(@state_file, JSON.pretty_generate(instances))
    end

    # Delete every instance, keeping the ones that fail recorded for a later cleanup
    def delete_instances
      errors = {}
      failed = read_state.select do |_, instance|
        @logger.debug "deleting #{instance}"
        @incushelper.delete(instance)
        false
      rescue IncusHelper::IncusError => e
        errors[instance] = e.message
        true
      end
      if failed.empty?
        FileUtils.rm_f(@state_file)
      else
        write_state(failed)
        raise IncusHelper::IncusError, errors.map { |instance, message| "#{instance}: #{message}" }.join('; ')
      end
    end

    def generate_key
      FileUtils.rm_f([@key_file, "#{@key_file}.pub"])
      keygen_cmd = ['ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'beaker-incus', '-f', @key_file]
      _, stderr_str, status = Open3.capture3(*keygen_cmd)
      raise "`#{keygen_cmd.join(' ')}` failed with status #{status.exitstatus}: #{stderr_str}" unless status.success?
    end

    def instance_name(host)
      suffix = "-#{SecureRandom.hex(3)}"
      name = "beaker-#{host.name.downcase.gsub(/[^a-z0-9-]/, '-')}"
      name[0, MAX_NAME_LENGTH - suffix.length].sub(/-+\z/, '') + suffix
    end

    # The images do not ship sshd, nor wget, which beaker_puppet_helpers uses,
    # nor on EL the SELinux policy, without which enabling SELinux stops boot
    def default_config(host)
      if host['platform'].start_with?('el-8-')
        EL8_CONFIG
      elsif host['platform'].start_with?('archlinux')
        ARCHLINUX_CONFIG
      else
        {}
      end
    end

    def selinux?(host)
      host['platform'].start_with?('el-', 'fedora-')
    end

    # SELinux only starts on the next boot. As RHEL documents, that boot relabels
    # in permissive mode; booting enforcing on unlabeled files freezes EL10.
    def reboot_into_selinux(instance)
      @logger.notify "rebooting #{instance} to enable SELinux"
      @incushelper.restart(instance)
      # The relabel boot reboots again once done
      @incushelper.wait_for_output(instance, ['sh', '-c', 'test ! -e /.autorelabel && getenforce'], 'Permissive')
      enforce = "setenforce 1 && sed -i 's/^SELINUX=.*/SELINUX=enforcing/' /etc/selinux/config && getenforce"
      @incushelper.wait_for_output(instance, ['sh', '-c', enforce], 'Enforcing')
      @incushelper.wait_for_boot(instance)
    end

    def user_data(host)
      platform = host['platform']
      packages = [platform.start_with?('archlinux') ? 'openssh' : 'openssh-server', 'wget']
      files = [{ 'path' => '/root/.ssh/authorized_keys', 'permissions' => '0600',
                 'content' => File.read("#{@key_file}.pub"), }]
      if platform.start_with?('archlinux')
        files << { 'path' => '/etc/pacman.d/mirrorlist',
                   'content' => ARCHLINUX_MIRRORS.map { |mirror| "Server = #{mirror}/$repo/os/$arch\n" }.join, }
      end
      runcmd = ['systemctl enable --now sshd.service || systemctl enable --now ssh.service']
      if selinux?(host)
        packages << 'selinux-policy-targeted'
        # The agent runs from /run, whose label keeps it confined, and so denied vsock, under SELinux
        files << { 'path' => '/etc/systemd/system/incus-agent.service.d/selinux.conf',
                   'content' => "[Service]\nExecStartPre=-/usr/bin/chcon -t bin_t /run/incus_agent/incus-agent\n", }
        runcmd << "sed -i 's/^SELINUX=.*/SELINUX=permissive/' /etc/selinux/config"
        # Files written while SELinux is off are unlabeled: relabel when it is turned on
        runcmd << 'selinuxenabled || touch /.autorelabel'
      end

      config = {
        # As under vagrant, the hostname is the full host name
        'hostname' => host.name.split('.').first,
        'fqdn' => host.name,
        'prefer_fqdn_over_hostname' => true,
        # beaker logs in as root; the default user's groups (e.g. netdev) would
        # be created as normal groups, which breaks packages that add them
        'users' => [],
        'disable_root' => false,
        # EL's cloud.cfg otherwise writes a bare sshd_config before sshd is
        # installed, which then runs without PAM and rejects root as locked
        'ssh_pwauth' => 'unchanged',
        'package_update' => true,
        'packages' => packages,
        'write_files' => files,
        'runcmd' => runcmd,
      }
      "#cloud-config\n#{config.to_yaml.delete_prefix("---\n")}"
    end

    def set_ssh(host, ip)
      forward_ssh_agent = @options[:forward_ssh_agent] || false
      host['ip'] = ip
      host['user'] = 'root'
      host['ssh'] = host['ssh'].merge(
        user: 'root',
        keys: [@key_file],
        keys_only: !forward_ssh_agent,
        forward_agent: forward_ssh_agent,
      )
    end
  end
end
