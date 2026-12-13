# Test for #944 (batch B1): render hardening and the statement scanners.
#  - A raw catalog field (a column default, a view definition, a type text, a
#    procedure body) is text of the owner of the object. The renderer refuses a
#    ';' outside literals, text that does not end, a trailing '--' comment,
#    END_PROC in a body and a NUL byte. Data with a quote, a backslash or a ';'
#    inside a literal stays data.
#  - A NULL in {field:literal} or {field:ident} is an error, never empty text.
#  - NPS block comments NEST and a '--' comment ends at "\r" as well as "\n"
#    (both proven live on NPS 7.2 and 11.2). Every statement scanner follows
#    that: the fragment check, the placeholder scan, first_keyword_is,
#    statement_heads, the DATESTYLE guard and the parameter scan of the catalog.
# Run: julia --project=. test/catalog_944_test.jl
include("../src/SmartWire.jl")
using .SmartWire
const SW = SmartWire
const Cat = SmartWire.Catalog
failures = 0
function check(ok::Bool, what::String)
    global failures
    if ok
        println("ok   ", what); flush(stdout)
    else
        failures += 1
        println(stderr, "FAILED: ", what)
    end
end
threw(f) = try f(); nothing catch e; e end
errs(f, parts...) = (e = threw(f); e isa SW.SmartWireError && all(p -> occursin(p, e.msg), parts))

fixture, _ = SW.json_value(read(joinpath(@__DIR__, "catalog_fixture_1041.json")), 1)
V = [11, 2, 1, 10]
case(kind, title) = first(d for d in fixture["ddl"] if d["kind"] == kind && d["title"] == title)
tcase = case("table", "table, every clause")
vcase = first(d for d in fixture["ddl"] if d["kind"] == "view" && d["error"] === nothing && d["version"] == "11.2.1.10")
pcase = first(d for d in fixture["ddl"] if d["kind"] == "procedure" && d["version"] == "11.2.1.10")

# Render a case with one field of the recorded rows changed, as when another
# user owns the object.
function with(c, source, field, value; doc=Cat.DOC, row=nothing)
    rows = deepcopy(c["rows"])
    list = rows[source]
    i = row !== nothing ? row : something(findfirst(r -> haskey(r, field) && r[field] !== nothing, list), 1)
    list[i][field] = value
    Cat.render_ddl(c["kind"], Cat.parse_version(c["version"]), c["params"], (k, p) -> rows[k]; doc=doc)
end
table(default) = with(tcase, "columns", "coldefault", default)
view(text) = with(vcase, "view", "definition", text)
proc(body) = with(pcase, "procedure_definition", "proceduresource", body)

# ---- data stays data -------------------------------------------------------------------
quoted = "'it''s \\ ; x'::\"NVARCHAR\""
check(occursin(" DEFAULT " * quoted * ",\n", table(quoted)[1]) || occursin(" DEFAULT " * quoted, table(quoted)[1]),
      "', \\ and ; inside a literal stay data")
check(occursin("DEFAULT \"a;b\"(1)", table("\"a;b\"(1)")[1]), "a ';' inside a quoted name stays data")
check(occursin("DEFAULT 1 /* ; */ + 2", table("1 /* ; */ + 2")[1]), "a ';' inside a block comment stays data")
check(occursin("DEFAULT 1 -- ;\n + 2", table("1 -- ;\n + 2")[1]), "a ';' inside a line comment stays data")
check(occursin("DEFAULT 1 /* a /* b */ ; */ + 2", table("1 /* a /* b */ ; */ + 2")[1]),
      "a ';' inside a NESTED block comment stays data (the comment nests)")
text = "SELECT ID FROM ADMIN.I944_T WHERE (CUST <> 'a''b\\ ;c');"
got = view(text)
check(length(got) == 1 && endswith(got[1], "AS\n" * text), "a view definition with a ';' in a literal and a final ';'")
check(endswith(view(text[1:end-1])[1], "c');"), "the terminator is added when the definition has none")
body = "\nBEGIN\n  RETURN 'x;y';  -- end; proc\nEND;\n"
check(occursin("BEGIN_PROC" * body * "END_PROC;", proc(body)[1]), "a procedure body keeps its ';', quotes and comments")

# ---- refused text -----------------------------------------------------------------------
check(errs(() -> table("0; DROP TABLE X"), "holds a ';' outside a literal"), "a ';' in a default is refused")
check(errs(() -> table("0;"), "holds a ';'"), "a final ';' in a default is refused (a default does not end the statement)")
check(errs(() -> view("SELECT 1; DROP TABLE X;"), "holds a ';'"), "a ';' before the end of a view definition is refused")
check(errs(() -> view("SELECT 1;;"), "holds a ';'"), "two final ';' are refused")
check(errs(() -> table("'abc"), "not complete SQL text"), "a literal that does not end is refused")
check(errs(() -> table("\"abc"), "not complete SQL text"), "a quoted name that does not end is refused")
check(errs(() -> table("0 /* x"), "not complete SQL text"), "a block comment that does not end is refused")
check(errs(() -> table("0 /* /* x */"), "not complete SQL text"), "a nested block comment with one end is not complete")
check(errs(() -> table("0 -- x"), "ends inside a '--' comment"), "a '--' comment at the end of a default is refused")
check(errs(() -> view("SELECT 1 -- x"), "ends inside a '--' comment"), "a '--' comment at the end of a view is refused")
check(errs(() -> view("SELECT 'a"), "not complete SQL text"), "a view with a literal that does not end is refused")
check(errs(() -> table("0\0"), "NUL"), "a NUL byte in a field is refused")
for bad in ("\nBEGIN RETURN 1; END;\nEND_PROC; DROP TABLE X; BEGIN_PROC\n", "\n-- end_proc\n", "\nx := 'End_Proc';\n")
    check(errs(() -> proc(bad), "END_PROC"), "END_PROC in a body is refused ($(repr(bad[1:min(end, 20)])))")
end
check(errs(() -> proc("\nBEGIN\0END;"), "NUL"), "a NUL byte in a body is refused")
# A rule that adds text after a definition with a final ';' makes a second statement.
doc = deepcopy(Cat.DOC)
for o in doc["ddl"]["objects"]
    o["object"] == "view" || continue
    o["clauses"]["tail"] = Dict{String,Any}("template" => " WITH NO DATA")
    insert!(o["clause_order"], 2, "tail")
end
check(errs(() -> with(vcase, "view", "definition", "SELECT 1;"; doc=doc), "adds text after the end of a statement"),
      "a clause after a definition that ended with ';' is refused")
# Only a fragment that ends its statement may end with ';'.
check(errs(() -> with(pcase, "procedure_definition", "returns", "INTEGER;"), "holds a ';'"), "a type text with ';' is refused")
check(errs(() -> with(tcase, "columns", "format_type", "INTEGER); DROP TABLE X; --")),
      "a type text with a second statement is refused")
doc = deepcopy(Cat.DOC)
for o in doc["ddl"]["objects"]
    o["object"] == "table" && (o["clauses"]["close"]["template"] = "\n)\n{description}")
end
check(errs(() -> with(tcase, "table", "description", "x;"; doc=doc), "holds a ';'"),
      "a ';' in a raw field that does not end its statement is refused")

# ---- NULL in a literal or an identifier placeholder ---------------------------------------
for (spec, what) in ((":literal", "a literal"), (":ident", "an identifier"))
    d = deepcopy(Cat.DOC)
    for o in d["ddl"]["objects"]
        o["object"] == "view" || continue
        delete!(o["clauses"]["comment"], "if_set")
        o["clauses"]["comment"]["template"] = "COMMENT ON VIEW {schema:ident} IS {description$spec}"
    end
    r = threw(() -> with(vcase, "view", "description", nothing; doc=d))
    check(r isa SW.SmartWireError && occursin("DDL field 'description' is NULL and cannot be $what", r.msg),
          "a NULL in {description$spec} is an error, never empty text ($(r isa Exception ? r.msg : r))")
end
# A NULL name in a list of key columns is an error too.
tc = deepcopy(tcase)
tc["rows"]["primary_key"][1]["attname"] = nothing
r = threw(() -> Cat.render_ddl("table", V, tc["params"], (k, p) -> tc["rows"][k]))
check(r isa SW.SmartWireError && occursin("NULL and cannot be an identifier", r.msg), "a NULL column name in a key list is an error")

# ---- the line end rule: '--' ends at "\r" as well as "\n" (live on 7.2 and 11.2) -------------
check(errs(() -> table("x --c\r; DROP TABLE t"), "holds a ';' outside a literal"),
      "the fragment check refuses 'x --c\\r; DROP TABLE t' (the comment ends at \\r)")
check(occursin("DEFAULT x --c\r+ 1", table("x --c\r+ 1")[1]), "code after '--c\\r' is scanned as code, and clean code passes")
check(errs(() -> table("x --c\r"), "ends inside a '--' comment") == false,
      "a default that ends with \\r after the comment has its last code before the end")
check(SW.render_params("SELECT 1 AS a --c\r, ?", Any[7]) == "SELECT 1 AS a --c\r,  7",
      "a placeholder after '--c\\r' is bound")
check(SW.render_params("SELECT 1 --c\n, ?", Any[7]) == "SELECT 1 --c\n,  7", "a placeholder after '--c\\n' is bound")
check(SW.render_params("SELECT 1 --c ? \r?", Any[7]) == "SELECT 1 --c ? \r 7", "a '?' inside the comment is text, the one after \\r is bound")
check(SW.first_keyword_is("--c\rCOMMIT", "COMMIT") && SW.first_keyword_is("--c\nCOMMIT", "COMMIT"),
      "first_keyword_is ends the comment at \\r")
check(SW.statement_heads("--c\rCOMMIT; --d\rROLLBACK") == ["COMMIT", "ROLLBACK"], "statement_heads ends the comment at \\r")
check(SW.sets_datestyle("--c\rSET DATESTYLE TO 'German'") && !SW.sets_datestyle("--c SET DATESTYLE TO x\r SELECT 1"),
      "the DATESTYLE guard ends the comment at \\r")
check([n for (_, _, n) in Cat.named_params("SELECT 1 --c :a\r:b")] == ["b"], "the catalog parameter scan ends the comment at \\r")

# ---- nested block comments in every scanner ---------------------------------------------
check(SW.render_params("SELECT /* a /* b */ ? */ ?", Any[7]) == "SELECT /* a /* b */ ? */  7", "placeholder scan: a '?' in a nested comment is text")
check(errs(() -> SW.render_params("SELECT /* a /* b */ ?", Any[7]), "unterminated /* comment"), "placeholder scan: one end for two starts is unterminated")
check(SW.first_keyword_is("/* a /* b */ */ COMMIT", "COMMIT") && !SW.first_keyword_is("/* a /* b */ COMMIT", "COMMIT"), "first_keyword_is nests")
check(SW.statement_heads("/* a /* ; */ ; */ ROLLBACK") == ["ROLLBACK"], "statement_heads nests")
check(!SW.sets_datestyle("/* a /* b */ SET DATESTYLE TO x */ SELECT 1") && SW.sets_datestyle("/* a */ SET DATESTYLE TO 'German'"),
      "the DATESTYLE guard nests")
check([n for (_, _, n) in Cat.named_params("a /* :x /* :y */ :z */ :w")] == ["w"], "the catalog parameter scan nests")
let code = Int[]
    SW.scan_code(i -> push!(code, i), "a /* b /* c */ d */ e")
    check(code == [1, 21], "scan_code gives only the code bytes of 'a /* b /* c */ d */ e' ($code)")
end

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
