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
# The test checks the order on the client. When the driver closes the main
# socket, the server must have acknowledged the cancel: it closed the cancel
# connection after it logged "cancel" (see .sw_cancel()). trace() records
# this at the socket close of the connection with the order_probe mark (a
# garbage collection can close other connections). The log of the fake
# server cannot show the order: it has no session number, and the thread of
# an earlier session can write its "eof" after srv$reset(), before the
# "cancel" of this test (seen once on CI).
close_order <- new.env()
trace(".sw_sock_close", quote(if (isTRUE(con$order_probe))
        close_order$acked <- c(close_order$acked, !is.null(con$cancel_acked_at))),
      where = asNamespace("smartwire"), print = FALSE)
cancel_then_close <- function() {
  a <- close_order$acked; close_order$acked <- NULL
  identical(a, TRUE)
}
srv$reset()
con <- connect(srv, security_level = 3)
# The state after an interrupt: the statement was sent, its answer was not read.
smartwire:::.sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
                         charToRaw("select SLOW"), as.raw(0)))
con$busy <- TRUE; con$framing_ok <- TRUE; con$order_probe <- TRUE
invisible(fake_tls_wait(srv, "^query tls select SLOW"))
suppressWarnings(sw_close(con))
l <- fake_tls_wait(srv, "^eof$|^closed")
stopifnot(cancel_then_close(), any(grepl("^cancel", l)))
must_fail(sw_tls_info(con), "connection is closed")
cat("ok close_of_a_busy_tls_connection_cancels_first\n")

# 17b. A busy TLS connection that the caller dropped: garbage collection
#      cancels and drains before the socket closes (NPS 7.2 restarts when a
#      client closes under a running statement).
srv$reset()
con <- connect(srv, security_level = 3)
smartwire:::.sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
                         charToRaw("select SLOW"), as.raw(0)))
con$busy <- TRUE; con$framing_ok <- TRUE; con$order_probe <- TRUE
invisible(fake_tls_wait(srv, "^query tls select SLOW"))
rm(con); suppressWarnings(invisible(gc()))
l <- fake_tls_wait(srv, "^eof$|^closed")
stopifnot(cancel_then_close(), any(grepl("^cancel", l)))
untrace(".sw_sock_close", where = asNamespace("smartwire"))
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
# 19. (PR #1096 review H1) Ctrl-C on the compiled transport. The answer loop
#     holds interrupts back, and only the wait of the transport can deliver
#     one. A SIGINT 1 s into a slow statement: the cancel request goes out at
#     once, the driver reads the answer to its end, raises 57014, and the
#     connection stays usable. Level 3 (TLS), and level 0 against a server
#     that requires TLS (the login moved to the compiled transport).
for (case in list(list(s = srv, level = 3), list(s = srv_always, level = 0))) {
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  stopifnot(!is.null(con$nio), !is.null(sw_tls_info(con)))
  system(sprintf("(sleep 1; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  t0 <- Sys.time()
  e <- suppressWarnings(tryCatch(sw_query(con, "select SLOW"), error = function(e) e,
                                 interrupt = function(i) "the interrupt escaped"))
  took <- as.numeric(Sys.time() - t0, units = "secs")
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            grepl("interrupted", conditionMessage(e), fixed = TRUE),
            took > 0.8, took < 4, any(grepl("^cancel", case$s$log())))
  stopifnot(identical(sw_query(con, "select 2")$A, "1"))
  sw_close(con)
  cat("ok interrupt_cancels_on_the_compiled_transport level =", case$level, "\n")
}

# 19b. Ctrl-C during sw_fetch() on TLS is an early end, as on a base R socket
#      (#816): the driver reads the rest with NO cancel, then signals the
#      interrupt again. The connection stays usable.
srv$reset()
con <- connect(srv, security_level = 3)
res <- sw_send_query(con, "select PAUSE")
system(sprintf("(sleep 1; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
got <- tryCatch({ sw_fetch(res, 100); "no interrupt" }, interrupt = function(i) "interrupt")
stopifnot(identical(got, "interrupt"), !isTRUE(con$closed), is.null(con$stream))
stopifnot(identical(sw_query(con, "select 4")$A, "1"))
sw_close(con)
stopifnot(!any(grepl("^cancel", srv$log())))
cat("ok fetch_interrupt_on_tls_drains_without_cancel\n")

# 20. (review M1) A signal that is no interrupt must not end a wait early: the
#     driver would read it as "no data" and send a cancel request that it
#     does not need. Rprof() installs the SIGPROF handler of R; a shell loop
#     then sends SIGPROF every 50 ms.
srv$reset()
con <- connect(srv, security_level = 3)
prof <- tempfile(); Rprof(prof)
system(sprintf("(for i in $(seq 1 60); do kill -PROF %d 2>/dev/null; sleep 0.05; done) >/dev/null 2>&1 &",
               Sys.getpid()))
Sys.sleep(0.2)
t0 <- Sys.time()
r <- smartwire:::.sw_sel(con, 1)                       # no data comes: the full second
took <- as.numeric(Sys.time() - t0, units = "secs")
stopifnot(identical(r, FALSE), took >= 0.95)
smartwire:::.sw_wr(con, c(charToRaw("P"), as.raw(c(0xFF, 0xFF, 0xFF, 0xFF)),
                         charToRaw("select DELAY"), as.raw(0)))
con$busy <- TRUE; con$framing_ok <- TRUE
t0 <- Sys.time()
r <- smartwire:::.sw_sel(con, 2)                       # the data comes after 0.6 s
took <- as.numeric(Sys.time() - t0, units = "secs")
stopifnot(isTRUE(r), took >= 0.4, took < 1.5)
sw_close(con)                                          # reads the answer; no cancel
Rprof(NULL); Sys.sleep(0.5)
stopifnot(!any(grepl("^cancel", srv$log())))
cat("ok other_signals_do_not_end_a_wait\n")

# 21. (review M2) The write limit is the time with no progress, not the time
#     of the whole write. 16 MiB to a peer that reads 256 KiB in each 0.1 s
#     takes about 6 s, with a limit of 1.5 s: it must pass. A peer that
#     reads nothing: the write stops after the limit.
slow <- fake_tls_start("--mode sink --sink-rate 262144")
p <- .Call("sw_r_io_connect", "127.0.0.1", slow$port, 5000L, PACKAGE = "smartwire")
t0 <- Sys.time()
invisible(.Call("sw_r_io_write", p, raw(16L * 1048576L), 1500L, PACKAGE = "smartwire"))
took <- as.numeric(Sys.time() - t0, units = "secs")
invisible(.Call("sw_r_io_close", p, PACKAGE = "smartwire"))
l <- fake_tls_wait(slow, "^sink ", secs = 15)
stopifnot(took > 2, any(l == paste("sink", 16L * 1048576L)))
slow$stop()
stuck <- fake_tls_start("--mode sink --sink-rate 0")
p <- .Call("sw_r_io_connect", "127.0.0.1", stuck$port, 5000L, PACKAGE = "smartwire")
t0 <- Sys.time()
must_fail(.Call("sw_r_io_write", p, raw(64L * 1048576L), 1500L, PACKAGE = "smartwire"),
          "the server took no data")
took <- as.numeric(Sys.time() - t0, units = "secs")
stopifnot(took >= 1.4, took < 5)
invisible(.Call("sw_r_io_close", p, PACKAGE = "smartwire")); stuck$stop()
cat("ok write_limit_counts_only_time_without_progress\n")

# 22. (review L1) The TLS 1.2 floor, read back from the session. The child
#     process runs with an EMPTY OpenSSL configuration: many systems set a
#     TLS 1.2 floor of their own there, which would hide a driver that sets
#     none. Without the floor of the driver the child prints "none".
con <- connect(srv, security_level = 3)
stopifnot(identical(sw_tls_info(con)$min_protocol, "TLSv1.2"))
sw_close(con)
empty_conf <- file.path(work, "openssl-empty.cnf"); writeLines("# no system defaults", empty_conf)
child <- file.path(work, "min_protocol_child.R")
writeLines(c(
  sprintf("library(smartwire, lib.loc = %s)", deparse(pkg$lib)),
  sprintf("con <- suppressMessages(sw_connect('localhost', 'DB', 'USR', 'pw-988', port = %dL, security_level = 3))",
          srv$port),
  "cat('MIN', sw_tls_info(con)$min_protocol, '\\n'); sw_close(con)"), child)
out <- suppressWarnings(system2(file.path(R.home("bin"), "Rscript"), child, stdout = TRUE, stderr = TRUE,
                                env = paste0("OPENSSL_CONF=", empty_conf)))
if (!any(trimws(out) == "MIN TLSv1.2")) stop("the TLS 1.2 floor is not set: ", paste(out, collapse = " | "))
cat("ok min_protocol_is_tls_1_2\n")

# 23. (review L3) A server with anonymous suites only (no certificate). With
#     a certificate check the driver must refuse it, and send no user name.
#     Three guards stand in the way: the cipher list without aNULL, OpenSSL
#     security level 1, and the check for a verified peer certificate.
srv_anon <- fake_tls_start("--anon")
for (v in c("ca", "full")) {
  must_fail(connect(srv_anon, security_level = 3, ssl_verify = v, ssl_root_cert = ca$cert),
            "TLS handshake failed")
}
r <- tryCatch({ con <- connect(srv_anon, security_level = 3); sw_close(con); "connected" },
              error = function(e) conditionMessage(e))
Sys.sleep(0.2)
stopifnot(no_user(srv_anon) || identical(r, "connected"),
          !any(grepl("^user plain", srv_anon$log())))
srv_anon$stop()
cat("ok anonymous_suites_refused_with_a_certificate_check\n")

# 24. (PR #1105, R-1) A pause in the middle of a message is no close. NPS
#     can stall for minutes in the middle of a row. The read limit
#     (smartwire.io_seconds, 60 s) is 1 s here, and the server stops the row
#     message for 4 s: more than the limit plus the 1 s of each compiled
#     read. The driver must wait while the socket is alive, on the compiled
#     transport (TLS) and on the base R socket (plain). A real end of file
#     in the middle of a message says "closed"; a query_timeout there says
#     "timeout", and the driver cancels before it closes.
old_io <- options(smartwire.io_seconds = 1)
# The client order of the cancel and the close, as in test 17.
trace(".sw_sock_close", quote(if (isTRUE(con$order_probe))
        close_order$acked <- c(close_order$acked, !is.null(con$cancel_acked_at))),
      where = asNamespace("smartwire"), print = FALSE)
# The server log of one session: the cancel came while the row message was
# stopped (before the server sent the rest of it).
cancel_in_pause <- function(l) {
  c1 <- which(grepl("^cancel", l))[1]; e1 <- which(l == "mid-pause-end")[1]
  !is.na(c1) && (is.na(e1) || c1 < e1)
}
both <- list(list(s = srv, level = 3, nio = TRUE), list(s = srv_refuse, level = 0, nio = FALSE))
for (case in both) {
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  stopifnot(identical(!is.null(con$nio), case$nio))
  t0 <- Sys.time()
  r <- tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e)
  took <- as.numeric(Sys.time() - t0, units = "secs")
  if (inherits(r, "error")) stop("a pause in a message failed the statement: ", conditionMessage(r))
  stopifnot(identical(r$A, "1"), took > 3.5, any(case$s$log() == "mid-pause-end"))
  stopifnot(identical(sw_query(con, "select 2")$A, "1"))
  # A real end of file in the middle of a message.
  e <- tryCatch(sw_query(con, "select MIDCLOSE"), error = function(e) e)
  stopifnot(inherits(e, "error"),
            grepl("the server closed the connection", conditionMessage(e), fixed = TRUE),
            !grepl("timeout", conditionMessage(e), fixed = TRUE),
            !any(grepl("^cancel", case$s$log())))
  sw_close(con)
  # A query_timeout in the middle of a message: a timeout, never "closed".
  # The stream position is lost, so the driver cancels, drains and closes.
  case$s$reset()
  con <- connect(case$s, security_level = case$level, query_timeout = 1)
  con$order_probe <- TRUE
  e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e))
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            grepl("query_timeout", conditionMessage(e), fixed = TRUE),
            !grepl("closed the connection", conditionMessage(e), fixed = TRUE),
            cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
  # (review TESTS-7) A Ctrl-C during the pause, with no query_timeout: the
  # same order, and the error says "interrupted".
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  con$order_probe <- TRUE
  system(sprintf("(sleep 1.5; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e,
                                 interrupt = function(i) "the interrupt escaped"))
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            grepl("interrupted", conditionMessage(e), fixed = TRUE),
            cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
}
cat("ok pause_in_a_message_is_no_close\n")

# 24b. (PR #1105 review LOW-4) On TLS a socket can wake up readable and then
#      give no byte: a TLS record that is not complete yet. Only the "eof"
#      mark of the compiled read proves the end of file. The server stops a
#      row; 3 s later it writes 3 bytes of a TLS record header. The driver
#      must keep the wait (a pause), then the query_timeout of 5 s cancels
#      before the close. A driver that reads "readable, no byte" as end of
#      file closes at 3 s under a running statement, with no cancel (#188).
srv$reset()
con <- connect(srv, security_level = 3, query_timeout = 5)
stopifnot(!is.null(con$nio))
con$order_probe <- TRUE
e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPARTIAL"), error = function(e) e))
l <- srv$log()
stopifnot(inherits(e, "error"), any(l == "mid-partial"),
          identical(e$sqlstate, "57014"),
          grepl("query_timeout", conditionMessage(e), fixed = TRUE),
          !grepl("closed the connection", conditionMessage(e), fixed = TRUE),
          cancel_then_close())
sw_close(con)
# The C wait peeks one TLS byte, so the case above ends as a pause in the
# wait already. The rule of the read itself: .sw_sel() is forced TRUE for
# 3 s while the row is stopped (a readable socket with no byte). The read
# must go on waiting to the query_timeout of 2 s, never close.
real_sel <- smartwire:::.sw_sel
force_until <- NULL
assignInNamespace(".sw_sel", function(con, timeout)
  if (!is.null(force_until) && Sys.time() < force_until) TRUE else real_sel(con, timeout),
  "smartwire")
srv$reset()
con <- connect(srv, security_level = 3, query_timeout = 2)
con$order_probe <- TRUE
force_until <- Sys.time() + 3
e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e))
force_until <- NULL
assignInNamespace(".sw_sel", real_sel, "smartwire")
stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
          grepl("query_timeout", conditionMessage(e), fixed = TRUE),
          !grepl("closed the connection", conditionMessage(e), fixed = TRUE),
          cancel_then_close())
sw_close(con)
cat("ok readable_with_no_tls_byte_is_a_pause\n")

# 24c. (PR #1105 review MEDIUM-3) sw_query: the query_timeout comes between
#      two messages (the second wait is held 1.2 s), then the cancel gate
#      reads the next message, and that message stops in the middle. The
#      gate ends at its own deadline with the position lost. The driver
#      must never read the rest as messages: cancel, drain, close.
probe <- new.env()
invisible(trace(".sw_wait", quote(if (isTRUE(con$wait_probe)) {
        probe$waits <- probe$waits + 1L
        if (probe$waits == 2L) Sys.sleep(1.2) }),
      where = asNamespace("smartwire"), print = FALSE))
invisible(trace(".sw_answer_step", quote(if (isTRUE(con$wait_probe) && !isTRUE(con$framing_ok))
        probe$lost_read <- TRUE),
      where = asNamespace("smartwire"), print = FALSE))
for (case in both) {
  probe$waits <- 0L; probe$lost_read <- FALSE
  case$s$reset()
  con <- connect(case$s, security_level = case$level, query_timeout = 1)
  con$order_probe <- TRUE; con$wait_probe <- TRUE
  e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e))
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            grepl("query_timeout", conditionMessage(e), fixed = TRUE),
            probe$waits >= 2L, !probe$lost_read,
            cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
}
untrace(".sw_wait", where = asNamespace("smartwire"))
untrace(".sw_answer_step", where = asNamespace("smartwire"))
cat("ok gate_stop_in_a_message_is_a_lost_position\n")

# 25. (PR #1105 review HIGH-1) A Ctrl-C during a pause inside a message of a
#     STREAMED result. The position is lost: the driver must cancel, then
#     close (#188), and then raise the interrupt.
for (case in both) {
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  con$order_probe <- TRUE
  res <- sw_send_query(con, "select MIDPAUSE")
  system(sprintf("(sleep 1.5; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
  got <- suppressWarnings(tryCatch({ sw_fetch(res, 100); "no interrupt" },
                                   interrupt = function(i) "interrupt",
                                   error = function(e) paste("error:", conditionMessage(e))))
  stopifnot(identical(got, "interrupt"), isTRUE(con$sock_closed),
            cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
}
cat("ok interrupt_in_a_streamed_message_cancels_before_close\n")

# 26. (PR #1105 review MEDIUM-2) The timeout of a streamed result reaches a
#     pause inside a message: 57014 before the server resumes, and the
#     cancel goes before the close.
for (case in both) {
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  con$order_probe <- TRUE
  res <- sw_send_query(con, "select MIDPAUSE", timeout = 1)
  t0 <- Sys.time()
  e <- suppressWarnings(tryCatch(sw_fetch(res), error = function(e) e))
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
}
cat("ok stream_timeout_reaches_a_pause_in_a_message\n")

# 27. (PR #1105 review MEDIUM-3) The cancel gate holds its 1 s bound inside
#     a message: sw_cancel() during the pause sends the cancel before the
#     server resumes, then closes (the position is lost).
for (case in both) {
  case$s$reset()
  con <- connect(case$s, security_level = case$level)
  con$order_probe <- TRUE
  res <- sw_send_query(con, "select MIDPAUSE")
  invisible(fake_tls_wait(case$s, "^mid-pause$")); Sys.sleep(0.3)
  ok <- suppressWarnings(sw_cancel(res))
  stopifnot(identical(ok, FALSE), cancel_then_close(), cancel_in_pause(case$s$log()))
  sw_close(con)
}
cat("ok cancel_gate_bound_holds_inside_a_message\n")

# 27b. (PR #1105 review LOW-5) The base R socket stops at the deadline inside
#      a message too, not only after smartwire.io_seconds. With 30 s there,
#      a blocking read would wait through the whole pause of 4 s: the
#      query_timeout of 1 s and the gate would both come too late.
local({
  o <- options(smartwire.io_seconds = 30); on.exit(options(o))
  srv_refuse$reset()
  con <- connect(srv_refuse, security_level = 0, query_timeout = 1)
  stopifnot(is.null(con$nio))
  con$order_probe <- TRUE
  # The cancel must reach the server while the row is still stopped. The
  # drain after it runs to its own deadline, so the total time says nothing.
  e <- suppressWarnings(tryCatch(sw_query(con, "select MIDPAUSE"), error = function(e) e))
  stopifnot(inherits(e, "error"), identical(e$sqlstate, "57014"),
            cancel_then_close(), cancel_in_pause(srv_refuse$log()))
  sw_close(con)
  srv_refuse$reset()
  con <- connect(srv_refuse, security_level = 0)
  con$order_probe <- TRUE
  res <- sw_send_query(con, "select MIDPAUSE")
  invisible(fake_tls_wait(srv_refuse, "^mid-pause$")); Sys.sleep(0.3)
  ok <- suppressWarnings(sw_cancel(res))
  stopifnot(identical(ok, FALSE), cancel_then_close(), cancel_in_pause(srv_refuse$log()))
  sw_close(con)
})
cat("ok base_socket_deadline_holds_inside_a_message\n")
untrace(".sw_sock_close", where = asNamespace("smartwire"))

# 28. (PR #1105 review TESTS-6) A pause inside a message of the LOGIN is an
#     error that says "no answer", never "closed".
for (a in list(list(args = "--login-stall 4", cert = good, level = 3),
               list(args = "--mode refuse --login-stall 4", cert = NULL, level = 0))) {
  st_srv <- fake_tls_start(a$args, cert = a$cert)
  t0 <- Sys.time()
  m <- tryCatch({ connect(st_srv, security_level = a$level); "connected" },
                error = function(e) conditionMessage(e))
  stopifnot(grepl("no answer from the server within 1 s", m, fixed = TRUE),
            !grepl("closed", m, fixed = TRUE),
            as.numeric(Sys.time() - t0, units = "secs") < 3.5)
  st_srv$stop()
}
options(old_io)
cat("ok pause_in_the_login_says_no_answer\n")

cat("ALL TLS TESTS PASSED\n")
