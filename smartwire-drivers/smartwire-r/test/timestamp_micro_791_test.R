# Regression test (#791): TIMESTAMP, TIME and INTERVAL far from the year
# 2000 keep their microseconds. A double holds an int64 microsecond count
# exactly only below 2^53 (about 285 years), so 0001-01-01 00:00:00.000001
# lost its fraction and 9999-12-31 23:59:59.999999 read as year 10000.
# The expected values are exact integers computed outside R.
here <- if (file.exists("R/smartwire.R")) "." else ".."
source(file.path(here, "R/smartwire.R"))
dbos_one <- function(type, size, payload, fixed = FALSE) {
  d <- list(nulls_allowed = 0, fixed_fields_size = 0L, num_fields = 1L,
            type = type, size = size, offset = 0L, phys = 0L, fixed = fixed)
  .dbos_decode(d, c(.pack_i32(length(payload)), payload), 1L)[1]
}
eq <- function(got, want, what) {
  if (!identical(got, want)) stop(sprintf("%s: got [%s], want [%s]", what, got, want), call. = FALSE)
  cat("ok", what, "\n")
}
b8 <- function(...) as.raw(c(...))
i32 <- function(v) writeBin(as.integer(v), raw(), size = 4L, endian = "little")

eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0x01, 0x60, 0x9c, 0xc5, 0xff, 0xe2, 0x1f, 0xff), TRUE), "0001-01-01 00:00:00.000001", "ts_0001-01-01_00:00:00.000001")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0xff, 0x7f, 0x3b, 0x91, 0x0b, 0xe7, 0x80, 0x03), TRUE), "9999-12-31 23:59:59.999999", "ts_9999-12-31_23:59:59.999999")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0x00, 0x60, 0x9c, 0xc5, 0xff, 0xe2, 0x1f, 0xff), TRUE), "0001-01-01 00:00:00", "ts_0001-01-01_00:00:00")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0x81, 0x69, 0xc2, 0x19, 0x2a, 0x18, 0xe0, 0xff), TRUE), "1715-06-01 12:30:45.123457", "ts_1715-06-01_12:30:45.123457")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00), TRUE), "2000-01-01 00:00:00.000001", "ts_2000-01-01_00:00:00.000001")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff), TRUE), "1999-12-31 23:59:59.999999", "ts_1999-12-31_23:59:59.999999")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0x60, 0x43, 0xa3, 0xb5, 0x78, 0xb5, 0x02, 0x00), TRUE), "2024-02-29 00:00:01.5", "ts_2024-02-29_00:00:01.5")
eq(dbos_one(.SW$T_TIMESTAMP, 8L, b8(0xff, 0x7f, 0x18, 0xa7, 0x80, 0x10, 0x20, 0x00), TRUE), "2285-12-31 23:59:59.999999", "ts_2285-12-31_23:59:59.999999")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff), i32(0)), TRUE), "-00:00:00.000001", "iv_-00:00:00.000001")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00), i32(0)), TRUE), "00:00:00.000001", "iv_00:00:00.000001")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0x01, 0x60, 0xd7, 0x1d, 0x14, 0x00, 0x00, 0x00), i32(0)), TRUE), "1 day 00:00:00.000001", "iv_1_day_00:00:00.000001")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0xff, 0x9f, 0x28, 0xe2, 0xeb, 0xff, 0xff, 0xff), i32(0)), TRUE), "-1 day -00:00:00.000001", "iv_-1_day_-00:00:00.000001")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f), i32(0)), TRUE), "106751991 days 04:00:54.775807", "iv_106751991_days_04:00:54.775807")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80), i32(0)), TRUE), "-106751991 days -04:00:54.775808", "iv_-106751991_days_-04:00:54.775808")
eq(dbos_one(.SW$T_INTERVAL, 12L, c(b8(0xe0, 0x5e, 0xf8, 0xff, 0xff, 0xff, 0xff, 0xff), i32(14)), TRUE), "1 year 2 mons -00:00:00.5", "iv_1_year_2_mons_-00:00:00.5")
eq(dbos_one(.SW$T_TIME, 8L, b8(0xff, 0x5f, 0xd7, 0x1d, 0x14, 0x00, 0x00, 0x00), TRUE), "23:59:59.999999", "time_23:59:59.999999")
eq(dbos_one(.SW$T_TIME, 8L, b8(0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00), TRUE), "00:00:00.000001", "time_00:00:00.000001")
eq(dbos_one(.SW$T_TIME, 8L, b8(0x00, 0xb0, 0xeb, 0x0e, 0x0a, 0x00, 0x00, 0x00), TRUE), "12:00:00", "time_12:00:00")
cat("all ok\n")
