# The compiled row decoder (src/decode.c) against the R reference
# .dbos_decode() on this platform: random rows of every type, bad values,
# and the UTF-8 table (helper-decode.R). The full test with the transports
# is test/decode_batch_test.R.
test_that("the compiled row decoder is in this build", {
  expect_true(is.loaded("sw_r_dbos_rows", PACKAGE = "smartwire"))
  expect_true(.sw_compiled_decode())
})

test_that("the compiled row decoder gives the rows of the R decoder", {
  n <- dec_differential(25L, 80L, 3L, noise = 0.1, bad_rate = 0.002)
  expect_gt(n[["values"]], 5000)
  n <- dec_differential(12L, 40L, 4L)
  expect_gt(n[["errors"]], 5)
})

test_that("the compiled UTF-8 check agrees with validUTF8()", {
  expect_gt(dec_utf8_check(), 20000)
})
