# Test for #986: DBInterface.jl and Tables.jl in include mode (no Pkg.develop
# of the driver): load the packages, include SmartWire.jl, then include
# SmartWireInterfaces.jl.
# Run from smartwire-julia:
#   julia --project=test/interfaces test/interfaces/include_mode_986_test.jl
using DBInterface, Tables
include(joinpath(@__DIR__, "..", "..", "src", "SmartWire.jl"))
using .SmartWire
include(joinpath(@__DIR__, "..", "..", "src", "SmartWireInterfaces.jl"))
include(joinpath(@__DIR__, "..", "fake_nps_816.jl"))

@async (sleep(240); println(stderr, "FAILED: watchdog"); exit(1))

f = fake_nps() do f, s, sql
    write(s, vcat(rowdesc("x", "y"), datarow(1, 2), datarow(3, 4), tagmsg("SELECT 2"), ready()))
    flush(s)
end
c = DBInterface.connect(SmartWire.Connection, "127.0.0.1", "u", "p"; database="D", port=f.port,
                        tcp_keepalive=false)
check(parentmodule(SmartWire) === Main, "the driver is the included module, not a package")
ct = Tables.columntable(DBInterface.execute(c, "SELECT x, y FROM t"))
check(ct == (x=[1, 2 + 1], y=[2, 4]) && eltype(ct.x) == Int64, "include mode: a typed Tables.jl table ($ct)")
n = DBInterface.execute(c, "SELECT x, y FROM t"; stream=true) do cur
    sum(r.x for r in cur)
end
check(n == 4, "include mode: a stream cursor")
DBInterface.close!(c)
check(c.closed, "include mode: close!")
close(f.srv)

if failures > 0
    println(stderr, "$failures failure(s)")
    exit(1)
end
println("all ok")
