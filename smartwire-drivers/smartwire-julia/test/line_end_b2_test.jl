# Batch B2, item 1 (security): every statement scanner ends a '--' comment at
# the first "\r" OR "\n", as NPS does (live on NPS 7.2 and 11.2:
# 'SELECT 1 AS a --x\r, 2 AS b' gives two columns), and the SET DATESTYLE
# guard reads a quoted parameter name by its content (QUOTED SET NAME, review
# of #1126: NPS accepts SET "DATESTYLE" and SET "datestyle").
#
# The scanners of this driver and the one rule they share (line_comment_end):
#   scan_code         the placeholder scan (render_params, prepare) and the
#                     ';' check of a DDL fragment (Catalog.check_fragment)
#   blank_non_code    the SET DATESTYLE guard (sets_datestyle)
#   first_keyword_is  the first-keyword scan (COMMIT, ROLLBACK, BEGIN rules)
#   statement_heads   the statement splitter and the transaction text check
#   Catalog.named_params  the :name scan of a catalog query
# Offline. Run: julia --project=. test/line_end_b2_test.jl
include("../src/SmartWire.jl")
using .SmartWire
const SW = SmartWire
const Cat = SmartWire.Catalog

failures = 0
function check(ok::Bool, what::String)
    global failures
    ok || (failures += 1; println(stderr, "FAILED: ", what))
    ok && println("ok   ", what)
end
threw(f) = try f(); nothing catch e; e end
safe(f) = try f() catch e; e end
emsg(e) = e === nothing ? "no error" : e isa SW.SmartWireError ? e.msg : sprint(showerror, e)

# (a) The fragment check refuses 'x --c\r; DROP TABLE t'.
let e = threw(() -> Cat.check_fragment("coldefault", "x --c\r; DROP TABLE t"; final=false))
    check(e isa SW.SmartWireError && occursin("';'", emsg(e)),
          "(a) the DDL fragment check refuses 'x --c\\r; DROP TABLE t': $(emsg(e))")
end
check(threw(() -> Cat.check_fragment("coldefault", "x --c; DROP TABLE t"; final=false)) !== nothing,
      "(a) the same text with no CR is refused at its end (the comment runs to the end)")

# (b) A placeholder after '--c\r' is bound.
check(safe(() -> SW.render_params("SELECT 1 --c\r, ?", Any[5])) == "SELECT 1 --c\r,  5",
      "(b) a placeholder after '--c\\r' is bound")
check(safe(() -> SW.render_params("SELECT ? --c\r", Any[5])) == "SELECT  5 --c\r", "(b) a placeholder before the comment is bound")

# (c) The injection case. The server reads "SELECT 1 --'\r, '\n ?" as: a
# comment that ends at the CR, then ", " and an UNTERMINATED literal "'\n ?".
# A scanner that ends the comment only at LF sees a literal "', '" hidden in
# the comment, and then a code '?' after the LF: it would put the caller's
# value into the SQL as code. The driver must see the unterminated literal and
# refuse; nothing is interpolated.
let e = threw(() -> SW.render_params("SELECT 1 --'\r, '\n ?", Any["1 OR 1=1"]))
    check(e isa SW.SmartWireError && occursin("unterminated string literal", emsg(e)),
          "(c) \"SELECT 1 --'\\r, '\\n ?\" with one value is refused as an unterminated literal: $(emsg(e))")
end
let e = threw(() -> SW.placeholder_positions("SELECT 1 --'\r, '\n ?"))
    check(e isa SW.SmartWireError, "(c) the placeholder scan itself refuses the text")
end
# The prepared-statement path uses the same scan.
let e = threw(() -> SW.prepare(SW.Connection(SW.Sockets.TCPSocket(), C_NULL, C_NULL, "", "", "", nothing, nothing, false),
                               "SELECT 1 --'\r, '\n ?"))
    check(e isa SW.SmartWireError && occursin("unterminated", emsg(e)), "(c) prepare refuses the text too: $(emsg(e))")
end

# The other scanners, one case each.
check(safe(() -> SW.first_keyword_is("--x\rCOMMIT", "COMMIT")) === true, "first_keyword_is: the comment ends at \\r")
check(safe(() -> SW.statement_heads("SELECT 1 --x\r; COMMIT")) == ["SELECT", "COMMIT"], "statement_heads: the ';' after \\r splits")
check(safe(() -> SW.tx_end_in_text("SELECT 1 --x\r; ROLLBACK")) === true, "the transaction text check sees ROLLBACK after the \\r")
check(!SW.tx_end_in_text("SELECT 1 --x; ROLLBACK"), "the transaction text check: ROLLBACK inside the comment is text")
check(safe(() -> SW.sets_datestyle("SELECT 1 --x\r; SET DATESTYLE TO 'SQL'")) === true, "the DATESTYLE guard sees the SET after \\r")
check(safe(() -> [n for (_, _, n) in Cat.named_params("SELECT 1 --c :a\r:b")]) == ["b"], "the catalog :name scan ends the comment at \\r")

# QUOTED SET NAME: NPS reads a quoted parameter name by its content.
for sql in ("SET \"DATESTYLE\" TO 'SQL'", "SET \"datestyle\" TO 'SQL'", "set session \"DateStyle\" to 'SQL'",
            "SELECT 1; SET \"DATESTYLE\" TO 'SQL'", "SET\"DATESTYLE\" TO 'SQL'", "SET DATESTYLE TO 'SQL'",
            # DATESTYLE GUARD WITH COMMENTS (review of node #1114): a comment is a blank.
            "SET/**/DATESTYLE TO 'SQL'", "SET --x\n\"DATESTYLE\" TO 'SQL'", "SET /* a */ SESSION /* b */ datestyle TO 'SQL'",
            "SET --x\r\"datestyle\" TO 'SQL'")
    check(SW.sets_datestyle(sql), "the DATESTYLE guard refuses $(repr(sql))")
end
for sql in ("SELECT '\"DATESTYLE\"'", "SELECT \"DATESTYLE\" FROM t", "SET \"DATE\"\"STYLE\" TO 'SQL'",
            "SET \"DATESTYLE_X\" TO 1", "INSERT INTO t SELECT * FROM EXTERNAL 'f' USING (DATESTYLE 'YMD')")
    check(!SW.sets_datestyle(sql), "the DATESTYLE guard lets $(repr(sql)) pass")
end
# The guard runs before the send: a quoted name throws and nothing is sent.
let c = SW.Connection(SW.Sockets.TCPSocket(), C_NULL, C_NULL, "", "", "", nothing, nothing, false)
    e = threw(() -> SW.query(c, "SET \"datestyle\" TO 'SQL'"))
    check(e isa SW.SmartWireError && e.msg == SW.DATESTYLE_REFUSED, "query refuses SET \"datestyle\" before the send: $(emsg(e))")
end

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
