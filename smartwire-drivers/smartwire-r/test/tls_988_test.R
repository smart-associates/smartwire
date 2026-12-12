# Offline test (#988): TLS in the R driver, against test/fake_tls_nps.py.
# Every guard has a case that makes it fire, and each refusal also checks the
# log of the fake appliance: after a refusal the driver sent no user name.
#
#   Rscript test/tls_988_test.R        (needs R with a compiler, OpenSSL
#                                       headers, the openssl command, python3)
local({ f <- if (file.exists("test/native_988_helpers.R")) "test/native_988_helpers.R"
             else "native_988_helpers.R"; sys.source(f, envir = globalenv()) })

pkg <- build_pkg("full", env = c("SMARTWIRE_R_REQUIRE_TLS=1"))
library(smartwire, lib.loc = pkg$lib)
stopifnot(isTRUE(smartwire:::.sw_caps()[["tls"]]))
options(smartwire.cancel_seconds = 3, smartwire.drain_seconds = 4)

ca <- make_ca("ca-one"); ca2 <- make_ca("ca-two")
good <- make_cert("server-good", ca, "DNS:localhost,IP:127.0.0.1")
other <- make_cert("server-other", ca, "DNS:other.example")

srv <- fake_tls_start(cert = good)                       # 'S' at level 2 and 3
srv_other <- fake_tls_start(cert = other)
srv_always <- fake_tls_start("--mode always", cert = good)
srv_refuse <- fake_tls_start("--mode refuse")
srv_garbage <- fake_tls_start("--mode garbage")
srv_rsa <- fake_tls_start("--static-rsa", cert = good)
srv_pw <- fake_tls_start("--auth 3", cert = good)

connect <- function(s, ..., host = "localhost")
  suppressMessages(sw_connect(host, "DB", "USR", "pw-988", port = s$port, ...))
no_user <- function(s) !any(grepl("^user|^password", s$log()))
# Connect, run one query, close; the TLS facts of the session.
session_ok <- function(s, ...) {
  con <- connect(s, ...)
  info <- sw_tls_info(con)
  stopifnot(identical(sw_query(con, "select 1")$A, "1"))
  sw_close(con)
  info
}

# 1. Level 3, no verification: a TLS session, and the user name goes inside it.
info <- session_ok(srv, security_level = 3)
stopifnot(info$protocol %in% c("TLSv1.2", "TLSv1.3"), isTRUE(info$forward_secret),
          grepl("BEGIN CERTIFICATE", info$peer_cert_pem, fixed = TRUE))
l <- srv$log()
stopifnot(any(l == "user tls USR"), !any(grepl("plain", l)), any(grepl("^query tls select 1", l)))
cat("ok level_3_is_tls\n")

# 2. The unverified-TLS notice comes once in a session, on the first such connect.
sw_state <- smartwire:::.SW; sw_state$warned_unverified_tls <- NULL
m <- character(0)
for (i in 1:2) withCallingHandlers(sw_close(sw_connect("localhost", "DB", "USR", "pw", port = srv$port,
                                                       security_level = 3)),
  message = function(c) { m <<- c(m, conditionMessage(c)); invokeRestart("muffleMessage") })
stopifnot(sum(grepl("NOT verifying the server certificate", m)) == 1L)
cat("ok unverified_tls_notice_once\n")

# 3. ssl_verify = "ca": the right CA passes; ssl_root_cert alone means "ca";
#    the leaf certificate as the pin passes too.
stopifnot(!is.null(session_ok(srv, security_level = 3, ssl_verify = "ca", ssl_root_cert = ca$cert)))
stopifnot(!is.null(session_ok(srv, security_level = 3, ssl_root_cert = ca$cert)))
stopifnot(!is.null(session_ok(srv, security_level = 3, ssl_verify = "ca", ssl_root_cert = good$cert)))
cat("ok verify_ca_passes_with_the_right_ca_and_with_a_pinned_leaf\n")

# 4. The wrong CA, and no CA at all (the system trust store): refused, and
#    nothing of the login was sent.
for (root in list(ca2$cert, NULL)) {
  srv$reset()
  must_fail(connect(srv, security_level = 3, ssl_verify = "ca", ssl_root_cert = root),
            "TLS certificate verification failed")
  Sys.sleep(0.2); stopifnot(no_user(srv))
}
srv$reset()
must_fail(connect(srv, security_level = 3, ssl_root_cert = ca2$cert),      # the cert alone
          "TLS certificate verification failed")
stopifnot(no_user(srv))
cat("ok wrong_ca_refused_and_nothing_sent\n")

# 5. ssl_verify = "full": the name must match. localhost (DNS SAN) and
#    127.0.0.1 (IP SAN) pass. A certificate of another host is refused with
#    "full" and accepted with "ca", so the refusal is the name check.
stopifnot(!is.null(session_ok(srv, security_level = 3, ssl_verify = "full", ssl_root_cert = ca$cert)))
stopifnot(!is.null(session_ok(srv, security_level = 3, ssl_verify = "full", ssl_root_cert = ca$cert,
                              host = "127.0.0.1")))
srv_other$reset()
m <- must_fail(connect(srv_other, security_level = 3, ssl_verify = "full", ssl_root_cert = ca$cert),
               "TLS certificate verification failed")
stopifnot(grepl("mismatch", m, ignore.case = TRUE), no_user(srv_other))
m <- must_fail(connect(srv_other, security_level = 3, ssl_verify = "full", ssl_root_cert = ca$cert,
                       host = "127.0.0.1"), "TLS certificate verification failed")
stopifnot(grepl("mismatch", m, ignore.case = TRUE))
stopifnot(!is.null(session_ok(srv_other, security_level = 3, ssl_verify = "ca", ssl_root_cert = ca$cert)))
cat("ok verify_full_checks_the_host_name\n")

# 6. A server that refuses TLS ('N'). Level 3, a certificate option and
#    require_forward_secrecy each demand TLS: refused, nothing sent. Level 2
#    alone and level 0 go on in the clear.
for (args in list(list(security_level = 3),
                  list(security_level = 2, ssl_verify = "ca", ssl_root_cert = ca$cert),
                  list(security_level = 2, ssl_root_cert = ca$cert),
                  list(security_level = 0, ssl_root_cert = ca$cert),
                  list(security_level = 0, ssl_verify = "full"),
                  list(security_level = 2, require_forward_secrecy = TRUE),
                  list(security_level = 0, require_forward_secrecy = TRUE))) {
  srv_refuse$reset()
  m <- tryCatch({ do.call(connect, c(list(srv_refuse), args)); NULL },
                error = function(e) conditionMessage(e))
  stopifnot(!is.null(m), grepl("refused TLS|declined TLS", m))
  Sys.sleep(0.1); stopifnot(no_user(srv_refuse), any(srv_refuse$log() == "connect"))
}
srv_refuse$reset()
stopifnot(is.null(session_ok(srv_refuse, security_level = 2)))
stopifnot(any(srv_refuse$log() == "level 2"), any(srv_refuse$log() == "user plain USR"))
srv_refuse$reset()
stopifnot(is.null(session_ok(srv_refuse, security_level = 0)))
stopifnot(any(srv_refuse$log() == "level 0"), any(srv_refuse$log() == "user plain USR"))
cat("ok server_without_tls_is_refused_when_tls_is_required\n")

# 7. Levels against a server that offers TLS: 0 and 1 stay unsecured, 2 is
#    TLS. A certificate option at level 0 asks like level 2.
srv$reset()
stopifnot(is.null(session_ok(srv, security_level = 0)), is.null(session_ok(srv, security_level = 1)))
stopifnot(!any(grepl("tls", srv$log())), all(c("level 0", "level 1") %in% srv$log()))
srv$reset()
stopifnot(!is.null(session_ok(srv, security_level = 2)), any(srv$log() == "user tls USR"))
srv$reset()
stopifnot(!is.null(session_ok(srv, security_level = 0, ssl_root_cert = ca$cert)))
stopifnot(any(srv$log() == "level 2"), any(srv$log() == "user tls USR"))
cat("ok levels_0_1_2_against_a_tls_server\n")

# 8. A server that requires TLS answers 'S' at level 0. The driver starts
#    again on the compiled transport, and the login goes through TLS.
srv_always$reset()
stopifnot(!is.null(session_ok(srv_always, security_level = 0)))
l <- srv_always$log()
stopifnot(sum(l == "connect") == 2L, any(l == "user tls USR"), !any(grepl("user plain", l)))
cat("ok level_0_upgrades_when_the_server_requires_tls\n")

# 9. Bad options stop before any network I/O.
srv$reset()
must_fail(connect(srv, security_level = 3, ssl_verify = "yes-please"), "ssl_verify must be")
must_fail(connect(srv, security_level = 3, ssl_verify = c("ca", "full")), "ssl_verify must be")
must_fail(connect(srv, security_level = 3, ssl_root_cert = file.path(work, "missing.pem")),
          "cannot be read")
must_fail(connect(srv, security_level = 1, ssl_verify = "ca"), "needs TLS")
must_fail(connect(srv, security_level = 1, ssl_root_cert = ca$cert), "needs TLS")
must_fail(connect(srv, security_level = 1, require_forward_secrecy = TRUE), "never asks for TLS")
must_fail(connect(srv, security_level = 3, require_forward_secrecy = "yes"), "must be TRUE or FALSE")
must_fail(connect(srv, security_level = 3, kerberos = NA), "must be TRUE or FALSE")
stopifnot(length(srv$log()) == 0L)
# A file that is no certificate: the connect fails, and never without the check.
junk <- file.path(work, "junk.pem"); writeLines("not a certificate", junk)
srv$reset()
must_fail(connect(srv, security_level = 3, ssl_root_cert = junk), "could not be loaded as a PEM")
Sys.sleep(0.1); stopifnot(no_user(srv))
cat("ok bad_options_stop_before_io\n")

# 10. Forward secrecy. A static-RSA session is reported, and refused with
#     require_forward_secrecy before any login message.
m <- character(0)
con <- withCallingHandlers(sw_connect("localhost", "DB", "USR", "pw", port = srv_rsa$port, security_level = 3),
  message = function(c) { m <<- c(m, conditionMessage(c)); invokeRestart("muffleMessage") })
info <- sw_tls_info(con); sw_close(con)
stopifnot(identical(info$cipher, "AES256-SHA256"), identical(info$forward_secret, FALSE),
          any(grepl("without forward secrecy", m)))
srv_rsa$reset()
must_fail(connect(srv_rsa, security_level = 3, require_forward_secrecy = TRUE),
          "no forward secrecy")
Sys.sleep(0.1); stopifnot(no_user(srv_rsa), any(grepl("^tls", srv_rsa$log())))
stopifnot(isTRUE(session_ok(srv, security_level = 3, require_forward_secrecy = TRUE)$forward_secret))
cat("ok forward_secrecy_reported_and_required\n")

# 11. The TLS 1.2 floor: a server that offers nothing above TLS 1.1 is refused.
srv_old <- tryCatch(fake_tls_start("--max-tls 1.1", cert = good), error = function(e) e)
if (inherits(srv_old, "error")) {
  # The OpenSSL of this host cannot serve TLS 1.1 at all, so no test server.
  cat("SKIP tls_1_2_floor: this host cannot start a TLS 1.1 server (",
      conditionMessage(srv_old), ")\n")
  if (nzchar(Sys.getenv("CI"))) stop("the TLS 1.2 floor test must run in CI")
} else {
  m <- must_fail(connect(srv_old, security_level = 3), "TLS handshake failed")
  stopifnot(grepl("no TLS 1.2", m, fixed = TRUE), no_user(srv_old))
  srv_old$stop()
  cat("ok tls_1_2_floor\n")
}

# 12. Bytes that are not TLS after 'S': a clear error, no fallback.
m <- must_fail(connect(srv_garbage, security_level = 2), "TLS handshake failed")
stopifnot(grepl("non-TLS bytes", m, fixed = TRUE))
cat("ok non_tls_bytes_after_S\n")

# 13. The password goes inside TLS.
srv_pw$reset()
stopifnot(!is.null(session_ok(srv_pw, security_level = 3)))
stopifnot(any(srv_pw$log() == "password tls pw-988"))
cat("ok password_inside_tls\n")

# 14. A timeout over TLS: the cancel request goes out (in plaintext, with a
#     warning once), the driver reads the answer to its end, raises 57014,
#     and the connection stays usable.
srv$reset()
con <- connect(srv, security_level = 3, query_timeout = 1)
w <- character(0)
e <- withCallingHandlers(tryCatch(sw_query(con, "select SLOW"), error = function(e) e),
  warning = function(c) { w <<- c(w, conditionMessage(c)); invokeRestart("muffleWarning") })
stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
          any(srv$log() == "cancel 4711 -12345"), sum(grepl("plaintext", w)) == 1L)
stopifnot(identical(sw_query(con, "select 2")$A, "1"))
w <- character(0)
e <- withCallingHandlers(tryCatch(sw_query(con, "select SLOW"), error = function(e) e),
  warning = function(c) { w <<- c(w, conditionMessage(c)); invokeRestart("muffleWarning") })
stopifnot(identical(e$sqlstate, "57014"), !any(grepl("plaintext", w)))   # once for a connection
sw_close(con)
cat("ok timeout_and_cancel_over_tls\n")

# 15. (rule 9.10.1) The complete answer is received but not read (it is in
#     the TLS layer): sw_cancel() sends NO cancel request.
srv$reset()
con <- connect(srv, security_level = 3)
con$in_tx <- TRUE
res <- sw_send_query(con, "select LATE")
invisible(fake_tls_wait(srv, "^sent$")); Sys.sleep(0.3)
stopifnot(isTRUE(sw_cancel(res)), !any(grepl("^cancel", srv$log())))
stopifnot(identical(sw_transaction_status(con), "active"),
          identical(sw_query(con, "select 2")$A, "1"))
sw_close(con)
stopifnot(!any(grepl("^cancel", srv$log())))
cat("ok no_cancel_after_complete_answer_over_tls\n")

# 16. (rule 9.10.1) A cancel that crossed the 'Z': the late 'E' and 'Z' come
#     through TLS, the driver reads them before the next statement, and the
#     transaction is failed.
srv$reset()
con <- connect(srv, security_level = 3)
con$in_tx <- TRUE
stopifnot(identical(sw_query(con, "select LATE")$A, "1"))
stopifnot(suppressWarnings(smartwire:::.sw_cancel(con)))         # the cancel comes after the 'Z'
con$late_watch <- TRUE
invisible(fake_tls_wait(srv, "^late-error-sent$")); Sys.sleep(0.2)
e <- tryCatch(sw_query(con, "select 3"), error = function(e) e)
stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
          identical(sw_transaction_status(con), "failed"),
          !any(grepl("select 3", srv$log())))
invisible(sw_execute(con, "ROLLBACK"))
stopifnot(identical(sw_transaction_status(con), "idle"))
stopifnot(any(grepl("^query tls ROLLBACK", srv$log())))
sw_close(con)
cat("ok late_cancel_error_read_over_tls\n")

# 17. sw_close() of a busy TLS connection: cancel and drain first, then close.
srv$reset()
con <- connect(srv, security_level = 3)
# The state after an interrupt: the statement was sent, its answer was not read.
smartwire:::.sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
                         charToRaw("select SLOW"), as.raw(0)))
con$busy <- TRUE; con$framing_ok <- TRUE
invisible(fake_tls_wait(srv, "^query tls select SLOW"))
suppressWarnings(sw_close(con))
l <- fake_tls_wait(srv, "^eof$|^closed")
stopifnot(any(grepl("^cancel", l)), which(grepl("^cancel", l))[1] < which(grepl("^eof$|^closed", l))[1])
must_fail(sw_tls_info(con), "connection is closed")
cat("ok close_of_a_busy_tls_connection_cancels_first\n")

# 17b. A busy TLS connection that the caller dropped: garbage collection
#      cancels and drains before the socket closes (NPS 7.2 restarts when a
#      client closes under a running statement).
srv$reset()
con <- connect(srv, security_level = 3)
smartwire:::.sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
                         charToRaw("select SLOW"), as.raw(0)))
con$busy <- TRUE; con$framing_ok <- TRUE
invisible(fake_tls_wait(srv, "^query tls select SLOW"))
rm(con); suppressWarnings(invisible(gc()))
l <- fake_tls_wait(srv, "^eof$|^closed")
stopifnot(any(grepl("^cancel", l)), which(grepl("^cancel", l))[1] < which(grepl("^eof$|^closed", l))[1])
cat("ok garbage_collection_of_a_busy_tls_connection_cancels_first\n")

# 18. The DBI interface passes the options through.
dcon <- suppressMessages(DBI::dbConnect(Smartwire(), host = "localhost", dbname = "DB", user = "USR",
                                        password = "pw", port = srv$port, security_level = 3,
                                        ssl_verify = "full", ssl_root_cert = ca$cert))
stopifnot(!is.null(sw_tls_info(dcon@ptr)), DBI::dbGetQuery(dcon, "select 1")[[1]] == 1)
DBI::dbDisconnect(dcon)
must_fail(DBI::dbConnect(Smartwire(), host = "localhost", dbname = "DB", user = "USR", password = "pw",
                         port = srv$port, security_level = 3, ssl_root_cert = ca2$cert),
          "TLS certificate verification failed")
cat("ok dbi_passes_the_tls_options\n")
cat("ALL TLS TESTS PASSED\n")
