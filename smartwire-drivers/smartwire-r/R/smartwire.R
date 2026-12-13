# smartwire.R — Smart Associates pure-R driver for IBM Netezza (NPS).
#
# Implements the NPS wire protocol over base R's socketConnection. The
# sw_* functions need base R only: no CRAN package, no ODBC, no Java. That
# includes MD5/SHA-256 for the login handshake (base R has no raw-bytes
# digest) and base64: both are implemented below, self-tested against the
# official specification vectors. They hash ~20 bytes once per connection,
# so pure-R speed is irrelevant.
#
# TLS and Kerberos (#988) are the exception: base R has neither, so they use
# the compiled code of the installed package (src/smartwire.c, with OpenSSL
# and krb5). See "TLS and Kerberos" below.
#
# Ported from Smart Associates' fully-debugged JDBC/Rust/.NET/Perl/Ruby/
# Elixir drivers and verified live against NPS 7.2 (CP_VERSION 3, MD5 auth)
# and NPS 11.2 (CP_VERSION 5, SHA-256 auth). Every framing rule was
# confirmed by raw wire capture — see the program's PROTOCOL.md.
#
#   source("R/smartwire.R")
#   con <- sw_connect("nps-host", "DEVELOPMENT", "admin", "secret")
#   df  <- sw_query(con, "SELECT id, name FROM customers")   # data.frame
#   df  <- sw_query_params(con, "SELECT * FROM t WHERE name = ?", list("O'Brien"))
#   n   <- sw_execute(con, "UPDATE t SET active = false")    # row count
#   sw_close(con)
#
# Result data.frames hold character columns (decoded exactly as the
# appliance's text format) with NA for SQL NULL; attr(df, "oids") carries
# the column type OIDs for callers that want to coerce.
#
# With source() alone (no installed package) there is no compiled code:
# security_level 2/3 and kerberos = TRUE then stop with a clear error, and
# the driver never falls back to an unsecured session.

# ---- wire constants ----------------------------------------------------------

.SW <- new.env(parent = emptyenv())
.SW$HSV2_CLIENT_BEGIN  <- 1L;  .SW$HSV2_DB          <- 2L
.SW$HSV2_USER          <- 3L;  .SW$HSV2_REMOTE_PID  <- 6L
.SW$HSV2_CLIENT_TYPE   <- 8L;  .SW$HSV2_PROTOCOL    <- 9L
.SW$HSV2_SSL_NEGOTIATE <- 11L; .SW$HSV2_SSL_CONNECT <- 12L
.SW$HSV2_64BIT_VARLENA <- 17L; .SW$HSV2_CLIENT_DONE <- 1000L
.SW$CP_VERSION_5       <- 5L

# THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
# client type and the appliance treats us as trusted on EVERY generation —
# external tables, describes and decoding all work through one code path.
# This driver announces ODBC (2); use REMOTESOURCE 'odbc' in SQL.
.SW$CLIENT_TYPE_ODBC <- 2L

# (#1024, owner decision 2026-12-11) The client version that the driver sets
# as the first session statement. NPS 11.2 refuses the JSON, JSONB and
# JSONPATH types to a client with no version or an old one ("Client does not
# support JSON datatype"); from this version on it sends them as their real
# types. NPS 7.2 accepts the statement. Every driver sends the same value.
.SW$CLIENT_VERSION <- "Release 12.0.5.0"

.SW$AUTH_OK <- 0L; .SW$AUTH_KRB5 <- 2L; .SW$AUTH_GSS <- 7L; .SW$AUTH_GSS_CONTINUE <- 8L
.SW$AUTH_PASSWORD <- 3L; .SW$AUTH_MD5 <- 5L; .SW$AUTH_SHA256 <- 6L
.SW$EXTAB_DATA <- 1L; .SW$EXTAB_ERROR <- 2L; .SW$EXTAB_DONE <- 3L
.SW$EXT_MAX_BLOCK_SIZE <- 16L * 1024L * 1024L   # largest accepted load block (#44)

# dbos field type codes (the DBOS engine enum, not PG OIDs)
.SW$T_DOUBLE <- 2L; .SW$T_INT <- 3L; .SW$T_FLOAT <- 4L; .SW$T_DATE <- 6L
.SW$T_NUMERIC <- 7L; .SW$T_TIME <- 8L; .SW$T_TIMESTAMP <- 9L
.SW$T_INTERVAL <- 10L; .SW$T_TIMETZ <- 11L; .SW$T_BOOL <- 12L
.SW$T_INT1 <- 13L; .SW$T_BINARY <- 14L; .SW$T_CHAR <- 15L; .SW$T_VARCHAR <- 16L
.SW$T_UNKNOWN <- 18L; .SW$T_INT2 <- 19L; .SW$T_INT8 <- 20L
.SW$T_VARFIXEDCHAR <- 21L; .SW$T_GEOMETRY <- 22L; .SW$T_VARBINARY <- 23L
.SW$T_NCHAR <- 25L; .SW$T_NVARCHAR <- 26L
.SW$T_JSON <- 30L; .SW$T_JSONB <- 31L; .SW$T_JSONPATH <- 32L

# ---- public API --------------------------------------------------------------

# Open a connection. security_level 0 = prefer unsecured (default),
# 1 = only unsecured, 2 = prefer TLS, 3 = require TLS.
# ssl_verify (#988): "none" (the default: TLS without a certificate check),
# "ca" (the certificate must chain to ssl_root_cert, else to the system trust
# store) or "full" ("ca" and the certificate must name the host).
# ssl_root_cert: the path of a PEM file with the appliance certificate or its
# CA; alone it means ssl_verify = "ca". require_forward_secrecy = TRUE
# refuses a TLS session without forward secrecy, and cleartext. Each of these
# options asks for TLS, so level 0 becomes 2 and level 1 is an error.
# kerberos = TRUE (#988): Kerberos login with the ticket of the caller; the
# password is not used. The host must be the name in the SPN netezza/<host>.
# local_data_dir (GH #5): confine external-table local file I/O to this
# directory. NULL (the default) leaves behaviour unchanged. Honest threat model:
# the path arrives in the appliance's external-table handshake, echoed from the
# caller's OWN DATAOBJECT clause, so under the normal trust model it is not
# attacker-controlled and this is NOT a live vulnerability. It is defence-in-depth
# against a COMPROMISED OR SPOOFED appliance: without ssl_verify the channel
# is not authenticated.
# query_timeout (#263): NULL (the default) waits for the answer of a statement
# as long as the socket is alive: a long INSERT ... SELECT or CTAS sends nothing
# for minutes, and that is not a failure. A number of seconds stops a statement
# that runs longer: the driver sends the NPS cancel request, reads the answer to
# its end, and raises an error with sqlstate 57014. The connection stays usable.
# char_varchar_encoding (#955): the decode of CHAR, VARCHAR and VARFIXEDCHAR
# table columns: "latin9" (the default, ISO 8859-15), "latin1" (ISO 8859-1)
# or "utf8". Also accepted, case ignored: latin-9, iso-8859-15, latin,
# iso-8859-1, utf-8. NCHAR and NVARCHAR are always UTF-8. Under utf8,
# bytes that are not valid UTF-8 raise an error with sqlstate 22021 that
# names the column.
# json_encoding (#1063, rule 9.11 of docs/session-settings.md): the decode of
# JSON, JSONB and JSONPATH values. NPS 11.2 sends such a value in LATIN9 when
# every character of it exists in LATIN9, else in UTF-8, with no marker.
# "auto" (the default) decodes UTF-8 and, when the bytes are not valid UTF-8,
# LATIN9: it never raises 22021. "utf8" and "latin9" force one decode; under
# "utf8", bytes that are not valid UTF-8 raise 22021. LIMIT of "auto": a
# LATIN9 value whose bytes are also valid UTF-8 (A with tilde then the
# copyright sign, bytes c3 a9) reads as the UTF-8 character (e with acute).
# session (#988): NPS session settings for this connection, as a named list
# (time_zone = "Europe/Warsaw", priority = "LOW"). See R/session.R and
# sw_session_settings(). The settings files and the SMARTWIRE_SESSION_*
# variables apply too; this argument wins over them.
sw_connect <- function(host, database, user, password = NULL,
                       port = 5480L, security_level = 0L,
                       local_data_dir = NULL, query_timeout = NULL,
                       unload_overwrite = FALSE, unload_timestamp = FALSE,
                       drain_seconds = NULL, char_varchar_encoding = "latin9",
                       json_encoding = "auto", session = NULL,
                       ssl_verify = NULL, ssl_root_cert = NULL,
                       require_forward_secrecy = FALSE, kerberos = FALSE) {
  # (#955) Check the encoding first: an unknown value must stop before any
  # network I/O, and never fall back to LATIN9 in silence.
  char_enc <- .sw_char_encoding(char_varchar_encoding)
  json_enc <- .sw_json_encoding(json_encoding)   # (#1063) the same rule
  if (!is.null(drain_seconds) &&
      (!is.numeric(drain_seconds) || length(drain_seconds) != 1L ||
       is.na(drain_seconds) || drain_seconds <= 0))
    stop("smartwire: drain_seconds must be NULL or one positive number of seconds",
         call. = FALSE)
  if (!is.null(query_timeout) &&
      (!is.numeric(query_timeout) || length(query_timeout) != 1L ||
       is.na(query_timeout) || query_timeout <= 0))
    stop("smartwire: query_timeout must be NULL or one positive number of seconds",
         call. = FALSE)
  # (#238) Check the level before any I/O. A negative level went to the server
  # as is and connected in cleartext; NA failed with an R internal error.
  if (!is.numeric(security_level) || length(security_level) != 1L ||
      is.na(security_level) || security_level != round(security_level) ||
      security_level < 0 || security_level > 3)
    stop("smartwire: security_level must be one whole number 0..3 (got ",
         paste(deparse(security_level), collapse = " "), ")", call. = FALSE)
  security_level <- as.integer(security_level)
  # (#988) The TLS and Kerberos options: every check runs before any network
  # I/O, and the level that goes to the server can rise from 0 to 2.
  tls <- .sw_tls_options(security_level, ssl_verify, ssl_root_cert,
                         require_forward_secrecy, kerberos)
  security_level <- tls$level
  # (#263) Resolve the host name once. The session socket and the cancel
  # request both use this address, so a cancel cannot reach another server
  # of a round-robin name, and needs no second lookup.
  # (#988) Session settings (R/session.R): resolve and check them before any
  # network I/O. A bad name, value or settings file stops the connect here.
  # The settings must never be skipped in silence, so a missing R/session.R
  # (a script that sourced only this file) is an error too.
  if (!exists(".sw_session_resolve", mode = "function"))
    stop("smartwire: R/session.R is not loaded; install the package, or source ",
         "R/session.R after R/smartwire.R", call. = FALSE)
  sess <- .sw_session_resolve(session, host, port, database)
  # The query_timeout argument wins over the session setting of that name.
  if (is.null(query_timeout) && !is.null(sess$query_timeout) && sess$query_timeout > 0)
    query_timeout <- sess$query_timeout
  addr <- .sw_resolve(host)
  con <- new.env(parent = emptyenv())
  con$host <- host; con$addr <- addr; con$database <- database; con$user <- user
  con$update_count <- -1L
  con$local_data_dir <- local_data_dir     # GH #5; NULL = unrestricted
  # (#656, owner decision) An unload never replaces an existing file unless the
  # caller sets this: the server names the file. Only an explicit TRUE counts.
  con$unload_overwrite <- isTRUE(unload_overwrite)
  # (#656, owner decision) A taken unload name goes to NAME.YYYYMMDD-HHMMSS
  # instead of a refusal. Off by default; unload_overwrite wins.
  con$unload_timestamp <- isTRUE(unload_timestamp)
  con$ext_refused <- NULL
  con$closed <- FALSE                      # (#29) set when the server ends the session
  # (#237) Transaction state, kept from the command tags: NPS sends no
  # transaction status. See sw_transaction_status().
  con$in_tx <- FALSE; con$tx_failed <- FALSE
  # (#263) port and BackendKeyData: the cancel request needs them.
  con$port <- as.integer(port); con$backend_pid <- NULL; con$backend_key <- NULL
  # (#263) The session handshake and the two bootstrap statements get the
  # old fixed limit of 60 s; query_timeout applies after them.
  con$query_timeout <- 60
  con$drain_seconds <- drain_seconds       # (#816) see .sw_early_drain_seconds()
  con$char_enc <- char_enc                 # (#955) see .sw_char_decode()
  con$json_enc <- json_enc                 # (#1063) see .sw_json_decode()

  # No statement runs before the end of the login, so a close is safe here.
  ok <- FALSE
  on.exit(if (!ok) .sw_sock_close(con), add = TRUE)

  # Steps 1 to 3: open the socket, negotiate the version, send the database
  # and agree on the secure session. (#988) A connection that can become TLS
  # uses the compiled transport from its first byte: R cannot hand a base
  # socket to OpenSSL. At level 0 or 1 the driver starts on a base R socket;
  # when the server then asks for TLS ('S'), .sw_login_start() closes that
  # socket and gives NULL, and the login starts once more on the compiled
  # transport.
  hs_version <- .sw_login_start(con, tls, native = security_level >= 2L)
  if (is.null(hs_version)) hs_version <- .sw_login_start(con, tls, native = TRUE)

  # 4. HSV2 handshake
  .sw_send(con, c(.pack_i16(.SW$HSV2_USER), charToRaw(user), as.raw(0)))
  .sw_expect_n(con, "USER")
  .sw_send(con, c(.pack_i16(.SW$HSV2_PROTOCOL), .pack_i16(3L), .pack_i16(5L)))
  .sw_expect_n(con, "PROTOCOL")
  .sw_send(con, c(.pack_i16(.SW$HSV2_REMOTE_PID), .pack_i32(Sys.getpid())))
  .sw_expect_n(con, "REMOTE_PID")
  .sw_send(con, c(.pack_i16(.SW$HSV2_CLIENT_TYPE), .pack_i16(.SW$CLIENT_TYPE_ODBC)))
  .sw_expect_n(con, "CLIENT_TYPE")
  if (hs_version == .SW$CP_VERSION_5) {
    .sw_send(con, c(.pack_i16(.SW$HSV2_64BIT_VARLENA), .pack_i16(1L)))
    .sw_expect_n(con, "64BIT_VARLENA")
  }
  .sw_send(con, c(.pack_i16(.SW$HSV2_CLIENT_DONE), as.raw(0)))  # no ack follows

  # 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
  # base64 with trailing '=' stripped.
  # (#988) After a TLS upgrade the server sends one more 'N' (its answer to
  # SSL_CONNECT, inside TLS). Each step above then read the 'N' of the step
  # before it, and the last 'N' arrives here, as in the SmartWire C driver.
  t <- .sw_byte(con)
  if (t == 0x4E) t <- .sw_byte(con)                          # skip a notice
  if (t != 0x52) stop(sprintf("auth: expected 'R' got 0x%02x", t))
  code <- .unpack_i32(.sw_read(con, 4))
  if (code == .SW$AUTH_KRB5 || code == .SW$AUTH_GSS) {
    # A Kerberos-mapped user gets code 2 or 7. Without kerberos = TRUE the
    # driver stops: a Kerberos exchange in silence would hide that the
    # password was never used. (#753, #786) NPS sends this code also when
    # the user name does not exist, so the text names both causes.
    if (!tls$kerberos)
      stop("the server asks for Kerberos login for user '", user,
           "' (authentication code ", code, "). NPS sends this code also when the ",
           "user name does not exist: check the user name, or connect with Kerberos ",
           "(kerberos = TRUE; see the Kerberos section of the R README)", call. = FALSE)
    gss <- .sw_gss_open(host)
    on.exit(gss$free(), add = TRUE)
    if (code == .SW$AUTH_KRB5) .sw_krb_sendauth(con, gss) else .sw_krb_gss(con, gss)
  } else if (tls$kerberos && code == .SW$AUTH_OK) {
    # AUTH_OK with no Kerberos exchange: the server proved nothing, and a
    # false server needs no keytab to send it.
    stop("Kerberos requested but the server sent AUTH_OK without any Kerberos ",
         "exchange, so it did not prove its identity; refusing the connection",
         call. = FALSE)
  } else if (tls$kerberos) {
    # The caller asked for Kerberos and the server offers a password code.
    # The driver never sends a password that the caller did not ask it to use.
    stop("Kerberos requested but the server offered password auth code ", code,
         " for user '", user, "': this user is not Kerberos-mapped on this appliance",
         call. = FALSE)
  } else if (code %in% c(.SW$AUTH_PASSWORD, .SW$AUTH_MD5, .SW$AUTH_SHA256) &&
             (!is.character(password) || length(password) != 1L || is.na(password))) {
    stop("the server asks for a password (auth code ", code, ") for user '", user,
         "', but password is not one string", call. = FALSE)
  } else if (code == .SW$AUTH_PASSWORD) {
    .sw_send(con, c(charToRaw(password), as.raw(0)))
  } else if (code == .SW$AUTH_MD5 || code == .SW$AUTH_SHA256) {
    salt  <- .sw_read(con, 2)
    input <- c(salt, charToRaw(password))
    digest <- if (code == .SW$AUTH_MD5) .md5(input) else .sha256(input)
    b64 <- sub("=+$", "", .base64(digest))
    .sw_send(con, c(charToRaw(b64), as.raw(0)))
  } else if (code == 1L) {
    # (#753) Code 1 is Kerberos 4. No SmartWire driver has it. The text
    # "unsupported auth code 1" named no cause; NPS asks for Kerberos also
    # for a user that does not exist.
    stop("the server asks for Kerberos 4 login (authentication code 1), which this ",
         "driver does not support (see the Kerberos section of the R README). NPS also ",
         "asks for Kerberos when the user does not exist on the server", call. = FALSE)
  } else if (code != .SW$AUTH_OK) stop("unsupported auth code ", code)
  # consume the auth response stream up to ReadyForQuery
  repeat {
    r <- .sw_byte(con)
    if (!(r %in% c(0x52, 0x4E, 0x45))) .sw_read(con, 8)      # not R/N/E
    if (r == 0x52) .sw_read(con, 4)                          # 'R'
    else if (r == 0x4B) {                                    # 'K'
      # (#263) BackendKeyData: the process id and the secret key of the
      # session. The cancel request sends them back on a new connection.
      k <- .sw_read(con, 8)
      con$backend_pid <- .unpack_i32(k[1:4]); con$backend_key <- .unpack_i32(k[5:8])
    }
    else if (r == 0x5A) break                                # 'Z'
    else if (r == 0x45) {                                    # 'E'
      stop("authentication failed: ", .sw_auth_error_text(con), call. = FALSE)
    }
  }

  # 6. session bootstrap. (#1024) SET CLIENT_VERSION goes first, so that
  # every later statement of the session runs with it. Then UTF-8 for
  # frontend-computed text (dbos tuples keep the stored encoding — see decode
  # paths) + ISO dates. A refused statement fails the connect.
  .sw_run(con, paste0("SET CLIENT_VERSION = '", .SW$CLIENT_VERSION, "'"))
  sw_query(con, "set nz_encoding to 'utf8'")
  .sw_run(con, "set DateStyle to 'ISO'")  # (#488) past the user guard
  .sw_session_apply(con, sess)            # (#988) after the bootstrap, under its 60 s limit
  con$query_timeout <- query_timeout
  # (#263) R closes the socket of an unreachable connection in garbage
  # collection, also while a statement runs (for example after an interrupt).
  # NPS 7.2 restarts when a client closes during a statement. So the finalizer
  # first cancels and drains a busy connection, exactly as sw_close() does.
  # The finalizer holds the connection, so R keeps the socket open until the
  # finalizer has run. A busy connection can make one garbage collection wait
  # for about 20 s in the worst case (#318): one cancel request can take
  # 2 x smartwire.cancel_seconds (the connect, then the wait for the close), and
  # the drain can send a second one after the 10 s drain deadline began.
  reg.finalizer(con, .sw_finalize, onexit = TRUE)
  ok <- TRUE
  con
}

# ---- TLS and Kerberos (#988) ---------------------------------------------------
# Base R has no TLS socket and no GSS-API, so both need the compiled code of
# the installed package (src/smartwire.c, linked with OpenSSL and krb5).
#
# DESIGN: socket I/O moves to the compiled transport only for a connection
# that can become TLS (security_level 2 or 3, or a server that answers 'S' at
# a lower level). Every other connection stays on the base R socket, which
# also works when this file is loaded with source() and no package is
# installed. All I/O of the driver goes through .sw_sel(), .sw_rd(), .sw_wr()
# and .sw_sock_close(), so the cancel, timeout and drain rules are the same
# code on both transports.
#
# A build with no OpenSSL or no krb5 (see the configure script), the Windows
# build for Kerberos, and a source()d file have no such feature. The driver
# then refuses it here, before any network I/O. It never gives an unsecured
# session to a caller who asked for a secured one.

# What the compiled code of this build can do.
.sw_caps <- function() {
  if (!is.loaded("sw_r_caps", PACKAGE = "smartwire"))
    return(c(native = FALSE, tls = FALSE, kerberos = FALSE))
  .Call("sw_r_caps", PACKAGE = "smartwire")
}

# Why a feature is missing, and what to do, for the refusal texts.
.sw_caps_hint <- function(what) {
  libs <- if (identical(what, "TLS")) "OpenSSL (libssl-dev or openssl-devel)"
          else "the krb5 GSS-API library (libkrb5-dev or krb5-devel)"
  if (!isTRUE(.sw_caps()[["native"]]))
    return(paste0("this R session uses the driver without its compiled code ",
                  "(R/smartwire.R was loaded with source()); install the smartwire ",
                  "package on a host with ", libs))
  # Windows: TLS uses the static OpenSSL of Rtools. Rtools has no GSS-API
  # library, so a Windows build has no Kerberos.
  if (.Platform$OS.type == "windows") {
    if (identical(what, "TLS"))
      return(paste0("the smartwire package was built without TLS; install Rtools ",
                    "(it has OpenSSL), then install the package again from source"))
    return(paste0("the Windows build of the smartwire package has no Kerberos ",
                  "(Rtools has no GSS-API library); use Linux or macOS for Kerberos login, ",
                  "or another SmartWire driver"))
  }
  paste0("the smartwire package was built without ", what, "; install ", libs,
         ", then install the package again")
}

# TRUE or FALSE only: a value such as "no" or NA must not read as a choice.
.sw_flag <- function(name, v) {
  if (!is.logical(v) || length(v) != 1L || is.na(v))
    stop("smartwire: ", name, " must be TRUE or FALSE (got ",
         paste(deparse(v), collapse = " "), ")", call. = FALSE)
  v
}

# Check the TLS and Kerberos options before any network I/O (the rules of
# the SmartWire C driver). The result holds the level to send, the verify
# mode (0 none, 1 ca, 2 full) and the checked options.
.sw_tls_options <- function(level, ssl_verify, ssl_root_cert,
                            require_forward_secrecy, kerberos) {
  fs <- .sw_flag("require_forward_secrecy", require_forward_secrecy)
  krb <- .sw_flag("kerberos", kerberos)
  if (!is.null(ssl_verify) &&
      (!is.character(ssl_verify) || length(ssl_verify) != 1L || is.na(ssl_verify) ||
       !(ssl_verify %in% c("", "none", "ca", "full"))))
    stop("smartwire: ssl_verify must be \"none\", \"ca\" or \"full\" (got ",
         paste(deparse(ssl_verify), collapse = " "), "). Use \"ca\" with ssl_root_cert ",
         "for a self-signed appliance; \"full\" also checks the host name and cannot ",
         "pass against a stock appliance certificate (CN=dashDB, no SAN)", call. = FALSE)
  if (identical(ssl_verify, "")) ssl_verify <- NULL
  if (!is.null(ssl_root_cert)) {
    if (!is.character(ssl_root_cert) || length(ssl_root_cert) != 1L || is.na(ssl_root_cert) ||
        !nzchar(ssl_root_cert))
      stop("smartwire: ssl_root_cert must be the path of one PEM file", call. = FALSE)
    # A named root certificate that cannot be read is a caller error at every
    # level, and it never means "do not verify".
    ssl_root_cert <- path.expand(ssl_root_cert)
    if (!file.exists(ssl_root_cert) || dir.exists(ssl_root_cert) ||
        file.access(ssl_root_cert, 4L) != 0L)
      stop("smartwire: ssl_root_cert=\"", ssl_root_cert, "\" cannot be read ",
           "(no connection was opened)", call. = FALSE)
  }
  # ssl_root_cert alone means "ca": to name a certificate and then not to
  # verify against it is never the intent.
  verify <- if (is.null(ssl_verify)) (if (is.null(ssl_root_cert)) 0L else 1L)
            else match(ssl_verify, c("none", "ca", "full")) - 1L
  cert_check <- verify > 0L || !is.null(ssl_root_cert)
  # (#134) require_forward_secrecy demands TLS: cleartext is worse than a TLS
  # session without forward secrecy. Level 1 never asks for TLS.
  if (fs && level == 1L)
    stop("smartwire: require_forward_secrecy needs a TLS session, but security_level 1 ",
         "never asks for TLS; use security_level 3 (no connection was opened)", call. = FALSE)
  # (#752) A certificate check needs a TLS session too.
  if (cert_check && level == 1L)
    stop("smartwire: ssl_verify or ssl_root_cert needs TLS, but security_level=1 allows ",
         "only cleartext; use security_level 2 or 3, or remove the certificate setting ",
         "(no connection was opened)", call. = FALSE)
  # At "prefer unsecured" the server answers 'N' even when it offers TLS. So
  # an option that demands TLS asks like "prefer secured" (2).
  if ((fs || cert_check) && level == 0L) level <- 2L
  caps <- .sw_caps()
  if (level >= 2L && !isTRUE(caps[["tls"]]))
    stop("smartwire: security_level ", level, " asks for TLS, but ", .sw_caps_hint("TLS"),
         ". The driver does not fall back to an unsecured session (no connection was opened)",
         call. = FALSE)
  if (krb && !isTRUE(caps[["kerberos"]]))
    stop("smartwire: kerberos = TRUE asks for Kerberos login, but ",
         .sw_caps_hint("Kerberos"), " (no connection was opened)", call. = FALSE)
  list(level = level, verify = verify,
       verify_name = c("none", "ca", "full")[verify + 1L],
       root_cert = ssl_root_cert, require_fs = fs, kerberos = krb)
}

# The limit of one read, write or handshake. Inside the answer of a
# statement a read that reaches it is no error: .sw_read_stalled() goes on
# while the socket is alive. Tests lower it with the option
# smartwire.io_seconds.
.sw_io_secs <- function() getOption("smartwire.io_seconds", 60)

# Steps 1 to 3 of the login on a new socket: version negotiation, database,
# secure session. The handshake version; NULL when the base R socket cannot
# go on because the server asks for TLS (the socket is closed then, and the
# caller starts again with native = TRUE).
.sw_login_start <- function(con, tls, native) {
  con$sock_closed <- NULL; con$s <- NULL; con$nio <- NULL; con$tls <- NULL
  if (native)
    con$nio <- .Call("sw_r_io_connect", .sw_cancel_target(con), con$port,
                     .sw_io_secs() * 1000L, PACKAGE = "smartwire")
  else
    con$s <- socketConnection(.sw_cancel_target(con), con$port, open = "r+b",
                              blocking = TRUE, timeout = .sw_io_secs())

  # 1. version negotiation: propose 6, walk down on 'M' + ASCII digit
  version <- 6L
  .sw_send(con, c(.pack_i16(.SW$HSV2_CLIENT_BEGIN), .pack_i16(version)))
  hs_version <- NULL
  repeat {
    r <- .sw_byte(con)
    if (r == 0x4E) { hs_version <- version; break }          # 'N'
    else if (r == 0x4D) {                                    # 'M'
      version <- .sw_byte(con) - 0x30
      .sw_send(con, c(.pack_i16(.SW$HSV2_CLIENT_BEGIN), .pack_i16(version)))
    } else stop(sprintf("version negotiation: byte 0x%02x", r))
  }

  # 2. database (string payloads are NUL-terminated)
  .sw_send(con, c(.pack_i16(.SW$HSV2_DB), charToRaw(con$database), as.raw(0)))
  .sw_expect_n(con, "send_database")

  # 3. secure session: 'S' = TLS (send SSL_CONNECT, then upgrade in place);
  # 'N' = go on in the clear.
  .sw_send(con, c(.pack_i16(.SW$HSV2_SSL_NEGOTIATE), .pack_i32(tls$level)))
  sec <- .sw_byte(con)
  if (sec == 0x53) {                                         # 'S'
    if (!native) {
      # The base R socket cannot do TLS. Nothing secret was sent, and no
      # statement runs, so close it and start again on the compiled transport.
      .sw_sock_close(con)
      if (!isTRUE(.sw_caps()[["tls"]]))
        stop("the server requires TLS ('S' at security_level ", tls$level, "), but ",
             .sw_caps_hint("TLS"), call. = FALSE)
      return(NULL)
    }
    .sw_send(con, c(.pack_i16(.SW$HSV2_SSL_CONNECT), .pack_i32(0L)))
    # The handshake, the certificate check and (with "full") the host name
    # check. A failure stops here; there is no fallback to cleartext at any
    # level, because the server already switched to TLS.
    info <- .Call("sw_r_io_tls", con$nio, con$host, con$port, tls$verify, tls$root_cert,
                  .sw_io_secs() * 1000L, PACKAGE = "smartwire")
    con$tls <- info
    if (tls$verify == 0L) .sw_warn_unverified_tls()
    # (#134) Forward secrecy, checked HERE: after the handshake and before
    # the user name, the password or the Kerberos token goes out.
    if (!isTRUE(info$forward_secret)) {
      if (tls$require_fs)
        stop("TLS session has no forward secrecy (protocol ", info$protocol, ", cipher ",
             info$cipher, "); require_forward_secrecy refuses it. No authentication ",
             "message was sent.", call. = FALSE)
      message("smartwire: WARNING - TLS session without forward secrecy (", info$protocol,
              " ", info$cipher, "): a recorded session can be decrypted later with the ",
              "server's RSA key; set require_forward_secrecy = TRUE to refuse such sessions")
    }
  } else if (sec == 0x4E) {                                  # 'N'
    # The answer byte arrives in CLEARTEXT, before any TLS exists, so an
    # on-path attacker can change 'S' to 'N' and remove the encryption that
    # the caller demanded. Level 3, a certificate check and
    # require_forward_secrecy each demand TLS: fail closed (#39).
    why <- if (tls$level >= 3L) "security_level 3"
           else if (tls$verify > 0L) "ssl_verify"
           else if (!is.null(tls$root_cert)) "ssl_root_cert" else NULL
    if (!is.null(why))
      stop("server (or an on-path attacker) refused TLS ('N') but ", why,
           " requires a secured session; refusing to continue in cleartext", call. = FALSE)
    if (tls$require_fs)
      stop("require_forward_secrecy needs a TLS session, but the server declined TLS; ",
           "the connection was closed before authentication.", call. = FALSE)
  } else {
    stop(sprintf("secure_session: byte 0x%02x (security_level %d)", sec, tls$level))
  }
  hs_version
}

# Said once in each R session, not once for each connection: a pool that
# opens many connections must not hide every other message.
.sw_warn_unverified_tls <- function() {
  if (isTRUE(.SW$warned_unverified_tls)) return(invisible())
  .SW$warned_unverified_tls <- TRUE
  message("smartwire: WARNING - TLS is encrypting this connection but NOT verifying the ",
          "server certificate, so it is not protected against an active ",
          "man-in-the-middle. Fix: set ssl_verify = \"ca\" and ssl_root_cert = <pem>, ",
          "with the appliance certificate from <data-dir>/security/server-cert.pem.")
}

# The TLS facts of a connection: NULL for an unsecured session; else
# list(protocol, cipher, forward_secret, peer_cert_pem, min_protocol).
# min_protocol is the lowest protocol version that the session accepted.
sw_tls_info <- function(con) {
  if (isTRUE(con$closed) || isTRUE(con$sock_closed))
    stop("smartwire: connection is closed", call. = FALSE)
  if (is.null(con$nio) || is.null(con$tls)) return(NULL)
  .Call("sw_r_io_info", con$nio, PACKAGE = "smartwire")
}

# ---- Kerberos: the two exchanges (the tokens come from src/smartwire.c) ------
# gss is list(step = function(token) list(token, complete, mutual), free =
# function()). The tests give a false one to .sw_krb_sendauth() and
# .sw_krb_gss(); sw_connect() always uses .sw_gss_open().
.sw_gss_open <- function(host) {
  ctx <- .Call("sw_r_gss_new", host, PACKAGE = "smartwire")
  list(step = function(token = NULL) .Call("sw_r_gss_step", ctx, token, PACKAGE = "smartwire"),
       free = function() invisible(.Call("sw_r_gss_free", ctx, PACKAGE = "smartwire")))
}

# One BER definite length at b[pos] (pos counts from 1). c(length, next pos);
# NULL for a truncated or indefinite length.
.sw_asn1_len <- function(b, pos) {
  if (pos > length(b)) return(NULL)
  first <- as.integer(b[pos]); pos <- pos + 1L
  if (first < 128L) return(c(first, pos))
  cnt <- first - 128L
  if (cnt == 0L || cnt > 4L || pos + cnt - 1L > length(b)) return(NULL)
  len <- 0
  for (i in seq_len(cnt)) { len <- len * 256 + as.integer(b[pos]); pos <- pos + 1L }
  c(len, pos)
}

# gss_init_sec_context() gives a GSS-API InitialContextToken:
#   0x60 <BER length> 06 <oid length> <mechanism OID> <2-byte token id> <AP-REQ>
# The krb5_sendauth exchange wants the AP-REQ alone. The BER lengths are
# parsed, not skipped by a fixed offset, and the AP-REQ tag check at the end
# proves that the parse ended at the right byte.
.SW_OID_KRB5 <- as.raw(c(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02))
.sw_krb_strip_gss <- function(tok) {
  n <- length(tok)
  if (n < 2L || tok[1] != as.raw(0x60))
    stop(sprintf("Kerberos: GSS token starts with 0x%02x, expected 0x60 (InitialContextToken)",
                 if (n) as.integer(tok[1]) else 0L), call. = FALSE)
  l <- .sw_asn1_len(tok, 2L)
  if (is.null(l)) stop("Kerberos: bad GSS token length", call. = FALSE)
  p <- l[2]
  if (p > n || tok[p] != as.raw(0x06)) stop("Kerberos: GSS token has no mech OID", call. = FALSE)
  o <- .sw_asn1_len(tok, p + 1L)
  if (is.null(o) || o[2] + o[1] + 2 > n) stop("Kerberos: truncated GSS token", call. = FALSE)
  p <- o[2] + o[1] + 2                  # the mechanism OID, then the 2-byte token id
  if (tok[p] != as.raw(0x6e))
    stop(sprintf(paste0("Kerberos: stripped token starts with 0x%02x, not the AP-REQ tag ",
                        "0x6e; the parse of the GSS wrapper is wrong"), as.integer(tok[p])),
         call. = FALSE)
  tok[p:n]
}

# Wrap the AP-REP of the server as a GSS token again, so that
# gss_init_sec_context() can complete mutual authentication with it.
.sw_krb_wrap_gss <- function(aprep) {
  # The length form below has two bytes. A larger reply is no AP-REP of a
  # real server (the read limit of a field is 1 MiB, so it can arrive).
  if (length(aprep) > 65000L)
    stop("Kerberos: the AP-REP of the server has ", length(aprep),
         " bytes, more than the 65000 that the driver accepts", call. = FALSE)
  inner <- c(as.raw(0x06), as.raw(length(.SW_OID_KRB5)), .SW_OID_KRB5,
             as.raw(c(0x02, 0x00)), aprep)             # token id AP-REP, RFC 1964
  n <- length(inner)
  len <- if (n < 128L) as.raw(n)
         else if (n <= 255L) as.raw(c(0x81, n))
         else as.raw(c(0x82, n %/% 256L, n %% 256L))
  c(as.raw(0x60), len, inner)
}

# [int32 length][payload]: the length does NOT count itself (the sendauth
# convention; .sw_send() counts its own 4 bytes).
.sw_krb_write_lp <- function(con, payload) {
  .sw_wr(con, c(.pack_i32(length(payload)), payload)); .sw_fl(con)
}
.sw_krb_read_lp <- function(con) {
  n <- .unpack_i32(.sw_read(con, 4))
  if (is.na(n) || n < 0 || n > 1048576)
    stop("Kerberos: implausible field length ", format(n), " from server", call. = FALSE)
  if (n == 0) raw(0) else .sw_read(con, n)
}

# Mutual authentication is a hard requirement (#42). The AP-REP is the ONLY
# proof that the peer holds the service key: a false server never validates
# the AP-REQ and can send any bytes. So a context that is not complete, or
# that lacks the mutual flag, fails the connection.
.sw_krb_require_mutual <- function(st, what) {
  if (!isTRUE(st$complete) || !isTRUE(st$mutual))
    stop("Kerberos: mutual authentication did not complete ", what, " (complete=",
         as.integer(isTRUE(st$complete)), ", mutual=", as.integer(isTRUE(st$mutual)),
         "), so the server did not prove its identity; refusing the connection",
         call. = FALSE)
}

# Authentication code 2: the krb5_sendauth exchange. NPS offers it to a
# client that announces the ODBC client type, as this driver does. Every
# Kerberos step that can fail runs BEFORE the first byte goes out: half a
# token on the wire would make the error of the server unreadable.
.sw_krb_sendauth <- function(con, gss) {
  ap <- .sw_krb_strip_gss(gss$step(NULL)$token)
  # Two SEPARATE length-prefixed fields; each length counts the NUL at the end.
  .sw_krb_write_lp(con, c(charToRaw("KRB5_SENDAUTH_V1.0"), as.raw(0)))
  .sw_krb_write_lp(con, c(charToRaw("netezza"), as.raw(0)))
  # The server answers the two strings with ONE byte (0 = accepted).
  ack <- .sw_byte(con)
  if (ack != 0L)
    stop(sprintf(paste0("Kerberos: server rejected the sendauth handshake (ack byte 0x%02x); ",
                        "the appliance may not have Kerberos enabled for this database or user"),
                 ack), call. = FALSE)
  .sw_krb_write_lp(con, ap)
  # Then a status int32 (0 = the AP-REQ was accepted), then the AP-REP.
  status <- .unpack_i32(.sw_read(con, 4))
  if (status != 0L)
    stop("Kerberos: appliance rejected the AP-REQ (status ", status, "): the ticket is for ",
         "the wrong service principal, or the keytab of the appliance does not match the KDC",
         call. = FALSE)
  aprep <- .sw_krb_read_lp(con)
  # A bare AP-REP is [APPLICATION 15]. Other bytes mean that the framing is
  # wrong: stop here, and do not give them to GSS-API.
  if (length(aprep) == 0L || aprep[1] != as.raw(0x6f))
    stop(sprintf("Kerberos: expected a bare AP-REP (tag 0x6f), got %d bytes starting 0x%02x",
                 length(aprep), if (length(aprep)) as.integer(aprep[1]) else 0L), call. = FALSE)
  st <- tryCatch(gss$step(.sw_krb_wrap_gss(aprep)), error = function(e)
    stop("Kerberos: the AP-REP of the server failed the mutual-authentication check, so ",
         "the server did not prove its identity; refusing the connection (",
         conditionMessage(e), ")", call. = FALSE))
  .sw_krb_require_mutual(st, "after the AP-REP of the server")
  invisible(TRUE)                      # the caller reads 'R' + AUTH_OK next
}

# Authentication code 7: the GSS-API exchange. The tokens go out in the
# normal message framing; the tokens of the server come back as
# 'R' + code 8 + [int32 length][token]. AUTH_OK is only the claim of the
# server: it counts only when OUR context is complete with the mutual flag.
# The lab appliances send AUTH_OK with no AP-REP on this path, so a login
# there fails closed; they offer code 2 to this driver.
.sw_krb_gss <- function(con, gss) {
  st <- gss$step(NULL)
  .sw_send(con, st$token)
  repeat {
    t <- .sw_byte(con)
    if (t != 0x52) stop(sprintf("GSS auth: expected 'R' got 0x%02x", t), call. = FALSE)
    code <- .unpack_i32(.sw_read(con, 4))
    if (code == .SW$AUTH_OK) {
      if (!isTRUE(st$complete) || !isTRUE(st$mutual))
        stop("GSS auth: server sent AUTH_OK before mutual authentication completed ",
             "(complete=", as.integer(isTRUE(st$complete)), ", mutual=",
             as.integer(isTRUE(st$mutual)), "), so the server did not prove its identity; ",
             "refusing the connection", call. = FALSE)
      return(invisible(TRUE))
    }
    if (code != .SW$AUTH_GSS_CONTINUE)
      stop("GSS auth: unexpected auth code ", code, " (expected 8 or 0)", call. = FALSE)
    st <- gss$step(.sw_krb_read_lp(con))
    if (length(st$token)) .sw_send(con, st$token)
  }
}

# Close the connection. Later calls fail with "connection is closed".
# (#263) When a statement may still run on the server (an interrupt, a
# timeout or a broken answer left the connection busy), a plain close is
# dangerous: NPS 7.2 restarts when a client closes during a statement. So
# sw_close() first sends the NPS cancel request and waits until the server
# closes the cancel connection. Then it reads the answer to ReadyForQuery,
# at most smartwire.drain_seconds (default 10 s; the cancel request goes once
# more at half of it). When the stream position is lost, it reads and
# discards until end of file or the same deadline (see .sw_quiet_drain()).
# Only then does it close. A Ctrl-C does not cut this (PR #297 review).
sw_close <- function(con) {
  .sw_shutdown(con)
  # (#816) The drain of an open streamed result reached its no-data limit.
  if (!is.null(con$close_err)) {
    e <- con$close_err; con$close_err <- NULL
    stop(.sw_error(e, sqlstate = "08006"))
  }
  invisible(TRUE)
}

# (#263) The seconds that the driver waits for the server to close the cancel
# connection, and for the answer of a cancelled statement. Tests lower them.
# (#292) The sentinel "reason" of the guard after a failed local-file load.
.SW_EXT_GUARD <- "the server did not end the failed load"
.sw_cancel_seconds <- function() getOption("smartwire.cancel_seconds", 5)
.sw_drain_seconds  <- function() getOption("smartwire.drain_seconds", 10)
# (#816, owner decision 2026-12-09) The no-data limit of the drain after an
# early end of a streamed result (no cancel was sent, so the statement may
# run a long time between two messages): the drain_seconds argument of
# sw_connect(), else the option smartwire.drain_seconds, else 60 s. It
# restarts at each message.
.sw_early_drain_seconds <- function(con)
  if (!is.null(con$drain_seconds)) con$drain_seconds else getOption("smartwire.drain_seconds", 60)

# (#263, PR #297 review) A warning of the cancel and close path. With
# options(warn = 2) a warning() is an error, and an error here would leave a
# busy socket for R to close. So it becomes a message then.
.sw_warn <- function(...) {
  msg <- paste0("smartwire: ", ...)
  tryCatch(warning(msg, call. = FALSE), error = function(e) message(msg))
}

# (#263) The IPv4 address of a host name (utils::nsl() exists on Unix only).
# The host name itself when there is no lookup function or no IPv4 address
# (an IPv6-only host): then the cancel request does its own lookup.
.sw_resolve <- function(host) {
  nsl <- if (.Platform$OS.type == "unix") get0("nsl", envir = asNamespace("utils"),
                                                mode = "function") else NULL
  if (is.null(nsl)) return(host)
  a <- tryCatch(suppressWarnings(nsl(host)), error = function(e) NULL)
  if (is.character(a) && length(a) == 1L && !is.na(a) && nzchar(a)) a else host
}
.sw_cancel_target <- function(con) if (is.null(con$addr)) con$host else con$addr

.sw_finalize <- function(con)
  tryCatch({
    .sw_shutdown(con)
    # (#816) Garbage collection cannot raise to a caller: warn.
    if (!is.null(con$close_err)) .sw_warn(con$close_err)
  }, error = function(e)
    .sw_warn("the close of an unused connection failed: ", conditionMessage(e)))

# (PR #297 review) A Ctrl-C must not cut the drain of a busy connection and
# close the socket under a running statement. suspendInterrupts() holds an
# interrupt back only in R code: a wait in socketSelect(), readBin() or
# Sys.sleep() still delivers it (checked with R 4.6). So each wait that must
# not be cut runs in a loop that catches the interrupt and goes on, with the
# same deadline. An interrupt pressed meanwhile can arrive after the close.
.sw_shutdown <- function(con) suspendInterrupts({
  # (#816) An open streamed result: read the rest of its answer with NO
  # cancel (owner rule), then close. A later sw_fetch() of it fails with
  # "the connection was closed before the end of the stream".
  res <- con$stream
  if (!is.null(res) && identical(res$state, "open") && !isTRUE(con$sock_closed) &&
      !isTRUE(con$closed)) {
    .sw_stream_drain(res, cancel = FALSE)
    con$close_err <- res$drain_err       # sw_close() raises it after the close
    res$state <- "lost"; res$why_sqlstate <- "08006"
    res$why <- "the connection was closed before the end of the stream"
    res$st$rows <- list()
    con$stream <- NULL
  }
  if ((!is.null(con$s) || !is.null(con$nio)) && !isTRUE(con$sock_closed)) {
    # (#1069) No cancel when the rest of the answer is already received.
    if (isTRUE(con$busy) &&
        isTRUE(tryCatch(.sw_cancel_gate(con, function() {
          m <- .sw_msg(con)
          if (is.null(m$body)) stop("an external-table message")
          if (m$type == "Z") con$busy <- FALSE
          m$type
        }), interrupt = function(i) FALSE, error = function(e) FALSE)))
      con$busy <- FALSE
    if (isTRUE(con$busy)) {
      .sw_start_drain(con)
      .sw_cancel_hold(con)
      if (!.sw_drain_hold(con))
        .sw_warn("the server did not end the cancelled statement within ",
                 .sw_drain_seconds(), " s; the connection is closed anyway")
      con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
    }
    .sw_sock_close(con)
  }
  con$closed <- TRUE
  con$busy <- FALSE
})

# Set the drain deadline (smartwire.drain_seconds) and the time of the second
# cancel request (half of it).
.sw_start_drain <- function(con) {
  secs <- .sw_drain_seconds()
  con$deadline <- Sys.time() + secs
  con$resend_at <- Sys.time() + secs / 2
  con$qd_last <- raw(0); con$qd_last_at <- Sys.time()
  # (#318) From here, a read of one message also obeys the deadline (see
  # .sw_read), and no cancel is acknowledged yet (see .sw_quiet_drain).
  con$draining <- TRUE; con$cancel_acked_at <- NULL
}

# .sw_cancel() and the drain, with an interrupt caught and the work resumed
# (see .sw_shutdown()). An interrupt during .sw_cancel() sends the request
# once more; an interrupt in the middle of a message makes con$framing_ok
# FALSE, and the drain goes on as .sw_quiet_drain() to the same deadline.
#
# (#318) The wait of all the tries together is smartwire.cancel_seconds. A
# restart after each interrupt would give a user who keeps pressing Ctrl-C an
# endless wait.
.sw_cancel_hold <- function(con) {
  end <- Sys.time() + .sw_cancel_seconds()
  repeat {
    left <- as.numeric(end - Sys.time(), units = "secs")
    if (left <= 0) {
      .sw_warn("the cancel request was interrupted again and again; ",
               "the driver stops waiting for the server")
      return(FALSE)
    }
    r <- tryCatch(.sw_cancel(con, left), interrupt = function(i) NA)
    if (!is.na(r)) return(r)
  }
}
.sw_drain_hold <- function(con) repeat {
  r <- tryCatch(if (isTRUE(con$framing_ok)) .sw_drain(con) else .sw_quiet_drain(con),
                interrupt = function(i) NA)
  if (!is.na(r)) return(r)
}

# Close the socket once. R stops with "invalid connection" on a second close.
.sw_sock_close <- function(con) {
  if (!isTRUE(con$sock_closed)) {
    if (!is.null(con$nio)) try(.Call("sw_r_io_close", con$nio, PACKAGE = "smartwire"), silent = TRUE)
    else if (!is.null(con$s)) try(close(con$s), silent = TRUE)
  }
  con$sock_closed <- TRUE
}

# (#988) The four I/O calls of the driver. con$nio is the compiled transport
# (a TLS session, or a plaintext session that asked for TLS); else con$s is
# a base R socket. Both give the same answers:
# .sw_sel(): TRUE when a read does not block (data, or end of file).
# .sw_rd(): up to n bytes; no bytes at end of file or after 60 s.
#
# Interrupts (Ctrl-C). The driver reads an answer inside suspendInterrupts(),
# and R then holds an interrupt back in R code and after a .Call(). A base R
# socket still delivers it, because socketSelect() and readBin() open
# interrupts inside their wait. The compiled transport must do the same, or
# a Ctrl-C would wait for the end of the statement and send no cancel. So
# the compiled wait runs inside allowInterrupts(), and the C code raises a
# pending interrupt at its start and when a signal cuts its poll(). That
# call holds no C state, so nothing is lost. The compiled read never raises:
# with no byte it comes back, and the wait before the next try raises. With
# bytes in hand it goes on, so an interrupt does not cut a message in two.
# Why not R_SelectEx() of R_ext/eventloop.h, which base R uses: it is not
# part of the documented API of R, and select() fails for a file descriptor
# above FD_SETSIZE. allowInterrupts() and R_CheckUserInterrupt() are API.
.sw_sel <- function(con, timeout) {
  if (is.null(con$nio)) return(socketSelect(list(con$s), timeout = timeout))
  nio <- con$nio; ms <- ceiling(max(0, timeout) * 1000)
  allowInterrupts(.Call("sw_r_io_wait", nio, ms, PACKAGE = "smartwire"))
}
# The seconds left to con$deadline (a POSIXct). The reads and the wait run it
# for each message: plain numbers cost about 2 us a call, a difftime with
# units = "secs" about 34 us (PR #1105, measured with R 4.6.2).
.sw_left <- function(con) unclass(con$deadline) - unclass(Sys.time())

# (PR #1105 review, LOW-5) The socket timeout of the base R socket. A call of
# socketTimeout() on each read made a fetch with a query_timeout 3 to 4
# times slower (262,144 rows on NPS 11.2: 22 s, then 59 s to 96 s). So the
# driver sets it only when the deadline is nearer than smartwire.io_seconds,
# and again at most each .SW_BASE_TIMEOUT_STEP s: a read can stop that much
# after the deadline. With no deadline, and before each write, the timeout
# goes back to smartwire.io_seconds (a short timeout must not cut a write).
.SW_BASE_TIMEOUT_STEP <- 0.25
.sw_base_timeout <- function(con, write = FALSE) {
  if (!write && !is.null(con$deadline)) {
    now <- unclass(Sys.time())
    left <- unclass(con$deadline) - now
    if (left < .sw_io_secs()) {
      if (is.null(con$sock_to_at) || now - con$sock_to_at >= .SW_BASE_TIMEOUT_STEP) {
        socketTimeout(con$s, max(0.01, left))
        con$sock_to_at <- now
      }
      return(invisible())
    }
  }
  if (!is.null(con$sock_to_at)) {
    socketTimeout(con$s, .sw_io_secs())
    con$sock_to_at <- NULL
  }
  invisible()
}
.sw_rd <- function(con, n) {
  # The base R socket: readBin() waits for all n bytes, up to the socket
  # timeout (smartwire.io_seconds). (PR #1105 review, LOW-5) A deadline
  # (query_timeout, drain, cancel gate) nearer than that sets the socket
  # timeout to the time left, so a pause inside a message ends at the
  # deadline as on the compiled transport. Then readBin() gives the bytes it
  # has, and .sw_read_stalled() raises the timeout.
  if (is.null(con$nio)) {
    .sw_base_timeout(con)
    return(readBin(con$s, "raw", n))
  }
  first <- 1000L
  if (!is.null(con$deadline))
    first <- as.integer(max(0, min(1000, ceiling(.sw_left(con) * 1000))))
  b <- .Call("sw_r_io_read", con$nio, n, first, PACKAGE = "smartwire")
  if (length(b) == n) return(b)
  end <- Sys.time() + .sw_io_secs()
  # A deadline (query_timeout, drain, cancel gate) ends the wait earlier:
  # then the caller sees no byte and raises the timeout (see
  # .sw_read_stalled()).
  if (!is.null(con$deadline) && con$deadline < end) end <- con$deadline
  while (length(b) == 0L && !isTRUE(attr(b, "eof"))) {
    left <- as.numeric(end - Sys.time(), units = "secs")
    if (left <= 0) break
    .sw_sel(con, min(left, 1))         # the wait that an interrupt can cut
    b <- .Call("sw_r_io_read", con$nio, n, 0L, PACKAGE = "smartwire")
  }
  attributes(b) <- NULL
  b
}
.sw_wr <- function(con, bytes) {
  if (is.null(con$nio)) {
    .sw_base_timeout(con, write = TRUE)
    return(writeBin(bytes, con$s))
  }
  .Call("sw_r_io_write", con$nio, bytes, .sw_io_secs() * 1000L, PACKAGE = "smartwire")
  invisible()
}
.sw_fl <- function(con) if (is.null(con$nio)) flush(con$s)

# (#263) The NPS cancel request (the PostgreSQL CancelRequest): a new plain
# connection to the same address and port that sends int32 16, int32
# 80877102, the backend process id and the secret key. The server closes that
# connection after it has applied the cancel; the driver waits for that close,
# so a late cancel cannot stop the NEXT statement. TRUE when the server closed
# the connection in time; FALSE (with a warning) otherwise. Never stops.
.SW_CANCEL_REQUEST_CODE <- 80877102L
.sw_cancel <- function(con, secs = .sw_cancel_seconds()) {
  if (is.null(con$backend_pid) || is.null(con$backend_key) || is.null(con$port)) {
    .sw_warn("no cancel key for this connection; the cancel request is not sent")
    return(FALSE)
  }
  # (#988, rule 7 of docs/session-settings.md) On a TLS session the cancel
  # still goes in plaintext: NPS sets up TLS only inside its own handshake,
  # and a cancel socket does not run it. An observer on the network then
  # learns the cancel key and can cancel statements of this session. It
  # cannot read data. Said once for each connection.
  if (!is.null(con$tls) && !isTRUE(con$warned_plain_cancel)) {
    con$warned_plain_cancel <- TRUE
    .sw_warn("the cancel request of this TLS session goes to the server in plaintext ",
             "(NPS accepts no TLS on a cancel connection); an observer on the network ",
             "can learn the cancel key of this session")
  }
  ok <- tryCatch({
    cs <- socketConnection(.sw_cancel_target(con), con$port, open = "r+b",
                           blocking = TRUE, timeout = secs)
    on.exit(try(close(cs), silent = TRUE), add = TRUE)
    writeBin(c(.pack_i32(16L), .pack_i32(.SW_CANCEL_REQUEST_CODE),
               .pack_i32(con$backend_pid), .pack_i32(con$backend_key)), cs)
    flush(cs)
    deadline <- Sys.time() + secs
    res <- NA
    while (is.na(res)) {
      left <- as.numeric(deadline - Sys.time(), units = "secs")
      if (left <= 0) res <- FALSE
      else if (socketSelect(list(cs), timeout = min(left, 1)) &&
               length(readBin(cs, "raw", 1L)) == 0L)
        res <- TRUE                      # EOF: the server applied the cancel
    }
    if (!res) attr(res, "why") <- paste0("the server did not close the cancel connection within ",
                                         secs, " s")
    res
  }, error = function(e) structure(FALSE, why = paste0("the cancel request failed: ",
                                                       conditionMessage(e))))
  if (!isTRUE(ok)) .sw_warn(attr(ok, "why"))
  # (#318) The time of the acknowledgement: .sw_quiet_drain trusts only bytes
  # that came after it.
  if (isTRUE(ok)) con$cancel_acked_at <- Sys.time()
  isTRUE(ok)
}

# (#1069, rule 9.10.1 of docs/session-settings.md) A cancel request that
# reaches NPS after the 'Z' of the statement, while the session is idle in a
# transaction, aborts that transaction: NPS 11.2 then sends an extra 'E'
# ("Query was cancelled.") and 'Z'. So before the first cancel of a statement
# the driver reads the bytes that are already received, one message at a
# time with step(), which handles the message and gives its type. It sends
# the cancel (FALSE) at the first of: a probe finds no byte within 5 ms, 8 MiB
# read, 1 s of reading. When it reads the 'Z', the answer is complete and the
# driver sends nothing (TRUE). R runs one thread and the caller waits in this
# loop, so the 30 s bound of the rule (for a caller that stopped reading)
# cannot apply. With the stream position unknown, the cancel goes at once.
.SW_HOLD_PROBE_SECS <- 0.005
.SW_HOLD_MAX_BYTES <- 8 * 1048576
.SW_HOLD_MAX_SECS <- 1
#
# (PR #1105 review, MEDIUM-3) The bound holds inside a message too. The gate
# sets its own deadline for the reads of step(): the 1 s of the gate plus
# .SW_HOLD_GRACE_SECS. The 1 s bound applies between messages; the grace
# lets a message that began before it end, because a cut in the middle of a
# message that still arrives would lose the position for no reason. A
# message that stops in the middle and stays stopped past the deadline ends
# the gate with FALSE (not complete). Then con$framing_ok is FALSE: the
# position is lost, so the caller must cancel, drain without the framing and
# close (#188). con$gate_read marks the reads of the gate.
.SW_HOLD_GRACE_SECS <- 1
.sw_cancel_gate <- function(con, step) {
  if (!isTRUE(con$framing_ok) || isTRUE(con$sock_closed) || isTRUE(con$closed)) return(FALSE)
  t0 <- Sys.time(); rx0 <- if (is.null(con$rx)) 0 else con$rx
  old_deadline <- con$deadline; old_gate <- con$gate_read
  con$deadline <- t0 + .SW_HOLD_MAX_SECS + .SW_HOLD_GRACE_SECS; con$gate_read <- TRUE
  on.exit({ con$deadline <- old_deadline; con$gate_read <- old_gate })
  repeat {
    rx <- if (is.null(con$rx)) 0 else con$rx
    if (rx - rx0 >= .SW_HOLD_MAX_BYTES ||
        as.numeric(Sys.time() - t0, units = "secs") >= .SW_HOLD_MAX_SECS) return(FALSE)
    if (!isTRUE(.sw_sel(con, .SW_HOLD_PROBE_SECS))) return(FALSE)
    r <- tryCatch(step(), smartwire_timeout = function(e) NULL)
    if (is.null(r)) return(FALSE)
    if (identical(r, "Z")) return(TRUE)
    if (!isTRUE(con$framing_ok)) return(FALSE)
  }
}

# (#1069, rule 9.10.1) After a cancel that was sent, the answer ended with no
# cancel error: the cancel can have crossed the 'Z'. Inside a transaction the
# driver then waits at most 0.5 s for the late 'E' and its 'Z'. The text of
# the late error when it came (the transaction is failed now); else NULL, and
# the next statement looks for it first (.sw_late_cancel_check()).
.SW_LATE_WAIT_SECS <- 0.5
.sw_late_cancel_wait <- function(con, st) {
  if (!isTRUE(con$in_tx) || isTRUE(con$closed) || isTRUE(con$sock_closed)) return(NULL)
  if (identical(st$err_sqlstate, "57014")) return(NULL)  # the statement took the cancel
  if (isTRUE(.sw_sel(con, .SW_LATE_WAIT_SECS)))
    return(.sw_late_cancel_read(con))
  con$late_watch <- TRUE
  NULL
}

# Read the late 'E' and its 'Z' (a NOTICE may come too). Any other message
# after a complete answer is a broken stream. The session is idle on the
# server, so a close is safe then.
.sw_late_cancel_read <- function(con) {
  con$late_watch <- FALSE
  con$deadline <- Sys.time() + .sw_drain_seconds(); con$resend_at <- NULL
  con$draining <- TRUE
  on.exit({ con$deadline <- NULL; con$draining <- FALSE })
  txt <- NULL
  r <- tryCatch({
    repeat {
      .sw_wait(con)
      m <- .sw_msg(con)
      if (is.null(m$body)) stop(sprintf("unexpected message '%s'", m$type), call. = FALSE)
      if (m$type == "Z") break
      if (m$type == "E") {
        b <- m$body; z <- which(b == 0)
        if (length(z)) b <- b[seq_len(z[1] - 1L)]
        if (is.null(txt)) txt <- trimws(.r_utf8(b))
      } else if (m$type != "N") stop(sprintf("unexpected message '%s'", m$type), call. = FALSE)
    }
    NULL
  }, interrupt = function(i) simpleError("interrupted"), error = function(e) e)
  if (inherits(r, "error")) {
    msg <- paste0("unexpected data after the end of an answer (", conditionMessage(r),
                  "); the driver closed the connection, and the server rolls back an open transaction")
    .sw_sock_close(con)
    con$closed <- TRUE; con$busy <- FALSE; con$broken <- msg
    con$in_tx <- FALSE; con$tx_failed <- FALSE
    stop(.sw_error(msg, sqlstate = "08006"))
  }
  if (isTRUE(con$in_tx)) con$tx_failed <- TRUE
  if (is.null(txt)) "the server sent an error after the end of the answer" else txt
}

# (#1069, rule 9.10.1) Before a statement: a late 'E' of an earlier cancel
# that is already received is read first, never as the answer of this
# statement. A ROLLBACK then runs; a COMMIT becomes a ROLLBACK and raises
# 40000 (the caller's failed-transaction rule); any other statement raises
# 57014 and is not sent.
.sw_late_cancel_check <- function(con, sql) {
  if (!isTRUE(con$late_watch)) return(invisible())
  # The watch stays on for every statement of the transaction: the late 'E'
  # can come after the first look. Outside a transaction NPS sends none.
  if (!isTRUE(con$in_tx) || isTRUE(con$closed) || isTRUE(con$sock_closed)) {
    con$late_watch <- FALSE
    return(invisible())
  }
  if (!isTRUE(.sw_sel(con, 0))) return(invisible())
  txt <- .sw_late_cancel_read(con)
  if (.sw_first_keyword_is(sql, "ROLLBACK") || .sw_first_keyword_is(sql, "COMMIT"))
    return(invisible())
  stop(.sw_error(paste0("a cancel request of the previous statement reached the server after ",
                        "the end of its answer, and the server rolled back the transaction (",
                        txt, "). Nothing was sent; call ROLLBACK"), sqlstate = "57014"))
}

# (#263) Read and discard the answer of a cancelled statement to
# ReadyForQuery, up to con$deadline; at con$resend_at the cancel request goes
# once more (a first cancel can arrive before the statement starts). TRUE at
# 'Z'; FALSE at the deadline, at end of file, or at a message that is not
# standard (the external-table channel). Stops only for an interrupt.
.sw_drain <- function(con) {
  tryCatch({
    repeat {
      .sw_wait(con)
      m <- .sw_msg(con)
      if (is.null(m$body)) return(FALSE)
      if (m$type == "Z") { con$busy <- FALSE; return(TRUE) }
    }
  }, error = function(e) FALSE)
}

# (#263) The stream position is lost, so 'Z' cannot be found by the framing.
# Read and discard until end of file or con$deadline (the cancel request goes
# once more at con$resend_at). Silence alone is no proof that the cancelled
# statement ended (PR #297 review): the read ends early only when the last
# bytes were a ReadyForQuery frame ('Z', a 4-byte marker, length 0) that came
# after an acknowledged cancel request (#318), and the server then sent
# nothing for 1 s. This stays a heuristic: the stream has no marker for it. Bytes go one at a time: R's blocking read
# of n bytes waits for all n. The state is in con, so the read can go on
# after an interrupt. Stops only for an interrupt.
.sw_quiet_drain <- function(con) {
  if (is.null(con$qd_last)) { con$qd_last <- raw(0); con$qd_last_at <- Sys.time() }
  tryCatch({
    repeat {
      now <- Sys.time()
      if (!is.null(con$resend_at) && now >= con$resend_at) {
        con$resend_at <- NULL
        .sw_cancel(con)
      }
      left <- if (is.null(con$deadline)) 0 else as.numeric(con$deadline - now, units = "secs")
      if (left <= 0) return(FALSE)
      if (!.sw_sel(con, min(left, 0.2))) {
        last <- con$qd_last
        # (#318) Row data can look like ReadyForQuery too. So the bytes count
        # only when they came AFTER the server acknowledged a cancel request:
        # the statement was told to stop, and then 1 s of silence is no pause
        # inside a result.
        if (length(last) == 9L && last[1] == as.raw(0x5A) && all(last[6:9] == 0) &&
            !is.null(con$cancel_acked_at) && con$qd_last_at >= con$cancel_acked_at &&
            as.numeric(Sys.time() - con$qd_last_at, units = "secs") >= 1)
          return(TRUE)
        next
      }
      b <- .sw_rd(con, 1L)
      if (length(b) == 0L) return(TRUE)  # EOF: the server ended the session
      last <- c(con$qd_last, b)
      con$qd_last <- if (length(last) > 9L) last[-1L] else last
      con$qd_last_at <- Sys.time()
    }
  }, error = function(e) FALSE)
}

# SQL text -> the UTF-8 bytes to put on the wire, encoded EXACTLY ONCE.
#
# The obvious `charToRaw(enc2utf8(sql))` is a locale-dependent corruption bug.
# R only marks a string "UTF-8" when the running locale is UTF-8; under a C or
# latin1 locale the very same string literal is marked "unknown", and
# enc2utf8() then treats its bytes as NATIVE and re-encodes them. Each
# non-ASCII byte becomes a multi-byte sequence in its own right, so text that
# is already valid UTF-8 is silently mangled and INFLATED — measured here,
# 'café €' went from 9 bytes to 24, which then overflowed a varchar(20) and
# surfaced as the appliance error "value '...' too large for column". The data
# was wrong long before the width check caught it; on a wider column it stored
# mojibake with no error at all.
#
# The driver must not change behaviour with the operator's locale, so the
# decision is made from the BYTES and not from R's encoding label:
#   - already marked UTF-8            -> take the bytes as they are
#   - unmarked but valid UTF-8        -> already UTF-8, take as they are
#   - not valid UTF-8                 -> genuinely native/latin1, convert once
# Pure ASCII is valid UTF-8 and so passes through untouched, which is correct.
.sw_utf8_bytes <- function(sql) {
  if (Encoding(sql) == "UTF-8") return(charToRaw(sql))
  if (isTRUE(validUTF8(sql))) return(charToRaw(sql))
  charToRaw(enc2utf8(sql))
}

# (#237) TRUE when the SQL text holds only blanks (or nothing).
.sw_blank <- function(sql) !grepl("[^ \t\n\r\f\v]", sql)

# (#237) TRUE when the first keyword of the SQL text is kw, after blanks, ';',
# "--" comments and slash-star comments, without regard to case. Used only to
# let ROLLBACK through, and to turn COMMIT into ROLLBACK, in a failed
# transaction: the server decides everything else. (#255) It uses the
# statement scanner below, so nested comments count as NPS counts them.
.sw_first_keyword_is <- function(sql, kw) {
  k <- .sw_statement_keywords(sql)
  length(k) >= 1L && identical(k[1], toupper(kw))
}

# (#255) The first keyword (upper case) of each statement of a SQL text, in
# order; "" for a statement that does not start with a word. Statements are
# split at ';' outside '...' literals, "..." identifiers (both with doubled
# quotes), "--" comments and nested slash-star comments (live NPS 7.2 and
# 11.2 accept nested comments, and an empty statement gets no answer at
# all, so it is not counted). NULL when the text cannot be counted for sure:
# an open literal or comment, or a procedure body (BEGIN_PROC holds ';').
# Each statement that runs gets one tag 'C', so the tags tell which
# statement the server answers. A NULL makes the driver miss a check, never
# invent one.
.sw_statement_keywords <- function(sql, starts = FALSE) {
  b <- .sw_utf8_bytes(sql)
  b[b >= as.raw(0x80) | b == as.raw(0)] <- as.raw(0x5F)  # one ASCII char per byte
  s <- rawToChar(b)
  if (grepl("begin_proc", s, ignore.case = TRUE)) return(NULL)
  # (PR #1105, CR-1) NPS ends a "--" comment at a bare CR too (live on
  # NPS 7.2 and 11.2), so "\r" is a token as "\n" is.
  m <- gregexpr("'|\"|/\\*|\\*/|--|;|\n|\r", s, perl = TRUE)[[1]]
  pos <- if (m[1] == -1L) integer(0) else as.integer(m)
  tok <- if (length(pos)) regmatches(s, list(m))[[1]] else character(0)
  kws <- character(0)
  kw <- NA_character_                    # first keyword of the current statement
  from <- 1L                             # start of the current code segment
  state <- "code"; depth <- 0L
  # Look at the code from `from` to `to`: the first word starts a statement.
  seg <- function(to) {
    if (is.na(kw) && to >= from) {
      t <- sub("^[ \t\r\n\f\v]+", "", substr(s, from, to))
      if (nzchar(t)) {
        # (#488) starts = TRUE gives the code text of the segment from its
        # first word, for a check of more than one word.
        w <- regmatches(t, regexpr(if (starts) "^[A-Za-z_].*" else "^[A-Za-z_][A-Za-z0-9_]*", t))
        kw <<- if (length(w)) (if (starts) w else toupper(w)) else ""
      }
    }
  }
  for (i in seq_along(pos)) {
    p <- pos[i]; t <- tok[i]
    if (state == "code") {
      if (t == ";") {
        seg(p - 1L)
        if (!is.na(kw)) kws <- c(kws, kw)
        kw <- NA_character_; from <- p + 1L
      } else if (t == "'" || t == '"') {
        seg(p - 1L)
        if (is.na(kw)) kw <- ""          # a statement that starts with a literal
        state <- t
      } else if (t == "--") {
        seg(p - 1L); state <- "line"
      } else if (t == "/*") {
        seg(p - 1L); state <- "block"; depth <- 1L
      }                                  # "*/" or a new line in code: no change
    } else if (state == "line") {
      if (t == "\n" || t == "\r") { state <- "code"; from <- p + 1L }
    } else if (state == "block") {
      if (t == "/*") depth <- depth + 1L
      else if (t == "*/") {
        depth <- depth - 1L
        if (depth == 0L) { state <- "code"; from <- p + 2L }
      }
    } else if (t == state) {             # the closing quote ('' reopens at once)
      state <- "code"; from <- p + 1L
    }
  }
  if (state == "line") state <- "code"   # a "--" comment may end the text
  if (state != "code") return(NULL)
  seg(nchar(s))
  if (!is.na(kw)) kws <- c(kws, kw)
  kws
}

.SW_ABORTED_MSG <- paste("the transaction is aborted because an earlier statement",
                         "failed; roll back (SQLSTATE 25P02)")

# (#237) The transaction state of the connection, as the driver keeps it from
# the command tags (BEGIN opens; COMMIT or ROLLBACK closes) and from errors:
#   "idle"    no transaction is open (every statement commits itself)
#   "active"  a BEGIN is open
#   "failed"  a statement failed inside the open transaction; the driver
#             refuses every statement but ROLLBACK, and turns COMMIT into
#             ROLLBACK with an error (SQLSTATE 40000)
#   "closed"  the connection is closed or broken; the server rolled back any
#             open transaction when the session ended
sw_transaction_status <- function(con) {
  # A closed connection has no transaction: never report a stale state.
  if (isTRUE(con$closed)) "closed" else if (isTRUE(con$tx_failed)) "failed" else if (isTRUE(con$in_tx)) "active" else "idle"
}

# Run a SQL statement. Row-returning statements give a data.frame of
# character columns (NA = SQL NULL) with attr "oids"; DDL/DML give NULL —
# check sw_update_count(con).
# (#237) A multi-statement text gives ONE result: the rows of the LAST
# statement that returns rows (a SELECT, also with 0 rows), or NULL when no
# statement returns rows. sw_update_count(con) is then the TOTAL of the
# INSERT, UPDATE and DELETE counts (#635), or -1 when there is none. Use sw_query_multi() for every result. When any
# statement fails, the call fails with the first error.
sw_query <- function(con, sql) {
  .sw_refuse_datestyle(sql)
  rs <- .sw_run(con, sql)
  for (r in rev(rs)) if (!is.null(r$data)) return(r$data)
  invisible(NULL)
}

# (#237) Run a SQL text and give one result per statement, in order. Each
# result is a list:
#   data          a data.frame as sw_query() gives it, or NULL when the
#                 statement returns no rows (DDL, DML, COMMIT, ...)
#   tag           the command tag ("SELECT", "INSERT 0 5", "CREATE TABLE"),
#                 or NA when the server sent none
#   update_count  the affected-row count of the statement, -1 when none
# When statement k fails, the call fails with an error of class
# "smartwire_error"; its element `results` holds the results of statements
# 1 .. k-1:
#   rs <- tryCatch(sw_query_multi(con, sql), smartwire_error = function(e) {
#     message("failed after ", length(e$results), " statement(s): ",
#             conditionMessage(e))
#     e$results
#   })
# The rules of sw_query() for empty SQL and failed transactions apply here too.
sw_query_multi <- function(con, sql) {
  .sw_refuse_datestyle(sql)
  .sw_run(con, sql)
}

# ---- (#816) streamed results --------------------------------------------------
#
# sw_query() reads the WHOLE answer into memory before it returns: 1,000,000
# narrow rows took 565 MB. A streamed result reads rows from the socket only
# when the caller asks for them, so memory stays flat:
#
#   res <- sw_send_query(con, "SELECT id, name FROM big_table")
#   while (!sw_has_completed(res)) {
#     df <- sw_fetch(res, 5000)          # at most 5000 rows, as a data.frame
#     ...
#   }
#   sw_clear_result(res)
#
# The rules (owner decisions of #816):
# - The driver holds at most the rows of one sw_fetch() call plus one message.
# - timeout (default: the query_timeout of the connection) counts only the
#   time that the driver waits for the server, never the time of the caller
#   between two sw_fetch() calls. The deadline wakes the socket wait itself.
#   At the deadline the driver sends the NPS cancel request, reads the answer
#   to its end, and fails with SQLSTATE 57014.
# - An early end (sw_clear_result() before the end, an error, sw_close() with
#   an open result) NEVER sends a cancel. The driver reads the rest of the
#   answer and drops it. Each message restarts a no-data deadline of
#   the drain_seconds of sw_connect() (else the option smartwire.drain_seconds,
#   else 60 s). When the server sends nothing
#   for that time, the driver closes the connection and reports an error.
#   Only sw_cancel() and the timeout send a cancel.
# - The driver never closes the socket in the middle of an answer: NPS 7.2
#   restarts then (#188).
# - While a streamed result is open, every other statement on the connection
#   fails with a "busy" error and sends nothing.
# - A connection that closes in the middle of the stream is an error (SQLSTATE
#   08006), never a normal end.
# - One statement only: a text of more than one statement is refused (use
#   sw_query_multi()).

sw_send_query <- function(con, sql, timeout = con$query_timeout) {
  .sw_refuse_datestyle(sql)
  if (isTRUE(con$closed))
    stop(.sw_error(paste0("connection is closed",
                          if (!is.null(con$broken)) paste0(": ", con$broken))))
  .sw_refuse_busy(con)
  if (!is.character(sql) || length(sql) != 1L || is.na(sql))
    stop(.sw_error("sql must be one character string (not NA)"))
  if (.sw_blank(sql))
    stop(.sw_error("empty SQL statement: nothing was sent to the server"))
  if (!is.null(timeout) &&
      (!is.numeric(timeout) || length(timeout) != 1L || is.na(timeout) || timeout <= 0))
    stop(.sw_error("timeout must be NULL or one positive number of seconds"))
  kws <- .sw_statement_keywords(sql)
  if (length(kws) > 1L)
    stop(.sw_error(paste0("sw_send_query() takes one statement; the text has ",
                          length(kws), " (use sw_query_multi()). Nothing was sent.")))
  .sw_late_cancel_check(con, sql)        # (#1069) a late 'E' of an earlier cancel
  if (isTRUE(con$tx_failed) && !.sw_first_keyword_is(sql, "ROLLBACK"))
    stop(.sw_error(.SW_ABORTED_MSG, sqlstate = "25P02"))
  st <- new.env(parent = emptyenv())
  st$sql <- sql; st$cols <- NULL; st$oids <- NULL; st$rows <- list(); st$dbos <- NULL
  st$results <- list(); st$err <- NULL; st$err_sqlstate <- NULL; st$err_rule <- NULL
  st$kws <- kws; st$n_done <- 0L; st$commit_ignored <- NULL
  res <- structure(new.env(parent = emptyenv()), class = "smartwire_result")
  res$con <- con; res$st <- st; res$budget <- timeout; res$timeout <- timeout
  res$eof <- FALSE                       # TRUE when 'Z' was read
  res$first_done <- FALSE                # TRUE after the tag of the row set
  res$state <- "open"
  res$cols <- NULL; res$oids <- NULL
  con$update_count <- -1L
  con$notices <- character(0)            # (#988) the notices of this call only
  con$ext_load_err <- NULL; con$ext_refused <- NULL
  con$busy <- TRUE; con$framing_ok <- FALSE
  con$stream <- res
  tryCatch({
    .sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
               .sw_utf8_bytes(sql), as.raw(0)))
    .sw_fl(con)
  }, error = function(e) .sw_stream_fail(res, paste0("the send failed: ", conditionMessage(e))))
  con$framing_ok <- TRUE
  # Read to the row descriptor (or to the end of a statement with no rows),
  # so that sw_column_info() knows the columns before the first fetch.
  .sw_stream_fill(res, 1L, until_cols = TRUE)
  res
}

# (#816) The column names and type OIDs of a streamed result.
sw_column_info <- function(res)
  data.frame(name = if (is.null(res$cols)) character(0) else res$cols,
             oid = if (is.null(res$oids)) integer(0) else res$oids,
             stringsAsFactors = FALSE)

# (#816) TRUE when the answer has ended and every row was fetched.
sw_has_completed <- function(res)
  !identical(res$state, "open") || (isTRUE(res$eof) && length(res$st$rows) == 0L)

# (#816) The next rows of a streamed result: a data.frame of at most n rows,
# as sw_query() gives it. n = -1 (or Inf) reads all the rest: then memory
# grows with the rows again. After the end, a data.frame with 0 rows.
sw_fetch <- function(res, n = 1000L) {
  if (!inherits(res, "smartwire_result")) stop(.sw_error("res must be a result of sw_send_query()"))
  if (!is.numeric(n) || length(n) != 1L || is.na(n) || (n < 1 && n != -1))
    stop(.sw_error("n must be a positive number of rows, or -1 for all"))
  want <- if (n == -1 || is.infinite(n)) .Machine$integer.max else as.integer(n)
  if (identical(res$state, "lost") || identical(res$state, "failed"))
    stop(.sw_error(paste0("the stream ended with an error: ", res$why), sqlstate = res$why_sqlstate))
  if (identical(res$state, "cleared"))
    stop(.sw_error("the result is cleared (sw_clear_result()); it has no more rows"))
  if (identical(res$state, "cancelled"))
    stop(.sw_error("the result was cancelled (sw_cancel()); it has no more rows", sqlstate = "57014"))
  .sw_stream_fill(res, want)
  st <- res$st
  k <- min(want, length(st$rows))
  rows <- st$rows
  st$rows <- NULL
  take <- rows[seq_len(k)]
  st$rows <- if (k < length(rows)) rows[(k + 1L):length(rows)] else list()
  rm(rows)
  if (is.null(res$cols)) return(NULL)    # a statement that returns no rows
  .sw_frame(res$cols, res$oids, take)
}

# (#816) End a streamed result. Before the end of the answer the driver reads
# the rest and drops it; it sends NO cancel (owner decision). TRUE when the
# connection is usable again.
sw_clear_result <- function(res) {
  if (!identical(res$state, "open")) {
    if (identical(res$state, "done")) res$state <- "cleared"
    return(invisible(!isTRUE(res$con$closed)))
  }
  had_err <- !is.null(res$st$err)
  ok <- .sw_stream_drain(res, cancel = FALSE)
  # A server error in the dropped rest is no error of the clear, but it must
  # not vanish in silence (it can mean a failed transaction).
  if (!had_err && !is.null(res$st$err))
    .sw_warn("the rest of the cleared result ended with a server error: ", res$st$err)
  res$state <- "cleared"
  res$st$rows <- list()
  if (!is.null(res$drain_err)) stop(.sw_error(res$drain_err, sqlstate = "08006"))
  invisible(ok)
}

# (#816) Stop a streamed result on the server: the NPS cancel request, then the
# rest of the answer is read and dropped. TRUE when the connection is usable.
sw_cancel <- function(res) {
  # (#988) A DBI result (dbSendQuery()) works too: its stream, if it has one.
  if (isS4(res)) {
    res <- res@ptr$stream
    if (is.null(res)) return(invisible(TRUE))
  }
  if (!identical(res$state, "open") || isTRUE(res$eof)) {
    if (identical(res$state, "open")) { res$state <- "cleared"; res$st$rows <- list() }
    return(invisible(!isTRUE(res$con$closed)))
  }
  ok <- .sw_stream_drain(res, cancel = TRUE)
  res$state <- "cancelled"
  res$st$rows <- list()
  # (#1069) The cancel came after the end of the answer: the server rolled
  # back the open transaction. That must not read as a clean cancel.
  if (!is.null(res$late_cancel))
    stop(.sw_error(paste0("the cancel request came after the end of the answer, and the server ",
                          "rolled back the transaction (", res$late_cancel, ")"), sqlstate = "57014"))
  invisible(ok)
}

#' @export
print.smartwire_result <- function(x, ...) {
  cat("<smartwire_result ", x$state, if (isTRUE(x$eof)) ", answer read" else "",
      ", ", length(x$st$rows), " row(s) buffered>\n", sep = "")
  invisible(x)
}

# (#816) A second statement while a streamed result is open would read the
# rows of that result as its own answer. Refuse it and send nothing.
.sw_refuse_busy <- function(con)
  if (!is.null(con$stream) && identical(con$stream$state, "open"))
    stop(.sw_error(paste("connection busy: a streamed result (sw_send_query()) is open;",
                         "fetch it to the end, or call sw_clear_result() first. Nothing was sent.")))

# (#816) The stream broke (end of file, a send or protocol error). The
# connection is unusable; it is never a normal end.
.sw_stream_fail <- function(res, why, sqlstate = "08006") {
  con <- res$con
  con$closed <- TRUE
  if (is.null(con$broken)) con$broken <- why
  res$state <- "lost"; res$why <- why; res$why_sqlstate <- sqlstate
  res$st$rows <- list()
  if (identical(con$stream, res)) con$stream <- NULL
  stop(.sw_error(paste0("the connection failed in the middle of the stream: ", why), sqlstate = sqlstate))
}

# (#816) Wait for the server with the timeout budget, then read one message.
# Only the time spent in the wait and the read counts. (PR #1105 review,
# MEDIUM-2) The deadline holds through the read of the message too: a pause
# in the middle of a row must reach the timeout, as a pause between rows
# does. The message comes back for the caller to handle. With rows > 0 a run
# of at most that many data rows that is received already is read and kept
# first (see .sw_take_rows()); then the result is the message that ended the
# run, or NULL.
.sw_stream_read_msg <- function(res, rows = 0L) {
  con <- res$con
  con$resend_at <- NULL
  if (is.null(res$budget)) {
    con$deadline <- NULL
    .sw_wait(con)
    return(suspendInterrupts(.sw_stream_take(res, rows)))
  }
  t0 <- Sys.time()
  con$deadline <- t0 + res$budget
  on.exit({
    res$budget <- max(0, res$budget - as.numeric(Sys.time() - t0, units = "secs"))
    con$deadline <- NULL
  })
  .sw_wait(con)
  suspendInterrupts(.sw_stream_take(res, rows))
}
.sw_stream_take <- function(res, rows) {
  con <- res$con; st <- res$st
  if (rows > 0L && !is.null(st$dbos) && !is.null(st$cols) && isTRUE(con$framing_ok)) {
    m <- .sw_take_rows(con, min(rows, .SW_BATCH_MAX_ROWS), function(b) .sw_stream_rows(res, b))
    if (!isFALSE(m)) return(m)
  }
  .sw_msg(con)
}
# The rows of a run, as .sw_stream_handle() handles each 'Y' message: rows
# of a second row set are an error, and the first decode error ends the rows.
.sw_stream_rows <- function(res, bodies) {
  if (res$first_done) {
    .sw_set_err(res$st, "the text returned more than one row set; use sw_query_multi()")
    return(invisible())
  }
  .sw_push_dbos(res$con, res$st, bodies, stop_at_err = TRUE)
}

# (#1069) One message of a streamed answer for .sw_cancel_gate(). keep =
# FALSE drops the rows (sw_cancel()); TRUE keeps them (a timeout).
.sw_stream_step <- function(res, keep) suspendInterrupts({
  m <- .sw_msg(res$con)
  if (is.null(m$body))
    stop(sprintf("unexpected message '%s' in a streamed result", m$type), call. = FALSE)
  if (keep || !(m$type %in% c("D", "Y"))) .sw_stream_handle(res, m$type, m$body)
  m$type
})

# (#816) Read messages until `want` rows are buffered, or the answer ends.
.sw_stream_fill <- function(res, want, until_cols = FALSE) {
  con <- res$con; st <- res$st
  while (!isTRUE(res$eof) && length(st$rows) < want && is.null(st$err) &&
         !(until_cols && !is.null(res$cols))) {
    if (isTRUE(con$closed) || !identical(con$stream, res))
      .sw_stream_fail(res, "the connection was closed before the end of the stream")
    why <- tryCatch({
      # (#816) At most the rows that this fetch asks for: a run never reads
      # more rows than want.
      m <- .sw_stream_read_msg(res, if (until_cols) 0L else want - length(st$rows))
      if (!is.null(m)) suspendInterrupts({
        if (is.null(m$body))
          stop(sprintf("unexpected message '%s' in a streamed result", m$type), call. = FALSE)
        .sw_stream_handle(res, m$type, m$body)
      })
      NULL
    }, interrupt = function(i) "interrupted",
       smartwire_timeout = function(e) sprintf("the timeout of %s s passed", format(res$timeout)),
       error = function(e) e)
    if (is.null(why)) next
    if (inherits(why, "error")) {
      if (!isTRUE(con$sock_closed) && !isTRUE(con$framing_ok)) con$busy <- TRUE
      .sw_stream_fail(res, conditionMessage(why))
    }
    if (identical(why, "interrupted")) {
      # (PR #836 review, as Julia) A Ctrl-C is an early end: read the rest
      # with NO cancel, under the drain limit, then signal the interrupt again.
      # (PR #1105 review, HIGH-1) A Ctrl-C in the middle of a message: the
      # position is lost, so .sw_stream_drain() cancels first.
      .sw_stream_drain(res, cancel = FALSE)
      res$state <- "failed"; res$st$rows <- list()
      res$why <- if (!is.null(res$drain_err)) res$drain_err
                 else "the fetch was interrupted"
      res$why_sqlstate <- if (is.null(res$drain_err)) NULL else "08006"
      # A lost position (res$lost_why) is cancelled and closed already: the
      # caller gets the interrupt that it asked for, and the next fetch
      # gets the error (res$why).
      if (!is.null(res$drain_err) && is.null(res$lost_why))
        stop(.sw_error(res$drain_err, sqlstate = "08006"))
      signalCondition(structure(class = c("interrupt", "condition"),
                                list(message = "interrupted", call = NULL)))
      invokeRestart("abort")
    }
    # (#1069) The timeout, but the rest of the answer is already received:
    # read it, send no cancel; the rows stand.
    g <- tryCatch(.sw_cancel_gate(con, function() .sw_stream_step(res, keep = TRUE)),
                  interrupt = function(i) FALSE, error = function(e) e)
    if (isTRUE(g)) next
    if (inherits(g, "error")) .sw_stream_fail(res, conditionMessage(g))
    # The timeout: cancel, drain, 57014.
    ok <- .sw_stream_drain(res, cancel = TRUE, gate = FALSE)
    res$state <- "failed"
    srv <- res$st$err
    res$why <- paste0("the statement was cancelled (", why, ")",
                      if (!is.null(srv)) paste0(": ", srv),
                      if (!is.null(res$late_cancel))
                        paste0("; the cancel came after the end of the answer, and the server ",
                               "rolled back the transaction (", res$late_cancel, ")"),
                      if (!ok) "; the answer did not end in step, the connection is closed")
    res$why_sqlstate <- "57014"
    stop(.sw_error(res$why, sqlstate = "57014"))
  }
  if (!is.null(st$err)) {
    # A server error (or a decode error) ends the stream. Read the rest
    # without a cancel (owner rule), then raise the FIRST error.
    if (!isTRUE(res$eof)) .sw_stream_drain(res, cancel = FALSE)
    res$state <- "failed"; res$why <- st$err; res$why_sqlstate <- st$err_sqlstate
    st$rows <- list()
    if (!is.null(res$drain_err))
      stop(.sw_error(paste0(st$err, " (then: ", res$drain_err, ")"), sqlstate = "08006"))
    stop(.sw_error(st$err, sqlstate = st$err_sqlstate, rule = st$err_rule))
  }
  invisible()
}

# (#816) One message of a streamed answer. Rows stay in st$rows until a
# fetch takes them. Rows of a second row set are a broken promise (the text
# could not be counted): they are dropped and the call fails.
.sw_stream_handle <- function(res, ch, body) {
  con <- res$con; st <- res$st
  if (ch %in% c("D", "Y") && res$first_done) {
    .sw_set_err(st, "the text returned more than one row set; use sw_query_multi()")
    return(invisible())
  }
  if (ch == "C") {
    keep <- st$rows
    st$rows <- list()
    .sw_handle(con, st, ch, body)
    st$rows <- keep
    res$first_done <- TRUE
    return(invisible())
  }
  if (ch == "Z") {
    keep <- st$rows
    st$rows <- list(); st$cols <- NULL     # no frame of the buffered rows
    .sw_handle(con, st, ch, body)
    st$rows <- keep
    res$eof <- TRUE
    if (identical(con$stream, res)) con$stream <- NULL
    return(invisible())
  }
  .sw_handle(con, st, ch, body)
  if (ch == "T") { res$cols <- st$cols; res$oids <- st$oids }
  invisible()
}

# (#816) Read the rest of the answer and drop it.
#   cancel = FALSE: the early end. No cancel request. Each message restarts
#     the no-data deadline (smartwire.drain_seconds). Silence for that time:
#     the driver closes the connection (the last resort) and warns.
#   cancel = TRUE: sw_cancel() or the timeout. The cancel request goes first,
#     then the drain runs as for sw_query() (#263): one deadline, a second
#     cancel request at half of it.
# A Ctrl-C does not cut the drain. TRUE when 'Z' was read.
.sw_stream_drain <- function(res, cancel, gate = TRUE) suspendInterrupts({
  con <- res$con; st <- res$st
  if (isTRUE(res$eof)) return(TRUE)
  if (isTRUE(con$closed) || isTRUE(con$sock_closed)) return(FALSE)
  res$late_cancel <- NULL
  if (cancel && gate) {
    # (#1069) No cancel when the rest of the answer is already received.
    g <- tryCatch(.sw_cancel_gate(con, function() .sw_stream_step(res, keep = FALSE)),
                  interrupt = function(i) FALSE, error = function(e) e)
    if (isTRUE(g)) { st$rows <- list(); return(TRUE) }
    if (inherits(g, "error") && (isTRUE(con$sock_closed) || isTRUE(con$framing_ok)))
      return(.sw_stream_drain_broken(res, g))
  }
  # (PR #1105 review, HIGH-1) The stream stopped in the middle of a message
  # (a Ctrl-C, a timeout or the cancel gate during a pause there). The rest
  # cannot be read as messages: row bytes would read as a message type. The
  # statement may still run, so the #188 order holds: cancel, drain to end
  # of file or the deadline without the framing, then close. Also for an
  # early end (cancel = FALSE): with the position lost, only a cancel ends
  # the statement before the close.
  if (!isTRUE(con$framing_ok)) {
    st$rows <- list()
    # (PR #1105 review) The cancel goes also for an early end here, so the
    # warning of a cancel inside a transaction applies, as below.
    if (isTRUE(con$in_tx))
      .sw_warn("the cancel request inside a transaction makes the server roll it back")
    .sw_lost_position_close(con)
    res$lost_why <- paste0("the stream stopped in the middle of a message; the driver ",
                           "cancelled the statement and closed the connection",
                           if (isTRUE(con$in_tx)) ", and the server rolls back the open transaction")
    con$broken <- res$lost_why
    # (PR #1105 review) The connection is closed: an error for the caller
    # (sw_clear_result(), sw_close() through con$close_err, an interrupted
    # fetch), never a clean end.
    res$drain_err <- res$lost_why
    con$in_tx <- FALSE; con$tx_failed <- FALSE
    if (identical(con$stream, res)) con$stream <- NULL
    return(FALSE)
  }
  if (cancel) {
    if (isTRUE(con$in_tx))
      .sw_warn("the cancel request inside a transaction makes the server roll it back")
    .sw_start_drain(con)
    .sw_cancel_hold(con)
    con$draining <- FALSE                # read whole messages; .sw_wait has the deadline
  } else {
    con$resend_at <- NULL; con$draining <- FALSE
  }
  st$rows <- list()
  res$draining <- TRUE
  on.exit({ con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
            res$draining <- FALSE }, add = TRUE)
  repeat {
    if (!cancel) con$deadline <- Sys.time() + .sw_early_drain_seconds(con)
    r <- tryCatch({
      .sw_wait(con)
      m <- .sw_msg(con)
      if (is.null(m$body)) stop(sprintf("unexpected message '%s' in a streamed result", m$type))
      if (!(m$type %in% c("D", "Y"))) .sw_stream_handle(res, m$type, m$body)
      if (isTRUE(res$eof)) TRUE else NA
    }, interrupt = function(i) NA,
       smartwire_timeout = function(e) "timeout",
       error = function(e) e)
    if (isTRUE(r)) {
      st$rows <- list()
      # (#1069) The cancel can have crossed the end of the answer.
      if (cancel) res$late_cancel <- .sw_late_cancel_wait(con, st)
      return(TRUE)
    }
    if (identical(r, "timeout")) {
      # The last resort: the server sent nothing for the whole deadline.
      # (#816, owner decision) This is an ERROR for the caller, not only a
      # warning: the statement may still run, and an open transaction is lost.
      msg <- paste0(if (cancel) "the server did not end the cancelled statement within "
                    else "the server sent nothing for ",
                    if (cancel) .sw_drain_seconds() else .sw_early_drain_seconds(con),
                    " s while the driver read the rest of a streamed result; the driver ",
                    "closed the connection. The server may still run the statement, and ",
                    "it rolls back an open transaction")
      .sw_sock_close(con)
      con$closed <- TRUE; con$busy <- FALSE
      con$broken <- msg
      res$drain_err <- msg
      con$in_tx <- FALSE; con$tx_failed <- FALSE
      if (identical(con$stream, res)) con$stream <- NULL
      return(FALSE)
    }
    if (inherits(r, "error")) return(.sw_stream_drain_broken(res, r))
  }
})

# The stream position is lost and the statement may still run: cancel, drain
# without the framing to end of file or the deadline, then close (#188).
.sw_lost_position_close <- function(con) {
  .sw_start_drain(con)
  .sw_cancel_hold(con)
  ok <- .sw_drain_hold(con)               # framing_ok is FALSE: the quiet drain
  .sw_sock_close(con)
  con$closed <- TRUE; con$busy <- FALSE
  con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
  ok
}

# (PR #836 review) A reset or a broken message in the drain is an error for
# the caller, never a clean clear. The stream position is lost, so the socket
# closes here (it cannot leak). FALSE.
.sw_stream_drain_broken <- function(res, r) {
  con <- res$con
  msg <- paste0("the connection failed while the driver read the rest of a streamed ",
                "result (", conditionMessage(r), "); the driver closed the connection. ",
                "The server may still run the statement, and it rolls back an open transaction")
  .sw_sock_close(con)
  con$closed <- TRUE; con$busy <- FALSE
  con$broken <- msg
  res$drain_err <- msg
  con$in_tx <- FALSE; con$tx_failed <- FALSE
  if (identical(con$stream, res)) con$stream <- NULL
  FALSE
}

# (#488) The driver sets DateStyle ISO at connect and parses ISO date text
# only. After a SQL SET DATESTYLE the server sends dates in another form, and
# the reads go wrong. So the user entry points refuse the statement before
# the send. When the text cannot be split, any SET DATESTYLE text counts: the
# check can only refuse too much, never too little.
.SW_DATESTYLE_RE <- "^SET\\s+((SESSION|LOCAL)\\s+)?DATESTYLE\\b"
.sw_sets_datestyle <- function(sql) {
  if (!is.character(sql) || length(sql) != 1L || is.na(sql)) return(FALSE)
  k <- .sw_statement_keywords(sql, starts = TRUE)
  if (is.null(k))
    return(grepl("\\bSET\\s+((SESSION|LOCAL)\\s+)?DATESTYLE\\b", sql, ignore.case = TRUE, perl = TRUE))
  any(grepl(.SW_DATESTYLE_RE, k, ignore.case = TRUE, perl = TRUE))
}
.sw_refuse_datestyle <- function(sql)
  if (.sw_sets_datestyle(sql))
    stop(.sw_error(paste("SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP",
                         "text in the ISO style only, and another DateStyle makes it",
                         "decode dates wrongly (#488); format a date in SQL with",
                         "TO_CHAR. Nothing was sent.")))

# Every error of sw_query()/sw_query_multi() has this class. results = the
# results of the statements before the failure; sqlstate = the SQLSTATE where
# the driver knows one (25P02, 40000), else NULL.
# (#817) rule = the rule_order of the error-rules.json row that gave the
# SQLSTATE of a server error, else NULL.
.sw_error <- function(message, results = list(), sqlstate = NULL, rule = NULL)
  structure(class = c("smartwire_error", "error", "condition"),
            list(message = message, call = NULL, results = results,
                 sqlstate = sqlstate, rule = rule))

# (#817) The SQLSTATE of a server error. NPS sends no SQLSTATE: its error
# frame is only the text "ERROR:  ...". The rows below map the text to a code.
# The text is a byte copy of the sync Python driver's error-rules.json (#337),
# so both drivers give the same code; test/sqlstate_817_test.R fails when the
# two copies differ. It lives in this file because the driver ships as this
# one file. The first active row in rule_order whose "match" is a
# case-insensitive substring of the text wins. No match gives no code: the
# driver never guesses one. A caller can add a row at run time to
# .SW$error_rules (the parsed table).
.SW_ERROR_RULES_JSON <- r"---[{
  "about": "Issue #337. NPS sends no SQLSTATE in its error frame (live, NPS 7.2 and 11.2, 2026-12-09): the frame is only the text 'ERROR:  ...'. These rows map the server text to a SQLSTATE and a PEP 249 class. First active match in rule_order wins; the exception records the rule. 'match' is a case-insensitive substring of the server text. A text that matches no row raises ProgrammingError with sqlstate None.",
  "rules": [
    {"rule_order": 10, "is_active": true, "match": "field cannot contain null values", "sqlstate": "23502", "class": "IntegrityError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 20, "is_active": true, "match": "cannot insert a duplicate key", "sqlstate": "23505", "class": "IntegrityError", "source": "PostgreSQL text; not live-proven on NPS (NPS does not enforce unique keys)"},
    {"rule_order": 30, "is_active": true, "match": "divide by 0", "sqlstate": "22012", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 40, "is_active": true, "match": "too large for column", "sqlstate": "22001", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 50, "is_active": true, "match": "out of range", "sqlstate": "22003", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 60, "is_active": true, "match": "pg_atoi: error in", "sqlstate": "22P02", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 70, "is_active": true, "match": "external representation", "sqlstate": "22007", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 55, "is_active": true, "match": "numeric overflow", "sqlstate": "22003", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 65, "is_active": true, "match": "input format", "sqlstate": "22P02", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 75, "is_active": true, "match": "invalid date.", "sqlstate": "22007", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 76, "is_active": true, "match": "can't take sqrt of a negative number", "sqlstate": "2201F", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 77, "is_active": true, "match": "can't take log of zero", "sqlstate": "2201E", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 56, "is_active": true, "match": "bit arithmetic", "sqlstate": "22003", "class": "DataError", "note": "'overflow in 8/16/32/64 bit arithmetic' of BYTEINT, SMALLINT, INTEGER and BIGINT", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 57, "is_active": true, "match": "precision range error", "sqlstate": "22003", "class": "DataError", "note": "'40: Precision range error' of a NUMERIC cast", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 78, "is_active": true, "match": "can't take log of a negative number", "sqlstate": "2201E", "class": "DataError", "note": "ln() and log() of a negative number", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 79, "is_active": true, "match": "result is a nan", "sqlstate": "22000", "class": "DataError", "note": "'0 : Float8 result is a NaN', INSERT of 'nan' into FLOAT8; no closer SQLSTATE exists", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 80, "is_active": true, "match": "password authentication failed", "sqlstate": "28P01", "class": "OperationalError", "source": "live run of issue #337 on NPS 7.2 and 11.2"},
    {"rule_order": 90, "is_active": true, "match": "relation does not exist", "sqlstate": "42P01", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 100, "is_active": true, "match": "already exists", "sqlstate": "42P07", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 110, "is_active": true, "match": "expecting a keyword", "sqlstate": "42601", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 120, "is_active": true, "match": "query was cancelled", "sqlstate": "57014", "class": "OperationalError", "source": "issue #448, live cancel on NPS 11.2, 2026-12-08; 57014 is query_canceled, as in the Rust and Go drivers"}
  ]
}
]---"

# A minimal JSON reader: the driver uses base R only (no jsonlite). It reads
# objects, arrays, strings (with the standard escapes), numbers, true, false
# and null. A broken table stops the driver: an empty table would silently
# give every error no code.
.sw_json <- function(txt) {
  ch <- strsplit(txt, "")[[1]]; n <- length(ch); i <- 1L
  ws <- function() while (i <= n && ch[i] %in% c(" ", "\t", "\n", "\r")) i <<- i + 1L
  bad <- function(what) stop("error-rules.json: ", what, " at character ", i, call. = FALSE)
  # The character at i; the end of the text is a parse error, never NA.
  cur <- function() { if (i > n) bad("unexpected end"); ch[i] }
  val <- function() {
    ws(); if (i > n) bad("unexpected end")
    c1 <- ch[i]
    if (c1 == "{") {
      i <<- i + 1L; out <- list(); ws()
      if (cur() == "}") { i <<- i + 1L; return(out) }
      repeat {
        ws(); k <- val(); ws(); if (cur() != ":") bad("':' expected"); i <<- i + 1L
        out[[k]] <- val(); ws()
        if (cur() == ",") { i <<- i + 1L; next }
        if (cur() == "}") { i <<- i + 1L; return(out) }
        bad("',' or '}' expected")
      }
    } else if (c1 == "[") {
      i <<- i + 1L; out <- list(); ws()
      if (cur() == "]") { i <<- i + 1L; return(out) }
      repeat {
        out[[length(out) + 1L]] <- val(); ws()
        if (cur() == ",") { i <<- i + 1L; next }
        if (cur() == "]") { i <<- i + 1L; return(out) }
        bad("',' or ']' expected")
      }
    } else if (c1 == "\"") {
      i <<- i + 1L; buf <- character(0)
      repeat {
        if (i > n) bad("open string")
        c2 <- ch[i]; i <<- i + 1L
        if (c2 == "\"") break
        if (c2 == "\\") {
          e <- cur(); i <<- i + 1L
          c2 <- switch(e, n = "\n", t = "\t", r = "\r", b = "\b", f = "\f",
                       u = { h <- paste(ch[i:(i + 3L)], collapse = ""); i <<- i + 4L
                             intToUtf8(strtoi(h, 16L)) }, e)
        }
        buf[length(buf) + 1L] <- c2
      }
      paste(buf, collapse = "")
    } else if (startsWith(paste(ch[i:min(n, i + 3L)], collapse = ""), "true")) { i <<- i + 4L; TRUE }
    else if (startsWith(paste(ch[i:min(n, i + 4L)], collapse = ""), "false")) { i <<- i + 5L; FALSE }
    else if (startsWith(paste(ch[i:min(n, i + 3L)], collapse = ""), "null")) { i <<- i + 4L; NULL }
    else {
      j <- i
      while (i <= n && ch[i] %in% c(0:9, "-", "+", ".", "e", "E")) i <<- i + 1L
      if (i == j) bad("value expected")
      as.numeric(paste(ch[j:(i - 1L)], collapse = ""))
    }
  }
  v <- val(); ws(); if (i <= n) bad("text after the end")
  v
}

# The active rules in rule_order (parsed once, kept in .SW$error_rules).
.sw_error_rules <- function() {
  if (is.null(.SW$error_rules)) {
    rows <- .sw_json(.SW_ERROR_RULES_JSON)$rules
    if (!length(rows)) stop("error-rules.json: no rules", call. = FALSE)
    for (r in rows)
      if (!is.character(r$match) || !nzchar(r$match) || !is.character(r$sqlstate) ||
          !grepl("^[0-9A-Z]{5}$", r$sqlstate) || !is.logical(r$is_active) ||
          !is.numeric(r$rule_order))
        stop("error-rules.json: a broken rule row", call. = FALSE)
    rows <- Filter(function(r) isTRUE(r$is_active), rows)
    .SW$error_rules <- rows[order(vapply(rows, function(r) r$rule_order, 0))]
  }
  .SW$error_rules
}

# list(sqlstate, rule) of the first rule that matches a server text, or NULL.
.sw_sqlstate_for <- function(text) {
  low <- tolower(text)
  for (r in .sw_error_rules())
    if (grepl(tolower(r$match), low, fixed = TRUE))
      return(list(sqlstate = r$sqlstate, rule = r$rule_order))
  NULL
}

# One statement's rows as the data.frame that sw_query() returns.
.sw_frame <- function(cols, oids, rows) {
  # (perf) The compiled code builds the columns: the same data frame as the
  # R code below (test/decode_batch_test.R), without a character matrix of
  # every row first.
  if (length(cols) && length(rows) && .sw_compiled_decode()) {
    cl <- .Call("sw_r_rows_frame", rows, length(cols), PACKAGE = "smartwire")
    if (!is.null(cl)) {
      df <- structure(cl, names = cols, row.names = .set_row_names(length(rows)),
                      class = "data.frame")
      attr(df, "oids") <- oids
      return(df)
    }
  }
  df <- as.data.frame(do.call(rbind, c(rows, list(rep(NA_character_, length(cols)))))[
          seq_len(length(rows)), , drop = FALSE], stringsAsFactors = FALSE)
  names(df) <- cols
  attr(df, "oids") <- oids
  df
}

# (PR #261 review) Every error that leaves a query call has the class
# "smartwire_error", also an I/O or protocol error from a helper, so one
# handler catches them all. Such an error carries no results: after it, no
# result of the call is trustworthy.
# (#862) A failed unload removes the file that it created (see
# .ext_remove_failed_unload()); the original error stays the error.
.sw_run <- function(con, sql) {
  # A nested call (the ROLLBACK that a failed COMMIT sends) keeps the record
  # of the outer call.
  outer <- con$unload_created
  con$unload_created <- NULL
  r <- tryCatch(.sw_run_core(con, sql), error = function(e) {
    note <- .ext_remove_failed_unload(con)
    if (!inherits(e, "smartwire_error")) e <- .sw_error(conditionMessage(e))
    if (!is.null(note)) e$message <- paste0(e$message, " (warning: ", note, ")")
    stop(e)
  })
  con$unload_created <- outer
  r
}

# (#862) After a failed unload, remove the file that the statement created by
# an exclusive open, so that a retry is not refused by the #656 rule and no
# partial file looks like a good result. The driver removes it only when the
# name still points at that file: no symbolic link, a regular file, the same
# mode, an mtime not before the create, and exactly the bytes the driver
# wrote. LIMIT: base R has no fstat() and file.info() shows no inode, so a
# file swapped in under the name with the same size, mode and a later mtime
# cannot be told apart. NULL when all is done; else a note for the error text.
# Log, bad and stats files are never recorded here, so never removed.
.ext_remove_failed_unload <- function(con) {
  rec <- con$unload_created
  con$unload_created <- NULL
  if (is.null(rec)) return(NULL)
  p <- rec$path
  lnk <- suppressWarnings(Sys.readlink(p))
  now <- .ext_info(p)
  same <- !is.null(now) && !is.null(rec$info0) && !(!is.na(lnk) && nzchar(lnk)) &&
    .ext_is_regular(p) && (isTRUE(now$size == rec$bytes) || (isTRUE(rec$partial) && isTRUE(now$size <= rec$bytes))) &&
    isTRUE(now$mode == rec$info0$mode) && isTRUE(now$mtime >= rec$info0$mtime)
  if (!same) {
    if (is.null(now) && !(!is.na(lnk) && nzchar(lnk))) return(NULL)   # already gone
    return(paste0("the driver did not remove the partial unload file '", p,
                  "': the name no longer points at the file that it created"))
  }
  ok <- tryCatch(file.remove(p), warning = function(w) FALSE, error = function(e) FALSE)
  if (!isTRUE(ok))
    return(paste0("the driver could not remove the partial unload file '", p, "'"))
  NULL
}

.sw_run_core <- function(con, sql) {
  # (#29) (#263) A closed connection says why it broke, when it broke.
  if (isTRUE(con$closed))
    stop(.sw_error(paste0("connection is closed",
                          if (!is.null(con$broken)) paste0(": ", con$broken))))
  .sw_refuse_busy(con)                   # (#816) an open streamed result
  # (#237) NPS answers an empty or blank text with EmptyQueryResponse. That is
  # never what the caller meant (an empty variable, a bad split), so refuse it
  # here and send nothing.
  if (!is.character(sql) || length(sql) != 1L || is.na(sql))
    stop(.sw_error("sql must be one character string (not NA)"))
  if (.sw_blank(sql))
    stop(.sw_error("empty SQL statement: nothing was sent to the server"))
  .sw_late_cancel_check(con, sql)        # (#1069) a late 'E' of an earlier cancel
  # (#237) In a failed transaction NPS ignores every statement and still
  # answers with a tag ("*ABORT STATE*"), and it answers COMMIT with "COMMIT"
  # while it rolls back. So refuse the statement here and send nothing, and
  # make COMMIT a ROLLBACK that reports a failure: nothing may read as committed.
  if (isTRUE(con$tx_failed) && !.sw_first_keyword_is(sql, "ROLLBACK")) {
    if (.sw_first_keyword_is(sql, "COMMIT")) {
      rb <- tryCatch({ sw_query(con, "ROLLBACK"); NULL },
                     error = function(e) conditionMessage(e))
      if (!is.null(rb))
        stop(.sw_error(paste0("COMMIT refused: the transaction failed, and the ",
                              "ROLLBACK sent in its place failed too: ", rb),
                       sqlstate = "40000"))
      stop(.sw_error(paste("the transaction was rolled back, not committed: a",
                           "statement in it failed (SQLSTATE 40000)"),
                     sqlstate = "40000"))
    }
    stop(.sw_error(.SW_ABORTED_MSG, sqlstate = "25P02"))
  }
  # The state of the answer. It lives in an environment, so that the read can
  # go on after an interrupt or a timeout (#263).
  st <- new.env(parent = emptyenv())
  st$sql <- sql
  st$cols <- NULL; st$oids <- NULL; st$rows <- list(); st$dbos <- NULL
  st$results <- list()
  st$err <- NULL                         # (#237) the FIRST statement error of this call
  st$err_sqlstate <- NULL                # its SQLSTATE, when the driver knows it
  st$unload_fh <- NULL
  st$cancelled <- NULL                   # (#263) why the driver sent a cancel request
  # (#255) The statements of the text, and how many of them the server has
  # answered with a tag: the next tag answers statement n_done + 1.
  st$kws <- .sw_statement_keywords(sql)
  st$n_done <- 0L
  st$commit_ignored <- NULL              # (#282) a "COMMIT ignored" notice of this statement
  con$update_count <- -1L
  con$notices <- character(0)            # (#988) the notices of this call only
  on.exit(if (!is.null(st$unload_fh)) try(close(st$unload_fh), silent = TRUE), add = TRUE)
  # (#237) Until 'Z' is read, the stream position is unknown. When the send or
  # the read stops early (an I/O error, a protocol error), the next call would
  # read the rest of this answer as its own result. So mark the connection
  # closed: every later call then fails at once. busy is set BEFORE the send,
  # because a send that stops halfway is the same case. The socket stays open
  # here: NPS 7.2 restarts when a client closes it during a query. sw_close()
  # and the finalizer cancel and drain a busy connection before they close it.
  con$busy <- TRUE; con$framing_ok <- FALSE
  # (#292) No reason of an earlier call may reach this one.
  con$ext_load_err <- NULL; con$ext_refused <- NULL
  on.exit(if (isTRUE(con$busy)) {
    con$closed <- TRUE
    if (is.null(con$broken))
      con$broken <- "a call stopped before the end of its answer (interrupt or error)"
  }, add = TRUE)
  con$deadline <- if (is.null(con$query_timeout)) NULL else Sys.time() + con$query_timeout
  on.exit({ con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE }, add = TRUE)
  # ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message
  tryCatch({
    .sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
               .sw_utf8_bytes(sql), as.raw(0)))
    .sw_fl(con)
  }, error = function(e) .sw_lost(con, st, e))
  con$framing_ok <- TRUE

  # (#263) Read the answer. An interrupt (Ctrl-C) or the query_timeout stops
  # the read only between two messages, so the stream stays in step. The
  # statement may still run on the server: send the cancel request, then go
  # on with the read to 'Z' within smartwire.drain_seconds. A second stop, or
  # a stop in the external-table channel (where the position is lost), ends
  # with the cancelled connection closed.
  # (PR #297 review) The loop runs with interrupts held back in R code; an
  # interrupt arrives only in a wait (socketSelect, readBin), where the
  # tryCatch() below catches it.
  suspendInterrupts(repeat {
    why <- tryCatch({
      complete <- FALSE
      if (!is.null(st$cancelled) && !isTRUE(st$cancel_sent)) {
        # (#1069) No cancel for an answer that is already received: read
        # it first. The 'Z' came: the statement ended, its result stands.
        # (No return() here: it would leave .sw_run_core() with this text
        # as the result of the call.)
        if (!isTRUE(st$gated)) {
          st$gated <- TRUE
          complete <- .sw_cancel_gate(con, function() .sw_answer_step(con, st))
        }
        if (!complete) {
          st$cancel_sent <- TRUE
          .sw_start_drain(con)
          .sw_cancel(con)                # cut by an interrupt: the resend covers it
        }
      }
      # (PR #1105 review, MEDIUM-3) The gate stopped in the middle of a
      # message: the position is lost. The branch below drains without the
      # framing and closes; the reason stays the first stop (st$cancelled).
      if (complete) "complete"
      else if (!isTRUE(con$framing_ok)) "the position in the answer was lost"
      else { .sw_answer(con, st); NULL }
    }, interrupt = function(i) "interrupted",
       smartwire_timeout = function(e)
         if (isTRUE(st$cancel_sent)) "the drain deadline passed"
         else if (!is.null(con$ext_load_err)) .SW_EXT_GUARD
         else sprintf("the query_timeout of %s s passed", format(con$query_timeout)),
       error = function(e) e)
    if (is.null(why)) break
    if (identical(why, "complete")) { st$cancelled <- NULL; break }
    # An interrupt after 'Z': the answer is complete, so report it below.
    if (identical(why, "interrupted") && !isTRUE(con$busy)) break
    if (inherits(why, "error")) {
      # (#255) The answer broke (end of file, a short read, a protocol
      # error). Stop with what is known of each statement.
      r <- .sw_lost(con, st, why)
      if (!is.null(r)) return(r)
    }
    # (PR #297 review) After the first stop, a further Ctrl-C does not cut
    # the drain: go on to 'Z' or the deadline.
    if (identical(why, "interrupted") && isTRUE(st$cancel_sent) && isTRUE(con$framing_ok))
      next
    if (identical(why, .SW_EXT_GUARD)) {
      # (#292) The server did not end a failed load within the drain
      # deadline; the first cancel went at half of it. Cancel again, then
      # close (the #188 order: cancel before close).
      st$cancel_sent <- TRUE
      .sw_cancel_hold(con)
      .sw_sock_close(con)
      con$closed <- TRUE; con$busy <- FALSE
      con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
      .sw_lost(con, st, simpleError(paste0(
        "the server did not end the statement within ", .sw_drain_seconds(),
        " s after the failed load and two cancel requests; the connection is closed")),
        "57014")
    }
    if (isTRUE(st$cancel_sent) || !isTRUE(con$framing_ok)) {
      # The drain reached its deadline (the cancel went twice), or the stream
      # position is lost (a stop in the external-table channel or in the
      # middle of a message): cancel if not done, drain to end of file or
      # the deadline, then close.
      if (!isTRUE(st$cancel_sent)) {
        st$cancel_sent <- TRUE
        .sw_start_drain(con)
        .sw_cancel_hold(con)
      }
      .sw_drain_hold(con)
      .sw_sock_close(con)
      con$closed <- TRUE; con$busy <- FALSE
      con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
      .sw_lost(con, st, simpleError(paste0(
        "the statement was cancelled (", if (is.null(st$cancelled)) why else st$cancelled,
        "), and its answer did not end in step; the connection is closed")), "57014")
    }
    st$cancelled <- why
  })
  con$deadline <- NULL; con$resend_at <- NULL; con$draining <- FALSE
  # (#1069) A cancel that crossed the end of the answer inside a transaction:
  # read the late 'E' (at most 0.5 s), so the next statement cannot take it.
  if (isTRUE(st$cancel_sent)) st$late <- .sw_late_cancel_wait(con, st)

  # (#292) A failed local-file load: the local reason first, then the text
  # that the server answered ('E', usually "Transaction rolled back by client").
  if (!is.null(con$ext_load_err)) {
    local_err <- con$ext_load_err
    con$ext_load_err <- NULL; con$ext_refused <- NULL   # the log-file refusal is secondary
    # The server rolled the statement back; inside BEGIN the transaction is
    # now failed even when no 'E' came, so a later COMMIT gets 25P02/40000.
    if (isTRUE(con$in_tx)) con$tx_failed <- TRUE
    stop(.sw_error(paste0("external table load failed: ", local_err,
                          if (!is.null(st$err)) paste0(" (server: ", st$err, ")")),
                   st$results, st$err_sqlstate))
  }
  # 'Z' was read: the connection is in step again.
  # GH #5: a recorded containment refusal can now be surfaced.
  if (!is.null(con$ext_refused)) {
    why <- con$ext_refused
    con$ext_refused <- NULL
    stop(.sw_error(why, st$results))
  }
  if (!is.null(st$late))
    stop(.sw_error(paste0("the statement was cancelled (", st$cancelled, ") after the end ",
                          "of its answer, and the server rolled back the transaction (",
                          st$late, ")"), st$results, "57014"))
  err <- st$err
  # (#237) The server failed the COMMIT itself while the transaction is
  # open by our tags. NPS (like PostgreSQL) ends the transaction there;
  # send ROLLBACK, so client and server agree that it is over.
  if (!is.null(err) && isTRUE(con$in_tx) && .sw_first_keyword_is(sql, "COMMIT")) {
    con$tx_failed <- FALSE          # let the ROLLBACK through
    rb <- tryCatch({ sw_query(con, "ROLLBACK"); NULL },
                   error = function(e) conditionMessage(e))
    err <- paste0(err, "; the transaction is rolled back",
                  if (!is.null(rb)) paste0(" (the ROLLBACK failed: ", rb, ")"))
    con$in_tx <- FALSE; con$tx_failed <- FALSE
  }
  if (!is.null(st$cancelled)) {
    # (#263) The cancelled statement failed: report the cancel. A statement
    # that ended before the cancel took effect succeeded: its result stands.
    if (!is.null(err))
      stop(.sw_error(paste0("the statement was cancelled (", st$cancelled, "): ", err),
                     st$results, if (is.null(st$err_sqlstate)) "57014" else st$err_sqlstate))
    warning("smartwire: the statement ended before the cancel (", st$cancelled,
            ") took effect; its result stands", call. = FALSE)
  }
  if (!is.null(err)) stop(.sw_error(.sw_batch_note(err, con, st$results),
                                    st$results, st$err_sqlstate, st$err_rule))
  st$results
}

# (#716) When statement k of a text fails after statements 1..k-1 ran, the
# message must name k and say if the earlier statements are committed. The
# caller reads the message, not the `results` field, and "ERROR: value too
# large" alone hides that rows are already in the table (autocommit) or are
# still open in a transaction. A failure of the first statement keeps its
# message: nothing ran before it.
.sw_batch_note <- function(err, con, results) {
  n <- length(results)
  if (n == 0L) return(err)
  rows <- sum(vapply(results, function(r)
    if (is.numeric(r$update_count) && r$update_count > 0) r$update_count else 0, 0))
  state <- if (!isTRUE(con$in_tx)) "committed"
           else if (isTRUE(con$tx_failed)) "not committed, the transaction is aborted: send ROLLBACK"
           else "not committed, the transaction is open"
  paste0(err, "; statement ", n + 1L, " failed; statement",
         if (n > 1L) paste0("s 1-", n) else " 1", " ran (", rows, " row",
         if (rows != 1) "s", ") and ", if (n > 1L) "are " else "is ", state)
}

# (#255) The first keyword of the statement that the next tag answers, or NA
# when the text cannot be counted (see .sw_statement_keywords()).
.sw_cur_kw <- function(st) {
  i <- st$n_done + 1L
  if (is.null(st$kws) || i > length(st$kws)) NA_character_ else st$kws[i]
}

# (#282) The error text of a COMMIT that the server ignored.
.sw_commit_ignored_msg <- function(notice)
  paste0("the transaction was rolled back, not committed: the server answered ",
         "COMMIT with the notice: ", notice, " (SQLSTATE 40000)")

# The bytes of a server text up to its first NUL.
.sw_cut_nul <- function(body) {
  z <- which(body == 0)
  if (length(z)) body[seq_len(z[1] - 1L)] else body
}

# Keep the FIRST error of the call (#237).
.sw_set_err <- function(st, msg, sqlstate = NULL) {
  if (is.null(st$err)) { st$err <- msg; st$err_sqlstate <- sqlstate }
}

# (#255) The link failed (or the cancelled answer did not end) before 'Z'.
# The connection is unusable: the error says what is known.
#   - a 40000 found before the failure stays the error;
#   - a COMMIT of the text has no tag yet: the server may have committed or
#     not: "commit outcome unknown", 08007. Nothing more is sent: the link
#     is dead;
#   - every statement has its tag (only 'Z' is missing): the work is done,
#     COMMIT included. Returns the results, with a warning;
#   - else a link error (08006, or the given sqlstate) with the results of
#     the statements before it.
.sw_lost <- function(con, st, e, sqlstate = "08006") {
  con$closed <- TRUE
  lost <- conditionMessage(e)
  # (#292) A failed load started this loss: keep its local reason.
  if (!is.null(con$ext_load_err)) {
    lost <- paste0("external table load failed: ", con$ext_load_err, "; ", lost)
    con$ext_load_err <- NULL
  }
  if (is.null(con$broken)) con$broken <- lost
  if (identical(st$err_sqlstate, "40000"))
    stop(.sw_error(paste0(st$err, " (then the connection failed: ", lost, ")"),
                   st$results, "40000"))
  # (#282) The server said that it ignored this COMMIT, then the link failed
  # before the tag: the server rolled back.
  if (is.null(st$err) && !is.null(st$commit_ignored) && identical(.sw_cur_kw(st), "COMMIT"))
    stop(.sw_error(paste0(.sw_commit_ignored_msg(st$commit_ignored),
                          " (then the connection failed: ", lost, ")"),
                   st$results, "40000"))
  pending <- if (is.null(st$kws) || st$n_done >= length(st$kws)) character(0)
             else st$kws[(st$n_done + 1L):length(st$kws)]
  if (is.null(st$err) && "COMMIT" %in% pending)
    stop(.sw_error(paste0("commit outcome unknown: the connection failed before the ",
                          "answer to COMMIT arrived (", lost, "); the server may have ",
                          "committed or rolled back (SQLSTATE 08007)"),
                   st$results, "08007"))
  # (PR #297 review) A transaction that is still open when the link fails is
  # rolled back by the server ("commit; begin; insert" has all its tags):
  # never success then.
  if (is.null(st$err) && isTRUE(con$in_tx)) {
    con$in_tx <- FALSE; con$tx_failed <- FALSE
    stop(.sw_error(paste0("the connection failed (", lost, "); the open transaction ",
                          "was rolled back by the server", if (isTRUE(st$committed))
                            "; the COMMIT before it is committed" else ""),
                   st$results, "08006"))
  }
  if (is.null(st$err) && !is.null(st$kws) && length(st$kws) >= 1L &&
      st$n_done >= length(st$kws)) {
    warning("smartwire: every statement completed",
            if (isTRUE(st$committed)) " (a COMMIT is committed)" else "",
            ", then the connection failed before ReadyForQuery: ", lost, call. = FALSE)
    return(st$results)
  }
  stop(.sw_error(if (is.null(st$err)) lost else paste0(st$err, " (then the connection failed: ", lost, ")"),
                 st$results, if (is.null(st$err)) sqlstate else st$err_sqlstate))
}

# (#263) Read the messages of an answer to 'Z'. Each standard message is read
# whole and handled while interrupts are held back, so an interrupt arrives
# only in .sw_wait(), between two messages. The external-table channel has
# its own framing: an interrupt there loses the stream position
# (con$framing_ok is FALSE until the handler is done).
.sw_answer <- function(con, st) {
  repeat {
    .sw_wait(con)
    # A run of data rows that is already received goes in one batch; the
    # next message that is not such a row comes back (or FALSE: none read).
    m <- .sw_answer_rows(con, st)
    if (is.null(m)) next
    if (.sw_answer_step(con, st, if (isFALSE(m)) NULL else m) == "Z") return(invisible())
  }
}

# One message of the answer, the external-table channel included. Gives the
# message type. m is a message that the caller read already (see
# .sw_take_rows()). (#1069) .sw_cancel_gate() reads with it too.
.sw_answer_step <- function(con, st, m = NULL) {
    ch <- suspendInterrupts({
      if (is.null(m)) m <- .sw_msg(con)
      if (!is.null(m$body)) .sw_handle(con, st, m$type, m$body)
      m$type
    })
    if (ch %in% c("u", "U", "l", "x", "e")) {
      if (ch == "u") {
        st$unload_fh <- .ext_unload_init(con)
      } else if (ch == "U") {
        if (is.null(st$unload_fh)) stop("'U' before 'u'")
        fh <- st$unload_fh
        st$unload_fh <- NULL
        .ext_unload_data(con, fh)
      } else if (ch == "l") {
        .ext_load_file(con)
      } else if (ch == "x") {
        .sw_read(con, 4)
        # (#292) After our EXTAB_ERROR frame the server sends 'x' as part of
        # its normal answer; only an 'x' that we did not provoke is an abort.
        if (is.null(con$ext_load_err))
          stop("external table: cancelled by server (parser abort)")
      } else {
        .ext_receive_log(con)
      }
      con$framing_ok <- TRUE
    }
    ch
}

# ---- batched rows ------------------------------------------------------------
# A fetch reads most of its bytes as dbos data rows ('Y'). To read and decode
# them one message at a time in R cost about 380 us a row (200,000 rows of 10
# columns on NPS 11.2: 76 s). So the driver takes a run of 'Y' messages
# together, and the compiled decoder (src/decode.c) decodes the run in one
# call. The rules stay those of one message at a time:
# - The run holds only WHOLE messages, so the driver is at a message
#   boundary after it (con$framing_ok stays TRUE), and con$rx counts them.
# - The compiled transport takes only the messages that are received
#   already (sw_r_io_take() never waits); the base R socket reads the next
#   message only while socketSelect() says that bytes are there. So the
#   wait (.sw_wait(): con$deadline, the cancel resend, Ctrl-C) runs between
#   two runs, and a run is at most .SW_BATCH_MAX_BYTES bytes.
# - A message of another type ends the run; it is handled after the rows,
#   in stream order, by the code that handles one message.
# - The rows of a run go to st$rows in order, also when a read in the
#   middle of the run stops (an interrupt or an error).
# - The compiled decoder gives the values of .dbos_decode() (the reference,
#   test/decode_batch_test.R). A row that it cannot decode exactly (an error,
#   a malformed row) goes to .dbos_decode() through .sw_decode_guard(), so
#   an error has the same text, column and SQLSTATE as before.
# options(smartwire.compiled_decode = FALSE) turns the compiled decoder off.
.SW_BATCH_MAX_BYTES <- 262144L
.SW_BATCH_MAX_ROWS <- 8192L

.sw_compiled_decode <- function()
  isTRUE(getOption("smartwire.compiled_decode", TRUE)) &&
    is.loaded("sw_r_dbos_rows", PACKAGE = "smartwire")

# Append the rows of a run (a list of row vectors) to the rows of the statement.
.sw_push_rows <- function(st, new) {
  k <- length(new)
  if (!k) return(invisible())
  rows <- st$rows
  st$rows <- NULL
  n <- length(rows)
  rows[(n + 1L):(n + k)] <- new
  st$rows <- rows
  invisible()
}

# Decode the bodies of a run of 'Y' messages (a list of raw vectors) and
# keep the rows, as .sw_handle() does for each message. stop_at_err: stop at
# the first decode error and drop the rest of the run (a streamed result
# reads no more rows after an error; its drain drops them).
.sw_push_dbos <- function(con, st, bodies, stop_at_err = FALSE) {
  n <- length(bodies)
  d <- st$dbos; ncol <- length(st$cols)
  native <- .sw_compiled_decode()
  i <- 1L
  while (i <= n) {
    if (native) {
      # (PR #1129 review, MEDIUM-2) An internal fault of the compiled decoder
      # (an R error from C, an allocation failure) comes before it gives any
      # row of this call. The bytes of the run have left the read buffer, so
      # the R decoder decodes the rest of the run from row i: no row is lost
      # and no row is doubled. An interrupt is no error and still stops here.
      r <- tryCatch(.Call("sw_r_dbos_rows", d, bodies, i, ncol, con$char_enc, con$json_enc,
                          PACKAGE = "smartwire"),
                    error = function(e) {
                      warning("smartwire: the compiled row decoder failed (",
                              conditionMessage(e), "); the R decoder decodes the rest of these rows",
                              call. = FALSE)
                      NULL
                    })
      if (is.null(r)) { native <- FALSE; next }
      .sw_push_rows(st, r$rows)
      if (is.na(r$stop)) break
      i <- r$stop
    }
    row <- .sw_decode_guard(st, .dbos_decode(d, bodies[[i]], ncol, con$char_enc, st$cols,
                                             con$json_enc))
    if (!is.null(row)) .sw_push_row(st, row)
    else if (stop_at_err) break
    i <- i + 1L
  }
  invisible()
}

# Take a run of at most max_rows 'Y' messages and give their bodies to
# on_rows(). The result: FALSE when no message was read (the next message is
# no whole 'Y' message that is received already: the caller reads it with
# .sw_msg()); NULL when rows were taken and nothing else; or the message of
# another type that ended the run (base R socket only: it has no peek), for
# the caller to handle after the rows.
.sw_take_rows <- function(con, max_rows, on_rows) {
  if (!is.null(con$nio)) {
    b <- .Call("sw_r_io_take", con$nio, max_rows, .SW_BATCH_MAX_BYTES, PACKAGE = "smartwire")
    if (is.null(b)) return(FALSE)
    con$rx <- if (is.null(con$rx)) b$bytes else con$rx + b$bytes
    on_rows(b$bodies)
    return(NULL)
  }
  bodies <- vector("list", min(max_rows, 1024L)); n <- 0L; bytes <- 0
  # The rows read before a stop in the middle of the run (an interrupt in a
  # read, an error) are kept, as one message at a time keeps them.
  on.exit(if (n > 0L) on_rows(bodies[seq_len(n)]))
  # A 'Y' message goes through .sw_msg_y(), the same reads as .sw_msg() with
  # less R work; any other first byte goes to .sw_msg(). In the drain of a
  # cancel (con$draining) every read goes through .sw_read() (its deadline).
  lean <- !isTRUE(con$draining)
  s <- con$s
  repeat {
    m <- if (lean) {
      .sw_base_timeout(con)
      b <- readBin(s, "raw", 1L)
      if (length(b) == 1L && b == as.raw(0x59)) .sw_msg_y(con, s) else .sw_msg(con, b)
    } else .sw_msg(con)
    if (!identical(m$type, "Y") || is.null(m$body)) return(m)
    n <- n + 1L
    bodies[[n]] <- m$body
    bytes <- bytes + length(m$body)
    if (n >= max_rows || bytes >= .SW_BATCH_MAX_BYTES ||
        !isTRUE(socketSelect(list(con$s), timeout = 0)))
      return(NULL)
  }
}

# The run of rows of .sw_answer(): see .sw_take_rows(). Only between whole
# messages of a row set with a dbos descriptor; else FALSE, and the caller
# reads one message (which raises the protocol errors of .sw_handle()).
.sw_answer_rows <- function(con, st) {
  if (is.null(st$dbos) || is.null(st$cols) || !isTRUE(con$framing_ok)) return(FALSE)
  suspendInterrupts(.sw_take_rows(con, .SW_BATCH_MAX_ROWS,
                                  function(b) .sw_push_dbos(con, st, b)))
}

# Append a row to the rows of the statement. The list leaves the environment
# for the append: `st$rows[[k]] <- row` copied the whole list for each row
# (n^2 for n rows). Interrupts are held back here, so no row is lost.
.sw_push_row <- function(st, row) {
  rows <- st$rows
  st$rows <- NULL
  rows[[length(rows) + 1L]] <- row
  st$rows <- rows
}

# (#454) Run a decode of one data message. On an error, keep it as the error
# of the call (the first one wins), drop the partial rows, and give NULL: the
# caller reads on to 'Z' and then raises. Never stop in the middle of an answer.
.sw_decode_guard <- function(st, expr)
  tryCatch(expr, error = function(e) {
    # (#955) A decode error that knows its SQLSTATE (22021, bytes not valid
    # in the configured encoding) keeps it, so the caller can tell a data
    # error from a broken stream.
    .sw_set_err(st, paste0("cannot decode a value of the answer: ", conditionMessage(e)),
                if (inherits(e, "smartwire_decode_error")) e$sqlstate)
    st$rows <- list()
    NULL
  })

# (#669) The text row path (a query with no FROM) must give the value the
# table path gives for the same type. NPS sends BOOLEAN as t/f; the table path
# gives true/false. NPS sends VARBINARY (OID 2568, and 2569 for a hex literal)
# as the text X'00FF'; the table path gives lower-case hex text ("00ff") as R
# strings cannot hold a NUL byte (#454). A VARBINARY text in another form is an
# error: wrong bytes must never look like data.
.sw_text_row_value <- function(s, oid) {
  if (oid == 16L) {
    if (identical(s, "t")) return("true")
    if (identical(s, "f")) return("false")
  } else if (oid == 2568L || oid == 2569L) {
    if (!grepl("^[Xx]'([0-9A-Fa-f]{2})*'$", s))
      stop(sprintf("VARBINARY text is not X'..': %s", substr(s, 1L, 40L)), call. = FALSE)
    return(tolower(substr(s, 3L, nchar(s) - 1L)))
  }
  s
}

# One standard message of an answer. 'Z' only marks the end: the caller
# raises errors after the loop, outside the held interrupts.
.sw_handle <- function(con, st, ch, body) {
  if (ch == "Z") {                       # ReadyForQuery
    con$busy <- FALSE
    # A statement with rows but no tag still counts (not seen live).
    if (!is.null(st$cols) && is.null(st$err))
      st$results[[length(st$results) + 1L]] <-
        list(data = .sw_frame(st$cols, st$oids, st$rows), tag = NA_character_,
             update_count = -1L)
  } else if (ch == "I") {
    # (#237) EmptyQueryResponse. Live NPS 7.2 and 11.2 frame it like every
    # other message (marker, length 1, one NUL byte), and 'Z' follows.
  } else if (ch == "T") {              # row descriptor
    if (length(st$rows))
      stop(sprintf("protocol error: row descriptor 'T' after %d row(s)", length(st$rows)),
           call. = FALSE)
    p <- 1L
    n <- .unpack_i16(body[p:(p + 1)]); p <- p + 2L
    cols <- character(n); oids <- integer(n)
    for (i in seq_len(n)) {
      z <- p; while (body[z] != 0) z <- z + 1L
      cols[i] <- rawToChar(body[p:(z - 1L)]); p <- z + 1L
      oids[i] <- .unpack_i32(body[p:(p + 3L)]); p <- p + 4L + 2L + 4L + 1L
    }
    st$cols <- cols; st$oids <- oids
  } else if (ch == "D") {              # PG-style row: bitmap + len-prefixed values
    # (#237) Rows need the columns of a row descriptor. A row without one is
    # a broken stream, never a result.
    if (is.null(st$cols))
      stop("protocol error: data row 'D' before a row descriptor 'T'", call. = FALSE)
    n <- length(st$cols)
    bm <- body[seq_len((n + 7) %/% 8)]
    p <- length(bm) + 1L
    # (#454) The message is read whole, so a failed decode leaves the stream
    # in step. Record the error and go on to 'Z': a stop here would leave the
    # rest of the answer unread, and the next statement would get its result.
    row <- .sw_decode_guard(st, {
    row <- rep(NA_character_, n)
    for (i in seq_len(n)) {
      present <- bitwAnd(bitwShiftR(as.integer(bm[((i - 1) %/% 8) + 1]),
                                    7L - (i - 1L) %% 8L), 1L)
      if (present == 1L) {
        incl <- .unpack_i32(body[p:(p + 3L)]); p <- p + 4L
        # (#454) An empty value has incl == 4. R's a:b range DESCENDS when
        # b < a, so p:(p + incl - 5L) took two stray bytes and the decode
        # failed in the middle of the answer.
        v <- if (incl > 4L) body[p:(p + incl - 5L)] else raw(0)
        p <- p + incl - 4L
        # On our UTF-8 session every 'D'-format value is UTF-8. (#1004) Check
        # it: before, invalid bytes reached the caller in silence.
        # (#1063) Not the JSON types: the server sends their stored bytes,
        # LATIN9 or UTF-8, in this path too (rule 9.11).
        what <- .SW_JSON_OID_WHAT[[as.character(st$oids[i])]]
        row[i] <- if (!is.null(what)) .sw_json_decode(v, con$json_enc, i, st$cols[i], what)
                  else .sw_text_row_value(
                    .sw_utf8_strict(v, i, st$cols[i], "a text-format value"), st$oids[i])
      }
    }
    row
    })
    if (!is.null(row)) .sw_push_row(st, row)
  } else if (ch == "X") {              # dbos tuple descriptor (real tables)
    st$dbos <- .dbos_parse(body)
  } else if (ch == "Y") {              # dbos data tuple
    if (is.null(st$cols))
      stop("protocol error: dbos tuple 'Y' before a row descriptor 'T'", call. = FALSE)
    if (is.null(st$dbos)) stop("'Y' before 'X'")
    row <- .sw_decode_guard(st, .dbos_decode(st$dbos, body, length(st$cols),
                                             con$char_enc, st$cols, con$json_enc))
    if (!is.null(row)) .sw_push_row(st, row)
  } else if (ch == "C") {              # CommandComplete: tag like "INSERT 0 5"
    tag <- .raw_str(body)
    # (#255) The tag answers statement n_done + 1. When that statement is a
    # COMMIT and the tag is ROLLBACK, the server rolled the transaction back
    # (an abort that the driver did not see): never success.
    if (identical(.sw_cur_kw(st), "COMMIT") &&
        identical(toupper(sub(" .*", "", tag)), "ROLLBACK"))
      .sw_set_err(st, paste("the server answered COMMIT with ROLLBACK: the transaction",
                            "was rolled back, not committed (SQLSTATE 40000)"), "40000")
    # (#282) NPS answers the COMMIT of a transaction that the server aborted
    # with the tag COMMIT and the notice "transaction is aborted, COMMIT
    # ignored; now accepting queries" (live NPS 7.2 and 11.2), never with
    # the tag ROLLBACK. The server rolled back. The notice belongs to the
    # statement that this tag ends; only a COMMIT tag makes it a 40000.
    if (!is.null(st$commit_ignored) && identical(toupper(sub(" .*", "", tag)), "COMMIT"))
      .sw_set_err(st, .sw_commit_ignored_msg(st$commit_ignored), "40000")
    if (identical(toupper(sub(" .*", "", tag)), "COMMIT") && is.null(st$err))
      st$committed <- TRUE
    # (#862) The statement of an unload ended well: its file is a result.
    if (is.null(st$err)) con$unload_created <- NULL
    st$commit_ignored <- NULL
    st$n_done <- st$n_done + 1L
    # (#237) The transaction state follows the tags in stream order, so
    # "BEGIN; SELECT 1/0" ends with an open, failed transaction. BEGIN WORK,
    # COMMIT WORK and ROLLBACK WORK give the bare tags.
    if (tag == "BEGIN") { con$in_tx <- TRUE; con$tx_failed <- FALSE }
    else if (tag %in% c("COMMIT", "ROLLBACK")) { con$in_tx <- FALSE; con$tx_failed <- FALSE }
    if (tag == "*ABORT STATE*") {
      # The server ignored this statement: it must never read as success.
      # Normally refused before the send; this catches a failed
      # transaction that the driver did not see.
      con$in_tx <- TRUE; con$tx_failed <- TRUE
      if (is.null(st$err)) {
        st$err <- paste("the server ignored the statement:", .SW_ABORTED_MSG)
        st$err_sqlstate <- "25P02"
      }
      return(invisible())
    }
    parts <- strsplit(trimws(tag), "\\s+")[[1]]
    count <- -1L
    if (length(parts) >= 3 && parts[1] == "INSERT")
      count <- as.integer(parts[3])
    else if (length(parts) >= 2 && parts[1] %in% c("UPDATE", "DELETE"))
      count <- as.integer(parts[2])
    # After a statement error the server runs nothing more (live: "SELECT
    # 1; SELECT 1/0; SELECT 3" gives T D C E Z), but never let a later
    # result pass as part of a failed call.
    if (is.null(st$err)) {
      st$results[[length(st$results) + 1L]] <- list(
        data = if (is.null(st$cols)) NULL else .sw_frame(st$cols, st$oids, st$rows),
        tag = tag, update_count = count)
      # (#635) One call gives ONE count: the TOTAL of its INSERT, UPDATE and
      # DELETE statements (owner rule, as the Go driver). Only those have a
      # count (>= 0). Before, it was the count of the last of them, so
      # "insert 3; update 2; select 1" gave 2. With none, -1 stays.
      if (!is.na(count) && count >= 0L) con$update_count <- max(con$update_count, 0L) + count
    }
    st$cols <- NULL; st$oids <- NULL; st$rows <- list()
  } else if (ch == "E") {
    # Server error. Read to ReadyForQuery BEFORE stopping, or the
    # connection desyncs one message per statement (found live).
    z <- which(body == 0)
    if (length(z)) body <- body[seq_len(z[1] - 1L)]
    # (#237) Keep reading to 'Z' in this loop, so the tags and the
    # transaction state stay right; the first error is raised at 'Z'.
    # (#817) The SQLSTATE comes from the rules; the text stays unchanged.
    if (is.null(st$err)) {
      st$err <- trimws(.r_utf8(body))
      m <- .sw_sqlstate_for(st$err)
      st$err_sqlstate <- m$sqlstate; st$err_rule <- m$rule
    }
    st$commit_ignored <- NULL
    if (isTRUE(con$in_tx)) con$tx_failed <- TRUE
    st$cols <- NULL; st$oids <- NULL; st$rows <- list()   # partial rows are no result
  } else if (ch == "N") {
    # (#282) Keep a "COMMIT ignored" notice (any case) for the tag of its
    # statement.
    text <- trimws(.r_utf8(.sw_cut_nul(body)))
    if (grepl("commit ignored", text, ignore.case = TRUE)) st$commit_ignored <- text
    # (#988) Keep the notice for sw_notices(): the last 100 of the call
    # (rule 9.7 of docs/session-settings.md). Before, every other notice was
    # lost, and a caller could not see a "skipping" or a procedure message.
    n <- c(con$notices, text)
    con$notices <- if (length(n) > .SW_MAX_NOTICES) n[(length(n) - .SW_MAX_NOTICES + 1L):length(n)] else n
  }
  # 'P' portal, 'L' log: nothing to keep.
  invisible()
}

# (#988) The NOTICE texts of the last call (sw_query(), sw_execute(),
# sw_send_query() ...), oldest first: at most the last 100. character(0)
# when the server sent none. A DBI connection works too.
.SW_MAX_NOTICES <- 100L
sw_notices <- function(con) {
  if (isS4(con)) con <- con@ptr
  if (is.null(con$notices)) character(0) else con$notices
}

# Affected-row count of the last call: the total of its INSERT, UPDATE and
# DELETE counts (#635); -1 if none.
sw_update_count <- function(con) con$update_count

# DDL/DML helper: the affected-row count (0 when the tag carries none). For a
# text with several statements it is the total of the INSERT, UPDATE and DELETE
# counts (#635).
sw_execute <- function(con, sql) {
  sw_query(con, sql)
  max(con$update_count, 0L)
}

# Injection-safe '?' parameter binding by client-side interpolation (NPS's
# simple-query channel has no server-side binds). Strings are single-quoted
# with every quote doubled — on NPS a backslash is a literal character, so
# quote-doubling is the complete defence. Placeholders inside string
# literals, quoted identifiers and comments are untouched (#80).
sw_query_params <- function(con, sql, params) {
  sw_query(con, .sw_render_params(sql, params))
}

# Positions (character indexes) of each '?' outside '...' literals, "..."
# identifiers (both with doubled-quote escapes), -- comments and /* */
# comments (#80). An unterminated literal, identifier or block comment, or a
# nested /*, stops with an error.
.sw_placeholder_positions <- function(chars) {
  n <- length(chars); pos <- integer(0); i <- 1L
  nxt <- function(i) if (i + 1L <= n) chars[i + 1L] else ""
  while (i <= n) {
    ch <- chars[i]
    if (ch == "'" || ch == '"') {
      j <- i + 1L
      repeat {
        while (j <= n && chars[j] != ch) j <- j + 1L
        if (j > n)
          stop("unterminated ", if (ch == "'") "string literal" else "quoted identifier",
               " at offset ", i - 1L)
        if (j + 1L <= n && chars[j + 1L] == ch) { j <- j + 2L; next }
        break
      }
      i <- j + 1L
    } else if (ch == "-" && nxt(i) == "-") {
      # (PR #1105, CR-1) NPS ends a "--" comment at a bare CR as well as at
      # LF (live on NPS 7.2 and 11.2). A scanner that ends it only at LF
      # takes code after the CR for comment: a '?' there would not be
      # replaced, and a '?' that it sees as code could sit inside a string
      # literal of the server, where the bound literal becomes SQL.
      while (i <= n && chars[i] != "\n" && chars[i] != "\r") i <- i + 1L
      i <- i + 1L
    } else if (ch == "/" && nxt(i) == "*") {
      j <- i + 2L
      while (j < n && !(chars[j] == "*" && chars[j + 1L] == "/")) {
        if (chars[j] == "/" && chars[j + 1L] == "*")
          stop("nested /* comment at offset ", i - 1L)
        j <- j + 1L
      }
      if (j >= n) stop("unterminated /* comment at offset ", i - 1L)
      i <- j + 2L
    } else {
      if (ch == "?") pos <- c(pos, i)
      i <- i + 1L
    }
  }
  pos
}

.sw_render_params <- function(sql, params) {
  chars <- strsplit(sql, "")[[1]]
  pos <- .sw_placeholder_positions(chars)
  if (length(pos) > length(params))
    stop("parameter ", length(params) + 1L, " not supplied")
  if (length(pos) != length(params))
    stop(length(params), " parameters supplied but ", length(pos), " placeholders")
  for (k in seq_along(pos)) chars[pos[k]] <- .sw_literal(params[[k]])
  paste(chars, collapse = "")
}

# On NUL bytes in parameters (GH #4): the other ports reject an embedded NUL
# here, because the simple-query message is the SQL text plus a trailing NUL, so
# a NUL inside a parameter truncates the statement on the wire. R needs no such
# guard and one would be dead code: an R character string CANNOT hold an
# embedded NUL at all. The parser rejects "a\0b", and rawToChar() on bytes
# containing a zero raises "embedded nul in string" rather than returning a
# truncated value. So the value can never reach .sw_literal() -- R fails earlier
# and louder than our check would. Asserted in test/live_e2e.R so the claim is
# verified rather than assumed, and stated here so the absence reads as a
# deliberate N/A and not an oversight.
.sw_literal <- function(v) {
  # (#93) NaN and infinity have no SQL literal: format() gives "NaN" / "Inf",
  # a bare identifier on the server. NA (not NaN) is still NULL.
  if (is.numeric(v) && length(v) == 1 && (is.nan(v) || is.infinite(v)))
    stop("NaN and infinity have no SQL literal: ", format(v), call. = FALSE)
  if (is.null(v)) return("NULL")
  # (#455) Bytes go as a hex literal. Before, a raw vector of 2 bytes made two
  # values and R sent only the first one.
  if (is.raw(v)) return(paste0("x'", paste(sprintf("%02x", as.integer(v)), collapse = ""), "'"))
  # (#455) One parameter is one value. A vector or a list would be cut to its
  # first item with a warning, and a wrong value would reach the server.
  if (length(v) != 1L || is.list(v))
    stop("a parameter must be one value or NULL; got ", class(v)[1], " of length ", length(v),
         call. = FALSE)
  if (is.na(v)) return("NULL")
  if (is.logical(v)) return(if (v) "true" else "false")
  # (#46) Give numbers a leading space so a leading '-' can never join a '-' in
  # the caller's template and form a '--' comment ("100-?" with -1).
  # (#455) format() keeps 7 digits only: 0.123456789012345 became 0.1234568.
  # A double goes as the shortest text that reads back as the same double.
  if (is.integer(v)) return(paste0(" ", format(v)))
  if (is.numeric(v)) {
    # #677: NPS reads a bare number as NUMERIC first. A double with 17 digits
    # and a large or small exponent (1.2345678901234567e+38, the largest and
    # smallest double) then fails with "make_const: numeric value out of
    # range". The cast sends the shortest round-trip text to the float8
    # input, which reads it back bit for bit. JDBC does the same
    # (#268/#358). R writes 5 as a double, not an integer, and a template
    # such as LIMIT ? or WHERE id = ? needs a plain number there. So a whole
    # number below 1e15 stays bare: it is exact as NUMERIC and as a double.
    if (v == round(v) && abs(v) < 1e15) return(paste0(" ", .trim_float(v)))
    return(paste0(" CAST('", .trim_float(v), "' AS DOUBLE PRECISION)"))
  }
  paste0("'", gsub("'", "''", as.character(v)), "'")
}


# Raw vector → string, truncated at the first NUL (R strings cannot hold
# NUL, and server strings arrive NUL-terminated with the NUL counted).
.raw_str <- function(r) {
  z <- which(r == 0)
  if (length(z)) r <- if (z[1] == 1) raw(0) else r[seq_len(z[1] - 1L)]
  rawToChar(r)
}

# ---- transport (message envelope is BIG-endian) --------------------------------

.pack_i16 <- function(v) as.raw(c(bitwAnd(bitwShiftR(v, 8L), 255L), bitwAnd(v, 255L)))
.pack_i32 <- function(v) {
  v <- as.numeric(v); if (v < 0) v <- v + 4294967296
  as.raw(c(v %/% 16777216 %% 256, v %/% 65536 %% 256, v %/% 256 %% 256, v %% 256))
}
.unpack_i16 <- function(b) bitwOr(bitwShiftL(as.integer(b[1]), 8L), as.integer(b[2]))
.unpack_i32 <- function(b) {
  v <- as.numeric(b[1]) * 16777216 + as.numeric(b[2]) * 65536 +
       as.numeric(b[3]) * 256 + as.numeric(b[4])
  if (v >= 2147483648) v <- v - 4294967296
  as.integer(v)
}

.sw_send <- function(con, payload) {
  # wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes
  .sw_wr(con, c(.pack_i32(length(payload) + 4L), as.raw(payload)))
  .sw_fl(con)
}

# (#263) Wait until the socket has data, without a read. The old code read
# with the 60 s socket timeout, and a read timeout returned no bytes, which
# read as "connection closed mid-message" while the server still ran the
# statement (a long INSERT ... SELECT sends nothing until its tag). Now the
# driver waits as long as the socket is alive, in steps of at most 1 s (an
# interrupt arrives between steps), up to con$deadline when one is set. At
# con$resend_at it sends the cancel request once more.
.sw_wait <- function(con) {
  repeat {
    if (!is.null(con$resend_at) && Sys.time() >= con$resend_at) {
      con$resend_at <- NULL
      .sw_cancel(con)
    }
    step <- 1
    if (!is.null(con$deadline)) {
      left <- .sw_left(con)
      if (left <= 0)
        stop(structure(class = c("smartwire_timeout", "error", "condition"),
                       list(message = "smartwire: no answer before the deadline",
                            call = NULL)))
      step <- min(step, left)
    }
    if (!is.null(con$resend_at))
      step <- max(0, min(step, as.numeric(con$resend_at - Sys.time(), units = "secs")))
    if (isTRUE(.sw_sel(con, step))) return(invisible())
  }
}

# (#318) .sw_read() for the drain: waits in steps of at most 1 s and reads one
# byte at a time (R's blocking read of n bytes waits for all n), and stops
# with a smartwire_timeout at con$deadline. The data is discarded anyway.
.sw_read_to_deadline <- function(con, n) {
  cap <- min(n, 65536L)
  buf <- raw(cap); got <- 0L
  while (got < n) {
    left <- as.numeric(con$deadline - Sys.time(), units = "secs")
    if (left <= 0)
      stop(structure(class = c("smartwire_timeout", "error", "condition"),
                     list(message = "smartwire: no answer before the deadline",
                          call = NULL)))
    if (!isTRUE(.sw_sel(con, min(left, 1)))) next
    b <- .sw_rd(con, 1L)
    if (length(b) == 0) stop("connection closed mid-message")
    if (got == cap) { cap <- min(n, cap * 2); buf <- c(buf, raw(cap - got)) }
    got <- got + 1L
    buf[got] <- b
  }
  buf
}

# (#263) One message of a query answer, after .sw_wait() saw data. Standard
# messages ([type][4-byte marker][int32 length][body]) come back whole:
# list(type, body). An external-table message comes back as list(type,
# body = NULL) with con$framing_ok FALSE: its handler reads the rest. No data
# at a readable socket is end of file: the server closed the connection.
.SW_STD_TYPES <- charToRaw("ZITDXYCENPL")
.SW_EXT_TYPES <- charToRaw("uUlxe")       # the external-table channel
.SW_MAX_BODY <- 1073741824                # 1 GiB: a larger length is a broken stream
.sw_msg <- function(con, b = .sw_rd(con, 1L)) {
  if (length(b) == 0L) {
    # Nothing runs on the server any more, so a close is safe.
    con$busy <- FALSE; con$closed <- TRUE
    con$broken <- "the server closed the connection"
    .sw_sock_close(con)
    stop("the server closed the connection", call. = FALSE)
  }
  if (!(b %in% .SW_STD_TYPES)) {
    con$framing_ok <- FALSE
    # An unknown byte (0x00 too, which rawToChar() makes "") is a broken
    # stream: say which byte it was.
    if (!(b %in% .SW_EXT_TYPES))
      stop(sprintf("unexpected message type 0x%02x", as.integer(b)), call. = FALSE)
    .sw_read(con, 4)                     # the 4-byte marker follows every type byte
    return(list(type = rawToChar(b), body = NULL))
  }
  con$framing_ok <- FALSE                # until the whole message is read
  len <- .unpack_i32(.sw_read(con, 8)[5:8])
  if (is.na(len) || len < 0 || len > .SW_MAX_BODY)
    stop(sprintf("protocol error: message '%s' with length %s", rawToChar(b), format(len)),
         call. = FALSE)
  body <- if (len == 0) raw(0) else .sw_read(con, len)
  con$framing_ok <- TRUE
  # (#1069) The bytes read, for the 8 MiB bound of .sw_cancel_gate().
  con$rx <- if (is.null(con$rx)) 9 + len else con$rx + 9 + len
  list(type = rawToChar(b), body = body)
}

# (perf) The rest of a 'Y' message on the base R socket, after its type byte:
# .sw_msg() without its general steps. A short read goes on in .sw_read(),
# with its pause and end-of-file rules; con$framing_ok is FALSE until the
# body is read whole.
.sw_msg_y <- function(con, s) {
  con$framing_ok <- FALSE
  h <- readBin(s, "raw", 8L)
  if (length(h) < 8L) h <- c(h, .sw_read(con, 8L - length(h)))
  len <- .unpack_i32(h[5:8])
  if (is.na(len) || len < 0 || len > .SW_MAX_BODY)
    stop(sprintf("protocol error: message '%s' with length %s", "Y", format(len)), call. = FALSE)
  body <- if (len == 0) raw(0) else {
    x <- readBin(s, "raw", len)
    if (length(x) < len) c(x, .sw_read(con, len - length(x))) else x
  }
  con$framing_ok <- TRUE
  con$rx <- if (is.null(con$rx)) 9 + len else con$rx + 9 + len
  list(type = "Y", body = body)
}

.sw_read <- function(con, n) {
  # (#318) While a cancelled statement drains, the deadline holds inside one
  # message too.
  if (isTRUE(con$draining) && !is.null(con$deadline)) return(.sw_read_to_deadline(con, n))
  buf <- raw(0)
  while (length(buf) < n) {
    chunk <- .sw_rd(con, n - length(buf))
    if (length(chunk) == 0) chunk <- .sw_read_stalled(con, n - length(buf))
    buf <- c(buf, chunk)
  }
  buf
}

# A read inside a message gave no byte within .sw_io_secs(). That is end of
# file only when the socket is readable and a read still gives nothing. Else
# the server paused: NPS can stall for minutes in the middle of a row, and
# to read that as "closed" failed long fetches with a false error. While a
# statement runs (con$busy), wait as .sw_wait() does between messages: as
# long as the socket is alive, in steps of at most 1 s, with interrupts
# allowed and con$deadline honoured. An interrupt or a timeout here leaves
# con$framing_ok FALSE, so the caller cancels and drains before it closes
# (#188). Outside a statement (the login) a pause is an error that says
# "no answer", never "closed".
.sw_read_stalled <- function(con, n) {
  repeat {
    if (isTRUE(.sw_sel(con, 0))) {
      if (is.null(con$nio)) {
        b <- .sw_rd(con, n)
        if (length(b) > 0L) return(b)
      } else {
        # (PR #1105 review, LOW-4) Only the "eof" mark of the compiled read
        # proves the end of file. A socket can wake up readable and then
        # have no byte (a TLS record that is not complete yet): that is a
        # pause, and a close here would close under a running statement.
        b <- .Call("sw_r_io_read", con$nio, n, 0L, PACKAGE = "smartwire")
        if (length(b) > 0L) { attributes(b) <- NULL; return(b) }
        if (!isTRUE(attr(b, "eof"))) {
          if (!isTRUE(con$busy))
            stop(sprintf("no answer from the server within %s s", format(.sw_io_secs())),
                 call. = FALSE)
          .sw_wait_pause(con)
          next
        }
      }
      # End of file: nothing runs on the server any more, so a close is safe.
      con$busy <- FALSE; con$closed <- TRUE
      con$broken <- "the server closed the connection in the middle of a message"
      .sw_sock_close(con)
      stop("the server closed the connection in the middle of a message", call. = FALSE)
    }
    if (!isTRUE(con$busy))
      stop(sprintf("no answer from the server within %s s", format(.sw_io_secs())), call. = FALSE)
    .sw_wait(con)
  }
}
# A readable socket with no whole record: wait a short time, with the
# deadline of .sw_wait(), so the loop does not spin.
.sw_wait_pause <- function(con) {
  if (!is.null(con$deadline) && Sys.time() >= con$deadline)
    stop(structure(class = c("smartwire_timeout", "error", "condition"),
                   list(message = "smartwire: no answer before the deadline", call = NULL)))
  allowInterrupts(Sys.sleep(0.01))
}
# (#95) A NUL-terminated server-chosen name, capped at .SW_EXT_MAX_NAME bytes.
# The buffer doubles, so a long name costs linear time, not one copy per byte.
.SW_EXT_MAX_NAME <- 65536L
.sw_read_cstr <- function(con, what, max = .SW_EXT_MAX_NAME) {
  buf <- raw(64L)
  n <- 0L
  repeat {
    b <- .sw_read(con, 1)
    if (b == 0) break
    if (n >= max) {
      .sw_sock_close(con)
      con$closed <- TRUE
      stop(sprintf("malformed server message: %s longer than %d bytes; the connection is closed",
                   what, max), call. = FALSE)
    }
    n <- n + 1L
    if (n > length(buf)) buf <- c(buf, raw(length(buf)))
    buf[n] <- b
  }
  buf[seq_len(n)]
}
# (#95) A server-chosen length word, checked against 0..max before any read.
.sw_read_len <- function(con, what, max = .SW_EXT_MAX_NAME) {
  n <- .unpack_i32(.sw_read(con, 4))
  if (is.na(n) || n < 0 || n > max) {
    .sw_sock_close(con)
    con$closed <- TRUE
    stop(sprintf("malformed server message: %s %s out of range 0..%d; the connection is closed",
                 what, format(n), max), call. = FALSE)
  }
  n
}
# (#238) The text of an 'E' in the authentication phase. Live NPS 7.2 and
# 11.2 send two forms: a bad password as a bare NUL-terminated text, and
# "database does not exist" framed like a query error (4-byte zero marker,
# int32 length, text). The old code read both as bare text, so the framed form
# gave the zero marker: an empty reason. Text never starts with a NUL byte, so
# four zero bytes mean the framed form.
.sw_auth_error_text <- function(con) {
  head <- .sw_read(con, 4)
  txt <- if (all(head == 0)) {
    .sw_read(con, .sw_read_len(con, "authentication error length"))
  } else if (any(head == 0)) {
    head                                 # a bare text of 3 bytes or fewer
  } else {
    c(head, .sw_read_cstr(con, "authentication error text"))
  }
  trimws(.raw_str(txt))
}
.sw_byte <- function(con) as.integer(.sw_read(con, 1))
.sw_body <- function(con) {
  len <- .unpack_i32(.sw_read(con, 4))
  if (len == 0) raw(0) else .sw_read(con, len)
}
.sw_expect_n <- function(con, step) {
  r <- .sw_byte(con)
  if (r != 0x4E) stop(sprintf("%s: expected 'N' got 0x%02x", step, r))
}
.r_utf8 <- function(raw_bytes) {
  s <- rawToChar(raw_bytes); Encoding(s) <- "UTF-8"; s
}

# ---- external tables ------------------------------------------------------------
# The appliance streams table data over THIS socket; the client reads/writes
# the local file named in the SQL's DATAOBJECT clause.

# ---- external-table path containment (GH #5) --------------------------------

# Record a containment refusal without disturbing the wire.
#
# It cannot be signalled where it happens: the external-table channel is
# mid-conversation, and abandoning it leaves the connection one message out of
# phase for every later statement (the same desync trap as surfacing a server 'E'
# without draining to 'Z'). So the refusal is recorded, the protocol carried to
# its normal end with the data discarded, and the statement failed once the server
# is ready again.
.ext_refuse <- function(con, message) {
  if (is.null(con$ext_refused)) con$ext_refused <- message  # keep the FIRST
  NULL
}

# Resolve a server-supplied exttab path; NULL when refused.
#
# Compares CANONICAL paths. A string-prefix test is worthless: it passes "..", an
# absolute path, a symlink pointing out, and a sibling directory that merely
# shares the prefix ("/allowedevil" vs "/allowed"). The path often does not exist
# yet (an unload creates it), so the PARENT is resolved and the file name
# re-attached.
# (#62) base R file() treats a URL ("http://", "ftp://", "file://"), "stdin",
# "clipboard" and "" as special descriptions, not as file names. A server-named
# path must only ever be a local file, so these names are refused before any
# open, also when local_data_dir is unset.
.ext_special_name <- function(candidate) {
  !is.character(candidate) || length(candidate) != 1L || is.na(candidate) ||
    !nzchar(candidate) ||
    grepl("^[A-Za-z][A-Za-z0-9+.-]*://", candidate) ||
    tolower(candidate) %in% c("stdin", "clipboard") ||
    grepl("^clipboard-", tolower(candidate))
}

.checked_ext_path <- function(con, candidate) {
  if (.ext_special_name(candidate))
    return(.ext_refuse(con, sprintf(paste0(
      "external-table path refused: the server asked for '%s', which R file() ",
      "would open as a URL or a special connection, not as a local file"),
      if (is.character(candidate)) candidate[1] else "")))
  if (is.null(con$local_data_dir)) return(candidate)
  root <- suppressWarnings(normalizePath(con$local_data_dir, mustWork = FALSE))
  if (!dir.exists(root))
    return(.ext_refuse(con, sprintf(
      "external-table containment: local_data_dir '%s' does not exist", root)))
  # (#466) A relative name resolves against local_data_dir, not the working
  # directory of R. All drivers use the same rule.
  if (!grepl("^(/|[A-Za-z]:[/\\\\]|\\\\\\\\)", candidate)) candidate <- file.path(root, candidate)
  base <- basename(candidate)
  if (!nzchar(base) || base %in% c(".", ".."))
    return(.ext_refuse(con, sprintf(
      "external-table path refused: the server asked for '%s', whose final component is not a file name",
      candidate)))
  parent <- suppressWarnings(normalizePath(dirname(candidate), mustWork = FALSE))
  resolved <- file.path(parent, base)
  rtrim <- sub("/+$", "", root)
  if (resolved != rtrim && substr(resolved, 1, nchar(rtrim) + 1) != paste0(rtrim, "/"))
    return(.ext_refuse(con, sprintf(paste0(
      "external-table path refused: the server asked for '%s', which resolves to '%s', ",
      "outside the configured local_data_dir '%s'. This is the GH #5 containment check; ",
      "it fires when an appliance (or something impersonating one) names a path outside ",
      "the allowlist."), candidate, resolved, rtrim)))
  resolved
}

# (#51) Open a path that .checked_ext_path approved.
#
# With local_data_dir unset this is the plain file() the driver always did.
# With it set, base R has no O_NOFOLLOW, no way to fstat an open connection and
# no inode or link count, so the check is best effort and NOT race free:
#   1. Sys.readlink() of the final component before the open: a symlink
#      (even a dangling one) is refused;
#   2. file.info() before the open; file() opens the name;
#   3. Sys.readlink() and file.info() after the open: a symlink that appeared,
#      or a change of size, mtime or mode, means the name was swapped between
#      the check and the open, and the open is refused;
#   4. for a load and for a write (#98), the real path of the name after the
#      open must still be inside the root.
# A swap that keeps size, mtime and mode, and a hard link to an outside file
# (no link count is visible from base R), are NOT detected. (#98) Base R
# cannot ask where an open connection really is (no fd, no inode in
# file.info), so step 4 checks the NAME after the open, not the descriptor.
# A co-user who swaps a parent directory out before the open and back before
# step 4 is NOT detected, and a write open that is refused can leave an empty
# file outside the root (file() created it; no data is written). Use a driver with
# O_NOFOLLOW and fstat (C, Python, Ruby, Perl, Julia, Go) where that matters.
# Refusal is an R error whose message starts "external-table path refused".
.ext_info <- function(path) {
  i <- suppressWarnings(file.info(path, extra_cols = FALSE))
  if (is.na(i$size)) NULL else i[, c("size", "mtime", "mode")]
}

.open_ext_file <- function(con, path, mode, check_root = FALSE) {
  # (#62) Second line of defence: never hand file() a URL or special name.
  if (.ext_special_name(path))
    stop("external-table path refused: '", path,
         "' is a URL or a special connection name, not a local file", call. = FALSE)
  if (is.null(con$local_data_dir)) return(file(path, mode))
  refuse <- function(why) stop("external-table path refused: '", path, "' ", why,
                               "; local_data_dir forbids it", call. = FALSE)
  is_link <- function() {
    l <- suppressWarnings(Sys.readlink(path))
    !is.na(l) && nzchar(l)
  }
  if (is_link()) refuse("is a symbolic link")
  pre <- .ext_info(path)
  fh <- file(path, mode)
  ok <- FALSE
  on.exit(if (!ok) try(close(fh), silent = TRUE), add = TRUE)
  if (is_link()) refuse("became a symbolic link during the open")
  post <- .ext_info(path)
  if (is.null(post)) refuse("vanished during the open")
  if (!is.null(pre) && !isTRUE(all.equal(pre, post, check.attributes = FALSE)))
    refuse("changed between the check and the open")
  if (isTRUE(file.info(path)$isdir)) refuse("is a directory")
  # (#98) For writes and loads alike: after the open, the real path of the
  # name must still be inside the root. An intermediate directory swapped for a
  # symlink between .checked_ext_path and file() resolves outside and is
  # refused before any byte is written. check_root is kept for the callers.
  root <- sub("/+$", "", suppressWarnings(normalizePath(con$local_data_dir, mustWork = FALSE)))
  real <- suppressWarnings(normalizePath(path, mustWork = FALSE))
  if (substr(real, 1, nchar(root) + 1) != paste0(root, "/"))
    refuse(sprintf("resolves to '%s', outside the configured local_data_dir '%s'", real, root))
  ok <- TRUE
  fh
}

# Unload and log open: a refusal goes to the null device, as a containment
# refusal does; the statement fails at ReadyForQuery.
.open_ext_write <- function(con, target, excl = FALSE) {
  if (is.null(target)) return(file(nullfile(), "ab"))
  tryCatch(if (excl) .ext_open_new(con, target)
           else .ext_open_replace(con, target), error = function(e) {
    if (!grepl("^external-table path refused", conditionMessage(e))) stop(e)
    .ext_refuse(con, conditionMessage(e))
    file(nullfile(), "ab")
  })
}

# (#656) Open a NEW file. Mode "wxb" gives fopen "x", which is O_CREAT|O_EXCL
# (R sees a binary connection only when "b" is the last letter), so the open
# itself fails when the name exists (a file or a symlink, which it never
# follows), and no check-then-open race can replace a file. An existing FIFO
# stays allowed: a write to a FIFO destroys no stored data. It opens in append
# mode, so nothing is ever truncated.
.ext_open_new <- function(con, path) {
  fh <- tryCatch(suppressWarnings(.open_ext_file(con, path, "wxb")), error = function(e) e)
  if (!inherits(fh, "error")) {
    con$ext_new_created <- path          # (#862) this call created the file
    return(fh)
  }
  if (grepl("^external-table path refused", conditionMessage(fh))) stop(fh)
  lnk <- suppressWarnings(Sys.readlink(path))
  is_link <- !is.na(lnk) && nzchar(lnk)
  if (!is_link && !file.exists(path)) stop(fh)       # not EEXIST: report the real error
  if (!is_link && .ext_is_fifo(path)) return(.ext_open_fifo(con, path))
  # A classed condition: the log writer (#656) tries the next free name on it.
  stop(structure(class = c("smartwire_ext_exists", "error", "condition"), list(
    message = paste0("external-table path refused: the file '", path, "' exists, and the ",
      "driver does not replace an existing file. Remove the file, or, for an unload, ",
      "connect with unload_overwrite = TRUE to replace it"), call = NULL)))
}

# (#656, owner decision) A log, bad or stats file never replaces a file, never
# appends to one and is never discarded because the name exists. It opens
# exclusive (no symlink follow); when the name exists, it takes the first free
# name of NAME.2, NAME.3, ... Returns list(fh, used); used is NULL on a refusal.
.ext_log_max_tries <- 1000L
.open_ext_log <- function(con, target) {
  if (is.null(target)) return(list(fh = file(nullfile(), "ab"), used = NULL))
  for (k in seq_len(.ext_log_max_tries)) {
    cand <- if (k == 1L) target else paste0(target, ".", k)
    # A name that exists (a symlink too) moves on before the open, so the
    # local_data_dir symlink refusal never drops the log. The exclusive open
    # still guards a name that appears after this check.
    lnk <- suppressWarnings(Sys.readlink(cand))
    if (file.exists(cand) || (!is.na(lnk) && nzchar(lnk))) next
    fh <- tryCatch(.ext_open_new(con, cand), smartwire_ext_exists = function(e) NULL)
    if (!is.null(fh)) return(list(fh = fh, used = cand))
  }
  stop("external-table path refused: no free name for '", target, "' after ",
       .ext_log_max_tries, " tries", call. = FALSE)
}

# (#656, coordinator rule) unload_overwrite replaces only a regular file and
# never follows a symlink. Base R has no O_NOFOLLOW, so Sys.readlink() before
# the open refuses a link, and after the open the name must still be no link
# and show the same size, mtime and mode. Only then is a regular file
# truncated; a FIFO is written as is. A link that appears between the checks
# is refused before any byte is written.
.ext_open_replace <- function(con, path) {
  refuse <- function(why) stop("external-table path refused: '", path, "' ", why, call. = FALSE)
  is_link <- function() { l <- suppressWarnings(Sys.readlink(path)); !is.na(l) && nzchar(l) }
  if (is_link()) refuse("is a symbolic link, and the driver never follows a link for a write")
  pre <- .ext_info(path)
  fifo <- !is.null(pre) && .ext_is_fifo(path)
  if (!is.null(pre) && !fifo && !.ext_is_regular(path))
    refuse("is not a regular file or a FIFO; the driver replaces only a regular file")
  fh <- if (fifo) .ext_open_fifo(con, path) else .open_ext_file(con, path, "ab")
  ok <- FALSE
  on.exit(if (!ok) try(close(fh), silent = TRUE), add = TRUE)
  post <- .ext_info(path)
  if (is_link() || is.null(post) ||
      (!is.null(pre) && !isTRUE(all.equal(pre, post, check.attributes = FALSE))))
    refuse("changed between the check and the open (symbolic link or swapped file)")
  if (!fifo) fh <- .ext_truncate(fh, path)
  ok <- TRUE
  fh
}

# (#656 review) A write open of a FIFO blocks until a reader opens the other
# end. A non-blocking fifo() probe opens first: with no reader it fails at
# once, and the driver refuses the FIFO with a clear reason (the statement
# fails at 'Z', the session stays usable). With a reader, the probe holds a
# write end open while the normal open runs, so that open cannot block and
# the reader sees no early end of file. The probe closes after the open.
# A test sets .sw_test_hook to act between two steps of an open. NULL in
# normal use.
.sw_test_hook <- NULL
.ext_open_fifo <- function(con, path) {
  # fifo() creates a FIFO when the name is missing: check again just before.
  if (!.ext_is_fifo(path))
    stop("external-table path refused: '", path, "' is no longer a FIFO", call. = FALSE)
  probe <- tryCatch(fifo(path, "wb", blocking = FALSE),
                    warning = function(w) NULL, error = function(e) NULL)
  if (is.null(probe))
    stop("external-table path refused: '", path, "' is a FIFO with no reader; ",
         "start the reader before the statement", call. = FALSE)
  on.exit(try(close(probe), silent = TRUE), add = TRUE)
  hook <- .sw_test_hook
  if (is.function(hook)) hook("after_probe", path)
  # (#656 re-review) The reader can leave between the probe and the open, and
  # then the blocking "ab" open would wait for ever. A read end of our own,
  # opened non-blocking (that never waits), keeps the open from blocking. It
  # closes before any byte is written, so it reads none of the data. With no
  # reader left, the first write fails with an error, never a hang.
  own <- tryCatch(fifo(path, "rb", blocking = FALSE), warning = function(w) NULL,
                  error = function(e) NULL)
  if (is.null(own))
    stop("external-table path refused: '", path, "' could not be opened as a FIFO",
         call. = FALSE)
  on.exit(try(close(own), silent = TRUE), add = TRUE)
  suppressWarnings(.open_ext_file(con, path, "ab"))
}

# (#656, owner decision) unload_timestamp: when the unload name is taken,
# write to NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ... Each name opens
# exclusive with no symlink follow, and a warning names the file. An existing
# FIFO at NAME is still written as is. A refusal goes to the null device.
.ext_open_stamped <- function(con, target) {
  if (is.null(target)) return(file(nullfile(), "ab"))
  tryCatch({
    fh <- tryCatch(.ext_open_new(con, target), smartwire_ext_exists = function(e) NULL)
    if (is.null(fh)) {
      lo <- .open_ext_log(con, paste0(target, ".", format(Sys.time(), "%Y%m%d-%H%M%S")))
      .sw_warn("the unload file '", target, "' exists; the data was written to '", lo$used, "'")
      fh <- lo$fh
    }
    fh
  }, error = function(e) {
    if (!grepl("^external-table path refused", conditionMessage(e))) stop(e)
    .ext_refuse(con, conditionMessage(e))
    file(nullfile(), "ab")
  })
}

.ext_is_regular <- function(path) {
  if (.Platform$OS.type != "unix") return(isFALSE(file.info(path)$isdir))
  identical(suppressWarnings(system2("test", c("-f", shQuote(path)))), 0L)
}

# Base R file.info() shows no file type, so ask test(1). Windows has no FIFO
# that file() can name, so the answer there is FALSE.
.ext_is_fifo <- function(path) {
  .Platform$OS.type == "unix" &&
    identical(suppressWarnings(system2("test", c("-p", shQuote(path)))), 0L)
}

# (#466, owner decision) An unload replaces the file: append made a repeated
# export duplicate the rows. The truncate comes after the #51 checks, so a
# refused file keeps its content. A FIFO cannot be truncated and is empty, so
# a failure on an empty file is no loss; on a file with data it is an error.
.ext_truncate <- function(fh, path) {
  force(fh)  # a refusal of the open must raise here, not inside the tryCatch
  ok <- tryCatch({ seek(fh, 0, rw = "write"); truncate(fh); TRUE },
                 error = function(e) e)
  if (!isTRUE(ok) && !identical(suppressWarnings(file.info(path)$size), 0)) {
    try(close(fh), silent = TRUE)
    stop("cannot empty the unload file '", path, "': ", conditionMessage(ok), call. = FALSE)
  }
  fh
}

.ext_unload_init <- function(con) {
  .sw_read(con, 10); .sw_read(con, 16)
  path <- trimws(.raw_str(.sw_read(con, .unpack_i32(.sw_read(con, 4)))))
  # NUL may be counted in the length — .raw_str truncates at it
  # Refused: keep speaking the protocol -- ack and stream as usual -- but send the
  # bytes to the null device so nothing lands outside the allowlist and no temp
  # litter is left. The statement fails at 'Z'.
  target <- .checked_ext_path(con, path)
  # (#656) Exclusive unless unload_overwrite: an existing file is refused, the
  # data goes to the null device (no partial file) and the statement fails at 'Z'.
  con$ext_new_created <- NULL
  fh <- if (!isTRUE(con$unload_overwrite) && isTRUE(con$unload_timestamp))
    .ext_open_stamped(con, target)
  else .open_ext_write(con, target, excl = !isTRUE(con$unload_overwrite))
  # (#862) Remember a file that this statement created by an exclusive open
  # (the default or the timestamp name; not overwrite, not a FIFO), with its
  # state at the create and the count of bytes the driver writes to it.
  if (!is.null(con$ext_new_created)) {
    p <- con$ext_new_created
    con$unload_created <- list(path = p, info0 = .ext_info(p), bytes = 0)
  }
  con$ext_new_created <- NULL
  # (#862 review) A failed acknowledgement must not leave the file open.
  tryCatch({ .sw_wr(con, as.raw(c(0, 0, 0, 0))); .sw_fl(con) },
           error = function(e) { try(close(fh), silent = TRUE); stop(e) })
  fh
}

.ext_unload_data <- function(con, fh) {
  # (#862 review) Close the file on every exit: a socket error, a timeout or
  # a write error (disk full) left it open, so the size on disk did not match
  # and the failed-unload removal kept a partial file (and on Windows an open
  # handle blocks the removal). A second close of a closed handle is caught.
  on.exit(try(close(fh), silent = TRUE), add = TRUE)
  .sw_read(con, 4)                         # leading pad, per reference impl
  repeat {
    status <- .unpack_i32(.sw_read(con, 4))
    if (status == .SW$EXTAB_DATA) {
      chunk <- .sw_read(con, .unpack_i32(.sw_read(con, 4)))
      # A failed write can leave part of the chunk on disk: the removal then
      # accepts any size up to the bytes that the driver tried to write.
      if (!is.null(con$unload_created))
        con$unload_created$bytes <- con$unload_created$bytes + length(chunk)
      tryCatch(writeBin(chunk, fh), error = function(e) {
        if (!is.null(con$unload_created)) con$unload_created$partial <- TRUE
        stop(e)
      })
    } else if (status == .SW$EXTAB_DONE) { close(fh); return(invisible()) }
    else if (status == .SW$EXTAB_ERROR) {
      emsg <- rawToChar(.sw_read(con, .unpack_i16(.sw_read(con, 2))))
      eobj <- rawToChar(.sw_read(con, .unpack_i16(.sw_read(con, 2))))
      close(fh)
      stop("external table unload failed: ", emsg, " (", eobj, ")")
    } else { close(fh); return(invisible()) }  # unknown status ends stream
  }
}

.ext_load_file <- function(con) {
  .sw_read(con, 4)                         # fixed pad
  name <- .sw_read_cstr(con, "load file name")   # (#95) capped
  .sw_read(con, 4)                         # host version
  .sw_wr(con, .pack_i32(1L)); .sw_fl(con)   # client version = 1
  .sw_read(con, 4)                         # format (unused)
  block <- .unpack_i32(.sw_read(con, 4))
  # (#44) The server picks the block size. 0 or a negative value never reaches
  # EOF, and a huge one drives a huge read. Same range as the C driver: 1..16
  # MiB. The version exchange is done, so answer with EXTAB_ERROR.
  if (is.na(block) || block < 1 || block > .SW$EXT_MAX_BLOCK_SIZE)
    return(.ext_load_fail(con, sprintf("invalid block size %s from the server (must be 1..%d)",
                                       format(block, scientific = FALSE), .SW$EXT_MAX_BLOCK_SIZE)))
  fname <- rawToChar(name)
  load_from <- .checked_ext_path(con, fname)
  if (is.null(load_from)) {
    # A refusal is answered with the fixed EXTAB_ERROR frame, never DONE
    # (DONE reads as an empty file) and never the detail (the resolved path, the
    # root or errno text would let a server probe the client's file system). The
    # detail stays in the local error.
    detail <- con$ext_refused
    con$ext_refused <- NULL
    return(.ext_load_fail(con, detail))
  }
  # (#29) A file that cannot be opened or read must be answered with
  # EXTAB_ERROR, or the server waits for ever. See .ext_load_fail.
  fh <- NULL
  on.exit(if (!is.null(fh)) try(close(fh), silent = TRUE), add = TRUE)
  err <- NULL
  withCallingHandlers(
    tryCatch({
      fh <- .open_ext_file(con, load_from, "rb", check_root = TRUE)
      repeat {
        data <- readBin(fh, "raw", block)
        if (length(data) > 0)
          .sw_wr(con, c(.pack_i32(.SW$EXTAB_DATA), .pack_i32(length(data)), data))
        if (length(data) < block) break        # short block = EOF
      }
    }, error = function(e) if (is.null(err)) err <<- e),
    warning = function(w) {                    # the OS error text is in the warning
      if (is.null(err)) err <<- w
      invokeRestart("muffleWarning")
    })
  if (!is.null(err)) {
    m <- conditionMessage(err)
    return(.ext_load_fail(con, m))
  }
  close(fh)
  .sw_wr(con, .pack_i32(.SW$EXTAB_DONE)); .sw_fl(con)
}

# (#292) The EXTAB_ERROR answer to a load request: exactly 12 bytes, the
# int32 status and two strings of 2 bytes, each with an int16 length. Live NPS
# 11.2 and 7.2 (raw capture in issue #292): after the status the server reads
# 8 more bytes and takes byte 13 as a NEW command. The old frame (status +
# message + file name) was longer, so the server ended the session with
# "Socket command type g unknown". This frame keeps the session. The server
# never shows the two strings: the local reason stays local. (Fixed frame:
# no path and no errno goes to the server, #51.)
.SW_EXT_LOAD_ERROR_FRAME <- c(.pack_i32(2L), .pack_i16(2L), charToRaw("ER"),
                              .pack_i16(2L), charToRaw("OR"))

# (#29, #292) Answer the server's load request with EXTAB_ERROR. Never sends
# DONE: that reads as an empty file. The local reason is kept in
# con$ext_load_err and goes into the error that sw_query() raises at 'Z',
# with the server's own text. The function returns: sw_query() reads the rest
# of the answer with the normal framing ('x', the log-file exchange 'e', 'E',
# 'Z'), so the connection stays in step and open. A close here would come
# while the server still runs the statement, and that restarts NPS 7.2 (#188).
# Guard: when the server does not reach 'Z' within smartwire.drain_seconds,
# sw_query() sends the cancel request at half of it, again at the full
# deadline, and only then closes (see the smartwire_timeout case there).
.ext_load_fail <- function(con, msg) {
  if (is.null(con$ext_load_err)) con$ext_load_err <- msg   # keep the FIRST
  .sw_wr(con, .SW_EXT_LOAD_ERROR_FRAME); .sw_fl(con)
  .sw_start_drain(con)
  invisible(NULL)
}

.ext_receive_log <- function(con) {
  dir <- trimws(.raw_str(.sw_read(con, .sw_read_len(con, "log directory length"))))
  # NUL counted in the length — .raw_str truncates at it
  name <- .sw_read_cstr(con, "log file name")     # (#95) capped
  type <- .unpack_i32(.sw_read(con, 4))
  suffix <- c("1" = ".nzlog", "2" = ".nzbad", "3" = ".nzstats")[as.character(type)]
  if (is.na(suffix)) suffix <- ".log"
  # A refusal must NOT return early: the log stream is already in flight and
  # abandoning it mid-message desyncs the connection. Drain to the terminator
  # either way and write nothing.
  log_path <- file.path(dir, paste0(rawToChar(name), suffix))
  # (#524) With local_data_dir set, the server's log directory (/tmp by
  # default) lies outside it. Containment would refuse it and fail a load that
  # the server had already committed, so a retry would load the rows twice.
  # Write the same base name INSIDE local_data_dir instead. A log file is a
  # courtesy: when it cannot be written, skip it with a warning and never fail
  # the load (the Go #333 rule).
  if (!is.null(con$local_data_dir)) log_path <- file.path(con$local_data_dir, basename(log_path))
  prev_refused <- con$ext_refused
  log_to <- .checked_ext_path(con, log_path)
  # (#656, owner decision) The server names the log file too: it opens
  # exclusive, so it never replaces a file, never appends and never follows a
  # symlink. When the name exists, the log goes to a fresh name, and the
  # warning names it. The load still succeeds.
  fh <- tryCatch({
    lo <- tryCatch(.open_ext_log(con, log_to), error = function(e) {
      if (!grepl("^external-table path refused", conditionMessage(e))) stop(e)
      .ext_refuse(con, conditionMessage(e))
      list(fh = file(nullfile(), "ab"), used = NULL)
    })
    if (!is.null(lo$used) && !identical(lo$used, log_to))
      .sw_warn("the server's log file '", log_to, "' exists; the log was written to '", lo$used, "'")
    lo$fh
  }, error = function(e) {
    # An open that fails (a directory with that name, no rights): the log
    # stream is in flight, so drain it into the null device below.
    con$ext_refused <- prev_refused
    .sw_warn("the server's log file '", log_path, "' was not written: ", conditionMessage(e))
    file(nullfile(), "ab")
  })
  if (!identical(con$ext_refused, prev_refused)) {
    why <- con$ext_refused
    con$ext_refused <- prev_refused         # a log problem must not fail the load
    .sw_warn("the server's log file '", log_path, "' was not written: ", why)
  }
  repeat {
    n <- .unpack_i32(.sw_read(con, 4))
    if (n == 0) break                      # zero length = end of file stream
    writeBin(.sw_read(con, n), fh)
  }
  close(fh)
}

# ---- dbos tuple decoding ----------------------------------------------------------
# DBOS is the appliance's storage/execution engine. Its tuples are
# LITTLE-endian (unlike the big-endian envelope): fixed-size fields at byte
# offsets from record start; variable-size fields appended after
# fixed_fields_size, each prefixed with a little-endian u16 that INCLUDES
# its own two bytes, padded to even length. Null bitmap at record offset 2,
# bit k = PHYSICAL field k, LSB-first per byte. CHAR/VARCHAR carry the
# STORED encoding (LATIN9) regardless of session nz_encoding; N-types and
# JSON are UTF-8.

.le16 <- function(b, o) as.integer(b[o + 1]) + as.integer(b[o + 2]) * 256L
.le32 <- function(b, o) {
  v <- as.numeric(b[o + 1]) + as.numeric(b[o + 2]) * 256 +
       as.numeric(b[o + 3]) * 65536 + as.numeric(b[o + 4]) * 16777216
  if (v >= 2147483648) v <- v - 4294967296
  v
}
# 64-bit little-endian as EXACT decimal string via base-1e7 digit arithmetic
# (R doubles only hold 53 bits — sprintf would round large BIGINTs).
.le64_str <- function(b, o) {
  words <- c(.le32u(b, o + 4), .le32u(b, o))       # hi, lo (unsigned)
  neg <- words[1] >= 2147483648
  if (neg) {  # two's complement: invert and add one, in 32-bit halves
    words <- 4294967295 - words
    words[2] <- words[2] + 1
    if (words[2] > 4294967295) { words[2] <- 0; words[1] <- words[1] + 1 }
  }
  s <- .big_from_words(words)
  if (neg && s != "0") paste0("-", s) else s
}
.le32u <- function(b, o) {
  as.numeric(b[o + 1]) + as.numeric(b[o + 2]) * 256 +
    as.numeric(b[o + 3]) * 65536 + as.numeric(b[o + 4]) * 16777216
}
# big integer from 32-bit words (most significant first) → decimal string.
# Digit vector in base 1e4: the multiply-by-2^32 step then peaks at
# 9999 * 2^32 + carry ≈ 4.3e13, comfortably inside double's exact-integer
# range (2^53). Base 1e7 overflows it — caught by a live numeric(30,5) test.
.big_from_words <- function(words) {
  digits <- 0                                   # little-endian base-1e4 vector
  for (w in words) {
    # digits = digits * 2^32 + w
    carry <- w
    for (i in seq_along(digits)) {
      t <- digits[i] * 4294967296 + carry
      digits[i] <- t %% 1e4
      carry <- t %/% 1e4
    }
    while (carry > 0) { digits <- c(digits, carry %% 1e4); carry <- carry %/% 1e4 }
  }
  n <- length(digits)
  paste0(format(digits[n], scientific = FALSE),
         paste(sprintf("%04d", rev(digits[-n])), collapse = ""))
}

.dbos_parse <- function(body) {
  hdr <- vapply(0:8, function(i) .le32be(body, i * 4L), numeric(1))
  num <- as.integer(hdr[9])
  d <- list(nulls_allowed = hdr[2], fixed_fields_size = as.integer(hdr[7]),
            num_fields = num, type = integer(num), size = integer(num),
            offset = integer(num), phys = integer(num), fixed = logical(num))
  pos <- 36L
  for (i in seq_len(num)) {
    f <- vapply(0:8, function(k) .le32be(body, pos + k * 4L), numeric(1))
    pos <- pos + 36L
    # A Netezza row holds at most 64 KiB; the size drives CHAR padding (#56).
    if (f[2] < 0 || f[2] > 65536)
      stop(sprintf("malformed row descriptor: field size %.0f out of range", f[2]))
    d$type[i] <- f[1]; d$size[i] <- f[2]; d$offset[i] <- f[4]
    d$phys[i] <- f[5]; d$fixed[i] <- f[8] != 0
  }
  d   # trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped
}
.le32be <- function(b, o) {   # big-endian i32 at 0-based offset (descriptor ints)
  v <- as.numeric(b[o + 1]) * 16777216 + as.numeric(b[o + 2]) * 65536 +
       as.numeric(b[o + 3]) * 256 + as.numeric(b[o + 4])
  if (v >= 2147483648) v <- v - 4294967296
  v
}

.dbos_field_pos <- function(d, rec, i) {
  if (d$fixed[i]) return(d$offset[i])
  p <- d$fixed_fields_size
  k <- d$offset[i]                        # offset holds the varying INDEX here
  # #72: bound the server-chosen index and make each step move forward
  # inside the record, as Perl .dbos_field_pos does (#59).
  if (k < 0 || k > d$num_fields) stop(sprintf("malformed row: varying index %d out of range", k))
  while (k > 0) {
    if (p < 0 || p + 2 > length(rec)) stop(sprintf("malformed row: varying field at %d past record end %d", p, length(rec)))
    len <- .le16(rec, p)
    if (len < 2) stop(sprintf("malformed row: varying field length %d at %d", len, p))
    p <- p + if (len %% 2 == 0) len else len + 1L   # records pad to even
    k <- k - 1L
  }
  p
}

# enc (#955) is the decode of CHAR, VARCHAR and VARFIXEDCHAR: "latin9" (also
# for NULL), "latin1" or "utf8". names are the column names for the error text.
.dbos_decode <- function(d, body, cols, enc = "latin9", names = NULL, json_enc = "auto") {
  rec_len <- .unpack_i32(body[1:4])
  rec <- body[5:(4 + rec_len)]
  row <- rep(NA_character_, cols)
  for (i in seq_len(min(cols, d$num_fields))) {
    ph <- d$phys[i]
    if (d$nulls_allowed != 0 &&
        bitwAnd(bitwShiftR(as.integer(rec[3 + ph %/% 8]), ph %% 8L), 1L) == 1L)
      next                                # stays NA = SQL NULL
    pos <- .dbos_field_pos(d, rec, i)
    flen <- d$size[i]
    t <- d$type[i]
    row[i] <-
      if (t == .SW$T_INT1) {
        v <- as.integer(rec[pos + 1]); as.character(if (v > 127) v - 256L else v)
      } else if (t == .SW$T_INT2) {
        v <- .le16(rec, pos); as.character(if (v >= 32768) v - 65536L else v)
      } else if (t == .SW$T_INT) {
        format(.le32(rec, pos), scientific = FALSE)
      } else if (t == .SW$T_INT8) {
        .le64_str(rec, pos)
      } else if (t == .SW$T_DOUBLE) {
        .trim_float(readBin(rec[(pos + 1):(pos + 8)], "double", 1, 8, endian = "little"))
      } else if (t == .SW$T_FLOAT) {
        # (#455) REAL is a 4-byte float: print the shortest text that reads
        # back as the same float ("0.1"), not the widened double.
        .trim_float(readBin(rec[(pos + 1):(pos + 4)], "double", 1, 4, endian = "little"),
                    single = TRUE)
      } else if (t == .SW$T_BOOL) {
        if (as.integer(rec[pos + 1]) == 0) "false" else "true"
      } else if (t == .SW$T_CHAR) {
        .sw_char_decode(rec[(pos + 1):(pos + flen)], enc, i, names[i])   # fixed width
      } else if (t %in% c(.SW$T_VARCHAR, .SW$T_VARFIXEDCHAR)) {
        len <- .le16(rec, pos) - 2L                  # length includes itself
        # len == 0 must yield "": R's a:b range DESCENDS when b < a, so the
        # old slice returned two stray bytes (the next field's length) and
        # every empty VARCHAR decoded as garbage.
        s <- if (len > 0L) .sw_char_decode(rec[(pos + 3):(pos + 2 + len)], enc, i, names[i]) else ""
        # (#955) Pad with paste0(), not formatC(): formatC() drops the UTF-8
        # mark of the string, so a C locale shows the bytes as escapes.
        if (t == .SW$T_VARFIXEDCHAR && nchar(s) < flen)
          s <- paste0(s, strrep(" ", flen - nchar(s)))
        s
      } else if (t %in% c(.SW$T_JSON, .SW$T_JSONB, .SW$T_JSONPATH)) {
        # (#1063, rule 9.11) No fixed encoding on the wire: UTF-8, else
        # LATIN9, or the one decode that json_encoding forces.
        len <- .le16(rec, pos) - 2L
        if (len > 0L) .sw_json_decode(rec[(pos + 3):(pos + 2 + len)], json_enc, i, names[i],
                                      .SW_UTF8_TYPE_WHAT[[as.character(t)]]) else ""
      } else if (t %in% c(.SW$T_NCHAR, .SW$T_NVARCHAR)) {
        len <- .le16(rec, pos) - 2L                  # UTF-8 on the wire
        # (#1004) These types are always UTF-8 on the wire, whatever
        # char_varchar_encoding says. Bytes that are not valid UTF-8 are an
        # error (22021) that names the column, never a silent bad string.
        s <- if (len > 0L) .sw_utf8_strict(rec[(pos + 3):(pos + 2 + len)], i, names[i],
                                            .SW_UTF8_TYPE_WHAT[[as.character(t)]]) else ""
        if (t == .SW$T_NCHAR) {                      # pad in CHARS (size = n chars)
          # (#455) Measured live on NPS 7.2 and 11.2: the size of NCHAR(n) is n
          # characters, not 4 * n bytes. flen %/% 4 padded NCHAR(6) to 1.
          want <- flen
          if (nchar(s) < want) s <- paste0(s, strrep(" ", want - nchar(s)))
        }
        s
      } else if (t %in% c(.SW$T_BINARY, .SW$T_VARBINARY, .SW$T_GEOMETRY)) {
        len <- .le16(rec, pos) - 2L
        # (#454) Hex text. R strings cannot hold a NUL byte, and rawToChar()
        # failed on 0x00 values; binary is not text anyway.
        if (len > 0L) paste(sprintf("%02x", as.integer(rec[(pos + 3):(pos + 2 + len)])),
                            collapse = "") else ""
      } else if (t == .SW$T_DATE) {                  # int32 days since 2000-01-01
        ymd <- .j2date(.le32(rec, pos) + .date2j(2000, 1, 1))
        .fmt_date(ymd)
      } else if (t == .SW$T_TIME) {
        .fmt_time_us(rec, pos)
      } else if (t == .SW$T_TIMESTAMP) {             # int64 µs since 2000-01-01
        # (#791) Exact seconds and microseconds, not one double: a double
        # is exact only below 2^53 us (about 285 years from 2000), so the
        # microseconds were lost and 9999-12-31 23:59:59.999999 rolled
        # to year 10000.
        sm <- .le64_sm(rec, pos)
        days <- floor(sm[1] / 86400)
        ymd <- .j2date(days + .date2j(2000, 1, 1))
        .fmt_date(ymd, .fmt_time_sm(sm[1] - days * 86400, sm[2]))
      } else if (t == .SW$T_INTERVAL) {              # int64 µs + int32 months
        sm <- .le64_sm(rec, pos); months <- .le32(rec, pos + 8L)
        .fmt_interval_sm(sm[1], sm[2], months)
      } else if (t == .SW$T_TIMETZ) {                # int64 µs + int32 zone secs
        sm <- .le64_sm(rec, pos); zone <- .le32(rec, pos + 8L)
        zh <- abs(zone) %/% 3600; zm <- (abs(zone) %% 3600) %/% 60
        paste0(.fmt_time_sm(sm[1], sm[2]), if (zone <= 0) "+" else "-", sprintf("%02d", zh),
               if (zm != 0) sprintf(":%02d", zm) else "")
      } else if (t == .SW$T_NUMERIC) {
        # size packs precision/scale; value is 1/2/4 little-endian 32-bit
        # words, MOST significant word first, two's complement — exact via
        # the same digit-vector arithmetic as INT8.
        prec <- bitwAnd(bitwShiftR(d$size[i], 8L), 0x7FL)
        scale <- bitwAnd(d$size[i], 0xFFL)
        words <- if (prec <= 9) 1L else if (prec <= 18) 2L else 4L
        ws <- vapply(seq_len(words) - 1L,
                     function(w) .le32u(rec, pos + w * 4L), numeric(1))
        neg <- ws[1] >= 2147483648
        if (neg) {                                    # two's complement
          ws <- 4294967295 - ws
          ws[words] <- ws[words] + 1
          k <- words
          while (k > 1 && ws[k] > 4294967295) { ws[k] <- 0; ws[k - 1] <- ws[k - 1] + 1; k <- k - 1 }
        }
        s <- .big_from_words(ws)
        .fmt_decimal(s, scale, neg)
      } else if (t == .SW$T_UNKNOWN) {
        # (#1004) An untyped literal (type 18). NPS sends it like VARCHAR, in
        # the database encoding (measured 2026-12-11), so it decodes through
        # char_varchar_encoding as the Python driver does.
        len <- max(.le16(rec, pos) - 2L, 0L)
        if (len > 0L) .sw_char_decode(rec[(pos + 3):(pos + 2 + len)], enc, i, names[i]) else ""
      } else {                                        # another type code: varying text
        # (#1004) Strict UTF-8: invalid bytes must never reach the caller.
        len <- max(.le16(rec, pos) - 2L, 0L)
        if (len > 0L) .sw_utf8_strict(rec[(pos + 3):(pos + 2 + len)], i, names[i],
                                      sprintf("a value of type code %d", t)) else ""
      }
  }
  row
}

# int64 LE as numeric. Exact only for |v| < 2^53. Do NOT use it for a
# microsecond count: the NPS range 0001 to 9999 is far above 2^53 us (#791).
.le64_num <- function(b, o) {
  lo <- .le32u(b, o); hi <- .le32u(b, o + 4)
  if (hi >= 2147483648) (hi - 4294967296) * 4294967296 + lo
  else hi * 4294967296 + lo
}

# (#791) int64 LE microseconds as c(seconds, micro), micro in [0, 1e6), so
# that value = seconds * 1e6 + micro, both exact. 2^32 = 4294 * 1e6 + 967296,
# so value = (hi * 4294) * 1e6 + (hi * 967296 + lo). Both parts stay below
# 2^53 for every int64, and the division carries the whole seconds.
.le64_sm <- function(b, o) {
  lo <- .le32u(b, o); hi <- .le32u(b, o + 4)
  if (hi >= 2147483648) hi <- hi - 4294967296
  a <- hi * 4294
  r <- hi * 967296 + lo
  carry <- floor(r / 1e6)
  micro <- r - carry * 1e6
  if (micro < 0) { micro <- micro + 1e6; carry <- carry - 1 }
  if (micro >= 1e6) { micro <- micro - 1e6; carry <- carry + 1 }
  c(a + carry, micro)
}

# LATIN9 (ISO 8859-15) → UTF-8 string. LATIN9 == LATIN1 except 8 positions.
#
# Done as a pure BYTE→BYTE mapping, deliberately. The readable version
# (Encoding<-"latin1"; enc2utf8(); chartr() to patch the eight differing
# positions) is locale-dependent and FAILS OUTRIGHT on a non-UTF-8 host: under
# a C locale chartr() cannot take UTF-8 arguments and aborts the decode with
# "invalid multibyte string", so every CHAR/VARCHAR read from a real-table scan
# errors. A driver's decoding must not depend on the operator's locale, and the
# byte table has no locale input at all. (The write path has the mirror-image
# problem — see .sw_utf8_bytes.)
#
# Every byte 0x00-0x7F is itself; 0x80-0xFF is the LATIN1 code point, whose
# UTF-8 form is the standard two-byte encoding; the eight LATIN9-specific
# positions below override that with their real code points.
# (#955) LATIN1: byte b (>= 0x80) is code point b -> 2-byte UTF-8.
.LATIN1_HIGH <- local({
  tbl <- lapply(128:255, function(b) as.raw(c(
    bitwOr(192L, bitwShiftR(b, 6L)),
    bitwOr(128L, bitwAnd(b, 63L))
  )))
  names(tbl) <- as.character(128:255)
  tbl
})
.LATIN9_HIGH <- local({
  tbl <- .LATIN1_HIGH
  # the eight positions where LATIN9 differs from LATIN1
  tbl[["164"]] <- as.raw(c(0xE2, 0x82, 0xAC))  # 0xA4 EURO SIGN        U+20AC
  tbl[["166"]] <- as.raw(c(0xC5, 0xA0))        # 0xA6 S with caron     U+0160
  tbl[["168"]] <- as.raw(c(0xC5, 0xA1))        # 0xA8 s with caron     U+0161
  tbl[["180"]] <- as.raw(c(0xC5, 0xBD))        # 0xB4 Z with caron     U+017D
  tbl[["184"]] <- as.raw(c(0xC5, 0xBE))        # 0xB8 z with caron     U+017E
  tbl[["188"]] <- as.raw(c(0xC5, 0x92))        # 0xBC OE ligature      U+0152
  tbl[["189"]] <- as.raw(c(0xC5, 0x93))        # 0xBD oe ligature      U+0153
  tbl[["190"]] <- as.raw(c(0xC5, 0xB8))        # 0xBE Y with diaeresis U+0178
  tbl
})

.latin9 <- function(bytes, high = .LATIN9_HIGH) {
  iv <- as.integer(bytes)
  if (!any(iv > 127L)) {                       # pure ASCII: identical in UTF-8
    s <- rawToChar(bytes)
    Encoding(s) <- "UTF-8"
    return(s)
  }
  out <- vector("list", length(iv))
  for (i in seq_along(iv)) {
    b <- iv[i]
    out[[i]] <- if (b < 128L) bytes[i] else high[[as.character(b)]]
  }
  s <- rawToChar(unlist(out))
  Encoding(s) <- "UTF-8"
  s
}

# (#955) The accepted values of char_varchar_encoding: the spellings of the
# Python driver. The match ignores case.
.SW_CHAR_ENCODINGS <- c("latin9" = "latin9", "latin-9" = "latin9",
                        "iso-8859-15" = "latin9", "latin1" = "latin1",
                        "latin" = "latin1", "iso-8859-1" = "latin1",
                        "utf8" = "utf8", "utf-8" = "utf8")

# (#955) The canonical encoding of a char_varchar_encoding value. An unknown
# value is an error: a silent fall back to LATIN9 gives wrong characters with
# no sign. sw_connect() calls this before any network I/O.
.sw_char_encoding <- function(v) {
  if (is.character(v) && length(v) == 1L && !is.na(v)) {
    enc <- .SW_CHAR_ENCODINGS[tolower(v)]
    if (!is.na(enc)) return(unname(enc))
  }
  stop("smartwire: invalid char_varchar_encoding ",
       paste(deparse(v), collapse = " "),
       "; allowed values: latin9 (default), latin-9, iso-8859-15, latin1, latin, ",
       "iso-8859-1, utf8, utf-8; no connection was opened", call. = FALSE)
}

# (#955) The 0-based offset of the first byte that does not start a valid
# UTF-8 sequence. Only the error path calls it, so speed does not matter.
.sw_utf8_bad_at <- function(bytes) {
  n <- length(bytes); at <- 1L
  while (at <= n) {
    b <- as.integer(bytes[at])
    len <- if (b < 0x80L) 1L else if (b >= 0xC2L && b <= 0xDFL) 2L
           else if (b >= 0xE0L && b <= 0xEFL) 3L else if (b >= 0xF0L && b <= 0xF4L) 4L
           else 0L
    if (len == 0L || at + len - 1L > n ||
        !validUTF8(rawToChar(bytes[at:(at + len - 1L)])))
      return(at - 1L)
    at <- at + len
  }
  NA_integer_
}

# (#955) Decode the bytes of one CHAR, VARCHAR or VARFIXEDCHAR value with the
# encoding of the connection. The result is marked UTF-8. Under utf8, bytes
# that are not valid UTF-8 stop with a "smartwire_decode_error" (SQLSTATE
# 22021) that names the column. An R string with such bytes would print as
# escapes or turn into U+FFFD later, and the caller would not see the fault.
# The caller (.sw_decode_guard) reads the answer to 'Z' before it raises.
.sw_char_decode <- function(bytes, enc, col = NA_integer_, name = NULL) {
  if (is.null(enc) || identical(enc, "latin9")) return(.latin9(bytes))
  if (identical(enc, "latin1")) return(.latin9(bytes, .LATIN1_HIGH))
  if (!identical(enc, "utf8"))
    stop("smartwire: internal error: unknown CHAR/VARCHAR encoding ", enc, call. = FALSE)
  .sw_utf8_strict(bytes, col, name, "a CHAR or VARCHAR value",
                  "; set char_varchar_encoding to the encoding of the database")
}

# (#1063) The accepted values of json_encoding; the match ignores case. An
# unknown value is an error before any network I/O, never a silent "auto".
.SW_JSON_ENCODINGS <- c("auto" = "auto", "utf8" = "utf8", "utf-8" = "utf8",
                        "latin9" = "latin9", "latin-9" = "latin9", "iso-8859-15" = "latin9")
.sw_json_encoding <- function(v) {
  if (is.character(v) && length(v) == 1L && !is.na(v)) {
    enc <- .SW_JSON_ENCODINGS[tolower(v)]
    if (!is.na(enc)) return(unname(enc))
  }
  stop("smartwire: invalid json_encoding ", paste(deparse(v), collapse = " "),
       "; allowed values: auto (default), utf8, latin9; no connection was opened",
       call. = FALSE)
}

# (#1063) The type OIDs of JSON, JSONB and JSONPATH in a row descriptor, for
# the text-row path.
.SW_JSON_OID_WHAT <- list("2652" = "a JSON value", "2653" = "a JSONB value",
                          "2654" = "a JSONPATH value")

# (#1063, rule 9.11) Decode the bytes of one JSON, JSONB or JSONPATH value.
# auto: UTF-8 when the bytes are valid UTF-8, else LATIN9 (every byte has a
# LATIN9 character, so this never fails). utf8: strict, 22021 for invalid
# bytes. latin9: always LATIN9.
.sw_json_decode <- function(bytes, json_enc, col = NA_integer_, name = NULL, what = "a JSON value") {
  if (identical(json_enc, "latin9")) return(.latin9(bytes))
  if (identical(json_enc, "utf8"))
    return(.sw_utf8_strict(bytes, col, name, what,
                           "; json_encoding is utf8, set it to auto or latin9"))
  if (!is.null(json_enc) && !identical(json_enc, "auto"))
    stop("smartwire: internal error: unknown JSON encoding ", json_enc, call. = FALSE)
  s <- rawToChar(bytes)
  if (!validUTF8(s)) return(.latin9(bytes))
  Encoding(s) <- "UTF-8"
  s
}

# (#1004) The words for the value in the error text of each UTF-8 type.
.SW_UTF8_TYPE_WHAT <- list("25" = "an NCHAR value", "26" = "an NVARCHAR value",
                           "30" = "a JSON value", "31" = "a JSONB value",
                           "32" = "a JSONPATH value")

# (#955, #1004) The bytes of one value as an R string marked UTF-8. Bytes that
# are not valid UTF-8 stop with a "smartwire_decode_error" (SQLSTATE 22021)
# that names the column, the kind of value and the first bad offset, never the
# bytes (values can be personal data). An R string with such bytes would print
# as escapes or turn into U+FFFD later, and the caller would not see the
# fault. The caller (.sw_decode_guard) reads the answer to 'Z' before it
# raises, and the error does not mark the transaction failed.
.sw_utf8_strict <- function(bytes, col = NA_integer_, name = NULL, what = "a value", hint = "") {
  s <- rawToChar(bytes)
  if (!validUTF8(s)) {
    at <- .sw_utf8_bad_at(bytes)
    if (is.na(at)) at <- 0L
    where <- if (is.null(name) || is.na(name)) sprintf("column %d", col)
             else sprintf("column %d (%s)", col, name)
    msg <- sprintf("%s: the bytes of %s are not valid UTF-8 (byte 0x%02X at byte offset %d)%s (SQLSTATE 22021)",
                   where, what, as.integer(bytes[at + 1L]), at, hint)
    stop(structure(class = c("smartwire_decode_error", "error", "condition"),
                   list(message = msg, call = NULL, sqlstate = "22021")))
  }
  Encoding(s) <- "UTF-8"
  s
}

# (#455) The shortest text that reads back as the same number: 17 digits at
# most for a double, 9 for a single (REAL). digits = 15 lost the last digits of
# 1.0000000000000002, and a plain format() printed 1.5e300 with 300 digits.
# Plain notation between 1e-4 and 1e15, exponent form outside.
.f32 <- function(x)
  readBin(writeBin(x, raw(), size = 4L, endian = "little"), "numeric", size = 4L,
          endian = "little")
.trim_float <- function(v, single = FALSE) {
  if (!is.finite(v)) return(format(v))
  for (d in seq_len(if (single) 9L else 17L)) {
    s <- sprintf(paste0("%.", d, "g"), v)
    back <- as.numeric(s)
    if (if (single) .f32(back) == v else back == v) break
  }
  if (grepl("e", s, fixed = TRUE) && abs(v) >= 1e-4 && abs(v) < 1e15)
    s <- format(back, digits = d, scientific = FALSE, trim = TRUE)
  s
}

# (#455) A date as the server prints it: a year before 1 is "0044-03-15 BC"
# (the year in ymd is astronomical: 0 is 1 BC). A time of day goes before BC.
.fmt_date <- function(ymd, time = NULL) {
  bc <- ymd[1] <= 0
  d <- sprintf("%04.0f-%02.0f-%02.0f", if (bc) 1 - ymd[1] else ymd[1], ymd[2], ymd[3])
  paste0(d, if (!is.null(time)) paste0(" ", time), if (bc) " BC")
}

# (#455) An interval as NPS prints it: "-1 day -02:00:00", "1 year 2 mons".
# Each part keeps its own sign; the time part was printed with abs() before.
.fmt_interval <- function(us, months) {
  parts <- character(0)
  if (months != 0) {
    y <- trunc(months / 12); m <- months - y * 12
    if (y != 0) parts <- c(parts, sprintf("%.0f %s", y, if (abs(y) == 1) "year" else "years"))
    if (m != 0) parts <- c(parts, sprintf("%.0f %s", m, if (abs(m) == 1) "mon" else "mons"))
  }
  days <- trunc(us / 86400e6); rem <- us - days * 86400e6
  if (days != 0) parts <- c(parts, sprintf("%.0f %s", days, if (abs(days) == 1) "day" else "days"))
  if (rem != 0 || !length(parts))
    parts <- c(parts, paste0(if (rem < 0) "-", .fmt_time(abs(rem))))
  paste(parts, collapse = " ")
}

# INTERVAL from exact seconds and microseconds (value = sec * 1e6 + micro).
# Works on the magnitude, then puts the sign on the day part and the time
# part, as .fmt_interval does for a small value.
.fmt_interval_sm <- function(sec, micro, months) {
  neg <- sec < 0
  if (neg) {                                   # magnitude of -(sec*1e6 + micro)
    if (micro > 0) { sec <- -sec - 1; micro <- 1e6 - micro } else sec <- -sec
  }
  parts <- character(0)
  if (months != 0) {
    y <- trunc(months / 12); m <- months - y * 12
    if (y != 0) parts <- c(parts, sprintf("%.0f %s", y, if (abs(y) == 1) "year" else "years"))
    if (m != 0) parts <- c(parts, sprintf("%.0f %s", m, if (abs(m) == 1) "mon" else "mons"))
  }
  days <- sec %/% 86400; rem <- sec - days * 86400
  if (days != 0) parts <- c(parts, sprintf("%.0f %s", if (neg) -days else days,
                                           if (days == 1) "day" else "days"))
  if (rem != 0 || micro != 0 || !length(parts))
    parts <- c(parts, paste0(if (neg) "-", .fmt_time_sm(rem, micro)))
  paste(parts, collapse = " ")
}

.fmt_decimal <- function(digits_str, scale, neg) {
  if (scale == 0) return(paste0(if (neg) "-" else "", digits_str))
  if (nchar(digits_str) <= scale)
    digits_str <- paste0(strrep("0", scale + 1 - nchar(digits_str)), digits_str)
  split <- nchar(digits_str) - scale
  paste0(if (neg) "-" else "", substr(digits_str, 1, split), ".",
         substr(digits_str, split + 1, nchar(digits_str)))
}

.fmt_time <- function(us) {
  s <- us %/% 1e6; frac <- us %% 1e6
  t <- sprintf("%02d:%02d:%02d", s %/% 3600, (s %% 3600) %/% 60, s %% 60)
  if (frac != 0) t <- paste0(t, ".", sub("0+$", "", sprintf("%06d", frac)))
  t
}
.fmt_time_us <- function(rec, pos) { sm <- .le64_sm(rec, pos); .fmt_time_sm(sm[1], sm[2]) }
# Time of day from whole seconds and microseconds (see .le64_sm).
.fmt_time_sm <- function(sec, micro) {
  t <- sprintf("%02d:%02d:%02d", sec %/% 3600, (sec %% 3600) %/% 60, sec %% 60)
  if (micro != 0) t <- paste0(t, ".", sub("0+$", "", sprintf("%06d", micro)))
  t
}

# Julian day conversions (PostgreSQL's date2j/j2date). trunc() gives the
# C-style truncation toward zero the algorithm needs.
.date2j <- function(y, m, d) {
  m12 <- trunc((m - 14) / 12)
  trunc(1461 * (y + 4800 + m12) / 4) + trunc(367 * (m - 2 - 12 * m12) / 12) -
    trunc(3 * trunc((y + 4900 + m12) / 100) / 4) + d - 32075
}
.j2date <- function(jd) {
  l <- jd + 68569
  n <- trunc(4 * l / 146097); l <- l - trunc((146097 * n + 3) / 4)
  i <- trunc(4000 * (l + 1) / 1461001); l <- l + 31 - trunc(1461 * i / 4)
  j <- trunc(80 * l / 2447); day <- l - trunc(2447 * j / 80)
  l <- trunc(j / 11)
  c(100 * (n - 49) + i + l, j + 2 - 12 * l, day)
}

# ---- pure-R MD5 / SHA-256 / base64 (login handshake only) -----------------------
# Base R has no raw-bytes digest, and CRAN may be unreachable in the
# environments we ship to, so both algorithms live here. 32-bit words are
# held as doubles 0..2^32-1; logic ops work on 16-bit halves (R's bitw*
# functions only take signed 32-bit integers). Self-tested in
# test/unit_tests.R against RFC 1321 / FIPS 180-4 vectors.

.w32 <- function(x) x %% 4294967296
.hx <- function(x) x %/% 65536; .lx <- function(x) x %% 65536
.bxor32 <- function(a, b) bitwXor(.hx(a), .hx(b)) * 65536 + bitwXor(.lx(a), .lx(b))
.band32 <- function(a, b) bitwAnd(.hx(a), .hx(b)) * 65536 + bitwAnd(.lx(a), .lx(b))
.bor32  <- function(a, b) bitwOr(.hx(a), .hx(b)) * 65536 + bitwOr(.lx(a), .lx(b))
.bnot32 <- function(a) 4294967295 - a
.rotl32 <- function(x, s) .w32(x * 2^s) + x %/% 2^(32 - s)
.rotr32 <- function(x, s) .rotl32(x, 32 - s)
.shr32  <- function(x, s) x %/% 2^s

.md5 <- function(bytes) {
  S <- c(7,12,17,22, 7,12,17,22, 7,12,17,22, 7,12,17,22,
         5, 9,14,20, 5, 9,14,20, 5, 9,14,20, 5, 9,14,20,
         4,11,16,23, 4,11,16,23, 4,11,16,23, 4,11,16,23,
         6,10,15,21, 6,10,15,21, 6,10,15,21, 6,10,15,21)
  K <- floor(abs(sin(1:64)) * 4294967296)
  bitlen <- length(bytes) * 8
  msg <- c(bytes, as.raw(0x80))
  while (length(msg) %% 64 != 56) msg <- c(msg, as.raw(0))
  lenb <- numeric(8); v <- bitlen
  for (i in 1:8) { lenb[i] <- v %% 256; v <- v %/% 256 }   # little-endian u64
  msg <- c(msg, as.raw(lenb))
  h <- c(0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476)
  for (chunk in seq(1, length(msg), 64)) {
    blk <- msg[chunk:(chunk + 63)]
    M <- vapply(0:15, function(i)
      as.numeric(blk[i*4+1]) + as.numeric(blk[i*4+2])*256 +
      as.numeric(blk[i*4+3])*65536 + as.numeric(blk[i*4+4])*16777216, numeric(1))
    a <- h[1]; b <- h[2]; cc <- h[3]; dd <- h[4]
    for (i in 0:63) {
      if (i < 16)      { f <- .bor32(.band32(b, cc), .band32(.bnot32(b), dd)); g <- i }
      else if (i < 32) { f <- .bor32(.band32(dd, b), .band32(.bnot32(dd), cc)); g <- (5*i + 1) %% 16 }
      else if (i < 48) { f <- .bxor32(.bxor32(b, cc), dd); g <- (3*i + 5) %% 16 }
      else             { f <- .bxor32(cc, .bor32(b, .bnot32(dd))); g <- (7*i) %% 16 }
      tmp <- dd; dd <- cc; cc <- b
      b <- .w32(b + .rotl32(.w32(a + f + K[i + 1] + M[g + 1]), S[i + 1]))
      a <- tmp
    }
    h <- .w32(c(h[1] + a, h[2] + b, h[3] + cc, h[4] + dd))
  }
  out <- numeric(16)
  for (i in 1:4) { v <- h[i]; for (k in 1:4) { out[(i-1)*4+k] <- v %% 256; v <- v %/% 256 } }
  as.raw(out)
}

.sha256 <- function(bytes) {
  K <- c(0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,
         0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,
         0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,
         0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
         0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,
         0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,
         0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,
         0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
         0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,
         0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,
         0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2)
  h <- c(0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
         0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19)
  bitlen <- length(bytes) * 8
  msg <- c(bytes, as.raw(0x80))
  while (length(msg) %% 64 != 56) msg <- c(msg, as.raw(0))
  lenb <- numeric(8); v <- bitlen
  for (i in 8:1) { lenb[i] <- v %% 256; v <- v %/% 256 }    # BIG-endian u64
  msg <- c(msg, as.raw(lenb))
  for (chunk in seq(1, length(msg), 64)) {
    blk <- msg[chunk:(chunk + 63)]
    w <- numeric(64)
    for (i in 0:15) w[i + 1] <-
      as.numeric(blk[i*4+1])*16777216 + as.numeric(blk[i*4+2])*65536 +
      as.numeric(blk[i*4+3])*256 + as.numeric(blk[i*4+4])
    for (i in 17:64) {
      s0 <- .bxor32(.bxor32(.rotr32(w[i-15], 7), .rotr32(w[i-15], 18)), .shr32(w[i-15], 3))
      s1 <- .bxor32(.bxor32(.rotr32(w[i-2], 17), .rotr32(w[i-2], 19)), .shr32(w[i-2], 10))
      w[i] <- .w32(w[i-16] + s0 + w[i-7] + s1)
    }
    a<-h[1]; b<-h[2]; cc<-h[3]; d<-h[4]; e<-h[5]; f<-h[6]; g<-h[7]; hh<-h[8]
    for (i in 1:64) {
      S1 <- .bxor32(.bxor32(.rotr32(e, 6), .rotr32(e, 11)), .rotr32(e, 25))
      ch <- .bxor32(.band32(e, f), .band32(.bnot32(e), g))
      t1 <- .w32(hh + S1 + ch + K[i] + w[i])
      S0 <- .bxor32(.bxor32(.rotr32(a, 2), .rotr32(a, 13)), .rotr32(a, 22))
      mj <- .bxor32(.bxor32(.band32(a, b), .band32(a, cc)), .band32(b, cc))
      t2 <- .w32(S0 + mj)
      hh<-g; g<-f; f<-e; e<-.w32(d + t1); d<-cc; cc<-b; b<-a; a<-.w32(t1 + t2)
    }
    h <- .w32(c(h[1]+a, h[2]+b, h[3]+cc, h[4]+d, h[5]+e, h[6]+f, h[7]+g, h[8]+hh))
  }
  out <- numeric(32)
  for (i in 1:8) { v <- h[i]; for (k in 4:1) { out[(i-1)*4+k] <- v %% 256; v <- v %/% 256 } }
  as.raw(out)
}

.base64 <- function(bytes) {
  T <- strsplit("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", "")[[1]]
  out <- character(0)
  i <- 1
  n <- length(bytes)
  while (i <= n) {
    b1 <- as.numeric(bytes[i]); b2 <- if (i+1 <= n) as.numeric(bytes[i+1]) else 0
    b3 <- if (i+2 <= n) as.numeric(bytes[i+2]) else 0
    v <- b1 * 65536 + b2 * 256 + b3
    out <- c(out, T[v %/% 262144 + 1], T[(v %/% 4096) %% 64 + 1],
             if (i+1 <= n) T[(v %/% 64) %% 64 + 1] else "=",
             if (i+2 <= n) T[v %% 64 + 1] else "=")
    i <- i + 3
  }
  paste(out, collapse = "")
}

# ---- (#988) source() of this file alone ------------------------------------------
# sw_connect() needs R/session.R (the session settings). The package loads
# every file of R/. A script that runs source("R/smartwire.R") gets
# R/session.R from the same folder here, into the same environment, so the
# one source() line of the README and of the tests still gives a working
# driver. `ofile` exists only in the frame of a source() call, so this does
# nothing while R installs the package.
.sw_source_siblings <- function(env) {
  of <- NULL
  for (i in rev(seq_len(sys.nframe()))) {
    of <- get0("ofile", envir = sys.frame(i), inherits = FALSE)
    if (is.character(of) && length(of) == 1L) break
    of <- NULL
  }
  if (is.null(of) || !identical(basename(of), "smartwire.R")) return(invisible(FALSE))
  sib <- file.path(dirname(of), "session.R")
  if (!file.exists(sib)) return(invisible(FALSE))
  source(sib, local = env)
  invisible(TRUE)
}
.sw_source_siblings(environment())
