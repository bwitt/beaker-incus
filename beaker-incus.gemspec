# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('lib', __dir__)
require 'beaker-incus/version'

Gem::Specification.new do |s|
  s.name        = 'beaker-incus'
  s.version     = BeakerIncus::VERSION
  s.summary     = 'Incus hypervisor for Beaker acceptance testing framework'
  s.description = 'Allows running Beaker tests using Incus virtual machines'
  s.authors     = ['Brian Witt']
  s.email       = 'brianwitt@gmail.com'
  s.files       = `git ls-files`.split("\n")
  s.homepage    = 'https://github.com/bwitt/beaker-incus'
  s.license     = 'Apache-2.0'

  s.required_ruby_version = '>= 3.2'

  s.add_development_dependency 'fakefs', '>= 1.3', '< 4.0'
  s.add_development_dependency 'rake', '< 14'
  s.add_development_dependency 'rspec', '< 4'
  s.add_development_dependency 'voxpupuli-rubocop', '~> 3.0'

  s.add_dependency 'beaker', '>= 6', '< 8'
end
