# Live check for #257: a default connect to each lab appliance works with
# keepalive on, and the live socket holds 60/15/4. Hosts: SMARTWIRE_TEST_HOSTS
# (comma list) or NPS72_HOST / NPS112_HOST; password NPS_SWPW_PASS, user SWPW.
include("../src/SmartWire.jl")
using .SmartWire
hosts = filter(!isempty, split(get(ENV, "SMARTWIRE_TEST_HOSTS", ""), ","))
pw = ENV["NPS_SWPW_PASS"]
getopt(fd, level, opt) = (v = Ref{Cint}(0); l = Ref{Cuint}(4);
    @ccall(getsockopt(fd::Cint, level::Cint, opt::Cint, v::Ptr{Cint}, l::Ptr{Cuint})::Cint); v[])
seen = Any[]
SmartWire._KEEPALIVE_OBSERVER[] = s -> (fd = reinterpret(Cint, Base._fd(s));
    push!(seen, (getopt(fd,1,9), getopt(fd,6,4), getopt(fd,6,5), getopt(fd,6,6))))
for h in hosts
    c = SmartWire.connect(host=String(h), database="SWTEST", user="SWPW", password=pw)
    r = SmartWire.query(c, "SELECT 1")
    SmartWire.close(c)
    seen[end] == (1, 60, 15, 4) || error("keepalive options wrong: $(seen[end])")
    println("ok live connect, keepalive 60/15/4, rows=", length(r.rows))
end
