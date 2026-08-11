#!/usr/bin/env ruby
# Live Kerberos E2E. Host/database/user are read from env vars so no
# customer-identifying values are hardcoded in the committed source (see
# the project's docs-sanitisation rule). Run:
#
#   KRB5CCNAME=FILE:/tmp/smartwire_e2e_cc \
#   SMARTWIRE_KRB_HOST=<appliance-fqdn> SMARTWIRE_KRB_DB=SYSTEM \
#   SMARTWIRE_KRB_USER=<kerberos-principal> \
#   ruby test/kerberos_e2e.rb identity
#
# Also exercises: password-auth regression on both appliances (`pw <host>`),
# and the negative test (bogus KRB5CCNAME — `negative`).
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'

# Kerberos connect with NO password, then prove identity: the current
# database user must equal the principal that owns the active ticket.
def run_identity
  host = ENV.fetch('SMARTWIRE_KRB_HOST') { raise 'SMARTWIRE_KRB_HOST not set' }
  db = ENV.fetch('SMARTWIRE_KRB_DB', 'SYSTEM')
  user = ENV.fetch('SMARTWIRE_KRB_USER') { raise 'SMARTWIRE_KRB_USER not set' }

  c = SmartWire::Client.connect(host: host, database: db, user: user, kerberos: true)
  puts 'connected via Kerberos, no password sent'

  res = c.query('SELECT CURRENT_USER')
  current_user = res.rows[0][0] || '<null>'
  puts "CURRENT_USER = #{current_user}"

  # The appliance folds unquoted identifiers to upper case; compare
  # case-insensitively against the principal we asked to connect as.
  unless current_user.casecmp(user).zero?
    raise "identity mismatch: connected as ticket principal '#{user}' but CURRENT_USER reports '#{current_user}'"
  end
  puts 'identity verified: CURRENT_USER matches the ticket principal'
  c.close
end

# Password-auth regression: prove the pre-existing password path still
# works on an appliance (run against BOTH appliances to prove the
# Kerberos changes did not break MD5/SHA-256 auth).
def run_password(host)
  user = ENV.fetch('SMARTWIRE_PW_USER', 'admin')
  password = ENV.fetch('SMARTWIRE_PW_PASSWORD') { raise 'SMARTWIRE_PW_PASSWORD not set' }
  db = ENV.fetch('SMARTWIRE_PW_DB', 'SYSTEM')
  c = SmartWire::Client.connect(host: host, database: db, user: user, password: password)
  res = c.query('SELECT CURRENT_USER')
  puts "password auth OK, CURRENT_USER = #{res.rows[0][0].inspect}"
  c.close
end

# Negative test: point KRB5CCNAME at a bogus path and confirm the driver
# fails BEFORE writing anything to the socket, with an actionable message
# mentioning kinit. (Never destroys the real ticket cache — this test
# only overrides the env var for its own process.)
def run_negative
  host = ENV.fetch('SMARTWIRE_KRB_HOST') { raise 'SMARTWIRE_KRB_HOST not set' }
  db = ENV.fetch('SMARTWIRE_KRB_DB', 'SYSTEM')
  user = ENV.fetch('SMARTWIRE_KRB_USER') { raise 'SMARTWIRE_KRB_USER not set' }
  ENV['KRB5CCNAME'] = 'FILE:/tmp/smartwire_e2e_cc_bogus_does_not_exist'

  begin
    SmartWire::Client.connect(host: host, database: db, user: user, kerberos: true)
    raise 'expected Kerberos connect to fail with a bogus ticket cache, but it succeeded'
  rescue SmartWire::Kerberos::Unavailable, SmartWire::Kerberos::Error, SmartWire::Error => e
    puts "got expected failure: #{e.message}"
    raise "error message does not mention kinit (not actionable enough): #{e.message}" unless e.message.downcase.include?('kinit')
  end
end

mode = ARGV[0] || 'identity'
begin
  case mode
  when 'identity' then run_identity
  when 'pw'
    host = ARGV[1] or raise 'usage: kerberos_e2e.rb pw <host>'
    run_password(host)
  when 'negative' then run_negative
  else raise "unknown mode #{mode}"
  end
  puts "[#{mode}] [OK]"
rescue StandardError => e
  puts "[#{mode}] [FAIL] #{e.message}"
  exit 1
end
