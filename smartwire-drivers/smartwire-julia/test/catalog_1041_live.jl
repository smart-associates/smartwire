# Live check for #1041: the catalog API and the DDL reconstruction on a real
# appliance.
#  1. Make the test objects I1041_* (test/catalog_1041_objects.jl).
#  2. List them with each Catalog function and check the values.
#  3. Render the DDL of each object, drop the objects, run the DDL, and
#     compare the catalog rows before and after.
#  4. Drop every test object.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB (required). Small
# queries only. SMARTWIRE_I1041_DUMP names a file that gets the DDL text (for
# the comparison with the reference reader).
# Run: julia --project=. test/catalog_1041_live.jl
include("../src/SmartWire.jl")
using .SmartWire
include("catalog_1041_objects.jl")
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
conn(h) = SmartWire.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                            password=ENV["SMARTWIRE_TEST_PASSWORD"])
drop_all(c) = for d in I1041_DROPS; try SmartWire.query(c, d) catch end; end
names(rows, f) = sort([getproperty(r, f) for r in rows])
# A catalog row without the columns that change when an object is made again.
# PROCEDURESIGNATURE keeps the name as the CREATE wrote it: the DDL quotes the
# name, so "I1041_P"(...) follows I1041_P(...) (a note of the catalog file).
stable(r) = NamedTuple(k => v for (k, v) in pairs(r) if !(k in (:objid, :refconstrname, :proceduresignature)))

# What the catalog says about the objects: compared before and after the DDL runs again.
function picture(c, schema, args)
    out = Dict{String,Any}()
    for (kind, name) in I1041_OBJECTS
        if kind == "table"
            out["columns $name"] = stable.(Cat.columns(c, schema, name))
            k = Cat.keys(c, schema, name)
            out["keys $name"] = (stable.(k.primary_key), stable.(k.unique_keys), stable.(k.foreign_keys))
            out["dist $name"] = stable.(Cat.fetch(c, "distribution_columns"; schema=schema, relation=name))
            out["org $name"] = stable.(Cat.fetch(c, "organize_columns"; schema=schema, relation=name))
            out["table $name"] = stable.(Cat.fetch(c, "table"; schema=schema, relation=name))
        elseif kind == "view"
            out["view $name"] = stable.(Cat.fetch(c, "view"; schema=schema, view=name))
        elseif kind == "synonym"
            out["synonym $name"] = stable.(Cat.fetch(c, "synonym"; schema=schema, synonym=name))
        elseif kind == "sequence"
            out["sequence $name"] = Cat.fetch(c, "sequence_attributes"; database=Cat.current_database(c), schema=schema, sequence=name)
        elseif kind == "procedure"
            out["procedure $name"] = stable.(Cat.fetch(c, "procedure_definition"; schema=schema, procedure=name, arguments=args))
        end
    end
    out
end

dump = get(ENV, "SMARTWIRE_I1041_DUMP", "")
for (hi, h) in enumerate(hosts)
    println("== host ", hi)
    c = conn(h)
    try
        drop_all(c)
        for s in I1041_SETUP; SmartWire.query(c, s); end
        println("   NPS ", join(Cat.server_version(c), "."))
        # ---- the lists --------------------------------------------------------------
        check(uppercase(DB) in uppercase.(names(Cat.databases(c), :database)), "databases lists the test database")
        check(length(Cat.databases(c; pattern=Cat.like_escape(Cat.current_database(c)))) == 1, "databases with an exact pattern gives one row")
        t = Cat.tables(c; pattern="I1041%")
        check(names(t, :tablename) == ["I1041_Mixed", "I1041_PARENT", "I1041_R", "I1041_T"], "tables: $(names(t, :tablename))")
        schema = t[1].schema
        check(schema in names(Cat.schemas(c; system=true), :schema), "schemas lists the schema of the tables ($schema)")
        check(only(filter(r -> r.tablename == "I1041_T", t)).description == "issue 1041 table", "tables gives the comment")
        check(isempty(Cat.tables(c; pattern="I1041\\_NONE%")), "a pattern that matches nothing gives an empty list")
        check(names(Cat.tables(c; pattern=Cat.like_escape("I1041_T")), :tablename) == ["I1041_T"], "like_escape matches one exact name")
        check(names(Cat.views(c; pattern="I1041%"), :viewname) == ["I1041_V"], "views")
        check(names(Cat.synonyms(c; pattern="I1041%"), :synonym_name) == ["I1041_S"], "synonyms")
        check(names(Cat.sequences(c; pattern="I1041%"), :seqname) == ["I1041_SEQ"], "sequences")
        p = Cat.procedures(c; pattern="I1041%")
        check(names(p, :procedure) == ["I1041_P"] && p[1].executedasowner === false, "procedures: $(p)")
        args = p[1].arguments
        cols = Cat.columns(c, schema, "I1041_T")
        check([r.attname for r in cols] == ["ID", "CUST", "AMT", "CREATED", "PID", "NOTE"], "columns in order: $([r.attname for r in cols])")
        check(cols[3].format_type == "NUMERIC(12,3)" && cols[1].attnotnull === true && cols[5].attnotnull === false &&
              cols[2].description == "customer's name", "columns: type, NOT NULL and comment")
        k = Cat.keys(c, schema, "I1041_T")
        check([r.attname for r in k.primary_key] == ["ID", "CUST"] && [r.attname for r in k.unique_keys] == ["AMT", "CREATED"] &&
              [(r.attname, r.pkrelation, r.pkattname, r.del_type) for r in k.foreign_keys] == [("PID", "I1041_PARENT", "ID", "CASCADE")],
              "keys of I1041_T: primary, unique and foreign")
        kp = Cat.keys(c, schema, "I1041_PARENT")
        check([r.relation for r in kp.referencing_keys] == ["I1041_T"], "referencing keys of I1041_PARENT")
        check(isempty(Cat.keys(c, schema, "I1041_R").primary_key), "a table with no key gives empty key lists")
        other = Cat.tables(c; database=Cat.current_database(c), pattern="I1041%")
        check(names(other, :tablename) == names(t, :tablename), "the database argument reads the same rows")
        # ---- errors: never an empty answer ------------------------------------------
        for (what, run) in (("columns", () -> Cat.columns(c, schema, "I1041_NONE")), ("keys", () -> Cat.keys(c, schema, "I1041_NONE")),
                            ("ddl table", () -> Cat.ddl(c, "table", schema, "I1041_NONE")), ("ddl view", () -> Cat.ddl(c, "view", schema, "I1041_NONE")),
                            ("ddl sequence", () -> Cat.ddl(c, "sequence", schema, "I1041_NONE")),
                            ("tables of a database that does not exist", () -> Cat.tables(c; database="I1041_NO_DB")))
            e = threw(run)
            check(e isa SmartWire.SmartWireError, "$what of an object that does not exist throws ($(e === nothing ? "no error" : first(e.msg, 90)))")
        end
        check(!c.closed && !c.in_tx, "the connection is healthy after the errors")
        # ---- DDL round trip ---------------------------------------------------------
        ddl = [(kind, name, Cat.ddl(c, kind, schema, name; arguments=(kind == "procedure" ? args : nothing))) for (kind, name) in I1041_OBJECTS]
        for (kind, name, st) in ddl
            println("-- $kind $name"); foreach(println, st)
        end
        isempty(dump) || open(dump * ".$hi", "w") do io
            for (kind, name, st) in ddl, s in st; println(io, kind, "\t", name, "\t", repr(s)); end
        end
        before = picture(c, schema, args)
        drop_all(c)
        check(isempty(Cat.tables(c; pattern="I1041%")) && isempty(Cat.views(c; pattern="I1041%")), "the objects are dropped")
        for (kind, name, st) in ddl, s in st
            SmartWire.query(c, s)
        end
        after = picture(c, schema, args)
        for key in sort(collect(keys(before)))
            check(isequal(before[key], after[key]), "round trip: $key is the same" *
                  (isequal(before[key], after[key]) ? "" : "\n     before $(before[key])\n     after  $(after[key])"))
        end
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h))
        drop_all(c)
        left = vcat(names(Cat.tables(c; pattern="I1041%"), :tablename), names(Cat.views(c; pattern="I1041%"), :viewname),
                    names(Cat.synonyms(c; pattern="I1041%"), :synonym_name), names(Cat.sequences(c; pattern="I1041%"), :seqname),
                    names(Cat.procedures(c; pattern="I1041%"), :procedure))
        check(isempty(left), "every test object is dropped ($left)")
        SmartWire.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
