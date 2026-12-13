# frozen_string_literal: true

# The gem "smartwire": the SmartWire Ruby driver for IBM Netezza (NPS).
# .github/workflows/rubygems-publish.yml builds and publishes it, and
# scripts/ci/registry_packages.py gem checks the built file before the upload.
# The gem version is SmartWire::VERSION in lib/smartwire/version.rb.
require_relative 'lib/smartwire/version'

Gem::Specification.new do |s|
  s.name = 'smartwire'
  s.version = SmartWire::VERSION
  s.summary = 'Pure-Ruby driver for IBM Netezza (NPS) and PureData System for Analytics'
  s.description = <<~TEXT.tr("\n", ' ').strip
    SmartWire for Ruby connects to IBM Netezza Performance Server (NPS) over the
    native NPS wire protocol, in pure Ruby, with no ODBC and no native client.
    It supports TLS, Kerberos, bound parameters, streamed results,
    external-table loads and unloads, transactions and a connection pool.
    Tested on NPS 7.2 and NPS 11.2. Works with IBM Netezza (TwinFin) and IBM
    PureData System for Analytics (NPS 6.x and 7.x), and with IBM Netezza
    Performance Server 11.x on Cloud Pak for Data System, on Cloud Pak for Data,
    on IBM N4001 and as a Service on AWS and Azure.
    IBM®, Netezza® and PureData® are trademarks or registered trademarks of
    International Business Machines Corporation. Smart Associates Limited is not
    affiliated with, endorsed by, or sponsored by IBM. These marks are used only
    to describe compatibility.
  TEXT
  s.authors = ['Smart Associates Limited']
  s.email = ['smartwire-support@smart.associates']
  s.homepage = 'https://github.com/smart-associates/smartwire'
  s.license = 'MIT'
  s.metadata = {
    'homepage_uri' => 'https://github.com/smart-associates/smartwire',
    'source_code_uri' => 'https://github.com/smart-associates/smartwire/tree/main/smartwire-drivers/smartwire-ruby',
    'bug_tracker_uri' => 'https://github.com/smart-associates/smartwire/issues',
    # Only rubygems.org may receive this gem.
    'allowed_push_host' => 'https://rubygems.org',
    # An owner who pushes by hand needs MFA. The trusted publisher of
    # rubygems-publish.yml gets a short-lived key that needs no OTP.
    'rubygems_mfa_required' => 'true'
  }
  # The driver and its tests run on Ruby 3.0 (lab host) and 3.2 (CI runner).
  s.required_ruby_version = '>= 3.0'

  # The code below lib/ and the JSON data that it reads at run time
  # (session-settings.json, catalog-queries.json, error-rules.json,
  # bulk-load.json), plus the README and the licence. No test file, no blog,
  # no SKILL.md. Run
  # "gem build smartwire.gemspec" in this folder: the paths are relative to it.
  s.files = Dir.chdir(__dir__) { Dir['lib/**/*.{rb,json}'].sort } + %w[README.md LICENSE]
  s.require_paths = ['lib']

  # bigdecimal: lib/ requires it to decode NUMERIC. It is a default gem up to
  # Ruby 3.3 and a bundled gem from Ruby 3.4. Under Bundler on Ruby 3.4 or
  # later it loads only when a gemspec or the Gemfile names it, so the gem
  # declares it. No version bound: an upper bound would block the bigdecimal
  # of a future Ruby, and "gem build" then warns about an open-ended
  # dependency (expected).
  # Not declared (test/gem_deps_test.rb): base64 (the driver uses
  # Array#pack('m0') in its place) and fiddle (only Kerberos needs it, and
  # lib/smartwire/kerberos.rb loads it lazily). "gem install" upgrades each
  # declared gem to its newest release, and fiddle is a C extension that
  # needs the libffi headers to compile.
  s.add_dependency 'bigdecimal'
end
