# Live check for batch B1 (names, render hardening, transactions, on_connect, status
# message) on a real appliance. Test objects are ICX_JULIA_B1_*; all are dropped at the end.
#  1. export_ddl(conn, "<plain lower-case schema>") exports the schema; the quoted lower-case
#     form finds no schema.
#  2. A plain lower-case table name with the character U+00DF finds the upper-case table.
#  3. A view whose stored definition ends in a '--' comment is refused by the DDL renderer.
#  4. transaction(): commit and rollback; COMMIT text inside the block is refused.
#  5. on_connect runs; status_message gives the tag; a nested comment and a "\r" comment end
#     work as a statement on the server.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD,
# SMARTWIRE_TEST_DB. Tiny queries only. Not run by CI. NPS 7.2 restarts when a client closes
# mid-query: nothing here kills a running statement.
# Run: julia --project=. test/b1_live.jl
include("../src/SmartWire.jl")
using .SmartWire
const SW = SmartWire
const Cat = SmartWire.Catalog
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
threw(f) = try f(); nothing catch e; e end
conn(h; kw...) = SW.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"]; kw...)
qry(c, sql) = SW.query(c, sql)
count_rows(c, t) = parse(Int, qry(c, "SELECT COUNT(*) FROM $t").rows[1][1])

for h in hosts
    println("--- appliance ", findfirst(==(h), hosts))
    seen_on_connect = Ref(false)
    c = conn(h; on_connect = cc -> (seen_on_connect[] = true; qry(cc, "SELECT 1")))
    check(seen_on_connect[], "on_connect ran after the login")
    schema = String(qry(c, "SELECT CURRENT_SCHEMA").rows[1][1])
    check(SW.status_message(c) == "SELECT", "status_message after a SELECT: $(SW.status_message(c))")
    T = "ICX_JULIA_B1_T"; S = "icx_julia_b1_straße"; V = "ICX_JULIA_B1_V"
    drop_all() = for d in ["DROP VIEW $V", "DROP TABLE $S", "DROP TABLE $T"]
        try qry(c, d) catch end
    end
    drop_all()
    try
        qry(c, "CREATE TABLE $T (ID INTEGER, NAME VARCHAR(20)) DISTRIBUTE ON (ID)")
        qry(c, "CREATE TABLE $S (ID INTEGER) DISTRIBUTE ON RANDOM")      # an unquoted name: NPS folds it
        qry(c, "CREATE VIEW $V AS SELECT ID FROM $T -- trailing note")

        # 1. plain lower-case schema, and the quoted form
        stmts = Cat.export_ddl(c, lowercase(schema); objects=["table"])
        check(any(s -> occursin("\"$schema\".\"$T\"", s), stmts), "export_ddl(conn, \"$(lowercase(schema))\") exports $schema ($(length(stmts)) statements)")
        e = threw(() -> Cat.export_ddl(c, "\"" * lowercase(schema) * "\""))
        check(e isa SW.SmartWireError && occursin("no such schema", e.msg), "the quoted lower-case schema is not found")

        # 2. the character U+00DF
        stored = [r.tablename for r in Cat.tables(c; schema=schema, pattern="icx_julia_b1_stra%")]
        check(stored == ["ICX_JULIA_B1_STRAßE"], "the plain pattern icx_julia_b1_stra% finds $(stored)")
        cols = Cat.columns(c, lowercase(schema), S)
        check(length(cols) == 1 && cols[1].relation == "ICX_JULIA_B1_STRAßE", "columns(conn, plain schema, \"$S\") finds ICX_JULIA_B1_STRAßE")
        e = threw(() -> Cat.columns(c, schema, "\"" * S * "\""))
        check(e isa SW.SmartWireError && occursin("no such object", e.msg), "the quoted lower-case name is not found")
        d = Cat.ddl(c, "table", lowercase(schema), S)
        check(occursin("\"ICX_JULIA_B1_STRAßE\"", d[1]), "ddl of the plain name gives the stored name")
        k = threw(() -> Cat.keys(c, schema, "no_such_table_b1"))
        check(k isa SW.SmartWireError && occursin("no such object", k.msg), "keys of a missing table is a not-found error")

        # 3. render hardening. The server strips a trailing comment from a view, and it keeps
        # no ';' outside a literal in a stored text, so the refusal runs on the live rows with
        # the stored definition replaced, as when the text came from another user.
        v = threw(() -> Cat.ddl(c, "view", schema, lowercase(V)))
        check(v === nothing, "the live view renders (its stored text is clean)")
        ver = Cat.server_version(c)
        params = Dict{String,Any}("schema" => schema, "view" => V)
        for (bad, part) in (("SELECT 1; DROP TABLE X", "holds a ';' outside a literal"),
                            ("SELECT 1 -- c", "ends inside a '--' comment"),
                            ("SELECT 'abc", "not complete SQL text"),
                            ("SELECT 1 /* a /* b */", "not complete SQL text"),
                            ("SELECT 1 --c\r; DROP TABLE X", "holds a ';' outside a literal"))
            e = threw(() -> Cat.render_ddl("view", ver, params, function (key, p)
                rows = Cat.fetch(c, key, p)
                key == "view" ? [merge(Dict{String,Any}(String(k) => getfield(rows[1], k) for k in keys(rows[1])), Dict("definition" => bad))] : rows
            end))
            check(e isa SW.SmartWireError && occursin(part, e.msg), "the live view row with the text $(repr(bad)) is refused ($(e isa Exception ? first(e.msg, 70) : e))")
        end

        # 4. transactions
        n0 = count_rows(c, T)
        SW.transaction(c) do
            SW.execute(c, "INSERT INTO $T VALUES (1, 'a')")
        end
        check(count_rows(c, T) == n0 + 1, "transaction commits")
        e = threw(() -> SW.transaction(c) do
            SW.execute(c, "INSERT INTO $T VALUES (2, 'b')")
            error("boom")
        end)
        check(e isa ErrorException && count_rows(c, T) == n0 + 1, "transaction rolls back on an exception")
        e = threw(() -> SW.transaction(c) do
            SW.execute(c, "INSERT INTO $T VALUES (3, 'c')")
            SW.query(c, "/* a /* b */ */ COMMIT")
        end)
        check(e isa SW.SmartWireError && occursin("COMMIT or ROLLBACK in the SQL text", e.msg) && count_rows(c, T) == n0 + 1 && !c.in_tx,
              "COMMIT text in the block is refused, the block rolled back")
        e = threw(() -> SW.transaction(c) do
            try SW.query(c, "SELECT 1/0") catch end
        end)
        check(e isa SW.SmartWireError && occursin("rolled back, not committed", e.msg), "a failed statement makes the end of the block throw")
        SW.execute(c, "INSERT INTO $T VALUES (4, 'd')")
        check(SW.status_message(c) == "INSERT 0 1", "status_message after an INSERT: $(SW.status_message(c))")

        # 5. comments as the server reads them
        r = qry(c, "SELECT 1 AS a /* x /* nested */ y */, 2 AS b")
        check(length(r.columns) == 2, "the server reads a nested block comment as one comment (2 columns)")
        r = qry(c, "SELECT 1 AS a --x\r, 2 AS b")
        check(length(r.columns) == 2, "the server ends a '--' comment at a bare \\r (2 columns)")
        r = SW.query_params(c, "SELECT ? AS a --x\r, ? AS b", Any[1, 2])
        check(length(r.columns) == 2 && r.rows[1] == ["1", "2"], "a placeholder after '--x\\r' is bound and the server agrees")
    finally
        drop_all()
    end
    left = [r.objname for r in Cat.objects(c; schema=schema, pattern="ICX_JULIA_B1%")]
    check(isempty(left), "no test object is left ($(left))")
    SW.close(c)
end
println(fails == 0 ? "all ok" : "$fails FAILED")
exit(fails == 0 ? 0 : 1)
