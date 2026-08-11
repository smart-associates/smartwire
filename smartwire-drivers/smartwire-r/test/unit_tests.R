# Offline unit tests: hash vectors (RFC 1321 / FIPS 180-4), base64
# (RFC 4648), Julian dates, decimal formatting, int64 rendering.
# run from the repo root or test/: locate R/smartwire.R either way
src_path <- if (file.exists("R/smartwire.R")) "R/smartwire.R" else "../R/smartwire.R"
source(src_path)
hex <- function(r) paste(sprintf("%02x", as.integer(r)), collapse = "")
stopifnot(hex(.md5(raw(0))) == "d41d8cd98f00b204e9800998ecf8427e")
stopifnot(hex(.md5(charToRaw("abc"))) == "900150983cd24fb0d6963f7d28e17f72")
stopifnot(hex(.sha256(raw(0))) ==
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
stopifnot(hex(.sha256(charToRaw("abc"))) ==
  "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
stopifnot(.base64(charToRaw("foobar")) == "Zm9vYmFy")
stopifnot(.base64(charToRaw("f")) == "Zg==")
stopifnot(all(.j2date(.date2j(2026, 7, 22)) == c(2026, 7, 22)))
stopifnot(.fmt_decimal("314", 2, FALSE) == "3.14")
stopifnot(.fmt_decimal("5", 3, FALSE) == "0.005")
# int64 exact rendering: 9000000000 little-endian
b <- as.raw(c(0x00, 0x1a, 0x71, 0x18, 0x02, 0, 0, 0))
stopifnot(.le64_str(b, 0L) == "9000000000")
cat("[OK] unit tests\n")
