# Live check for #953 part 3: the connect option char_varchar_encoding.
# Hosts: SMARTWIRE_TEST_HOSTS (comma list), user SMARTWIRE_TEST_USER, password
# SMARTWIRE_TEST_PASSWORD, database SMARTWIRE_TEST_DB (required). Makes
# only I953_ENC and I953_UTF8 and drops them. Small queries only: NPS 7.2
# restarts when a client closes a socket under a running query.
# Run: julia --project=. test/char_varchar_encoding_953_live.jl
include("../src/SmartWire.jl")
using .SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
isempty(hosts) && (println("set SMARTWIRE_TEST_HOSTS"); exit(2))
const DB = get(ENV, "SMARTWIRE_TEST_DB", "")
isempty(DB) && (println("set SMARTWIRE_TEST_DB"); exit(2))
const AS_L9 = "€uro Š ž œ Ÿ"
const AS_L1 = "¤uro ¦ ¸ ½ ¾"
const CAFE = "café ż €"
fails = 0
function check(ok, what)
    global fails += ok ? 0 : 1
    println(ok ? "ok   " : "FAIL ", what); flush(stdout)
end
conn(h, enc) = SmartWire.connect(host=String(h), database=DB, user=ENV["SMARTWIRE_TEST_USER"],
                                 password=ENV["SMARTWIRE_TEST_PASSWORD"], char_varchar_encoding=enc)
drop_all(c) = for t in ("I953_ENC", "I953_UTF8")
    try SmartWire.query(c, "DROP TABLE $t") catch end
end

for h in hosts
    println("== host ", findfirst(==(h), hosts))
    c = conn(h, "latin9")
    try
        drop_all(c)
        SmartWire.query(c, "CREATE TABLE I953_ENC (V VARCHAR(20), C CHAR(12), N NVARCHAR(20))")
        SmartWire.query(c, "INSERT INTO I953_ENC VALUES ('$AS_L9', '$AS_L9', '$AS_L9')")
        SmartWire.query(c, "CREATE TABLE I953_UTF8 (V VARCHAR(20))")
        # The UTF-8 bytes of 'café ż €', one LATIN9 character per byte.
        SmartWire.query(c, "INSERT INTO I953_UTF8 VALUES ('caf' || chr(195) || chr(169) || ' ' || " *
                           "chr(197) || chr(188) || ' ' || chr(226) || chr(130) || chr(172))")
        SmartWire.close(c)

        for (enc, want) in [("latin9", AS_L9), ("LATIN1", AS_L1)]
            c = conn(h, enc)
            r = SmartWire.query(c, "SELECT V, C, N FROM I953_ENC")
            row = r.rows[1]
            check(row[1] == want, "$enc VARCHAR = $(repr(row[1]))")
            check(row[2] == want, "$enc CHAR = $(repr(row[2]))")
            check(row[3] == AS_L9, "$enc NVARCHAR = $(repr(row[3]))")
            SmartWire.close(c)
        end

        c = conn(h, "utf8")
        e = try SmartWire.query(c, "SELECT V, C, N FROM I953_ENC"); nothing catch x; x end
        check(e isa SmartWire.SmartWireError && e.sqlstate == "22021" && occursin("column 1 (V)", e.msg),
              "utf8 on LATIN9 bytes throws 22021: $(e === nothing ? "no error" : sprint(showerror, e))")
        r = SmartWire.query(c, "SELECT 1")
        check(r.rows == [["1"]], "utf8: SELECT 1 on the same connection = $(repr(r.rows))")
        r = SmartWire.query(c, "SELECT N FROM I953_ENC")
        check(r.rows == [[AS_L9]], "utf8: NVARCHAR alone = $(repr(r.rows))")
        r = SmartWire.query(c, "SELECT V FROM I953_UTF8")
        check(r.rows == [[CAFE]], "utf8: VARCHAR with UTF-8 bytes = $(repr(r.rows))")
    catch e
        global fails += 1
        println("FAIL unexpected error: ", sprint(showerror, e))
    finally
        c.closed && (c = conn(h, "latin9"))
        drop_all(c)
        r = SmartWire.query(c, "SELECT COUNT(*) FROM _V_TABLE WHERE TABLENAME IN ('I953_ENC', 'I953_UTF8')")
        check(r.rows == [["0"]], "both tables dropped")
        SmartWire.close(c)
    end
end
println(fails == 0 ? "all ok" : "$fails failure(s)")
exit(fails == 0 ? 0 : 1)
