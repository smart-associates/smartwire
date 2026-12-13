# The features of the compiled code. A binary build must not lose TLS in
# silence: R CMD check must fail instead.

test_that("the compiled code is loaded", {
  expect_true(isTRUE(smartwire:::.sw_caps()[["native"]]))
})

test_that("a Windows build has TLS", {
  # Rtools always has a static OpenSSL, so configure.win always finds it.
  # A Windows build without TLS (a binary of CRAN, for example) would refuse
  # every TLS connection. Only an explicit SMARTWIRE_R_WITHOUT_TLS build may
  # skip this check.
  skip_if_not(.Platform$OS.type == "windows", "not Windows")
  skip_if(nzchar(Sys.getenv("SMARTWIRE_R_WITHOUT_TLS")), "SMARTWIRE_R_WITHOUT_TLS is set")
  expect_true(isTRUE(smartwire:::.sw_caps()[["tls"]]))
})

test_that("a macOS build with the CRAN OpenSSL has TLS", {
  # The CRAN macOS toolchain puts a static OpenSSL in /opt/R/<arch> (the
  # folder that configure scans, with the arch of uname -m). When that
  # OpenSSL is there and the build still has no TLS, configure lost it in
  # silence (a changed folder, a failed link test): R CMD check must fail.
  # A Mac without that folder may build without TLS, as on Linux.
  skip_if_not(Sys.info()[["sysname"]] == "Darwin", "not macOS")
  skip_if(nzchar(Sys.getenv("SMARTWIRE_R_WITHOUT_TLS")), "SMARTWIRE_R_WITHOUT_TLS is set")
  ssl_h <- file.path("/opt/R", Sys.info()[["machine"]], "include", "openssl", "ssl.h")
  skip_if_not(file.exists(ssl_h), paste("no", ssl_h))
  expect_true(isTRUE(smartwire:::.sw_caps()[["tls"]]))
})
