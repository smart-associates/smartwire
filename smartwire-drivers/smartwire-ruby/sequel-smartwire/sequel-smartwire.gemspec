# frozen_string_literal: true

# (#983) Sequel adapter for IBM Netezza over the SmartWire Ruby driver. The
# driver itself is not a gem yet: put smartwire-ruby/lib on the load path.
Gem::Specification.new do |s|
  s.name = 'sequel-smartwire'
  s.version = '0.1.0'
  s.summary = 'Sequel adapter for IBM Netezza (NPS) over the SmartWire Ruby driver'
  s.authors = ['Smart Associates']
  s.homepage = 'https://smart-associates.biz'
  s.license = 'Apache-2.0'
  s.required_ruby_version = '>= 3.0'
  s.files = Dir['lib/**/*.rb'] + ['README.md']
  s.require_paths = ['lib']
  s.add_dependency 'sequel', '>= 5.0', '< 6'
end
