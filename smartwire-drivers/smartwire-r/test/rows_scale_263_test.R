# Regression test (#263 review): the reader keeps the rows of a statement in
# an environment (so that the read can go on after an interrupt). An append
# to a list inside an environment copied the whole list for each row, so a
# result of n rows cost n^2 (65536 rows: 50 s instead of 5 s, found live).
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
source(file.path(here, "test/fake_nps.R"))

local({
  con <- new.env(); st <- new.env()
  st$cols <- c("A", "B"); st$oids <- c(23L, 23L); st$rows <- list(); st$err <- NULL
  m <- fD(c("1", "2")); body <- m[10:length(m)]
  n <- 32768L
  t <- system.time(for (i in seq_len(n)) .sw_handle(con, st, "D", body))[["elapsed"]]
  stopifnot(length(st$rows) == n, identical(st$rows[[n]], c("1", "2")))
  # Linear: about 0.3 s here; the quadratic append took 11 s.
  if (t > 5) stop(sprintf("%d rows took %.1f s: the row append is not linear", n, t))
  cat(sprintf("ok rows_append_is_linear (%d rows in %.2f s)\n", n, t))
})
