# Kerberos.jl — GSSAPI plumbing for SmartWire.jl's Kerberos authentication.
#
# The appliance offers one of two Kerberos exchanges, chosen by the
# CLIENT_TYPE the driver announced during the handshake — NOT by anything
# the client asks for. SmartWire.jl announces CLIENT_TYPE_ODBC (2), the same
# as Smart Associates' C reference driver, which a live sweep against
# NPS 7.2 puts on the AUTH_REQ_KRB5 (code 2) path (only client types 3 and
# 11 are offered the GSS path, code 7).
#
# This module holds only the GSSAPI plumbing (context setup, one
# init_sec_context leg, ASN.1 token surgery) — it does no socket I/O
# itself, so it stays usable from SmartWire.connect's sendauth/gss legs.
# The wire exchange (which bytes go out in which order, the framing
# conventions, the one-ack-byte gotcha) lives in SmartWire.jl next to the
# rest of the handshake — see that section's comments for the byte-level
# narrative, ported from and cross-checked against
# smartwire-drivers/smartwire-c/src/smartwire.c's krb_auth_sendauth.
#
# GSSAPI is a RUNTIME capability only: resolved via `Libdl.dlopen` +
# `Libdl.dlsym` against the system libgssapi_krb5.so.2 (Heimdal
# libgssapi.so.3 fallback), called through Julia's built-in `ccall` — no
# registry package (no CxxWrap.jl / GSS.jl exists, and this driver's whole
# value proposition is "installs from a bare Julia, no registry needed").
# `ccall` is a LANGUAGE FEATURE (parsed by the compiler, not a stdlib
# function), so this is genuinely dependency-free — the same category as
# the existing direct `ccall`s into libssl for TLS a few lines above in
# SmartWire.jl. Importing this module on a host with no Kerberos runtime at
# all still works; only an actual kerberos=true connect attempt fails,
# with an actionable message.

module Kerberos

using Libdl

const OM_uint32 = UInt32

struct GssBuffer
    length::Csize_t
    value::Ptr{Cvoid}
end

struct GssOidDesc
    length::OM_uint32
    elements::Ptr{Cvoid}
end

const GSS_C_MUTUAL_FLAG    = OM_uint32(2)
const GSS_S_CONTINUE_NEEDED = OM_uint32(1)
const GSS_ERROR_MASK       = OM_uint32(0xFFFF0000)
const GSS_C_GSS_CODE       = Cint(1)
const GSS_C_MECH_CODE      = Cint(2)

# DER-encoded OID bodies, spelled out so no GSSAPI *data* symbol (the
# least portable part of the ABI) has to be resolved via dlsym.
const OID_KRB5 = UInt8[0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x02]
const OID_HOSTBASED_SERVICE = UInt8[0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x01,0x04]

"No usable GSSAPI runtime (MIT krb5 or Heimdal) is installed."
struct KerberosUnavailable <: Exception
    msg::String
end
Base.showerror(io::IO, e::KerberosUnavailable) = print(io, "KerberosUnavailable: ", e.msg)

"A GSSAPI call, or the server-side sendauth/GSS exchange, failed."
struct KerberosError <: Exception
    msg::String
end
Base.showerror(io::IO, e::KerberosError) = print(io, "KerberosError: ", e.msg)

# ---- dynamic library resolution (once per process) --------------------------

mutable struct Lib
    handle::Ptr{Cvoid}
    import_name::Ptr{Cvoid}
    init_sec_context::Ptr{Cvoid}
    delete_sec_context::Ptr{Cvoid}
    release_name::Ptr{Cvoid}
    release_buffer::Ptr{Cvoid}
    display_status::Ptr{Cvoid}
end

const _LIB = Ref{Union{Lib,Nothing}}(nothing)

# #99: on macOS dyld searches the current directory for a bare leaf name, so a
# planted libgssapi_krb5.so.2 in the cwd would be loaded. Load only absolute
# paths there. Linux glibc does not search the cwd for a bare soname.
function gss_candidates(apple::Bool=Sys.isapple())
    apple && return ("/System/Library/Frameworks/GSS.framework/GSS",
                             "/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
                             "/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib")
    ("libgssapi_krb5.so.2", "libgssapi_krb5.so", "libgssapi.so.3")
end

function load()
    _LIB[] !== nothing && return _LIB[]
    tried = String[]
    for name in gss_candidates()
        handle = Libdl.dlopen(name, throw_error=false)
        if handle == C_NULL
            push!(tried, name)
            continue
        end
        syms = Dict{String,Ptr{Cvoid}}()
        ok = true
        for fn in ("gss_import_name", "gss_init_sec_context",
                   "gss_delete_sec_context", "gss_release_name",
                   "gss_release_buffer", "gss_display_status")
            p = Libdl.dlsym(handle, fn, throw_error=false)
            if p === nothing || p == C_NULL
                ok = false
                break
            end
            syms[fn] = p
        end
        if !ok
            throw(KerberosUnavailable(
                "loaded $name but it is missing the standard gss_* entry " *
                "points — check that it is really the MIT/Heimdal GSSAPI runtime"))
        end
        lib = Lib(handle, syms["gss_import_name"], syms["gss_init_sec_context"],
                  syms["gss_delete_sec_context"], syms["gss_release_name"],
                  syms["gss_release_buffer"], syms["gss_display_status"])
        _LIB[] = lib
        return lib
    end
    throw(KerberosUnavailable(
        "Kerberos authentication requires the system GSSAPI runtime, which " *
        "could not be loaded (tried: $(join(tried, "; "))). Install it " *
        "(RHEL/CentOS: krb5-libs; Debian/Ubuntu: libgssapi-krb5-2), or " *
        "connect with a password instead."))
end

function status_text(lib::Lib, code::OM_uint32, status_type::Cint)
    minor = Ref{OM_uint32}(0)
    message_context = Ref{OM_uint32}(0)
    parts = String[]
    while true
        buf = Ref(GssBuffer(0, C_NULL))
        major = ccall(lib.display_status, OM_uint32,
            (Ref{OM_uint32}, OM_uint32, Cint, Ptr{Cvoid}, Ref{OM_uint32}, Ref{GssBuffer}),
            minor, code, status_type, C_NULL, message_context, buf)
        (major & GSS_ERROR_MASK) != 0 && break
        b = buf[]
        if b.value != C_NULL && b.length > 0
            push!(parts, unsafe_string(Ptr{UInt8}(b.value), b.length))
        end
        ig = Ref{OM_uint32}(0)
        ccall(lib.release_buffer, OM_uint32, (Ref{OM_uint32}, Ref{GssBuffer}), ig, buf)
        message_context[] == 0 && break
    end
    join(parts, "; ")
end

# The single most common failure is "no ticket / expired ticket", and the
# raw GSSAPI text for it tells an operator nothing actionable — call out
# kinit explicitly. Everything else is reported verbatim (both status
# chains), never swallowed.
function fail(lib::Lib, what::String, major::OM_uint32, minor::OM_uint32)
    gtext = status_text(lib, major, GSS_C_GSS_CODE)
    mtext = status_text(lib, minor, GSS_C_MECH_CODE)
    hay = mtext * " " * gtext
    if occursin("credentials cache", hay) || occursin("No credentials", hay) ||
       occursin("not found in cache", hay) || occursin("credentials available", hay)
        throw(KerberosError("no Kerberos ticket — run kinit and retry ($what: $mtext)"))
    elseif occursin("expired", hay)
        throw(KerberosError("Kerberos ticket expired — run kinit and retry ($what: $mtext)"))
    elseif occursin("Server not found", hay)
        throw(KerberosError(
            "Kerberos: SPN netezza/<host> is not in the KDC — host must be " *
            "the appliance FQDN exactly as it appears in the appliance's " *
            "own keytab ($what: $mtext)"))
    elseif occursin("Clock skew", hay)
        throw(KerberosError("Kerberos: clock skew between this host and the KDC is too great ($what: $mtext)"))
    else
        throw(KerberosError("Kerberos $what failed: $gtext / $mtext"))
    end
end

# One GSS security context, from SPN import to release. The service
# component is the literal "netezza" — the same constant sent in plaintext
# as the sendauth service name, and the sole entry in the appliance's
# keytab.
mutable struct Context
    lib::Lib
    ctx::Ptr{Cvoid}
    target::Ptr{Cvoid}
end

function Context(host::String)
    lib = load()
    spn = Vector{UInt8}("netezza@$host")
    inbuf = Ref(GssBuffer(length(spn), pointer(spn)))
    oidbuf = OID_HOSTBASED_SERVICE
    oid = Ref(GssOidDesc(length(oidbuf), pointer(oidbuf)))
    minor = Ref{OM_uint32}(0)
    target = Ref{Ptr{Cvoid}}(C_NULL)
    GC.@preserve spn oidbuf begin
        major = ccall(lib.import_name, OM_uint32,
            (Ref{OM_uint32}, Ref{GssBuffer}, Ref{GssOidDesc}, Ref{Ptr{Cvoid}}),
            minor, inbuf, oid, target)
        (major & GSS_ERROR_MASK) != 0 && fail(lib, "SPN import", major, minor[])
    end
    Context(lib, C_NULL, target[])
end

"One init_sec_context leg. Returns (token_out_or_nothing, complete::Bool, ret_flags::UInt32). ret_flags carries GSS_C_MUTUAL_FLAG once the peer proved its identity (#42)."
function step(c::Context, token_in::Vector{UInt8})
    lib = c.lib
    oidbuf = OID_KRB5
    oid = Ref(GssOidDesc(length(oidbuf), pointer(oidbuf)))
    inbuf = Ref(GssBuffer(length(token_in), isempty(token_in) ? C_NULL : pointer(token_in)))
    outbuf = Ref(GssBuffer(0, C_NULL))
    minor = Ref{OM_uint32}(0)
    flags = Ref{OM_uint32}(0)
    ctxref = Ref(c.ctx)
    major = GC.@preserve token_in oidbuf begin
        ccall(lib.init_sec_context, OM_uint32,
            (Ref{OM_uint32}, Ptr{Cvoid}, Ref{Ptr{Cvoid}}, Ptr{Cvoid}, Ref{GssOidDesc},
             OM_uint32, OM_uint32, Ptr{Cvoid}, Ref{GssBuffer}, Ptr{Cvoid},
             Ref{GssBuffer}, Ref{OM_uint32}, Ptr{Cvoid}),
            minor, C_NULL, ctxref, c.target, oid,
            GSS_C_MUTUAL_FLAG, OM_uint32(0), C_NULL, inbuf, C_NULL,
            outbuf, flags, C_NULL)
    end
    c.ctx = ctxref[]
    if (major & GSS_ERROR_MASK) != 0
        if outbuf[].value != C_NULL
            ig = Ref{OM_uint32}(0)
            ccall(lib.release_buffer, OM_uint32, (Ref{OM_uint32}, Ref{GssBuffer}), ig, outbuf)
        end
        fail(lib, "context initialisation", major, minor[])
    end
    out = nothing
    ob = outbuf[]
    if ob.length > 0
        out = unsafe_wrap(Array, Ptr{UInt8}(ob.value), ob.length) |> copy
    end
    if ob.value != C_NULL
        ig = Ref{OM_uint32}(0)
        ccall(lib.release_buffer, OM_uint32, (Ref{OM_uint32}, Ref{GssBuffer}), ig, outbuf)
    end
    (out, (major & GSS_S_CONTINUE_NEEDED) == 0, UInt32(flags[]))
end

function close(c::Context)
    lib = c.lib
    ig = Ref{OM_uint32}(0)
    if c.ctx != C_NULL
        ctxref = Ref(c.ctx)
        ccall(lib.delete_sec_context, OM_uint32, (Ref{OM_uint32}, Ref{Ptr{Cvoid}}, Ptr{Cvoid}),
            ig, ctxref, C_NULL)
        c.ctx = ctxref[]
    end
    if c.target != C_NULL
        ccall(lib.release_name, OM_uint32, (Ref{OM_uint32}, Ref{Ptr{Cvoid}}), ig, Ref(c.target))
    end
end

# ---- ASN.1 / GSS-token surgery for the legacy sendauth path ------------------
# See smartwire.c's matching section for the full narrative: gss_init_sec_
# context() can only emit a GSS-API InitialContextToken
# (0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>), but
# krb5_sendauth() wants the *bare* AP-REQ with no envelope. Parse the BER
# lengths properly (definite short AND long form) instead of skipping a
# fixed offset — the AP-REQ tag check at the end is the tripwire that
# proves the parse landed where it should.

function asn1_len(buf::Vector{UInt8}, pos::Int)
    first = buf[pos]
    pos += 1
    if (first & 0x80) == 0
        return Int(first), pos
    end
    count = Int(first & 0x7F)
    if count == 0 || count > 4 || pos + count - 1 > length(buf)
        throw(KerberosError("Kerberos: bad GSS token length"))
    end
    len = 0
    for _ in 1:count
        len = (len << 8) | Int(buf[pos])
        pos += 1
    end
    (len, pos)
end

"Return the bare AP-REQ bytes inside a GSS InitialContextToken."
function strip_gss(token::Vector{UInt8})::Vector{UInt8}
    if length(token) < 2 || token[1] != 0x60
        throw(KerberosError(
            "Kerberos: GSS token starts with 0x$(string(isempty(token) ? 0 : token[1], base=16)), " *
            "expected 0x60 (InitialContextToken)"))
    end
    pos = 2
    _, pos = asn1_len(token, pos)
    if pos > length(token) || token[pos] != 0x06
        throw(KerberosError("Kerberos: GSS token has no mech OID"))
    end
    pos += 1
    oidlen, pos = asn1_len(token, pos)
    if pos + oidlen + 2 - 1 > length(token)
        throw(KerberosError("Kerberos: truncated GSS token"))
    end
    pos += oidlen + 2
    if token[pos] != 0x6e
        throw(KerberosError(
            "Kerberos: stripped token starts with 0x$(string(token[pos], base=16)), " *
            "not the AP-REQ tag 0x6e — the GSS wrapper parse is wrong"))
    end
    token[pos:end]
end

# The GSS (code 7) path travels wrapped tokens both ways; the AP-REP mutual-
# auth verification step needs to re-wrap the server's bare AP-REP into an
# InitialContextToken envelope before feeding it back into
# gss_init_sec_context for the final leg. Short-form BER length only — the
# AP-REP token is always small.
function wrap_gss(ap_rep::Vector{UInt8})::Vector{UInt8}
    body = vcat(UInt8[0x06, length(OID_KRB5)], OID_KRB5, UInt8[0x02, 0x00], ap_rep)
    n = length(body)
    if n < 128
        vcat(UInt8[0x60, n], body)
    else
        lb = UInt8[]
        v = n
        while v > 0
            pushfirst!(lb, UInt8(v & 0xFF))
            v >>= 8
        end
        vcat(UInt8[0x60, 0x80 | length(lb)], lb, body)
    end
end

end # module
