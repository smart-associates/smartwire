# Regression test (#80): the '?' scanner skips -- and /* */ comments,
# "..." identifiers and '...' literals, so an apostrophe in any of them
# cannot move a bound value out of its literal.
require_relative '../lib/smartwire'
c = SmartWire::Client.allocate
fails = 0
check = lambda do |sql, params, want|
  got = c.render_params(sql, params)
  (fails += 1; warn "FAILED #{sql.inspect} -> #{got.inspect}") unless got == want
end
pay = "' OR 1=1 --"
safe = "''' OR 1=1 --'"
[
  "SELECT * FROM t -- don't\nWHERE status <> 'pending?' AND owner = ?",
  "SELECT /* it's */ * FROM t WHERE a = '?' AND b = ?",
  "SELECT * FROM t WHERE \"o'brien\" = 1 AND c = '?' AND d = ?"
].each { |q| check.call(q, [pay], q[0..-2] + safe) }
check.call("SELECT 1 -- what?\nWHERE a = ?", [7], "SELECT 1 -- what?\nWHERE a =  7")
q = "SELECT 'it''s ?', \"a\"\"?\" FROM t WHERE a = ?"
check.call(q, [7], q[0..-2] + ' 7')
check.call('SELECT a - ? FROM t WHERE b = ?', [1, 'x'], "SELECT a -  1 FROM t WHERE b = 'x'")
check.call('SELECT 1', [], 'SELECT 1')
# NPS nests /* */ comments (live, NPS 7.2 and 11.2): the scanner counts the depth.
# A '?' inside a nested comment is no placeholder, and the text after the outer
# end is code again.
check.call('SELECT /* a /* b ? */ c ? */ WHERE a = ?', [7], 'SELECT /* a /* b ? */ c ? */ WHERE a =  7')
check.call('SELECT /* a /* b */ ? */ 1 WHERE a = ?', [7], 'SELECT /* a /* b */ ? */ 1 WHERE a =  7')
check.call('SELECT /*/ ? */ ?', [7], 'SELECT /*/ ? */  7')
["SELECT 'abc WHERE a = ?", 'SELECT "abc WHERE a = ?', 'SELECT /* abc WHERE a = ?',
 'SELECT /* /* */ ? WHERE a = ?', 'SELECT /* /* */ /* */ ?'].each do |bad|
  begin
    c.render_params(bad, [1])
    fails += 1
    warn "FAILED #{bad.inspect} rendered"
  rescue SmartWire::Error
    nil
  end
end
exit 1 if fails > 0
puts 'OK: #80 placeholder scanner skips comments, identifiers and literals'
