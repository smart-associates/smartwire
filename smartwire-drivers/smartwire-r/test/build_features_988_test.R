# Offline test (#988): a build of the package without OpenSSL and without
# krb5. The design choice: such a build installs (password login over an
# unsecured session needs no system library), and it REFUSES TLS and Kerberos
# at connect time, before any network I/O. It never gives an unsecured
# session to a caller who asked for TLS.
local({ f <- if (file.exists("test/native_988_helpers.R")) "test/native_988_helpers.R"
             else "native_988_helpers.R"; sys.source(f, envir = globalenv()) })

# 1. The configure switches: a build without the two features says so.
pkg <- build_pkg("bare", env = c("SMARTWIRE_R_WITHOUT_TLS=1", "SMARTWIRE_R_WITHOUT_KERBEROS=1"))
stopifnot(any(grepl("TLS (OpenSSL): no; Kerberos (GSS-API): no", pkg$log, fixed = TRUE)),
          any(grepl("NOTE: no TLS in this build", pkg$log, fixed = TRUE)),
          any(grepl("NOTE: no Kerberos in this build", pkg$log, fixed = TRUE)))
cat("ok build_without_features_says_so\n")

# 2. SMARTWIRE_R_REQUIRE_*: the build stops when the feature cannot be built.
for (v in c("TLS", "KERBEROS")) {
  r <- tryCatch(build_pkg(paste0("req", v), env = c(paste0("SMARTWIRE_R_WITHOUT_", v, "=1"),
                                                     paste0("SMARTWIRE_R_REQUIRE_", v, "=1"))),
                error = function(e) conditionMessage(e))
  stopifnot(is.character(r), grepl(paste0("SMARTWIRE_R_REQUIRE_", v, " is set"), r, fixed = TRUE))
}
cat("ok require_switch_stops_the_build\n")

library(smartwire, lib.loc = pkg$lib)
stopifnot(identical(unname(smartwire:::.sw_caps()), c(TRUE, FALSE, FALSE)))
srv <- fake_tls_start("--mode refuse")

# 3. Levels 2 and 3, the certificate options, require_forward_secrecy and
#    kerberos = TRUE are refused, and no connection is opened.
for (args in list(list(security_level = 2), list(security_level = 3),
                  list(ssl_verify = "ca"), list(ssl_verify = "full"),
                  list(require_forward_secrecy = TRUE))) {
  m <- must_fail(do.call(sw_connect, c(list("localhost", "DB", "USR", "pw", port = srv$port), args)),
                 "asks for TLS")
  stopifnot(grepl("built without TLS", m, fixed = TRUE),
            grepl("does not fall back to an unsecured session", m, fixed = TRUE))
}
m <- must_fail(sw_connect("localhost", "DB", "USR", port = srv$port, kerberos = TRUE),
               "kerberos = TRUE asks for Kerberos login")
stopifnot(grepl("built without Kerberos", m, fixed = TRUE))
Sys.sleep(0.2)
stopifnot(length(srv$log()) == 0L)
cat("ok missing_features_refused_before_io\n")

# 4. A server that requires TLS ('S' at level 0): an error, no login message.
ca <- make_ca("ca-bare"); cert <- make_cert("server-bare", ca, "DNS:localhost")
srv_always <- fake_tls_start("--mode always", cert = cert)
m <- must_fail(sw_connect("localhost", "DB", "USR", "pw", port = srv_always$port),
               "the server requires TLS")
stopifnot(grepl("built without TLS", m, fixed = TRUE))
Sys.sleep(0.2)
stopifnot(!any(grepl("^user|^password|^tls", srv_always$log())))
cat("ok server_that_requires_tls_gives_an_error\n")

# 5. The unsecured password login still works in this build.
con <- sw_connect("localhost", "DB", "USR", "pw", port = srv$port)
stopifnot(identical(sw_query(con, "select 1")$A, "1"), is.null(sw_tls_info(con)))
sw_close(con)
stopifnot(any(srv$log() == "user plain USR"))
cat("ok unsecured_login_works_without_the_features\n")
# 6. The Windows mode of configure (configure.win sets SMARTWIRE_R_WINDOWS).
#    It must write src/Makevars.win (R on Windows ignores src/Makevars), link
#    Winsock and the certificate store API with TLS, and refuse Kerberos
#    when no GSS-API library is named: Rtools has none. The compile test
#    uses the compiler of this host, so this runs on Linux too.
win <- file.path(work, "src_win"); dir.create(win)
for (f in c("configure", "configure.win", "src")) file.copy(file.path(here, f), win, recursive = TRUE)
unlink(file.path(win, "src", c("Makevars", "Makevars.win")))
stopifnot(any(grepl("SMARTWIRE_R_WINDOWS=1", readLines(file.path(win, "configure.win")), fixed = TRUE)))
run_win_configure <- function(env = character(0)) {
  owd <- setwd(win); on.exit(setwd(owd))
  unlink(file.path("src", c("Makevars", "Makevars.win")))
  out <- suppressWarnings(system2("sh", "configure.win", stdout = TRUE, stderr = TRUE,
                                  env = c(paste0("R_HOME=", R.home()), env)))
  list(out = out, mv = if (file.exists("src/Makevars.win")) readLines("src/Makevars.win") else NULL,
       unix_mv = file.exists("src/Makevars"))
}
r <- run_win_configure()
stopifnot(any(grepl("TLS (OpenSSL): yes; Kerberos (GSS-API): no", r$out, fixed = TRUE)),
          any(grepl("Rtools has no GSS-API library", r$out, fixed = TRUE)),
          !is.null(r$mv), !r$unix_mv,
          any(grepl("-DSW_HAVE_TLS", r$mv, fixed = TRUE)),
          !any(grepl("-DSW_HAVE_GSS", r$mv, fixed = TRUE)),
          any(grepl("-lws2_32 -lcrypt32", r$mv, fixed = TRUE)))
# SMARTWIRE_R_REQUIRE_KERBEROS stops the Windows build that has no GSS-API.
r <- run_win_configure("SMARTWIRE_R_REQUIRE_KERBEROS=1")
stopifnot(identical(attr(r$out, "status"), 1L),
          any(grepl("SMARTWIRE_R_REQUIRE_KERBEROS is set", r$out, fixed = TRUE)))
cat("ok windows_configure_mode\n")

# 7. The Windows TLS rules in the C source: OpenSSL must not read a
#    configuration file, and the trust store is the Windows "ROOT" store,
#    never the OpenSSL default paths (a folder that any local user can
#    create on Windows). The live proof runs on the Windows build host.
csrc <- readLines(file.path(here, "src", "smartwire.c"))
init <- grep("OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG", csrc, fixed = TRUE)
dflt <- grep("SSL_CTX_set_default_verify_paths(", csrc, fixed = TRUE)
roots <- grep("sw_load_windows_roots(io->ctx, &no_filter)", csrc, fixed = TRUE)
win_if <- grep("^#(if|ifdef) .*_WIN32", csrc)
stopifnot(length(init) == 1L, length(dflt) == 1L, length(roots) == 1L,
          # the default paths sit in the #else branch of the Windows check
          any(win_if < roots & roots < dflt),
          identical(trimws(csrc[dflt - 1L]), "#else"),
          identical(trimws(csrc[roots + 1L]), "#else"))
# The order of the Windows guards (each check fails when its line is
# removed or moved): the body of a C function is the text from its head to
# the first "}" in column 1.
fn_body <- function(head_re) {
  h <- grep(head_re, csrc)[1L]
  stopifnot(!is.na(h))
  e <- h + which(csrc[(h + 1L):length(csrc)] == "}")[1L]
  csrc[h:e]
}
first <- function(body, pattern) grep(pattern, body, fixed = TRUE)[1L]
# sw_r_io_tls(): the init flag is checked before the first OpenSSL object.
tls_body <- fn_body("^SEXP sw_r_io_tls\\(SEXP ptr")
g <- first(tls_body, "if (!sw_ssl_init_ok) Rf_error(")
stopifnot(!is.na(g), g < first(tls_body, "SSL_CTX_new("))
# sw_r_io_connect(): the Winsock flag is checked before any socket call.
con_body <- fn_body("^SEXP sw_r_io_connect\\(SEXP host_")
g <- first(con_body, "if (!sw_wsa_ok) Rf_error(")
stopifnot(!is.na(g), g < first(con_body, "getaddrinfo("), g < first(con_body, "socket("))
# R_init_smartwire(): WSAStartup and OPENSSL_init_ssl run in it, on Windows,
# and OPENSSL_init_ssl is its first OpenSSL call. No other function calls
# OPENSSL_init_ssl.
init_body <- fn_body("^void R_init_smartwire\\(")
i <- first(init_body, "sw_ssl_init_ok = OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) == 1;")
w <- first(init_body, "sw_wsa_ok = WSAStartup(")
win <- first(init_body, "#if defined(_WIN32) && defined(SW_HAVE_TLS)")
ossl <- grep("\\b(SSL|ERR|X509|OPENSSL|BIO|EVP)_[A-Za-z0-9_]+\\(", init_body)
stopifnot(!is.na(i), !is.na(w), !is.na(win), win < w, win < i, min(ossl) == i,
          length(grep("OPENSSL_init_ssl(", csrc[!grepl("^\\s*(/\\*|\\*)", csrc)],
                      fixed = TRUE)) == 1L)
# (PR #1105 review L-6) A "Disallowed" store that cannot be opened gives a
# warning after the roots load: the fail-open is visible.
nf <- first(tls_body, "if (no_filter && !sw_warned_no_filter)")
stopifnot(!is.na(nf), nf > first(tls_body, "sw_load_windows_roots(io->ctx, &no_filter)"),
          any(grepl("Rf_warning(\"smartwire: ", tls_body[nf + 1L:5L], fixed = TRUE)))
# (PR #1105 review L-8) A failed wait (select() or poll() error) is -1, never
# "ready": sw_poll() returns 1 only when the socket is ready, once for each
# platform. Each caller handles -1 within a few lines with an error, so no
# caller reads it as 0 bytes or as success.
poll_body <- fn_body("^static int sw_poll\\(")
stopifnot(sum(grepl("return 1;", poll_body, fixed = TRUE)) == 2L,
          sum(grepl("return -1;", poll_body, fixed = TRUE)) == 2L)
calls <- setdiff(grep("sw_poll(", csrc, fixed = TRUE), grep("^static int sw_poll\\(", csrc))
stopifnot(length(calls) == 6L)   # (perf) sw_fill() of the batched read is the sixth
for (k in calls) {
  near <- csrc[k:(k + 3L)]
  stopifnot(any(grepl("&werr", near, fixed = TRUE)),
            any(grepl("== -1", near, fixed = TRUE)) ||
              any(grepl("pr == -1", csrc[k:(k + 5L)], fixed = TRUE)))
}
cat("ok windows_tls_rules_in_source\n")

# 8. (PR #1105) An OpenSSL folder with static libraries only: configure must
#    ask pkg-config for the static flags, so that Libs.private (-lz here)
#    reaches the link. A folder with a shared libssl gets the plain flags.
#    When pkg-config --static fails (a Requires.private that is not
#    installed), configure keeps the plain flags: an empty result would lose
#    TLS. Each case runs twice: through pkg-config, and through the folder
#    scan of macOS (SMARTWIRE_R_OPENSSL_DIRS, with no .pc file on the
#    pkg-config path). The libraries here are empty, so the link test
#    fails; the NOTE then names the flags that it tried.
if (nzchar(Sys.which("pkg-config"))) {
  n_cfg <- 0L
  ssl_flags <- function(kind, scan = FALSE) {
    n_cfg <<- n_cfg + 1L
    p <- file.path(work, paste0("ssl_", kind, "_", n_cfg))
    dir.create(file.path(p, "lib", "pkgconfig"), recursive = TRUE)
    dir.create(file.path(p, "include", "openssl"), recursive = TRUE)
    file.create(file.path(p, "include", "openssl", "ssl.h"))
    for (l in c("libssl", "libcrypto"))
      writeBin(charToRaw("!<arch>\n"), file.path(p, "lib", paste0(l, ".a")))
    if (kind == "shared") file.create(file.path(p, "lib", "libssl.so"))
    pc <- function(name, extra) writeLines(c(paste0("prefix=", p), "libdir=${prefix}/lib",
      "includedir=${prefix}/include", paste0("Name: ", name), "Description: test",
      "Version: 3.0.0", extra), file.path(p, "lib", "pkgconfig", paste0(name, ".pc")))
    pc("openssl", "Requires: libssl libcrypto")
    pc("libssl", c("Requires.private: libcrypto", "Libs: -L${libdir} -lssl", "Cflags: -I${includedir}"))
    pc("libcrypto", c("Libs: -L${libdir} -lcrypto", "Libs.private: -lz", "Cflags: -I${includedir}",
                      if (kind == "broken") "Requires.private: zlib-that-is-not-installed"))
    d <- file.path(work, paste0("cfg_", n_cfg)); dir.create(d)
    empty <- file.path(work, paste0("pc_empty_", n_cfg)); dir.create(empty)
    file.copy(file.path(here, c("configure", "src")), d, recursive = TRUE)
    owd <- setwd(d); on.exit(setwd(owd))
    # SMARTWIRE_R_OPENSSL_DIRS is set in both runs. The pkg-config of
    # freedesktop.org (unlike pkgconf) also fails --exists for a missing
    # Requires.private; configure then goes on to the folder scan, which
    # must find the same prefix and keep the same plain flags.
    env <- c(paste0("R_HOME=", R.home()), "PKG_CONFIG_PATH=", "SMARTWIRE_R_WITHOUT_KERBEROS=1",
             paste0("SMARTWIRE_R_OPENSSL_DIRS=", p),
             paste0("PKG_CONFIG_LIBDIR=", if (scan) empty else file.path(p, "lib", "pkgconfig")))
    out <- suppressWarnings(system2("sh", "configure", stdout = TRUE, stderr = TRUE, env = env))
    l <- grep("OpenSSL flags:|The link test used:", out, value = TRUE)
    stopifnot(length(l) == 1L)
    list(flags = l, plain = grepl(paste0("-L", p, "/lib -lssl -lcrypto"), l, fixed = TRUE),
         inc = grepl(paste0("-I", p, "/include"), l, fixed = TRUE))
  }
  for (scan in c(FALSE, TRUE)) {
    st <- ssl_flags("static", scan); sh <- ssl_flags("shared", scan); br <- ssl_flags("broken", scan)
    stopifnot(grepl("-lz", st$flags, fixed = TRUE),
              !grepl("-lz", sh$flags, fixed = TRUE), sh$plain,
              br$plain, br$inc, !grepl("-lz", br$flags, fixed = TRUE))
  }
  cat("ok static_only_openssl_gets_the_static_flags\n")
  cat("ok failed_static_flags_keep_the_plain_flags\n")
} else message("skip static_only_openssl: no pkg-config")

cat("ALL BUILD TESTS PASSED\n")
