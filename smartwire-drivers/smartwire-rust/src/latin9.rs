//! Text decoding of CHAR, VARCHAR and VARFIXEDCHAR values (#947).
//!
//! Netezza stores CHAR/VARCHAR columns in the database character set on
//! disk and serves those bytes unchanged inside dbos tuples, regardless of
//! the session's `nz_encoding`. The usual set is LATIN9 (ISO 8859-15). The
//! connection option `char_varchar_encoding` selects the decoder; LATIN9 is
//! the default. NCHAR, NVARCHAR and JSON are always UTF-8.

/// The decoder of CHAR, VARCHAR and VARFIXEDCHAR bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CharEncoding {
    /// ISO 8859-15, the default.
    Latin9,
    /// ISO 8859-1.
    Latin1,
    /// UTF-8, strict: bytes that are not UTF-8 are an error.
    Utf8,
}

impl Default for CharEncoding {
    fn default() -> Self { CharEncoding::Latin9 }
}

impl CharEncoding {
    /// (#947) Parse the option value. The spellings are those of the
    /// Python driver, case-insensitive. An unknown value is an error: a
    /// silent fall-back to LATIN9 would change the text of every row.
    pub(crate) fn parse(name: &str) -> Result<CharEncoding, String> {
        match name.trim().to_ascii_lowercase().as_str() {
            "latin9" | "latin-9" | "iso-8859-15" => Ok(CharEncoding::Latin9),
            "latin1" | "latin" | "iso-8859-1" => Ok(CharEncoding::Latin1),
            "utf8" | "utf-8" => Ok(CharEncoding::Utf8),
            _ => Err(format!(
                "char_varchar_encoding {name:?} is not valid: use latin9 (default, ISO-8859-15), \
                 latin1 (ISO-8859-1) or utf8; no connection was opened")),
        }
    }

    /// The canonical name of the encoding.
    pub(crate) fn name(self) -> &'static str {
        match self {
            CharEncoding::Latin9 => "latin9",
            CharEncoding::Latin1 => "latin1",
            CharEncoding::Utf8 => "utf8",
        }
    }

    /// Decode the bytes of one value. The error text names the reason; the
    /// caller adds the column.
    pub(crate) fn decode(self, bytes: &[u8]) -> Result<String, String> {
        match self {
            CharEncoding::Latin9 => Ok(decode(bytes)),
            // LATIN1 byte values are the first 256 Unicode code points.
            CharEncoding::Latin1 => Ok(bytes.iter().map(|&b| b as char).collect()),
            // (#947) Strict: a value that is not UTF-8 must never become a
            // replacement character, NULL or an empty string in silence.
            CharEncoding::Utf8 => String::from_utf8(bytes.to_vec()).map_err(|e| e.utf8_error().to_string()),
        }
    }
}

/// Decode LATIN9 bytes into a Rust `String`.
///
/// LATIN9 is identical to LATIN1 (whose code points map 1:1 to Unicode)
/// except for EIGHT positions. Substituting those and passing the rest
/// through is a complete decoder.
pub fn decode(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|&b| match b {
            0xA4 => '€', // LATIN1 ¤
            0xA6 => 'Š', // LATIN1 ¦
            0xA8 => 'š', // LATIN1 ¨
            0xB4 => 'Ž', // LATIN1 ´
            0xB8 => 'ž', // LATIN1 ¸
            0xBC => 'Œ', // LATIN1 ¼
            0xBD => 'œ', // LATIN1 ½
            0xBE => 'Ÿ', // LATIN1 ¾
            other => other as char, // LATIN1 == first 256 Unicode code points
        })
        .collect()
}

/// Decode UTF-8 bytes strictly. Used for NCHAR, NVARCHAR, JSON and text
/// rows, which the server always sends as UTF-8. (#964) The lossy decode
/// changed bytes that are not UTF-8 into U+FFFD in silence, so a corrupt
/// value read as good data. The error text names the reason; the caller
/// adds the column.
pub fn utf8(bytes: &[u8]) -> Result<String, String> {
    CharEncoding::Utf8.decode(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The issue's test value as LATIN9 bytes: "€uro Š ž œ Ÿ".
    const EURO_L9: &[u8] = b"\xa4uro \xa6 \xb8 \xbd \xbe";

    #[test]
    fn latin9_specials_roundtrip() {
        assert_eq!(decode(&[0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE]), "€ŠšŽžŒœŸ");
        assert_eq!(decode(b"caf\xe9"), "café"); // plain LATIN1 é passes through
    }

    #[test]
    fn each_value_decodes_947() {
        assert_eq!(CharEncoding::Latin9.decode(EURO_L9).unwrap(), "€uro Š ž œ Ÿ");
        assert_eq!(CharEncoding::Latin1.decode(EURO_L9).unwrap(), "¤uro ¦ ¸ ½ ¾");
        assert_eq!(CharEncoding::Utf8.decode("€uro Š ž œ Ÿ".as_bytes()).unwrap(), "€uro Š ž œ Ÿ");
        assert_eq!(CharEncoding::default(), CharEncoding::Latin9);
    }

    #[test]
    fn spellings_parse_case_insensitive_947() {
        for (s, want) in [
            ("latin9", CharEncoding::Latin9), ("LATIN-9", CharEncoding::Latin9),
            ("iso-8859-15", CharEncoding::Latin9), ("Latin1", CharEncoding::Latin1),
            ("latin", CharEncoding::Latin1), ("ISO-8859-1", CharEncoding::Latin1),
            ("utf8", CharEncoding::Utf8), ("UTF-8", CharEncoding::Utf8),
        ] {
            assert_eq!(CharEncoding::parse(s), Ok(want), "{s}");
        }
    }

    #[test]
    fn unknown_value_is_refused_947() {
        for s in ["", "latin2", "cp1252", "utf16", "ascii"] {
            let e = CharEncoding::parse(s).expect_err(s);
            assert!(e.contains("char_varchar_encoding") && e.contains("not valid"), "{s}: {e}");
        }
    }

    #[test]
    fn invalid_utf8_is_an_error_947() {
        let e = CharEncoding::Utf8.decode(EURO_L9).expect_err("LATIN9 bytes are not UTF-8");
        assert!(e.contains("invalid utf-8"), "{e}");
    }

    /// (#964) The decoder of NCHAR, NVARCHAR, JSON and text rows is strict:
    /// bytes that are not UTF-8 are an error, never U+FFFD.
    #[test]
    fn utf8_is_strict_964() {
        assert_eq!(utf8("café ż €".as_bytes()).unwrap(), "café ż €");
        for bad in [EURO_L9, b"\xff", b"\xc3(", b"\xed\xa0\x80"] {
            let e = utf8(bad).expect_err("not UTF-8");
            assert!(e.contains("invalid utf-8"), "{e}");
        }
    }
}
