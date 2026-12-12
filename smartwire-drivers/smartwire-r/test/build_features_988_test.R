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
roots <- grep("sw_load_windows_roots(io->ctx)", csrc, fixed = TRUE)
win_if <- grep("^#(if|ifdef) .*_WIN32", csrc)
stopifnot(length(init) == 1L, length(dflt) == 1L, length(roots) == 1L,
          # the default paths sit in the #else branch of the Windows check
          any(win_if < roots & roots < dflt),
          identical(trimws(csrc[dflt - 1L]), "#else"),
          identical(trimws(csrc[roots + 1L]), "#else"))
cat("ok windows_tls_rules_in_source\n")

cat("ALL BUILD TESTS PASSED\n")
