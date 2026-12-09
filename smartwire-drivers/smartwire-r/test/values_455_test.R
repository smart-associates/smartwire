# Regression test (#455): the R driver returned or sent wrong values.
#   DOUBLE   17 significant digits (round trip), not 15
#   REAL     single precision text ("0.1"), not the widened double
#   INTERVAL the sign of the time part is kept ("-1 day -02:00:00")
#   DATE/TIMESTAMP before year 1 end with " BC" ("0044-03-15 BC")
#   NCHAR(n) pads to n characters (the descriptor size is n, not 4 * n)
#   numeric parameters keep full precision; a vector parameter is an error
#   and a raw vector is sent as x'..' hex.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))

dbos_one <- function(type, size, payload, fixed = FALSE) {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = size, offset = 0L, phys = 0L, fixed = fixed)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L)[1]
}
varying <- function(bytes)
  c(as.raw(c((length(bytes) + 2L) %% 256L, (length(bytes) + 2L) %/% 256L)), bytes)
le32 <- function(v) rev(.pack_i32(v))
le64 <- function(x) { hi <- floor(x / 4294967296); c(le32(x - hi * 4294967296), le32(hi)) }
eq <- function(got, want, what) {
  if (!identical(charToRaw(got), charToRaw(want))) stop(sprintf("%s: got [%s], want [%s]", what, got, want), call. = FALSE)
  cat("ok", what, "\n")
}

dbl <- function(x) writeBin(x, raw(), size = 8L, endian = "little")
sgl <- function(x) writeBin(x, raw(), size = 4L, endian = "little")

# DOUBLE and REAL
eq(dbos_one(.SW$T_DOUBLE, 8L, dbl(1.0000000000000002), TRUE), "1.0000000000000002", "double_17_digits")
eq(dbos_one(.SW$T_DOUBLE, 8L, dbl(0.1), TRUE), "0.1", "double_short")
eq(dbos_one(.SW$T_DOUBLE, 8L, dbl(1.5e300), TRUE), "1.5e+300", "double_large_not_300_digits")
eq(dbos_one(.SW$T_DOUBLE, 8L, dbl(100), TRUE), "100", "double_whole")
eq(dbos_one(.SW$T_DOUBLE, 8L, dbl(-2.5), TRUE), "-2.5", "double_negative")
eq(dbos_one(.SW$T_FLOAT, 4L, sgl(0.1), TRUE), "0.1", "real_single_precision")
eq(dbos_one(.SW$T_FLOAT, 4L, sgl(1.5), TRUE), "1.5", "real_exact")
eq(dbos_one(.SW$T_FLOAT, 4L, sgl(16777216), TRUE), "16777216", "real_whole")

# INTERVAL
day <- 86400e6; hr <- 3600e6
iv <- function(us, months = 0L) dbos_one(.SW$T_INTERVAL, 12L, c(le64(us), le32(months)), TRUE)
eq(iv(-(day + 2 * hr)), "-1 day -02:00:00", "interval_negative_time_keeps_sign")
eq(iv(-0.5e6), "-00:00:00.5", "interval_negative_fraction_only")
eq(iv(day + 2 * hr), "1 day 02:00:00", "interval_positive")
eq(iv(3 * day), "3 days", "interval_days_plural")
eq(iv(0, 14L), "1 year 2 mons", "interval_months")
eq(iv(0, -14L), "-1 year -2 mons", "interval_negative_months")
eq(iv(100000 * day), "100000 days", "interval_days_not_scientific")

# DATE and TIMESTAMP, including BC
date <- function(y, m, d) dbos_one(.SW$T_DATE, 4L, le32(.date2j(y, m, d) - .date2j(2000, 1, 1)), TRUE)
ts <- function(y, m, d, us) dbos_one(.SW$T_TIMESTAMP, 8L,
  le64((.date2j(y, m, d) - .date2j(2000, 1, 1)) * day + us), TRUE)
eq(date(2024, 2, 29), "2024-02-29", "date_ad")
eq(date(-43, 3, 15), "0044-03-15 BC", "date_bc")
eq(date(0, 12, 31), "0001-12-31 BC", "date_year_one_bc")
eq(date(1, 1, 1), "0001-01-01", "date_year_one")
eq(ts(-43, 3, 15, 12 * hr), "0044-03-15 12:00:00 BC", "timestamp_bc")
eq(ts(2024, 2, 29, 1.5e6), "2024-02-29 00:00:01.5", "timestamp_ad")

# NCHAR
eq(dbos_one(.SW$T_NCHAR, 6L, varying(charToRaw("abc"))), "abc   ", "nchar_padded_to_n_chars")
eq(dbos_one(.SW$T_NCHAR, 6L, varying(charToRaw("é€"))), "é€    ", "nchar_counts_code_points")
eq(dbos_one(.SW$T_NCHAR, 3L, varying(charToRaw("abc"))), "abc", "nchar_full")
eq(dbos_one(.SW$T_NVARCHAR, 6L, varying(charToRaw("abc"))), "abc", "nvarchar_not_padded")

# Parameters
eq(.sw_literal(0.123456789012345), " CAST('0.123456789012345' AS DOUBLE PRECISION)", "param_double_precision")
eq(.sw_literal(123456789.123456), " CAST('123456789.123456' AS DOUBLE PRECISION)", "param_double_large")
eq(.sw_literal(5L), " 5", "param_integer")
eq(.sw_literal(-1), " -1", "param_negative_keeps_space")
eq(.sw_literal(NULL), "NULL", "param_null")
eq(.sw_literal(NA_real_), "NULL", "param_na")
eq(.sw_literal(as.raw(c(0, 255, 16))), "x'00ff10'", "param_raw_hex")
eq(.sw_literal(raw(0)), "x''", "param_raw_empty")
for (bad in list(c(1, 2), c("a", "b"), list(1), list(), character(0), numeric(0))) {
  e <- tryCatch({ .sw_literal(bad); NULL }, error = function(e) conditionMessage(e))
  if (is.null(e)) stop("a vector or list parameter did not fail", call. = FALSE)
}
cat("ok param_vector_is_error\n")
