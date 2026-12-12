# Offline test (#988): Kerberos login in the R driver.
#
# Part A (source() only, no compiled code): the wire exchange of
# authentication code 2 (krb5_sendauth) and code 7 (GSS-API), with a false
# GSS object in place of the Kerberos library. Each guard fires here: a
# server that does not prove its identity never gets a session.
# Part B (the installed package): sw_connect(kerberos = TRUE) against
# test/fake_tls_nps.py: no password fallback, no ticket, no exchange.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

err_of <- function(expr) conditionMessage(fake_err(expr))
lp <- function(b) c(.pack_i32(length(b)), b)
APREQ <- as.raw(c(0x6e, 0x82, 0x01, 0x00, 1:40))
APREP <- as.raw(c(0x6f, 0x81, 0x10, 101:116))
# A GSS InitialContextToken around the AP-REQ, as gss_init_sec_context() makes it.
gss_token <- function(ap) {
  inner <- c(as.raw(0x06), as.raw(9L), .SW_OID_KRB5, as.raw(c(0x01, 0x00)), ap)
  c(as.raw(0x60), as.raw(length(inner)), inner)
}
# A false GSS object. It records each token that the driver gives it.
fake_gss <- function(complete = TRUE, mutual = TRUE, fail_second = FALSE) {
  g <- new.env()
  g$seen <- list()
  g$step <- function(token = NULL) {
    g$seen <- c(g$seen, list(token))
    if (is.null(token)) return(list(token = gss_token(APREQ), complete = FALSE, mutual = FALSE))
    if (fail_second) stop("Kerberos context initialisation failed: bad AP-REP")
    list(token = raw(0), complete = complete, mutual = mutual)
  }
  g$free <- function() invisible(NULL)
  g
}
all_sent <- function(f) {
  got <- raw(0)
  repeat { ch <- readBin(f$ss, "raw", 65536L); if (!length(ch)) break; got <- c(got, ch) }
  got
}

# A1. The token surgery: strip gives the bare AP-REQ; wrap gives a token that
#     has the Kerberos OID and the AP-REP token id; both lengths forms work.
local({
  stopifnot(identical(.sw_krb_strip_gss(gss_token(APREQ)), APREQ))
  big <- c(as.raw(0x6e), as.raw(rep(7L, 400)))                 # long-form BER length
  inner <- c(as.raw(0x06), as.raw(9L), .SW_OID_KRB5, as.raw(c(0x01, 0x00)), big)
  tok <- c(as.raw(0x60), as.raw(c(0x82, length(inner) %/% 256L, length(inner) %% 256L)), inner)
  stopifnot(identical(.sw_krb_strip_gss(tok), big))
  w <- .sw_krb_wrap_gss(APREP)
  stopifnot(w[1] == as.raw(0x60), as.integer(w[2]) == length(w) - 2L,
            identical(w[3:13], c(as.raw(0x06), as.raw(9L), .SW_OID_KRB5)),
            identical(w[14:15], as.raw(c(0x02, 0x00))), identical(w[16:length(w)], APREP))
  w <- .sw_krb_wrap_gss(as.raw(c(0x6f, rep(1L, 300))))
  stopifnot(identical(w[2:4], as.raw(c(0x82, 314 %/% 256, 314 %% 256))), length(w) == 318L)
  stopifnot(grepl("expected 0x60", err_of(.sw_krb_strip_gss(as.raw(c(0x61, 0x02, 0, 0)))), fixed = TRUE),
            grepl("no mech OID", err_of(.sw_krb_strip_gss(as.raw(c(0x60, 0x02, 0x05, 0)))), fixed = TRUE),
            grepl("bad GSS token length", err_of(.sw_krb_strip_gss(as.raw(c(0x60, 0x80)))), fixed = TRUE),
            grepl("truncated", err_of(.sw_krb_strip_gss(as.raw(c(0x60, 0x05, 0x06, 0x09, 1, 2, 3)))), fixed = TRUE),
            grepl("not the AP-REQ tag", err_of(.sw_krb_strip_gss(gss_token(APREP))), fixed = TRUE))
  # (PR #1096 review L4) The wrap has a two-byte length: a larger reply is
  # refused, and never wrapped with a wrong length.
  stopifnot(grepl("more than the 65000", err_of(.sw_krb_wrap_gss(raw(65600L))), fixed = TRUE))
  w <- .sw_krb_wrap_gss(as.raw(c(0x6f, rep(1L, 64999L))))
  n <- 65000L + 4L + length(.SW_OID_KRB5)              # OID header, OID, token id, AP-REP
  stopifnot(identical(w[2:4], as.raw(c(0x82, n %/% 256L, n %% 256L))), length(w) == n + 4L)
  cat("ok gss_token_strip_and_wrap\n")
})

# A2. Code 2, the full exchange: the driver sends the two strings, the bare
#     AP-REQ, then checks the AP-REP of the server through GSS.
local({
  f <- fake_open(); on.exit(fake_close(f))
  fake_serve(f, as.raw(0), .pack_i32(0L), lp(APREP))
  g <- fake_gss()
  stopifnot(isTRUE(.sw_krb_sendauth(f$con, g)))
  want <- c(lp(c(charToRaw("KRB5_SENDAUTH_V1.0"), as.raw(0))), lp(c(charToRaw("netezza"), as.raw(0))),
            lp(APREQ))
  stopifnot(identical(all_sent(f), want), length(g$seen) == 2L,
            identical(g$seen[[2]], .sw_krb_wrap_gss(APREP)))
  cat("ok sendauth_exchange\n")
})

# A3. Code 2, mutual authentication is required: a context that is not
#     complete, one without the mutual flag, and an AP-REP that GSS refuses.
local({
  for (case in list(list(g = fake_gss(complete = FALSE), want = "did not prove its identity"),
                    list(g = fake_gss(mutual = FALSE), want = "did not prove its identity"),
                    list(g = fake_gss(fail_second = TRUE), want = "failed the mutual-authentication check"))) {
    f <- fake_open()
    fake_serve(f, as.raw(0), .pack_i32(0L), lp(APREP))
    stopifnot(grepl(case$want, err_of(.sw_krb_sendauth(f$con, case$g)), fixed = TRUE))
    fake_close(f)
  }
  cat("ok sendauth_requires_mutual_authentication\n")
})

# A4. Code 2, the refusals of the server: a non-zero ack byte (the AP-REQ is
#     then never sent), a non-zero status, and a reply that is no AP-REP
#     (GSS never sees it).
local({
  f <- fake_open(); fake_serve(f, as.raw(1))
  stopifnot(grepl("rejected the sendauth handshake (ack byte 0x01)",
                  err_of(.sw_krb_sendauth(f$con, fake_gss())), fixed = TRUE))
  sent <- all_sent(f)
  stopifnot(length(sent) == 23L + 12L)             # the two strings only
  fake_close(f)
  f <- fake_open(); fake_serve(f, as.raw(0), .pack_i32(13L))
  stopifnot(grepl("rejected the AP-REQ (status 13)", err_of(.sw_krb_sendauth(f$con, fake_gss())),
                  fixed = TRUE))
  fake_close(f)
  for (bad in list(as.raw(c(0x30, 1, 2)), raw(0))) {
    f <- fake_open(); fake_serve(f, as.raw(0), .pack_i32(0L), lp(bad))
    g <- fake_gss()
    stopifnot(grepl("expected a bare AP-REP", err_of(.sw_krb_sendauth(f$con, g)), fixed = TRUE),
              length(g$seen) == 1L)
    fake_close(f)
  }
  f <- fake_open(); fake_serve(f, as.raw(0), .pack_i32(0L), .pack_i32(2000000L))
  stopifnot(grepl("implausible field length", err_of(.sw_krb_sendauth(f$con, fake_gss())), fixed = TRUE))
  fake_close(f)
  cat("ok sendauth_server_refusals\n")
})

# A5. Code 7. AUTH_OK right after the first token, with no AP-REP (what the
#     lab appliances do on this path): refused. With a CONTINUE token and a
#     complete mutual context: accepted. An unknown code: refused.
local({
  f <- fake_open()
  fake_serve(f, charToRaw("R"), .pack_i32(0L))
  stopifnot(grepl("AUTH_OK before mutual authentication completed",
                  err_of(.sw_krb_gss(f$con, fake_gss())), fixed = TRUE))
  fake_close(f)
  f <- fake_open()
  fake_serve(f, charToRaw("R"), .pack_i32(8L), lp(APREP), charToRaw("R"), .pack_i32(0L))
  g <- fake_gss()
  stopifnot(isTRUE(.sw_krb_gss(f$con, g)), identical(g$seen[[2]], APREP))
  tok <- gss_token(APREQ)
  stopifnot(identical(all_sent(f), c(.pack_i32(length(tok) + 4L), tok)))
  fake_close(f)
  f <- fake_open()
  fake_serve(f, charToRaw("R"), .pack_i32(8L), lp(APREP), charToRaw("R"), .pack_i32(0L))
  stopifnot(grepl("AUTH_OK before mutual authentication completed",
                  err_of(.sw_krb_gss(f$con, fake_gss(mutual = FALSE))), fixed = TRUE))
  fake_close(f)
  f <- fake_open()
  fake_serve(f, charToRaw("R"), .pack_i32(3L))
  stopifnot(grepl("unexpected auth code 3", err_of(.sw_krb_gss(f$con, fake_gss())), fixed = TRUE))
  fake_close(f)
  cat("ok gss_exchange_requires_mutual_authentication\n")
})

# ---- Part B: the installed package -----------------------------------------
sys.source(file.path(here, "test/native_988_helpers.R"), envir = globalenv())
pkg <- build_pkg("krb", env = c("SMARTWIRE_R_REQUIRE_KERBEROS=1"))
# One child R for each case: it has the package, a ticket cache that does not
# exist, and prints the error text of sw_connect().
child_connect <- function(port, args) {
  code <- sprintf(paste(
    "library(smartwire, lib.loc = '%s')",
    "stopifnot(isTRUE(smartwire:::.sw_caps()[['kerberos']]))",
    "m <- tryCatch({ sw_connect('localhost', 'DB', 'adam', port = %dL, %s); 'CONNECTED' },",
    "              error = function(e) conditionMessage(e))",
    "cat('RESULT:', m, '\\n')", sep = "\n"), pkg$lib, port, args)
  f <- tempfile(fileext = ".R"); writeLines(code, f)
  out <- suppressWarnings(system2(file.path(R.home("bin"), "Rscript"), f, stdout = TRUE, stderr = TRUE,
                 env = c(paste0("KRB5CCNAME=FILE:", file.path(work, "no-such-ccache")),
                         paste0("R_LIBS=", Sys.getenv("R_LIBS")))))
  r <- grep("^RESULT:", out, value = TRUE)
  if (!length(r)) stop("the child R failed: ", paste(out, collapse = "\n"))
  r
}

# B1. kerberos = TRUE and the server says AUTH_OK with no exchange: refused.
local({
  s <- fake_tls_start("--mode refuse --auth 0"); on.exit(s$stop())
  r <- child_connect(s$port, "kerberos = TRUE")
  stopifnot(grepl("AUTH_OK without any Kerberos exchange", r, fixed = TRUE),
            !any(grepl("^query", s$log())))
  cat("ok auth_ok_without_exchange_refused\n")
})

# B2. kerberos = TRUE and the server asks for a password: refused, and the
#     driver sends no password, also when the caller gave one.
local({
  s <- fake_tls_start("--mode refuse --auth 3"); on.exit(s$stop())
  for (a in c("kerberos = TRUE", "password = 'secret-988', kerberos = TRUE")) {
    r <- child_connect(s$port, a)
    stopifnot(grepl("offered password auth code 3", r, fixed = TRUE))
  }
  Sys.sleep(0.3)
  stopifnot(!any(grepl("^password", s$log())), !any(grepl("secret-988", s$log())))
  cat("ok no_password_fallback\n")
})

# B3. kerberos = TRUE, the server offers code 2, and there is no ticket: a
#     Kerberos error, and nothing of the exchange went on the wire.
local({
  s <- fake_tls_start("--mode refuse --auth 2"); on.exit(s$stop())
  r <- child_connect(s$port, "kerberos = TRUE")
  stopifnot(grepl("no Kerberos ticket: run kinit and retry", r, fixed = TRUE))
  l <- fake_tls_wait(s, "^after-auth-code|^closed")
  stopifnot(!any(grepl("^after-auth-code [1-9]", l)))
  cat("ok no_ticket_fails_before_any_kerberos_byte\n")
})

# B4. Without kerberos = TRUE, code 2 stops with the text that names the option.
local({
  s <- fake_tls_start("--mode refuse --auth 2"); on.exit(s$stop())
  r <- child_connect(s$port, "password = 'x'")
  stopifnot(grepl("asks for Kerberos login for user 'adam'", r, fixed = TRUE),
            grepl("kerberos = TRUE", r, fixed = TRUE))
  cat("ok code_2_without_the_option\n")
})
cat("ALL KERBEROS TESTS PASSED\n")
