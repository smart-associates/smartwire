# smartwire/kerberos.rb — GSSAPI plumbing for the Ruby driver's Kerberos
# authentication.
#
# The appliance offers one of two Kerberos exchanges, chosen by the
# CLIENT_TYPE the driver announced during the handshake — NOT by anything
# the client asks for. smartwire.rb announces CLIENT_TYPE_ODBC (2), the same
# as Smart Associates' C reference driver, which a live sweep against
# NPS 7.2 puts on the AUTH_REQ_KRB5 (code 2) path (only client types 3 and
# 11 are offered the GSS path, code 7).
#
# This module holds only the GSSAPI plumbing (context setup, one
# init_sec_context leg, ASN.1 token surgery) — it does no socket I/O
# itself, so it stays usable from SmartWire::Client's sendauth/gss legs. The
# wire exchange (which bytes go out in which order, the framing
# conventions, the one-ack-byte gotcha) lives in lib/smartwire.rb next to
# the rest of the handshake — see that section's comments for the
# byte-level narrative, ported from and cross-checked against
# smartwire-drivers/smartwire-c/src/smartwire.c's krb_auth_sendauth.
#
# GSSAPI is a RUNTIME capability only: called through 'fiddle' (Ruby
# STANDARD LIBRARY since 2.0 — no 'ffi' gem, which is the only other way
# to call a C function from Ruby and is NOT part of the standard
# distribution) against the system libgssapi_krb5.so.2 (Heimdal
# libgssapi.so.3 fallback). `require 'smartwire/kerberos'` on a host with no
# Kerberos runtime at all still works; only an actual kerberos: true
# connect attempt fails, with an actionable message.

# fiddle is not a default gem from Ruby 3.5. Under Bundler it loads
# only when the Gemfile names it. The gem smartwire does not declare it,
# because "gem install" would then compile the newest fiddle (a C extension
# that needs the libffi headers) for every user. So a missing fiddle must
# not stop "require 'smartwire'": only a Kerberos login needs it, and load!
# then raises Unavailable with the remedy.

module SmartWire
  module Kerberos
    # No usable GSSAPI runtime (MIT krb5 or Heimdal) is installed.
    class Unavailable < StandardError; end
    # A GSSAPI call, or the server-side sendauth/GSS exchange, failed.
    class Error < StandardError; end

    GSS_C_MUTUAL_FLAG     = 2
    GSS_S_CONTINUE_NEEDED = 1
    GSS_ERROR_MASK        = 0xFFFF0000
    GSS_C_GSS_CODE        = 1
    GSS_C_MECH_CODE       = 2

    # DER-encoded OID bodies, spelled out so no GSSAPI *data* symbol (the
    # least portable part of the ABI) has to be resolved via dlsym.
    OID_KRB5 = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02].pack('C*').b
    OID_HOSTBASED_SERVICE =
      [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x04].pack('C*').b

    # nil when fiddle loaded, else the LoadError (see the note at the top).
    FIDDLE_LOAD_ERROR = begin
      require 'fiddle'
      require 'fiddle/import'
      nil
    rescue LoadError => e
      e
    end
    V = defined?(::Fiddle::TYPE_VOIDP) ? Fiddle::TYPE_VOIDP : nil
    I = defined?(::Fiddle::TYPE_INT) ? Fiddle::TYPE_INT : nil

    # ---- dynamic library resolution (once per process) ----------------------
    @handle = nil
    @funcs = nil

    # (#114, as #99 in C, Rust, Julia and Python) GSSAPI library candidates,
    # in load order. On macOS dyld searches the current directory and fallback
    # directories for a bare leaf name, so a planted file there would load
    # into this process: macOS tries only absolute paths. glibc never
    # searches the cwd, so Linux keeps the sonames after the absolute
    # distribution paths.
    MAC_CANDIDATES = [
      '/System/Library/Frameworks/GSS.framework/GSS',
      '/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib',
      '/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib'
    ].freeze
    LINUX_CANDIDATES = [
      '/usr/lib64/libgssapi_krb5.so.2',                  # RHEL family
      '/usr/lib/x86_64-linux-gnu/libgssapi_krb5.so.2',   # Debian family
      '/usr/lib/aarch64-linux-gnu/libgssapi_krb5.so.2',
      '/usr/lib/libgssapi_krb5.so.2',
      'libgssapi_krb5.so.2', 'libgssapi_krb5.so', 'libgssapi.so.3'
    ].freeze

    def self.candidates(platform = RUBY_PLATFORM)
      platform.include?('darwin') ? MAC_CANDIDATES : LINUX_CANDIDATES
    end

    def self.load!
      return @funcs if @funcs

      if FIDDLE_LOAD_ERROR
        raise Unavailable,
              "Kerberos authentication needs the gem fiddle, which could not be loaded " \
              "(#{FIDDLE_LOAD_ERROR.message}). Run \"gem install fiddle\", or add " \
              "gem 'fiddle' to the Gemfile, or connect with a password instead."
      end

      tried = []
      handle = nil
      candidates.each do |name|
        handle = begin
          Fiddle::Handle.new(name)
        rescue Fiddle::DLError => e
          tried << "#{name} (#{e.message})"
          nil
        end
        break if handle
      end
      unless handle
        raise Unavailable,
              "Kerberos authentication requires the system GSSAPI runtime, " \
              "which could not be loaded (tried: #{tried.join('; ')}). " \
              'Install it (RHEL/CentOS: krb5-libs; Debian/Ubuntu: ' \
              'libgssapi-krb5-2), or connect with a password instead.'
      end
      @handle = handle

      begin
        @funcs = {
          import_name:        Fiddle::Function.new(handle['gss_import_name'], [V, V, V, V], I),
          init_sec_context:    Fiddle::Function.new(handle['gss_init_sec_context'],
                                                     [V, V, V, V, V, I, I, V, V, V, V, V, V], I),
          delete_sec_context:  Fiddle::Function.new(handle['gss_delete_sec_context'], [V, V, V], I),
          release_name:        Fiddle::Function.new(handle['gss_release_name'], [V, V], I),
          release_buffer:      Fiddle::Function.new(handle['gss_release_buffer'], [V, V], I),
          display_status:      Fiddle::Function.new(handle['gss_display_status'],
                                                     [V, I, I, V, V, V], I)
        }
      rescue Fiddle::DLError => e
        raise Unavailable,
              "loaded a GSSAPI library but it is missing the standard gss_* " \
              "entry points — check that it is really the MIT/Heimdal " \
              "GSSAPI runtime (#{e.message})"
      end
      @funcs
    end

    # ---- tiny scratch-memory helpers (fiddle has no struct macros in the
    # stdlib version shipped with Ruby, so these structs are hand-packed) ----

    Scratch = Struct.new(:ptr, :size) do
      def to_i = ptr.to_i
    end

    def self.malloc(n)
      p = Fiddle::Pointer.malloc(n)
      p[0, n] = "\0" * n
      Scratch.new(p, n)
    end

    def self.free(s)
      Fiddle.free(s.ptr) if s
    end

    # gss_buffer_desc on a 64-bit ABI: { size_t length; void *value; } = 16B,
    # no padding. Returns [struct_scratch, backing_value_scratch].
    def self.make_buffer(bytes)
      bytes = (bytes || '').b
      val = malloc([bytes.bytesize, 1].max)
      val.ptr[0, bytes.bytesize] = bytes unless bytes.empty?
      s = malloc(16)
      s.ptr[0, 8] = [bytes.bytesize].pack('Q')
      s.ptr[8, 8] = [bytes.empty? ? 0 : val.to_i].pack('Q')
      [s, val]
    end

    # gss_OID_desc: { OM_uint32 length; void *elements; } = 16B (4 pad 8).
    def self.make_oid(bytes)
      val = malloc(bytes.bytesize)
      val.ptr[0, bytes.bytesize] = bytes
      s = malloc(16)
      s.ptr[0, 4] = [bytes.bytesize].pack('L')
      s.ptr[8, 8] = [val.to_i].pack('Q')
      [s, val]
    end

    def self.read_u32(scratch) = scratch.ptr[0, 4].unpack1('L')
    def self.write_u32(scratch, v) = scratch.ptr[0, 4] = [v].pack('L')
    def self.read_ptr(scratch) = scratch.ptr[0, 8].unpack1('Q')

    def self.read_buffer_bytes(struct_scratch)
      length = struct_scratch.ptr[0, 8].unpack1('Q')
      valptr = struct_scratch.ptr[8, 8].unpack1('Q')
      return ''.b if length.zero? || valptr.zero?

      Fiddle::Pointer.new(valptr)[0, length].dup.b
    end

    # Fiddle::TYPE_INT arguments are C `int` (signed 32-bit) on the wire;
    # GSS status codes are logically unsigned (masked with 0xFFFF0000) and
    # can exceed INT32_MAX, which Fiddle refuses to pack as a plain
    # Integer ("too big to convert to `int'"). Reinterpret the same 32
    # bits as signed before handing it to a by-value `int` parameter —
    # the callee (gss_display_status) reads it back as OM_uint32 and sees
    # the identical bit pattern either way.
    def self.to_i32(u32) = u32 >= 0x80000000 ? u32 - 0x100000000 : u32

    def self.status_text(code, status_type)
      f = load!
      minor = malloc(4)
      msg_ctx = malloc(4)
      parts = []
      loop do
        out_s, = make_buffer('')
        major = f[:display_status].call(minor.to_i, to_i32(code), status_type, 0, msg_ctx.to_i, out_s.to_i)
        break if (major & GSS_ERROR_MASK) != 0

        text = read_buffer_bytes(out_s)
        parts << text.dup.force_encoding('UTF-8') unless text.empty?
        ig = malloc(4)
        f[:release_buffer].call(ig.to_i, out_s.to_i)
        free(ig)
        free(out_s)
        break if read_u32(msg_ctx).zero?
      end
      free(minor)
      free(msg_ctx)
      parts.join('; ')
    end

    # The single most common failure is "no ticket / expired ticket", and
    # the raw GSSAPI text for it tells an operator nothing actionable —
    # call out kinit explicitly. Everything else is reported verbatim
    # (both status chains), never swallowed.
    def self.fail!(what, major, minor)
      gtext = status_text(major, GSS_C_GSS_CODE)
      mtext = status_text(minor, GSS_C_MECH_CODE)
      hay = "#{mtext} #{gtext}"
      msg =
        if hay.include?('credentials cache') || hay.include?('No credentials') ||
           hay.include?('not found in cache') || hay.include?('credentials available')
          "no Kerberos ticket — run kinit and retry (#{what}: #{mtext})"
        elsif hay.include?('expired')
          "Kerberos ticket expired — run kinit and retry (#{what}: #{mtext})"
        elsif hay.include?('Server not found')
          "Kerberos: SPN netezza/<host> is not in the KDC — host must be the " \
          "appliance FQDN exactly as it appears in the appliance's own " \
          "keytab (#{what}: #{mtext})"
        elsif hay.include?('Clock skew')
          "Kerberos: clock skew between this host and the KDC is too great (#{what}: #{mtext})"
        else
          "Kerberos #{what} failed: #{gtext} / #{mtext}"
        end
      raise Error, msg
    end

    # One GSS security context, from SPN import to release. The service
    # component is the literal "netezza" — the same constant sent in
    # plaintext as the sendauth service name, and the sole entry in the
    # appliance's keytab.
    class Context
      def initialize(host)
        @f = Kerberos.load!
        @ctx = Kerberos.malloc(8) # gss_ctx_id_t, starts GSS_C_NO_CONTEXT (all zero)

        spn = "netezza@#{host}"
        name_buf, name_val = Kerberos.make_buffer(spn)
        oid_buf, oid_val = Kerberos.make_oid(Kerberos::OID_HOSTBASED_SERVICE)
        minor = Kerberos.malloc(4)
        target = Kerberos.malloc(8)

        major = @f[:import_name].call(minor.to_i, name_buf.to_i, oid_buf.to_i, target.to_i)
        Kerberos.fail!('SPN import', major, Kerberos.read_u32(minor)) if (major & Kerberos::GSS_ERROR_MASK) != 0
        @target = target

        [name_buf, name_val, oid_buf, oid_val, minor].each { |s| Kerberos.free(s) }
      end

      # One init_sec_context leg. Returns [token_out_or_nil, complete_bool,
      # ret_flags]. ret_flags carries GSS_C_MUTUAL_FLAG once the peer proved
      # its identity (#42).
      def step(token_in)
        oid_buf, oid_val = Kerberos.make_oid(Kerberos::OID_KRB5)
        in_buf, in_val = Kerberos.make_buffer(token_in)
        out_buf, = Kerberos.make_buffer('')
        minor = Kerberos.malloc(4)
        flags = Kerberos.malloc(4)

        # target_name is passed BY VALUE (the gss_name_t itself, not a
        # pointer to it) — @target is our own scratch cell holding that
        # value, written by gss_import_name in #initialize.
        major = @f[:init_sec_context].call(
          minor.to_i, 0, @ctx.to_i, Kerberos.read_ptr(@target),
          oid_buf.to_i, Kerberos::GSS_C_MUTUAL_FLAG, 0, 0, in_buf.to_i, 0, out_buf.to_i, flags.to_i, 0
        )
        if (major & Kerberos::GSS_ERROR_MASK) != 0
          ig = Kerberos.malloc(4)
          @f[:release_buffer].call(ig.to_i, out_buf.to_i)
          Kerberos.free(ig)
          Kerberos.fail!('context initialisation', major, Kerberos.read_u32(minor))
        end
        out = Kerberos.read_buffer_bytes(out_buf)
        ret_flags = Kerberos.read_u32(flags)
        ig = Kerberos.malloc(4)
        @f[:release_buffer].call(ig.to_i, out_buf.to_i)
        Kerberos.free(ig)

        [oid_buf, oid_val, in_buf, in_val, out_buf, minor, flags].each { |s| Kerberos.free(s) }
        [(out.empty? ? nil : out), (major & Kerberos::GSS_S_CONTINUE_NEEDED).zero?, ret_flags]
      end

      def close
        ig = Kerberos.malloc(4)
        @f[:delete_sec_context].call(ig.to_i, @ctx.to_i, 0)
        @f[:release_name].call(ig.to_i, @target.to_i)
        Kerberos.free(ig)
        Kerberos.free(@ctx)
        Kerberos.free(@target)
      end
    end

    # ---- ASN.1 / GSS-token surgery for the legacy sendauth path -------------
    # See smartwire.c's matching section for the full narrative:
    # gss_init_sec_context() can only emit a GSS-API InitialContextToken
    # (0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>),
    # but krb5_sendauth() wants the *bare* AP-REQ with no envelope. Parse
    # the BER lengths properly (definite short AND long form) instead of
    # skipping a fixed offset — the AP-REQ tag check at the end is the
    # tripwire that proves the parse landed where it should.

    def self.asn1_len(buf, pos)
      first = buf.getbyte(pos)
      pos += 1
      return [first, pos] if (first & 0x80).zero?

      count = first & 0x7F
      raise Error, 'Kerberos: bad GSS token length' if count.zero? || count > 4 || pos + count > buf.bytesize

      length = 0
      count.times do
        length = (length << 8) | buf.getbyte(pos)
        pos += 1
      end
      [length, pos]
    end

    # Return the bare AP-REQ bytes inside a GSS InitialContextToken.
    def self.strip_gss(token)
      if token.bytesize < 2 || token.getbyte(0) != 0x60
        raise Error, format('Kerberos: GSS token starts with 0x%02x, expected 0x60 (InitialContextToken)',
                             token.empty? ? 0 : token.getbyte(0))
      end
      pos = 1
      _, pos = asn1_len(token, pos)
      raise Error, 'Kerberos: GSS token has no mech OID' if pos >= token.bytesize || token.getbyte(pos) != 0x06

      pos += 1
      oidlen, pos = asn1_len(token, pos)
      raise Error, 'Kerberos: truncated GSS token' if pos + oidlen + 2 > token.bytesize

      pos += oidlen + 2
      if token.getbyte(pos) != 0x6e
        raise Error, format('Kerberos: stripped token starts with 0x%02x, not the AP-REQ tag 0x6e ' \
                             '— the GSS wrapper parse is wrong', token.getbyte(pos))
      end
      token[pos..]
    end

    # The GSS (code 7) path travels wrapped tokens both ways; the AP-REP
    # mutual-auth verification step needs to re-wrap the server's bare
    # AP-REP into an InitialContextToken envelope before feeding it back
    # into gss_init_sec_context for the final leg. Short-form BER length
    # only — the AP-REP token is always small.
    def self.wrap_gss(ap_rep)
      body = [0x06, OID_KRB5.bytesize].pack('C C') + OID_KRB5 + [0x02, 0x00].pack('C C') + ap_rep
      n = body.bytesize
      if n < 128
        [0x60, n].pack('C C') + body
      else
        lb = +''.b
        v = n
        while v.positive?
          lb = [v & 0xFF].pack('C') + lb
          v >>= 8
        end
        [0x60, 0x80 | lb.bytesize].pack('C C') + lb + body
      end
    end
  end
end
