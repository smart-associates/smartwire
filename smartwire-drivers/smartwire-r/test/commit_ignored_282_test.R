# Regression test (#282): NPS answers the COMMIT of a transaction that the
# server aborted with the tag COMMIT and the NOTICE "transaction is aborted,
# COMMIT ignored; now accepting queries" (live NPS 7.2 and 11.2). The server
# rolled back. The driver must fail with sqlstate 40000 and the notice text:
#   - the match is case-insensitive, and the notice counts only for the
#     statement whose tag follows it, when that tag is COMMIT;
#   - also when COMMIT is not the first statement of the text;
#   - also when the link fails after the notice (never 08007 then), and
#     when it fails after the COMMIT tag (the 40000 stays).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

NOTICE <- "transaction is aborted, COMMIT ignored; now accepting queries"

# 1. The real answer: 40000 with the notice; the session goes on.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fN(NOTICE), fC("COMMIT"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "40000"),
            grepl("rolled back, not committed", conditionMessage(e), fixed = TRUE),
            grepl(NOTICE, conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  invisible(fake_sent(f))
  fake_serve(f, fT("A"), fD("3"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 3 as a")$A, "3"))
  cat("ok commit_ignored_notice_is_40000\n")
})

# 2. Case-insensitive, and COMMIT WORK as the second statement.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"), fN("Transaction is aborted, commit IGNORED"),
             fC("COMMIT"), fZ())
  e <- fake_err(sw_query_multi(f$con, "insert into t values (1); commit work"))
  stopifnot(identical(e$sqlstate, "40000"), length(e$results) == 1L,
            identical(e$results[[1]]$tag, "INSERT 0 1"))
  cat("ok commit_ignored_second_statement\n")
})

# 3. Scoped to its own statement: a notice of another statement, or a notice
# whose own tag is not COMMIT, is no 40000.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fN(NOTICE), fC("CALL"), fC("COMMIT"), fZ())
  r <- sw_query_multi(f$con, "call p(); commit")
  stopifnot(identical(r[[2]]$tag, "COMMIT"))
  invisible(fake_sent(f))
  fake_serve(f, fN(NOTICE), fT("A"), fD("1"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 1 as a")$A, "1"))
  cat("ok commit_ignored_scoped_to_its_statement\n")
})

# 4. The link fails after the notice, before the tag: 40000, not 08007.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fN(NOTICE))
  close(f$ss)
  e <- fake_err(sw_query(f$con, "commit"))
  stopifnot(identical(e$sqlstate, "40000"),
            grepl(NOTICE, conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "closed"))
  cat("ok commit_ignored_then_lost_link_is_40000\n")
})

# 5. The notice and the COMMIT tag arrived, then the link failed: the 40000
# stays (never "committed").
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fN(NOTICE), fC("COMMIT"))
  close(f$ss)
  e <- fake_err(sw_query(f$con, "commit"))
  stopifnot(identical(e$sqlstate, "40000"),
            grepl(NOTICE, conditionMessage(e), fixed = TRUE))
  cat("ok commit_ignored_tag_then_lost_link_is_40000\n")
})
