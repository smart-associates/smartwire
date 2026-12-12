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
cat("ALL BUILD TESTS PASSED\n")
