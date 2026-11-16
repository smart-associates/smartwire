#!/usr/bin/env ruby
# Regression test for #98: with local_data_dir set, a parent directory that a
# co-user swaps for a symlink between checked_ext_path and the open must not
# make the driver write server data, or read a file, outside the root. The
# REAL checked_ext_path, open_ext_write and open_ext_file run; the swap
# happens between them.
$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'smartwire'
require 'tmpdir'
require 'fileutils'

$failures = 0
def check(cond, msg)
  return if cond
  $failures += 1
  warn "FAILED: #{msg}"
end

def with_tree
  Dir.mktmpdir do |base|
    root = File.join(base, 'root')
    outside = File.join(base, 'outside')
    FileUtils.mkdir_p(File.join(root, 'sub'))
    FileUtils.mkdir_p(outside)
    File.binwrite(File.join(outside, 'load.dat'), "OUTSIDE-SECRET\n")
    c = SmartWire::Client.allocate
    c.instance_variable_set(:@local_data_dir, root)
    yield c, root, outside
  end
end

def swap(root, outside)
  sub = File.join(root, 'sub')
  File.rename(sub, sub + '.old')
  File.symlink(outside, sub)
end

[false, true].each do |no_fd_path|
  label = no_fd_path ? 'realpath fallback' : 'descriptor path'
  with_tree do |c, root, outside|
    c.define_singleton_method(:ext_fd_real_path) { |_f| nil } if no_fd_path
    checked = c.send(:checked_ext_path, File.join(root, 'sub', 'unload.dat'))
    check(checked, "#{label}: the check refused a path inside the root")
    swap(root, outside)
    f = c.send(:open_ext_write, checked)
    f.write("SERVER-DATA\n")
    f.close
    leaked = File.join(outside, 'unload.dat')
    check(!File.exist?(leaked) || File.size(leaked).zero?,
          "#{label}: write: server data landed outside local_data_dir")
    # (#98) With the Linux walk, the open fails before it creates anything.
    if File.directory?('/proc/self/fd')
      check(!File.exist?(leaked), "#{label}: write: an empty file was created outside local_data_dir")
    end
    check(c.instance_variable_get(:@ext_refused), "#{label}: write: no refusal was recorded")
  end
  with_tree do |c, root, outside|
    c.define_singleton_method(:ext_fd_real_path) { |_f| nil } if no_fd_path
    checked = c.send(:checked_ext_path, File.join(root, 'sub', 'load.dat'))
    swap(root, outside)
    begin
      f = c.send(:open_ext_file, checked, false, true)
      f.close
      check(false, "#{label}: load: a file outside local_data_dir was opened")
    rescue SmartWire::Client::ExtPathRefused
      nil
    end
  end
end

with_tree do |c, root, _outside|
  # Below a subdirectory: written through the /proc walk where it exists;
  # refused (#122) where it does not, as on macOS.
  checked = c.send(:checked_ext_path, File.join(root, 'sub', 'ok.dat'))
  f = c.send(:open_ext_write, checked)
  f.write("DATA\n")
  f.close
  if File.directory?('/proc/self/fd')
    check(File.binread(File.join(root, 'sub', 'ok.dat')) == "DATA\n", 'inside root: write failed')
    f = c.send(:open_ext_file, checked, false, true)
    check(f.read == "DATA\n", 'inside root: load failed')
    f.close
    check(c.instance_variable_get(:@ext_refused).nil?, 'inside root: a refusal was recorded')
  else
    check(!File.exist?(File.join(root, 'sub', 'ok.dat')) && c.instance_variable_get(:@ext_refused),
          'no /proc: a subdirectory write was not refused (#122)')
  end
end

with_tree do |c, root, _outside|
  # Directly in the root: always written.
  checked = c.send(:checked_ext_path, File.join(root, 'top.dat'))
  f = c.send(:open_ext_write, checked)
  f.write("TOP\n")
  f.close
  f = c.send(:open_ext_file, checked, false, true)
  check(f.read == "TOP\n", 'root: write then load failed')
  f.close
  check(c.instance_variable_get(:@ext_refused).nil?, 'root: a refusal was recorded')
end

# (#122) With no descriptor walk (no /proc/self/fd, as on macOS), a write
# below a subdirectory is refused before any open; a write directly in the
# root still works.
with_tree do |c, root, outside|
  c.define_singleton_method(:ext_walk_open) { |_p, _f| nil }
  checked = c.send(:checked_ext_path, File.join(root, 'sub', 'unload.dat'))
  swap(root, outside)
  begin
    f = c.send(:open_ext_file, checked, true, false)
    f.close
    check(false, '#122 no-walk: subdir write not refused')
  rescue SmartWire::Client::ExtPathRefused => e
    check(e.message.include?('below a subdirectory'), "#122 no-walk: wrong refusal: #{e.message}")
  end
  check(!File.exist?(File.join(outside, 'unload.dat')), '#122 no-walk: a file was created outside local_data_dir')
  f = c.send(:open_ext_file, File.join(root, 'top.dat'), true, false)
  f.close
end

exit 1 if $failures > 0
puts 'OK: a parent directory swap cannot move a write or a load outside local_data_dir'
