# Regression test (#255): COMMIT as SQL text answered with the tag ROLLBACK
# read as success, and a lost link during COMMIT read as a plain I/O error.
#   - A ROLLBACK tag in answer to a COMMIT statement: error, sqlstate 40000,
#     also when COMMIT is not the first statement of the text.
#   - The counting of statements skips literals and nested comments, and it
#     never makes a 40000 out of the answer of a real ROLLBACK statement.
#   - The link fails before the COMMIT tag: "commit outcome unknown",
#     sqlstate 08007, and the driver sends nothing more. A later call says
#     "connection is closed", never "outcome unknown".
#   - The COMMIT tag arrived, then the link failed: the COMMIT is committed.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

# 1. COMMIT answered with ROLLBACK: 40000, and the transaction is over.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fC("ROLLBACK"), fZ())
  e <- fake_err(sw_query(f$con, "commit"))
  stopifnot(inherits(e, "smartwire_error"), identical(e$sqlstate, "40000"),
            grepl("rolled back, not committed", conditionMessage(e), fixed = TRUE))
  stopifnot(identical(sw_transaction_status(f$con), "idle"))
  invisible(fake_sent(f))
  fake_serve(f, fT("A"), fD("1"), fC("SELECT"), fZ())
  stopifnot(identical(sw_query(f$con, "select 1 as a")$A, "1"))
  cat("ok commit_answered_with_rollback_is_40000\n")
})

# 2. COMMIT WORK as the second statement, after a literal and a comment.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fT("A"), fD("1"), fC("SELECT"), fC("ROLLBACK"), fZ())
  e <- fake_err(sw_query_multi(f$con, "select ';commit' as a; /* x */ COMMIT WORK"))
  stopifnot(identical(e$sqlstate, "40000"), length(e$results) == 1L)
  cat("ok second_statement_commit_answered_with_rollback\n")
})

# 3. No invented 40000: the ROLLBACK tag answers a real ROLLBACK statement.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  for (sql in c("commit; rollback",
                "select ';' as a; rollback",
                "/* a /* nested; commit */ b */ rollback",
                "select 1 as a; -- ; commit\nrollback",
                "select \"x;commit\" from t; rollback")) {
    tags <- if (startsWith(sql, "commit")) list(fC("COMMIT"), fC("ROLLBACK"))
            else if (startsWith(sql, "/*")) list(fC("ROLLBACK"))
            else list(fT("A"), fD("1"), fC("SELECT"), fC("ROLLBACK"))
    do.call(fake_serve, c(list(f), tags, list(fZ())))
    r <- sw_query_multi(f$con, sql)
    stopifnot(identical(r[[length(r)]]$tag, "ROLLBACK"))
    invisible(fake_sent(f))
  }
  stopifnot(identical(.sw_statement_keywords("select 1; /* a /* b */ c */ ; commit work"),
                      c("SELECT", "COMMIT")),
            identical(.sw_statement_keywords("'x' ; (select 1)"), c("", "")),
            is.null(.sw_statement_keywords("select 'open")),
            is.null(.sw_statement_keywords("/* a /* b */ open")),
            is.null(.sw_statement_keywords(
              "create procedure p() returns int language nzplsql as begin_proc begin end; end_proc; commit")))
  cat("ok no_invented_40000\n")
})

# 4. The server closes the link after it reads COMMIT: 08007, nothing sent
# after it, and the next call says "connection is closed".
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fN("before"))
  close(f$ss)
  e <- fake_err(sw_query(f$con, "select 1 as a; commit"))
  stopifnot(identical(e$sqlstate, "08007"),
            grepl("commit outcome unknown", conditionMessage(e), fixed = TRUE))
  stopifnot(isTRUE(f$con$sock_closed), identical(sw_transaction_status(f$con), "closed"))
  e <- fake_err(sw_query(f$con, "select 2 as a"))
  stopifnot(grepl("connection is closed", conditionMessage(e), fixed = TRUE),
            !identical(e$sqlstate, "08007"))
  cat("ok lost_link_during_commit_is_08007\n")
})

# 5. The COMMIT tag arrived, then the link failed before 'Z': committed. The
# call gives its results (with a warning); a loss in a LATER statement is a
# plain link error that keeps the earlier results.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  f$con$in_tx <- TRUE
  fake_serve(f, fC("COMMIT"))
  close(f$ss)
  w <- NULL
  r <- withCallingHandlers(sw_query_multi(f$con, "commit"), warning = function(x) {
    w <<- conditionMessage(x); invokeRestart("muffleWarning") })
  stopifnot(identical(r[[1]]$tag, "COMMIT"), grepl("committed", w, fixed = TRUE))
  cat("ok commit_tag_then_lost_link_is_committed\n")
})
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("COMMIT"))
  close(f$ss)
  e <- fake_err(sw_query_multi(f$con, "commit; select 1 as a"))
  stopifnot(identical(e$sqlstate, "08006"), length(e$results) == 1L,
            identical(e$results[[1]]$tag, "COMMIT"))
  cat("ok lost_link_after_commit_tag_keeps_results\n")
})

# 6. (PR #297 review) Every tag arrived, but a transaction is still open
# ("commit; begin; insert"), then the link failed: the server rolls back
# the open transaction, so the call must fail (08006), never succeed.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("COMMIT"), fC("BEGIN"), fC("INSERT 0 1"))
  close(f$ss)
  w <- NULL
  e <- withCallingHandlers(fake_err(sw_query_multi(f$con, "commit; begin; insert into t values (1)")),
                           warning = function(x) { w <<- conditionMessage(x); invokeRestart("muffleWarning") })
  stopifnot(identical(e$sqlstate, "08006"), length(e$results) == 3L,
            grepl("the open transaction was rolled back", conditionMessage(e), fixed = TRUE),
            is.null(w))
  cat("ok open_transaction_then_lost_link_is_08006\n")
})

# 7. Every tag arrived and no transaction is open, and the text has no
# COMMIT: the results stand, and the warning does not claim a COMMIT.
local({
  f <- fake_open()
  on.exit(fake_close(f))
  fake_serve(f, fC("INSERT 0 1"))
  close(f$ss)
  w <- NULL
  r <- withCallingHandlers(sw_query_multi(f$con, "insert into t values (1)"),
                           warning = function(x) { w <<- conditionMessage(x); invokeRestart("muffleWarning") })
  stopifnot(identical(r[[1]]$tag, "INSERT 0 1"), !grepl("COMMIT", w, fixed = TRUE))
  cat("ok all_tags_no_commit_then_lost_link\n")
})
