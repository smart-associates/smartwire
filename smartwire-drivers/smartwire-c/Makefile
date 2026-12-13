# smartwire — build shared + static library and the live test harness.
CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra -fPIC -Iinclude

# Platform switch: Linux build hosts have a system OpenSSL (TLS on); the
# macOS packaging host has NEITHER an OpenSSL dev header NOR Homebrew
# authorised to install one, so the macOS leg builds with TLS compiled OUT
# (-DSMARTWIRE_NO_TLS, the driver's own documented escape hatch — see
# smartwire.h) and skips -lssl/-lcrypto entirely. This mirrors the Windows
# msi's existing tls:false position for the same reason (no system OpenSSL).
UNAME_S := $(shell uname -s)

# (#1033 review) The offline tests must not read the session settings of
# the developer: no SMARTWIRE_SESSION_* variable of the caller reaches a
# recipe, and the machine file and the user file are switched off (an
# empty path). A test that needs a setting sets it itself.
$(foreach v,$(filter SMARTWIRE_SESSION_%,$(.VARIABLES)),$(eval unexport $(v)))
export SMARTWIRE_SESSION_MACHINE_FILE :=
export SMARTWIRE_SESSION_USER_FILE :=

ifeq ($(UNAME_S),Darwin)
# macOS: emit a universal (arm64 + x86_64) .dylib via two single-arch
# compiles + `lipo -create`, since neither Apple Silicon nor Intel clang can
# emit both slices from one invocation reliably across toolchain versions.
CFLAGS  += -DSMARTWIRE_NO_TLS
# No -ldl on macOS: dlopen()/dlsym() live in libSystem (linked implicitly),
# and there is no separate libdl to pass -ldl for (ld would fail to find it).
LDLIBS   =

all: build/libsmartwire.dylib build/libsmartwire.a

build/smartwire-arm64.o: src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -arch arm64 -c -o $@ src/smartwire.c

build/smartwire-x86_64.o: src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -arch x86_64 -c -o $@ src/smartwire.c

# -install_name pins the path a consumer's binary records for this dylib
# (dyld resolves LC_LOAD_DYLIB against this ID, NOT against the -L search
# path used at link time). Without it, clang defaults the ID to the literal
# build-tree output path, so anything linked against a build/ copy keeps
# looking for build/libsmartwire-*.dylib even after the .pkg installs the
# real thing at /usr/local/lib/libsmartwire.dylib -- caught by actually
# running an installed test program, not by the build succeeding.
build/libsmartwire-arm64.dylib: build/smartwire-arm64.o
	$(CC) -dynamiclib -install_name /usr/local/lib/libsmartwire.dylib -arch arm64 -o $@ $< $(LDLIBS)

build/libsmartwire-x86_64.dylib: build/smartwire-x86_64.o
	$(CC) -dynamiclib -install_name /usr/local/lib/libsmartwire.dylib -arch x86_64 -o $@ $< $(LDLIBS)

# The manifest's pkg payload expects exactly this filename — combine both
# single-arch dylibs into one universal binary so the same .pkg installs on
# Apple Silicon and Intel Macs alike.
build/libsmartwire.dylib: build/libsmartwire-arm64.dylib build/libsmartwire-x86_64.dylib
	lipo -create -output $@ $^

# Static lib only needs to satisfy the local (arm64) architecture — it isn't
# part of the .pkg's cross-Mac payload the way the dylib is.
build/libsmartwire.a: build/smartwire-arm64.o
	ar rcs $@ $<

else
# -ldl only: the Kerberos runtime is dlopen()ed at RUNTIME, so there is
# deliberately no -lgssapi_krb5 here — a build host without Kerberos still
# produces a working library (password auth unaffected). -ldl ships inside
# glibc, so it adds no package dependency.
LDLIBS   = -lssl -lcrypto -ldl -lpthread

all: build/libsmartwire.so build/libsmartwire.a

build/smartwire.o: src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -c -o $@ src/smartwire.c

build/libsmartwire.so: build/smartwire.o
	$(CC) -shared -o $@ $< $(LDLIBS)

# `D` = deterministic archive (zeroed timestamps/uid/gid), so rebuilding for a
# second package format cannot produce a byte-different .a and trip the
# payload-hash verification gate against an already-built artifact.
build/libsmartwire.a: build/smartwire.o
	ar rcsD $@ $<
endif

build/live_e2e: test/live_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_e2e.c build/libsmartwire.a $(LDLIBS)

build/tls_e2e: test/tls_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/tls_e2e.c build/libsmartwire.a $(LDLIBS)

# Unity build (includes src/smartwire.c directly) so it can reach the static
# nz_report_unexpected_frame() helper and feed it a synthetic ErrorResponse
# over a socketpair — no appliance needed. Always built -DSMARTWIRE_NO_TLS
# (set inside the .c itself) since it never opens a real socket to a server.
build/error_frame_test: test/error_frame_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/error_frame_test.c -ldl

# (#36) Unity build, same socketpair pattern: hostile 'T', 'D' and 'Y' frames
# must fail with a protocol error instead of reading outside the body.
build/decoder_bounds_test: test/decoder_bounds_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/decoder_bounds_test.c -ldl

# (#663) Unity build, socketpair fake server: the text row path (no FROM)
# gives BOOLEAN as true/false and VARBINARY as bytes, as the table path does.
build/text_row_types_663_test: test/text_row_types_663_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/text_row_types_663_test.c -ldl

# (#39) Links the real TLS library: a forked loopback fake server answers 'N'
# to SSL_NEGOTIATE, and a caller that asked for ssl_verify must be refused.
build/ssl_negotiate_test: test/ssl_negotiate_test.c build/libsmartwire.a include/smartwire.h
	$(CC) $(CFLAGS) -o $@ test/ssl_negotiate_test.c build/libsmartwire.a $(LDLIBS)

# (#40) Unity build WITH TLS: a loopback `openssl s_server -nocert` that offers
# only anonymous suites must be refused under ssl_verify, and the post-handshake
# peer-certificate guard is driven directly on an anonymous session. Needs the
# openssl CLI on PATH.
build/anon_tls_test: test/anon_tls_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/anon_tls_test.c $(LDLIBS)

build/read_until_tls_307_test: test/read_until_tls_307_test.c test/fake_tls_appliance.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/read_until_tls_307_test.c $(LDLIBS)

build/poll_error_307_test: test/poll_error_307_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/poll_error_307_test.c $(LDLIBS)

build/float_roundtrip_308_test: test/float_roundtrip_308_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/float_roundtrip_308_test.c $(LDLIBS) -lm

# (#948) Unity build, socketpair fake server: char_varchar_encoding picks the
# decode of CHAR and VARCHAR; invalid UTF-8 fails with the column, and the
# connection stays in step.
build/char_encoding_948_test: test/char_encoding_948_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/char_encoding_948_test.c -ldl -lpthread

# (#1005) NCHAR, NVARCHAR, JSON and text rows must be valid UTF-8.
build/utf8_strict_1005_test: test/utf8_strict_1005_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/utf8_strict_1005_test.c -ldl -lpthread

# (#1063) JSON, JSONB and JSONPATH: UTF-8, else LATIN9 (session-settings 9.11).
build/json_1063_test: test/json_1063_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/json_1063_test.c -ldl -lpthread

# (#948 part 4) catalog API and DDL reconstruction: the same SQL and DDL as
# the reference reader packaging/catalog_queries.py (catalog_948_cases.h)
build/catalog_948_test: test/catalog_948_test.c test/catalog_948_cases.h test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/catalog_948_test.c -ldl -lpthread

# (#981) transaction helpers, typed accessors, prepared statements and batches
build/tx_981_test: test/tx_981_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/tx_981_test.c -ldl -lpthread

build/typed_981_test: test/typed_981_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/typed_981_test.c -ldl -lpthread

build/load_guard_b2_test: test/load_guard_b2_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/load_guard_b2_test.c -ldl -lpthread

build/b1_api_test: test/b1_api_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/b1_api_test.c -ldl -lpthread

build/cr_scan_b2_test: test/cr_scan_b2_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/cr_scan_b2_test.c -ldl -lpthread

build/stmt_981_test: test/stmt_981_test.c test/fake_wire_981.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/stmt_981_test.c -ldl -lpthread

# (#981) Session settings: the resolve rules offline, and the SET statements
# against a forked fake appliance.
build/session_981_test: test/session_981_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/session_981_test.c -ldl -lpthread

build/nchar_pad_376_test: test/nchar_pad_376_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/nchar_pad_376_test.c $(LDLIBS)

# (#816) Unity build, socketpair fake server plus a loopback cancel listener:
# streams hand out rows one at a time and an early close drains (or cancels,
# then drains) instead of closing the socket mid-answer.
# (#817) Unity build, socketpair fake server: smartwire_sqlstate() maps the
# server text with the rules of error-rules.json; driver codes still work.
build/sqlstate_817_test: test/sqlstate_817_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/sqlstate_817_test.c -ldl -lpthread

build/stream_816_test: test/stream_816_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/stream_816_test.c -ldl -lpthread

build/sigpipe_746_test: test/sigpipe_746_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/sigpipe_746_test.c $(LDLIBS)

build/security_level_494_test: test/security_level_494_test.c src/smartwire.c include/smartwire.h build/libsmartwire.a
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/security_level_494_test.c build/libsmartwire.a $(LDLIBS)

build/tls_cert_level_752_test: test/tls_cert_level_752_test.c test/fake_tls_appliance.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/tls_cert_level_752_test.c $(LDLIBS)

build/load_log_516_test: test/load_log_516_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -o $@ test/load_log_516_test.c $(LDLIBS)

build/value_len_532_test: test/value_len_532_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/value_len_532_test.c $(LDLIBS)

build/datetime_493_test: test/datetime_493_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/datetime_493_test.c $(LDLIBS)

build/extab_error_292_test: test/extab_error_292_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/extab_error_292_test.c $(LDLIBS) -lpthread

build/keepalive_257_test: test/keepalive_257_test.c test/fake_tls_appliance.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/keepalive_257_test.c $(LDLIBS)

build/forward_secrecy_test: test/forward_secrecy_test.c test/fake_tls_appliance.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/forward_secrecy_test.c $(LDLIBS)

build/tls_floor_test: test/tls_floor_test.c test/fake_tls_appliance.h src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/tls_floor_test.c $(LDLIBS)

build/cancel_test: test/cancel_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/cancel_test.c -ldl -lpthread

# (#1065) No cancel after the complete answer (session-settings 9.10.1).
build/late_cancel_1065_test: test/late_cancel_1065_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/late_cancel_1065_test.c -ldl -lpthread

# (#42) Unity build with stub GSSAPI entry points (no KDC, no ticket): a bad
# AP-REP, an early GSS AUTH_OK and a bare AUTH_OK must all be refused.
build/krb_mutual_test: test/krb_mutual_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/krb_mutual_test.c -ldl

# (#51) Unity build, socketpair fake server: a symlink or a multiply-linked
# file at the final component of an external-table path must be refused when
# local_data_dir is set. Always built without TLS; needs no network.
build/unload_datestyle_466_test: test/unload_datestyle_466_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -D_FORTIFY_SOURCE=2 -o $@ test/unload_datestyle_466_test.c -ldl

build/unload_overwrite_656_test: test/unload_overwrite_656_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -D_FORTIFY_SOURCE=2 -o $@ test/unload_overwrite_656_test.c -ldl

build/unload_cleanup_862_test: test/unload_cleanup_862_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -D_FORTIFY_SOURCE=2 -o $@ test/unload_cleanup_862_test.c -ldl

build/ext_links_test: test/ext_links_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -D_FORTIFY_SOURCE=2 -o $@ test/ext_links_test.c -ldl

# (#95, #98, #99) Unity build: an over-long NUL-terminated external-table
# name, a parent directory swapped for a symlink after the containment check,
# and the GSSAPI dlopen candidate list. No network.
build/ext_guard_test: test/ext_guard_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -D_GNU_SOURCE -o $@ test/ext_guard_test.c -ldl

# (#80) Unity build: the placeholder lexer must skip comments, quoted
# identifiers and '' escapes, and refuse unterminated ones. No network.
build/param_lexer_test: test/param_lexer_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/param_lexer_test.c -ldl

# (#153) Unity build with a forked fake server that answers by SQL text with
# frames captured live from NPS 7.2 and 11.2: empty SQL, multi-statement SQL,
# failed transactions and notices. No network.
build/protocol_sync_test: test/protocol_sync_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/protocol_sync_test.c -ldl

# (#264) Unity build with a forked fake appliance on loopback: a broken
# answer is cancelled before any close, and drained when it can be.
build/recover_264_test: test/recover_264_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/recover_264_test.c -ldl -lpthread

# (#275) Unity build: every public function accepts a NULL handle and an
# out-of-range index and returns an error value. No network.
build/null_handle_275_test: test/null_handle_275_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/null_handle_275_test.c -ldl -lpthread

# (#287) Unity build: a load whose ERROR frame gets no server close (or
# whose write fails) sends the cancel BEFORE it closes the socket.
build/ext_abandon_287_test: test/ext_abandon_287_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/ext_abandon_287_test.c -ldl -lpthread

# (#273) Unity build: the reason of a refused login in the bare, framed and
# length-only forms, never read past the frame, one bounded deadline.
build/auth_error_273_test: test/auth_error_273_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/auth_error_273_test.c -ldl -lpthread

build/auth_code2_786_test: test/auth_code2_786_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/auth_code2_786_test.c -ldl -lpthread

# Links the real library rather than including src/smartwire.c, because the
# whole point is to prove the SHARED/STATIC artifact carries its version as an
# exported symbol -- a unity build would only re-prove the header macro.
build/version_test: test/version_test.c build/libsmartwire.a include/smartwire.h
	$(CC) $(CFLAGS) -o $@ test/version_test.c build/libsmartwire.a $(LDLIBS)

# Kerberos E2E is NOT part of `make test`: it needs a Kerberos-mapped user, a
# kinit'd ticket and the appliance FQDN, none of which a plain build host has.
# Build it explicitly: `make build/krb_e2e`.
build/krb_e2e: test/krb_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/krb_e2e.c build/libsmartwire.a $(LDLIBS)

# Negative-paired proof that ssl_verify and external-table path containment
# are actually ENFORCED (GH #3, GH #5). Needs SMARTWIRE_TEST_HOSTS and the
# appliance certificates on disk, so it is opt-in like krb_e2e above rather
# than part of either default target: `make build/verify_e2e`.
build/tls_policy_e2e: test/tls_policy_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/tls_policy_e2e.c build/libsmartwire.a $(LDLIBS)

build/cancel_e2e: test/cancel_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/cancel_e2e.c build/libsmartwire.a $(LDLIBS) -lpthread

# (#816, #817) Live proof: streams, early close and SQLSTATE. Opt-in.
build/live_816_e2e: test/live_816_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_816_e2e.c build/libsmartwire.a $(LDLIBS)

# (#948) Live proof: char_varchar_encoding latin9, latin1 and utf8. Opt-in.
build/live_948_e2e: test/live_948_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_948_e2e.c build/libsmartwire.a $(LDLIBS)

# (#1005) Live proof: valid NVARCHAR, NCHAR and text rows read unchanged. Opt-in.
build/live_1005_e2e: test/live_1005_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_1005_e2e.c build/libsmartwire.a $(LDLIBS)

# (#1024) Live: CLIENT_VERSION at login, JSON, JSONB and JSONPATH columns. Opt-in.
build/live_1024_json_e2e: test/live_1024_json_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_1024_json_e2e.c build/libsmartwire.a $(LDLIBS)

# (#1063) Live: JSON, JSONB and JSONPATH decode (UTF-8, else LATIN9). Opt-in.
build/live_1063_json_e2e: test/live_1063_json_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_1063_json_e2e.c build/libsmartwire.a $(LDLIBS)

# (#1065) Live proof of the late cancel rule on NPS 11.2 (unity build: it
# shortens the hold bounds). Opt-in: SMARTWIRE_TEST_ALLOW_CANCEL=1.
build/live_1065_e2e: test/live_1065_e2e.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/live_1065_e2e.c $(LDLIBS) -lpthread

# (#948 part 4) Live proof of the catalog API and the DDL round trip. Opt-in.
build/live_948_catalog_e2e: test/live_948_catalog_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_948_catalog_e2e.c build/libsmartwire.a $(LDLIBS)

# (CATALOG-AND-LOAD.md sections 3 to 5) Live proof of the catalog extension and the DDL export. Opt-in.
build/live_catalog_ext_e2e: test/live_catalog_ext_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_catalog_ext_e2e.c build/libsmartwire.a $(LDLIBS)

# (CATALOG-AND-LOAD.md section 6) Live proof of smartwire_transaction and smartwire_callproc. Opt-in.
build/live_b1_api_e2e: test/live_b1_api_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_b1_api_e2e.c build/libsmartwire.a $(LDLIBS)

# (#981) Live proof: transactions, batches, prepared statements, typed accessors. Opt-in.
build/live_981_e2e: test/live_981_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/live_981_e2e.c build/libsmartwire.a $(LDLIBS)

# (#981) Live session settings (opt-in; a unity build that walks the catalog).
build/live_981_session_e2e: test/live_981_session_e2e.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/live_981_session_e2e.c $(LDLIBS) -lpthread

build/verify_e2e: test/verify_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/verify_e2e.c build/libsmartwire.a $(LDLIBS)

# (#153) Live proof on the lab appliances: empty SQL, multi-statement SQL,
# failed transactions and notices. Opt-in: needs SMARTWIRE_TEST_HOSTS, _USER,
# _PASSWORD and _DB. `make build/protocol_sync_e2e`.
build/protocol_sync_e2e: test/protocol_sync_e2e.c build/libsmartwire.a
	$(CC) $(CFLAGS) -o $@ test/protocol_sync_e2e.c build/libsmartwire.a $(LDLIBS)

# (#264, #251, #275, #282) Live proof on the lab appliances. Unity build, so
# the probes can reach the recovery functions. Opt-in: needs
# SMARTWIRE_TEST_HOSTS, _USER, _PASSWORD and _DB. `make build/issue264_e2e`.
build/issue264_e2e: test/issue264_e2e.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	$(CC) $(CFLAGS) -o $@ test/issue264_e2e.c $(LDLIBS) -lpthread

# `check` = everything that runs on a bare build host: no appliance, no
# network, no credentials. Kept separate from `test` because `test` opens
# real connections and so cannot pass anywhere the lab is unreachable --
# which previously meant the offline checks never ran at all on a build host
# (error_frame_test sat last in a && chain behind live_e2e), and version_test
# had no build rule and was never compiled by anything. Same failure mode as
# GH #12 in smartwire-jdbc: a suite that cannot run is not coverage.
check: sw-env-check build/error_frame_test build/decoder_bounds_test build/ssl_negotiate_test \
       build/anon_tls_test build/krb_mutual_test build/version_test build/ext_links_test \
       build/param_lexer_test build/ext_guard_test build/protocol_sync_test \
       build/forward_secrecy_test build/tls_floor_test build/cancel_test build/late_cancel_1065_test \
       build/recover_264_test build/null_handle_275_test \
       build/ext_abandon_287_test build/auth_error_273_test \
       build/read_until_tls_307_test build/poll_error_307_test build/float_roundtrip_308_test \
       build/extab_error_292_test build/keepalive_257_test build/nchar_pad_376_test \
       build/datetime_493_test build/unload_datestyle_466_test build/security_level_494_test build/tls_cert_level_752_test \
       build/load_log_516_test build/value_len_532_test build/text_row_types_663_test build/sigpipe_746_test build/stream_816_test \
       build/sqlstate_817_test \
       build/unload_overwrite_656_test build/unload_cleanup_862_test build/auth_code2_786_test \
       build/char_encoding_948_test build/utf8_strict_1005_test build/json_1063_test \
       build/catalog_948_test build/tx_981_test build/typed_981_test build/stmt_981_test build/load_guard_b2_test build/cr_scan_b2_test build/b1_api_test \
       build/session_981_test
	./build/error_frame_test && ./build/decoder_bounds_test && \
	./build/ssl_negotiate_test && ./build/anon_tls_test && \
	./build/krb_mutual_test && ./build/version_test && ./build/ext_links_test && \
	./build/param_lexer_test && ./build/ext_guard_test && \
	./build/protocol_sync_test && ./build/forward_secrecy_test && \
	./build/tls_floor_test && ./build/cancel_test && ./build/late_cancel_1065_test && \
	./build/recover_264_test && ./build/null_handle_275_test && \
	./build/ext_abandon_287_test && ./build/auth_error_273_test && \
	./build/read_until_tls_307_test && ./build/poll_error_307_test && \
	./build/float_roundtrip_308_test && \
	./build/extab_error_292_test && ./build/keepalive_257_test && \
	./build/nchar_pad_376_test && ./build/datetime_493_test && \
	./build/unload_datestyle_466_test && ./build/security_level_494_test && ./build/tls_cert_level_752_test && \
	./build/load_log_516_test && ./build/value_len_532_test && \
	./build/text_row_types_663_test && ./build/sigpipe_746_test && \
	./build/stream_816_test && ./build/sqlstate_817_test && ./build/unload_overwrite_656_test && ./build/unload_cleanup_862_test && ./build/auth_code2_786_test && \
	./build/char_encoding_948_test && ./build/utf8_strict_1005_test && ./build/json_1063_test && \
	./build/catalog_948_test && ./build/tx_981_test && ./build/typed_981_test && ./build/stmt_981_test && ./build/load_guard_b2_test && ./build/cr_scan_b2_test && ./build/b1_api_test && \
	./build/session_981_test && $(MAKE) --no-print-directory session-ubsan && \
	python3 tools/gen_session_catalog.py --check && \
	python3 tools/gen_catalog_queries.py --check && \
	python3 tools/gen_catalog_test_cases.py --check && \
	python3 tools/gen_sqlstate_rules.py --check

# (#1033 review) Proof that the recipes of `make check` see no session
# setting of the caller.
sw-env-check:
	@if env | grep -v -e '^SMARTWIRE_SESSION_MACHINE_FILE=$$' -e '^SMARTWIRE_SESSION_USER_FILE=$$' \
	    | grep -q '^SMARTWIRE_SESSION_'; then \
	  echo "FAIL a SMARTWIRE_SESSION_ variable reaches make check"; exit 1; fi
	@test "$${SMARTWIRE_SESSION_MACHINE_FILE-unset}" = "" && test "$${SMARTWIRE_SESSION_USER_FILE-unset}" = "" || \
	  { echo "FAIL the session files are not switched off in make check"; exit 1; }
	@echo "ok   make check: no session setting of the caller, no session file"

# (#1033 review) The session test again under clang UBSan: an offset on a
# NULL pointer (an empty INI section) is undefined behaviour that a plain
# build does not show. Skipped with a note where clang is missing.
session-ubsan: test/session_981_test.c src/smartwire.c include/smartwire.h
	@mkdir -p build
	@if command -v clang >/dev/null 2>&1; then \
	  clang -O1 -g -fsanitize=undefined,pointer-overflow -fno-sanitize-recover=all -fPIC -Iinclude \
	    -o build/session_981_ubsan_test test/session_981_test.c -ldl -lpthread && \
	  ./build/session_981_ubsan_test > build/session_981_ubsan_test.log 2>&1 || \
	  { cat build/session_981_ubsan_test.log; exit 1; }; \
	  echo "ok   session_981_test under UBSan"; \
	else echo "note: clang not found, session_981_test under UBSan skipped"; fi

# `test` = the live matrix. Runs `check` first so a local logic regression is
# reported before anything blames the appliance.
test: check build/live_e2e build/tls_e2e
	./build/live_e2e && ./build/tls_e2e

clean:
	rm -rf build

.PHONY: all check test clean session-ubsan sw-env-check
