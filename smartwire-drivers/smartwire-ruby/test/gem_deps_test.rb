#!/usr/bin/env ruby
# frozen_string_literal: true

# The gem "smartwire" declares only one runtime dependency:
# bigdecimal. "gem install" upgrades each declared dependency to its newest
# release, also when a default gem already meets it, so a declared C extension
# gets compiled at install time. base64 and fiddle left the default gems in
# Ruby 3.4 and 3.5. So:
# 1. "require 'smartwire'" must work with no base64 gem. The password
#    message uses Array#pack('m0') (core Ruby), which gives the same text.
# 2. "require 'smartwire'" must work with no fiddle gem (Ruby 3.5 or later
#    under Bundler, when the Gemfile has no fiddle). Only a Kerberos login
#    needs fiddle; it raises Kerberos::Unavailable with the remedy.
# 3. The gemspec declares exactly bigdecimal, and reads SmartWire::VERSION.
require 'open3'
require 'rbconfig'

LIB = File.expand_path('../lib', __dir__)
fails = 0
check = lambda do |ok, what|
  if ok
    puts "ok: #{what}"
  else
    warn "FAILED: #{what}"
    fails += 1
  end
end

# A child Ruby in which a require of the named libraries raises LoadError,
# as on a Ruby where the gem is not installed or not in the Gemfile.
def without(libs, code)
  block = <<~RUBY
    BLOCKED = #{libs.inspect}
    module Kernel
      alias_method :sw_gem_require, :require
      def require(name)
        raise LoadError, "cannot load such file -- \#{name}" if BLOCKED.any? { |l| name == l || name.start_with?(l + '/') }
        sw_gem_require(name)
      end
      private :require
    end
    $LOAD_PATH.unshift #{LIB.inspect}
  RUBY
  Open3.capture3(RbConfig.ruby, '-e', block + code)
end

out, err, st = without(%w[base64], <<~RUBY)
  require 'smartwire'
  puts 'loaded'
RUBY
check.call(st.success? && out.include?('loaded'), "require 'smartwire' works with no base64 gem #{err.lines.first}")

# The password token: base64 with no padding, as Base64.strict_encode64 gave.
$LOAD_PATH.unshift LIB
require 'smartwire'
require 'base64'
samples = [''.b, "\x00".b, 'ab'.b, (0..255).map(&:chr).join.b] +
          Array.new(50) { |i| Random.new(i).bytes(16 + (i % 17)) }
same = samples.all? { |d| SmartWire.password_token(d) == Base64.strict_encode64(d).delete('=') }
check.call(same, 'password_token equals Base64.strict_encode64 without padding')
check.call(SmartWire.password_token("\xFF\xFE".b) == '//4', 'password_token known vector')

out, err, st = without(%w[fiddle], <<~RUBY)
  require 'smartwire'
  begin
    SmartWire::Kerberos.load!
    puts 'no error'
  rescue SmartWire::Kerberos::Unavailable => e
    puts 'unavailable: ' + e.message
  end
RUBY
check.call(st.success? && out.include?('unavailable: ') && out.include?("gem 'fiddle'"),
           "with no fiddle gem: require works, Kerberos.load! raises Unavailable naming gem 'fiddle' (#{out.strip} #{err.lines.first})")

spec = Gem::Specification.load(File.expand_path('../smartwire.gemspec', __dir__))
check.call(spec && spec.runtime_dependencies.map(&:name) == ['bigdecimal'],
           "the gemspec declares only bigdecimal: #{spec&.runtime_dependencies&.map(&:name).inspect}")
check.call(spec && spec.version.to_s == SmartWire::VERSION, 'the gem version is SmartWire::VERSION')

puts 'ok: gem dependencies' if fails.zero?
exit(fails.zero? ? 0 : 1)
