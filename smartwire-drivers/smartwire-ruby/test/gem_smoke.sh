#!/usr/bin/env bash
# Install a built smartwire gem into an empty GEM_HOME and use it from
# a folder outside the repository, with no network.
#
#   bash smartwire-drivers/smartwire-ruby/test/gem_smoke.sh GEM_FILE VERSION
#
# The check fails when the gem lacks a file that lib/ loads at run time (the
# three JSON files), when "require 'smartwire'" loads the source tree in
# place of the installed gem, or when the version differs. ci.yml and
# rubygems-publish.yml run it.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 GEM_FILE VERSION" >&2
  exit 2
fi
gem_file=$(realpath "$1")
version=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# No load path of the repository may leak into the check.
unset RUBYLIB RUBYOPT BUNDLE_GEMFILE GEM_PATH
export GEM_HOME="$work/gems"
# The one dependency (bigdecimal) must come from the Ruby installation: the
# check has no network. --ignore-dependencies, because the resolver of
# RubyGems 3.2 ignores the installed bigdecimal for a .gem file. The Ruby
# check below then proves that each declared dependency resolves and loads.
# --install-dir: Ruby of RHEL adds its own install folder to "gem install",
# and that folder wins over GEM_HOME.
gem install --local --no-document --ignore-dependencies --install-dir "$GEM_HOME" "$gem_file"

cd "$work"
ruby -e '
  version, home = ARGV
  require "smartwire"
  fail "loaded from #{$LOADED_FEATURES.grep(/smartwire\.rb\z/)}" unless
    $LOADED_FEATURES.any? { |f| f.start_with?(home) && f.end_with?("/smartwire.rb") }
  fail "SmartWire::VERSION is #{SmartWire::VERSION}, not #{version}" unless SmartWire::VERSION == version
  spec = Gem.loaded_specs["smartwire"]
  fail "Gem version differs" unless spec.version.to_s == version
  spec.runtime_dependencies.each do |dep|
    puts "dependency #{dep}: #{dep.to_spec.full_name}"
    require dep.name
  end
  fail "NUMERIC decode" unless BigDecimal("12345678901234567890.123").to_s("F") == "12345678901234567890.123"
  # The four data files that lib/ reads with File.read.
  fail "no error rules" if SmartWire::ERROR_RULES.empty?
  fail "no session settings" if SmartWire::Session.shipped_rows.empty?
  fail "no catalog queries" if SmartWire::Catalog.document["queries"].empty?
  fail "no bulk-load statements" if SmartWire::Load.document["statements"].nil? || SmartWire::Load.document["statements"].empty?
  fail "no load_rows" unless SmartWire::Client.method_defined?(:load_rows) && SmartWire::Client.method_defined?(:load_csv)
  fail "parse_version" unless SmartWire::Catalog.parse_version("Release 7.2.1.11-P2 [Build 7]") == [7, 2, 1, 11]
  # A connect to a closed local port must raise, with no hang. The driver
  # passes the socket error (Errno::ECONNREFUSED) through unchanged.
  port = TCPServer.open("127.0.0.1", 0).then { |s| p = s.addr[1]; s.close; p }
  begin
    SmartWire::Client.connect(host: "127.0.0.1", port: port, database: "X", user: "U",
                              password: "P", connect_timeout: 5)
    fail "connect to a closed port did not raise"
  rescue SmartWire::Error, SystemCallError => e
    puts "connect to a closed port: #{e.class}: #{e.message}"
  end
  puts "OK: smartwire #{SmartWire::VERSION} from #{Gem.loaded_specs["smartwire"].full_gem_path}"
' "$version" "$GEM_HOME"
