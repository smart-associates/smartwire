//! LATIN9 (ISO 8859-15) decoding.
//!
//! Netezza stores CHAR/VARCHAR columns in LATIN9 on disk and serves them in
//! that encoding inside dbos tuples, regardless of the session's
//! `nz_encoding`. LATIN9 is identical to LATIN1 (whose code points map 1:1
//! to Unicode) except for EIGHT positions — substituting those and passing
//! the rest through is a complete, allocation-light decoder. Same table as
//! our nzpy/nzgo/JDBC forks, verified against live appliances.

/// Decode LATIN9 bytes into a Rust `String`.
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

/// Decode UTF-8 bytes leniently (invalid sequences become U+FFFD rather than
/// failing the whole row — a driver should never lose a result set to one
/// bad byte).
pub fn utf8(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn latin9_specials_roundtrip() {
        assert_eq!(decode(&[0xA4, 0xA6, 0xA8, 0xB4, 0xB8, 0xBC, 0xBD, 0xBE]), "€ŠšŽžŒœŸ");
        assert_eq!(decode(b"caf\xe9"), "café"); // plain LATIN1 é passes through
    }
}
