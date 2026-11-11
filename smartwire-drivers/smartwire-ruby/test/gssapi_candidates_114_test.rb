#!/usr/bin/env ruby
# Regression test for #114: on macOS the GSSAPI loader must try only absolute
# paths, because dyld searches the cwd for a bare leaf name. On Linux the
# absolute distribution paths come before the sonames.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire/kerberos'
fails = 0
mac = SmartWire::Kerberos.candidates('x86_64-darwin23')
unless mac.all? { |p| p.start_with?('/') }
  warn "FAILED: macOS candidates hold a bare name: #{mac.inspect}"; fails += 1
end
lin = SmartWire::Kerberos.candidates('x86_64-linux')
first_bare = lin.index { |p| !p.start_with?('/') }
unless first_bare && lin[0...first_bare].size >= 1 && lin[first_bare..].none? { |p| p.start_with?('/') }
  warn "FAILED: Linux order: #{lin.inspect}"; fails += 1
end
begin
  SmartWire::Kerberos.load!
  puts 'ok: GSSAPI loaded on this host'
rescue SmartWire::Kerberos::Unavailable => e
  warn "FAILED: load!: #{e.message}"; fails += 1
end
puts 'ok: #114 candidate lists' if fails.zero?
exit(fails.zero? ? 0 : 1)
