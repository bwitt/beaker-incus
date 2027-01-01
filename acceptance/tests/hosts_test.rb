# frozen_string_literal: true

test_name 'Incus hosts' do
  step 'log in as root' do
    hosts.each do |host|
      assert_equal('root', on(host, 'id -un').stdout.strip)
    end
  end

  step 'have the host name as hostname' do
    hosts.each do |host|
      assert_equal(host.name, on(host, 'hostname').stdout.strip)
      assert_equal(host.name, on(host, 'hostname -f').stdout.strip)
    end
  end

  step 'run with SELinux enforcing on EL and Fedora' do
    hosts.select { |host| host['platform'].start_with?('el-', 'fedora-') }.each do |host|
      assert_equal('Enforcing', on(host, 'getenforce').stdout.strip)
    end
  end

  step 'resolve each other by name' do
    hosts.each do |host|
      (hosts - [host]).each do |other|
        on(host, "getent hosts #{other.name}")
      end
    end
  end

  step 'reach the internet' do
    hosts.each do |host|
      host.install_package('curl')
    end
  end
end
