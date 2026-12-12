# Live test of #988 on real appliances: TLS and Kerberos login.
# It needs the INSTALLED package (the compiled code): set SMARTWIRE_R_LIB to
# its library when it is not in the default library path.
#
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_USER=... SMARTWIRE_TEST_PASSWORD=... \
#   SMARTWIRE_TEST_DB=... Rscript test/tls_kerberos_988_live.R
#
# Optional:
#   SMARTWIRE_TEST_CERTS="a.pem,b.pem"   one trust anchor for each host (the
#       appliance certificate or its CA). Without it the test pins the
#       certificate that each appliance presents (and says so).
#   SMARTWIRE_TEST_KRB_USER=name         also test Kerberos login (a ticket must
#       exist; the host names must be those of the service principals).
#   SMARTWIRE_TEST_CANCEL_HOSTS="hostB"  the timeout and late-cancel cases over
#       TLS. NEVER name an NPS 7.2 here: a fault there restarts the system.
#   SMARTWIRE_TEST_EXPECT_FULL="yes,no"  for each host: must ssl_verify "full"
#       pass (the certificate names the host) or be refused for the name.
# The test creates I988_TLS_T and drops it.
lib <- Sys.getenv("SMARTWIRE_R_LIB")
if (nzchar(lib)) library(smartwire, lib.loc = lib) else library(smartwire)
envv <- function(n) Sys.getenv(n)
hosts <- trimws(strsplit(envv("SMARTWIRE_TEST_HOSTS"), ",")[[1]])
user <- envv("SMARTWIRE_TEST_USER"); pass <- envv("SMARTWIRE_TEST_PASSWORD"); db <- envv("SMARTWIRE_TEST_DB")
if (!length(hosts) || user == "" || pass == "" || db == "") {
  cat("set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_USER, SMARTWIRE_TEST_PASSWORD and SMARTWIRE_TEST_DB\n")
  quit(status = 2)
}
certs <- trimws(strsplit(envv("SMARTWIRE_TEST_CERTS"), ",")[[1]])
krb_user <- envv("SMARTWIRE_TEST_KRB_USER")
cancel_hosts <- trimws(strsplit(envv("SMARTWIRE_TEST_CANCEL_HOSTS"), ",")[[1]])
expect_full <- trimws(strsplit(envv("SMARTWIRE_TEST_EXPECT_FULL"), ",")[[1]])
caps <- smartwire:::.sw_caps()
stopifnot(isTRUE(caps[["tls"]]))
work <- tempfile("sw988live_"); dir.create(work)

failed <- FALSE
check <- function(hi, what, ok, detail = "") {
  if (!isTRUE(ok)) failed <<- TRUE
  cat(if (isTRUE(ok)) "ok  " else "FAIL", sprintf("host%d: %s %s\n", hi, what, detail))
}
# Never print a host name: the error texts of the driver hold it.
clean <- function(m) { for (h in hosts) m <- gsub(h, "<host>", m, fixed = TRUE); substr(m, 1, 110) }
err_of <- function(expr) tryCatch({ expr; NULL }, error = function(e) e)
quiet <- function(expr) suppressMessages(withCallingHandlers(expr,
  warning = function(w) invokeRestart("muffleWarning")))
open <- function(host, ..., u = user, p = pass) quiet(sw_connect(host, db, u, p, ...))
# Connect, read one value, close. list(info, value) or the error.
probe <- function(host, ...) tryCatch({
  con <- open(host, ...)
  info <- sw_tls_info(con)
  v <- sw_query(con, "select 7 as a")$A
  sw_close(con)
  list(info = info, value = v)
}, error = function(e) e)
good <- function(r, tls) !inherits(r, "error") && identical(r$value, "7") && (is.null(r$info) != tls)

# A CA that signed no appliance certificate: for the refusal case.
wrong_ca <- file.path(work, "wrong-ca.pem")
system2("openssl", c("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout",
                     file.path(work, "wrong-ca.key"), "-out", wrong_ca, "-days", "2",
                     "-subj", "/CN=not-the-appliance-ca"), stdout = FALSE, stderr = FALSE)
stopifnot(file.exists(wrong_ca))

for (hi in seq_along(hosts)) {
  host <- hosts[hi]
  # ---- level 3, no verification ------------------------------------------------
  r <- probe(host, security_level = 3)
  check(hi, "level 3, ssl_verify none: a TLS session", good(r, TRUE),
        if (inherits(r, "error")) clean(conditionMessage(r))
        else sprintf("(%s %s, forward secret %s)", r$info$protocol, r$info$cipher, r$info$forward_secret))
  if (inherits(r, "error")) next
  fs <- isTRUE(r$info$forward_secret)
  check(hi, "the protocol is TLS 1.2 or later", r$info$protocol %in% c("TLSv1.2", "TLSv1.3"))
  pem <- if (length(certs) >= hi && nzchar(certs[hi])) certs[hi] else {
    p <- file.path(work, sprintf("host%d.pem", hi)); writeLines(r$info$peer_cert_pem, p)
    cat(sprintf("note host%d: no SMARTWIRE_TEST_CERTS entry; the test pins the certificate that the appliance presents\n", hi))
    p
  }
  # ---- ssl_verify ca and full --------------------------------------------------
  r <- probe(host, security_level = 3, ssl_verify = "ca", ssl_root_cert = pem)
  check(hi, "level 3, ssl_verify ca with the trust anchor", good(r, TRUE),
        if (inherits(r, "error")) clean(conditionMessage(r)) else "")
  r <- probe(host, security_level = 3, ssl_root_cert = pem)
  check(hi, "ssl_root_cert alone means ca", good(r, TRUE))
  r <- probe(host, security_level = 3, ssl_verify = "ca", ssl_root_cert = wrong_ca)
  check(hi, "ssl_verify ca with a wrong CA is refused",
        inherits(r, "error") && grepl("TLS certificate verification failed", conditionMessage(r), fixed = TRUE))
  r <- probe(host, security_level = 3, ssl_verify = "ca")
  check(hi, "ssl_verify ca with no trust anchor (system store) is refused",
        inherits(r, "error") && grepl("TLS certificate verification failed", conditionMessage(r), fixed = TRUE))
  r <- probe(host, security_level = 3, ssl_verify = "full", ssl_root_cert = wrong_ca)
  check(hi, "ssl_verify full with a wrong CA is refused",
        inherits(r, "error") && grepl("TLS certificate verification failed", conditionMessage(r), fixed = TRUE))
  r <- probe(host, security_level = 3, ssl_verify = "full", ssl_root_cert = pem)
  full_ok <- good(r, TRUE)
  name_refusal <- inherits(r, "error") && grepl("mismatch", conditionMessage(r), ignore.case = TRUE)
  want <- if (length(expect_full) >= hi) expect_full[hi] else ""
  check(hi, "level 3, ssl_verify full with the trust anchor",
        if (want == "yes") full_ok else if (want == "no") name_refusal else full_ok || name_refusal,
        if (full_ok) "(connected: the certificate names this host)"
        else paste0("(refused: ", clean(conditionMessage(r)), ")"))
  # ---- levels 2, 1 and 0 ---------------------------------------------------------
  check(hi, "level 2 (prefer TLS): a TLS session", good(probe(host, security_level = 2), TRUE))
  check(hi, "level 1 (only unsecured): an unsecured session", good(probe(host, security_level = 1), FALSE))
  check(hi, "level 0 (prefer unsecured): an unsecured session", good(probe(host, security_level = 0), FALSE))
  check(hi, "level 0 with ssl_root_cert: a verified TLS session",
        good(probe(host, security_level = 0, ssl_root_cert = pem), TRUE))
  e <- err_of(open(host, security_level = 1, ssl_root_cert = pem))
  check(hi, "level 1 with ssl_root_cert is refused before the connect",
        !is.null(e) && grepl("no connection was opened", conditionMessage(e), fixed = TRUE))
  # ---- forward secrecy -----------------------------------------------------------
  r <- probe(host, security_level = 3, require_forward_secrecy = TRUE)
  check(hi, "require_forward_secrecy",
        if (fs) good(r, TRUE)
        else inherits(r, "error") && grepl("no forward secrecy", conditionMessage(r), fixed = TRUE),
        if (fs) "(the session is forward secret: connected)" else "(no forward secrecy: refused)")
  # ---- a wrong password inside TLS: the error of the server is readable ----------
  e <- err_of(open(host, security_level = 3, p = "wrong-password-988"))
  check(hi, "a wrong password over TLS gives the server error",
        !is.null(e) && grepl("authentication failed", conditionMessage(e), fixed = TRUE))
  # ---- data over TLS: DDL, DML, a result of some size ---------------------------
  con <- open(host, security_level = 3, ssl_verify = "ca", ssl_root_cert = pem)
  ok <- tryCatch({
    sw_query(con, "DROP TABLE I988_TLS_T IF EXISTS")
    sw_query(con, "CREATE TABLE I988_TLS_T (ID INT, V VARCHAR(100)) DISTRIBUTE ON (ID)")
    sw_query_params(con, "INSERT INTO I988_TLS_T VALUES (1, ?)", list("first row"))
    for (k in 1:8) sw_query(con, "INSERT INTO I988_TLS_T SELECT ID + (SELECT MAX(ID) FROM I988_TLS_T), V || 'x' FROM I988_TLS_T")
    d <- sw_query(con, "SELECT ID, V FROM I988_TLS_T ORDER BY ID")
    check(hi, "256 rows read through TLS", nrow(d) == 256L && identical(d$ID, as.character(1:256)))
    res <- sw_send_query(con, "SELECT ID FROM I988_TLS_T ORDER BY ID")
    a <- sw_fetch(res, 100); b <- sw_fetch(res, -1)
    check(hi, "a streamed result through TLS", nrow(a) == 100L && nrow(b) == 156L && sw_has_completed(res))
    sw_clear_result(res)
    sw_query(con, "BEGIN"); sw_query(con, "DELETE FROM I988_TLS_T WHERE ID > 10"); sw_query(con, "ROLLBACK")
    check(hi, "a transaction through TLS", identical(sw_query(con, "SELECT COUNT(*) AS N FROM I988_TLS_T")$N, "256"))
    # ---- timeout and late cancel over TLS: only on the cancel hosts ---------------
    if (host %in% cancel_hosts) {
      # a. sw_cancel() after the complete answer, inside a transaction: no
      #    cancel goes (rule 9.10.1); the transaction stays open.
      sw_query(con, "BEGIN")
      sw_query(con, "INSERT INTO I988_TLS_T VALUES (-5, 'tx')")
      res <- sw_send_query(con, "SELECT ID FROM I988_TLS_T WHERE ID < 4 ORDER BY ID")
      Sys.sleep(1.5)                     # the whole answer is received now
      check(hi, "TLS: the answer is not parsed before the cancel", !isTRUE(res$eof))
      r <- quiet(err_of(sw_cancel(res)))
      check(hi, "TLS: sw_cancel() after the complete answer raises nothing", is.null(r))
      Sys.sleep(1)                       # a late 'E' would be here now
      check(hi, "TLS: the transaction stays active", identical(sw_transaction_status(con), "active"))
      check(hi, "TLS: the next statement reads its own answer",
            identical(sw_query(con, "SELECT COUNT(*) AS N FROM I988_TLS_T WHERE ID = -5")$N, "1"))
      sw_query(con, "ROLLBACK")
      # b. A query_timeout on a slow statement inside a transaction: the
      #    cancel request goes in plaintext, 57014, the connection stays usable.
      con$query_timeout <- 2
      sw_query(con, "BEGIN")
      sw_query(con, "INSERT INTO I988_TLS_T VALUES (-1, 'tx')")
      t0 <- Sys.time()
      w <- character(0)
      e <- suppressMessages(withCallingHandlers(err_of(sw_query(con, paste(
        "SELECT COUNT(*) AS N FROM I988_TLS_T A CROSS JOIN I988_TLS_T B CROSS JOIN I988_TLS_T C",
        "CROSS JOIN I988_TLS_T D WHERE A.ID + B.ID + C.ID + D.ID < 0"))),
        warning = function(c) { w <<- c(w, conditionMessage(c)); invokeRestart("muffleWarning") }))
      took <- as.numeric(Sys.time() - t0, units = "secs")
      check(hi, "TLS: the slow statement times out with 57014",
            inherits(e, "smartwire_error") && identical(e$sqlstate, "57014"), sprintf("(%.1f s)", took))
      check(hi, "TLS: the plaintext cancel is reported once", sum(grepl("plaintext", w)) == 1L)
      check(hi, "TLS: the connection stays open", !isTRUE(con$closed))
      check(hi, "TLS: the transaction is failed", identical(sw_transaction_status(con), "failed"))
      e2 <- err_of(sw_query(con, "SELECT 1 AS X"))
      check(hi, "TLS: a statement in the failed transaction is refused (25P02)",
            inherits(e2, "smartwire_error") && identical(e2$sqlstate, "25P02"))
      sw_query(con, "ROLLBACK")
      con$query_timeout <- NULL
      Sys.sleep(1)
      check(hi, "TLS: after the rollback each statement reads its own answer",
            identical(sw_query(con, "SELECT 41 + 1 AS X")$X, "42") &&
              identical(sw_query(con, "SELECT COUNT(*) AS N FROM I988_TLS_T WHERE ID < 0")$N, "0"))
      # c. (PR #1096 review H1) Ctrl-C over TLS: a SIGINT 1.5 s into a slow
      #    statement, with no query_timeout. The driver sends the cancel
      #    request, reads the answer to its end and raises 57014.
      system(sprintf("(sleep 1.5; kill -INT %d) >/dev/null 2>&1 &", Sys.getpid()))
      t0 <- Sys.time()
      e <- suppressMessages(suppressWarnings(tryCatch(sw_query(con, paste(
        "SELECT COUNT(*) AS N FROM I988_TLS_T A CROSS JOIN I988_TLS_T B CROSS JOIN I988_TLS_T C",
        "CROSS JOIN I988_TLS_T D WHERE A.ID + B.ID + C.ID + D.ID < 0")),
        error = function(e) e, interrupt = function(i) "the interrupt escaped")))
      took <- as.numeric(Sys.time() - t0, units = "secs")
      check(hi, "TLS: Ctrl-C cancels the slow statement with 57014 (interrupted)",
            inherits(e, "smartwire_error") && identical(e$sqlstate, "57014") &&
              grepl("interrupted", conditionMessage(e), fixed = TRUE) && took >= 1.2 && took < 8,
            sprintf("(%.1f s)", took))
      Sys.sleep(1)
      check(hi, "TLS: the connection is usable after the Ctrl-C",
            !isTRUE(con$closed) && identical(sw_query(con, "SELECT 6 * 7 AS X")$X, "42"))
    } else cat(sprintf("skip host%d: no cancel or timeout case (not in SMARTWIRE_TEST_CANCEL_HOSTS)\n", hi))
    TRUE
  }, error = function(e) { check(hi, "no unexpected error", FALSE, clean(conditionMessage(e))); FALSE })
  if (isTRUE(con$closed)) con <- open(host, security_level = 3)
  if (!identical(sw_transaction_status(con), "idle")) try(sw_query(con, "ROLLBACK"), silent = TRUE)
  sw_query(con, "DROP TABLE I988_TLS_T IF EXISTS")
  left <- sw_query(con, "SELECT COUNT(*) AS N FROM _V_TABLE WHERE TABLENAME = 'I988_TLS_T'")$N
  check(hi, "the test table is dropped", identical(left, "0"))
  sw_close(con)
  # ---- the DBI interface -----------------------------------------------------------
  dcon <- quiet(DBI::dbConnect(Smartwire(), host = host, dbname = db, user = user, password = pass,
                               security_level = 3, ssl_verify = "ca", ssl_root_cert = pem))
  check(hi, "DBI: dbConnect with TLS options", DBI::dbGetQuery(dcon, "select 3 as a")[[1]] == 3 &&
          !is.null(sw_tls_info(dcon@ptr)))
  DBI::dbDisconnect(dcon)
  # ---- Kerberos ----------------------------------------------------------------------
  if (nzchar(krb_user)) {
    if (!isTRUE(caps[["kerberos"]])) { check(hi, "this build has Kerberos", FALSE); next }
    for (lvl in c(0L, 3L)) {
      r <- tryCatch({
        con <- if (lvl == 3L) quiet(sw_connect(host, db, krb_user, security_level = 3L, kerberos = TRUE,
                                               ssl_verify = "ca", ssl_root_cert = pem))
               else quiet(sw_connect(host, db, krb_user, kerberos = TRUE))
        who <- sw_query(con, "select current_user as u")$U
        tls <- !is.null(sw_tls_info(con))
        sw_close(con)
        list(who = who, tls = tls)
      }, error = function(e) e)
      check(hi, sprintf("Kerberos login at level %d", lvl),
            !inherits(r, "error") && identical(toupper(r$who), toupper(krb_user)) && r$tls == (lvl == 3L),
            if (inherits(r, "error")) clean(conditionMessage(r)) else "(mutual authentication passed)")
    }
    dcon <- tryCatch(quiet(DBI::dbConnect(Smartwire(), host = host, dbname = db, user = krb_user,
                                          kerberos = TRUE)), error = function(e) e)
    check(hi, "DBI: dbConnect with kerberos = TRUE and no password",
          !inherits(dcon, "error") && toupper(DBI::dbGetQuery(dcon, "select current_user as u")[[1]]) == toupper(krb_user))
    if (!inherits(dcon, "error")) DBI::dbDisconnect(dcon)
    # A password user with kerberos = TRUE: refused, and no password is sent.
    e <- err_of(quiet(sw_connect(host, db, user, pass, kerberos = TRUE)))
    check(hi, "kerberos = TRUE for a password user is refused",
          !is.null(e) && grepl("offered password auth code", conditionMessage(e), fixed = TRUE))
    # A Kerberos user without the option: the text names the option.
    e <- err_of(quiet(sw_connect(host, db, krb_user, "x")))
    check(hi, "a Kerberos user without kerberos = TRUE gets the text that names it",
          !is.null(e) && grepl("kerberos = TRUE", conditionMessage(e), fixed = TRUE))
  }
}
cat(if (failed) "LIVE TEST FAILED\n" else "ALL LIVE CHECKS PASSED\n")
quit(status = if (failed) 1 else 0)
