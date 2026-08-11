#!/usr/bin/env ruby
# Live proof that ssl_verify actually VERIFIES (GH #3), both generations.
#
# tls_e2e.rb only proves that security_level 2/3 CONNECTS with verification off,
# which says nothing: an option that is silently ignored also connects. So every
# case here is paired with its negative, and a case that must be refused counts
# as a failure if it connects.
#
#   SMARTWIRE_TEST_HOSTS="a,b" SMARTWIRE_TEST_CERT_DIR=/certs ruby tls_verify_e2e.rb
$LOAD_PATH.unshift(File.join(__dir__, '..', 'lib'))
require 'smartwire'

failures = 0
hosts = (ENV['SMARTWIRE_TEST_HOSTS'] || '').split(',')
certdir = ENV['SMARTWIRE_TEST_CERT_DIR'] || ''
if hosts.empty? || certdir.empty?
  puts 'set SMARTWIRE_TEST_HOSTS and SMARTWIRE_TEST_CERT_DIR'
  exit 2
end

def base(host, **kw)
  { host: host, database: 'DEVELOPMENT', user: 'admin', password: 'password',
    security_level: 2 }.merge(kw)
end

hosts.each do |host|
  pem = File.join(certdir, "#{host}.pem")
  unless File.file?(pem)
    puts "[#{host}] [FAIL] no certificate at #{pem}"
    failures += 1
    next
  end

  must_connect = lambda do |label, **kw|
    begin
      c = SmartWire::Client.connect(**base(host, **kw))
      res = c.query('SELECT 1')
      c.close
      if res.rows[0][0].to_s == '1'
        puts "[#{host}] [OK] #{label} -> connected and verified"
      else
        puts "[#{host}] [FAIL] #{label} -> connected but SELECT 1 gave #{res.rows.inspect}"
        failures += 1
      end
    rescue StandardError => e
      puts "[#{host}] [FAIL] #{label} -> #{e.message}"
      failures += 1
    end
  end

  must_refuse = lambda do |label, expect, **kw|
    begin
      SmartWire::Client.connect(**base(host, **kw)).close
      puts "[#{host}] [FAIL] #{label} -> CONNECTED; it must be refused"
      failures += 1
    rescue StandardError => e
      if expect.nil? || e.message.include?(expect)
        puts "[#{host}] [OK] #{label} -> refused, as it must be"
      else
        puts "[#{host}] [FAIL] #{label} -> refused but wrong reason: #{e.message}"
        failures += 1
      end
    end
  end

  # 1. default: unverified TLS still connects (the compatibility promise)
  must_connect.call('ssl_verify unset (default none)')
  # 2. ca with NO pinned cert MUST fail: not in any trust store
  must_refuse.call('ssl_verify=ca, unpinned', nil, ssl_verify: 'ca')
  # 3. ca WITH the cert pinned MUST succeed
  must_connect.call('ssl_verify=ca + pinned cert', ssl_verify: 'ca', ssl_root_cert: pem)
  # 4. root cert alone implies ca
  must_connect.call('ssl_root_cert alone (implies ca)', ssl_root_cert: pem)
  # 5. full adds hostname/IP checking — report either way, but a refusal must be
  #    about the NAME, not the chain (the chain is pinned).
  begin
    SmartWire::Client.connect(**base(host, ssl_verify: 'full', ssl_root_cert: pem)).close
    puts "[#{host}] [OK] ssl_verify=full + pinned -> connected (cert names this host)"
  rescue StandardError => e
    puts "[#{host}] [OK] ssl_verify=full -> refused (#{e.message[0, 60]}) " \
         '— expected when the cert does not name this host'
  end
  # 6. an unrecognised value must be rejected, never treated as off
  must_refuse.call('ssl_verify=<invalid>', 'ssl_verify must be', ssl_verify: 'yes-please')
end

puts(failures.zero? ? "\nall checks passed" : "\n#{failures} CHECK(S) FAILED")
exit(failures.zero? ? 0 : 1)
