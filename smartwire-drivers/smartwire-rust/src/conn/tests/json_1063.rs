//! (#1063) Contract 9.11: a JSON, JSONB or JSONPATH value decodes as UTF-8
//! and, when its bytes are not valid UTF-8, as LATIN9. It never fails with
//! 22021 unless json_encoding is utf8. The bytes are those measured on
//! NPS 11.2 in a LATIN9 database.

use super::*;

const L9: &[u8] = b"{\"a\":\"\xe9\xa4\"}";                         // é€ in LATIN9
const U8: &[u8] = b"{\"a\":\"\xc3\xa9\xe2\x82\xac\xc5\xbc\"}";     // é€ż in UTF-8
const JSON_TYPES: [i32; 3] = [NZ_JSON, NZ_JSONB, NZ_JSONPATH];
const JSON_OIDS: [i32; 3] = [OID_JSON, OID_JSONB, OID_JSONPATH];

#[cfg(unix)]
fn conn_json(enc: &str, input: &[u8]) -> (std::os::unix::net::UnixStream, Connection) {
    let (server, mut c) = scripted(input);
    c.json_enc = latin9::JsonEncoding::parse(enc).unwrap();
    (server, c)
}
/// A text-row ('T', 'D') answer with one column of type `oid`.
fn text_answer(oid: i32, vals: &[&[u8]]) -> Vec<u8> {
    let mut t = 1i16.to_be_bytes().to_vec();
    t.extend_from_slice(b"V\0");
    t.extend_from_slice(&oid.to_be_bytes());
    t.extend_from_slice(&(-1i16).to_be_bytes());
    t.extend_from_slice(&(-1i32).to_be_bytes());
    t.push(0);
    let mut f = frame(b'T', &t);
    for v in vals {
        let mut body = vec![0x80];
        body.extend_from_slice(&((v.len() + 4) as i32).to_be_bytes());
        body.extend_from_slice(v);
        f.extend(frame(b'D', &body));
    }
    f.extend(tag("SELECT"));
    f.extend(ready());
    f
}

/// The table path, default option: both byte forms read right, in one
/// result set, for each JSON type.
#[cfg(unix)]
#[test]
fn table_path_reads_utf8_and_latin9() {
    assert_eq!(ConnectOpts::default().json_encoding, "auto");
    for ftype in JSON_TYPES {
        let (_s, mut c) = scripted(&dbos_text_answer(ftype, 40, &[L9, U8]));
        assert_eq!(c.json_encoding(), "auto");
        let rows = c.query("SELECT V FROM T").unwrap().unwrap();
        assert_eq!(rows.rows[0][0].as_deref(), Some("{\"a\":\"é€\"}"), "type {ftype}");
        assert_eq!(rows.rows[1][0].as_deref(), Some("{\"a\":\"é€ż\"}"), "type {ftype}");
    }
}

/// The text-row path gives the same text for the same bytes.
#[cfg(unix)]
#[test]
fn text_row_path_reads_utf8_and_latin9() {
    for oid in JSON_OIDS {
        let (_s, mut c) = scripted(&text_answer(oid, &[L9, U8]));
        let rows = c.query("SELECT V").unwrap().unwrap();
        assert_eq!(rows.rows[0][0].as_deref(), Some("{\"a\":\"é€\"}"), "oid {oid}");
        assert_eq!(rows.rows[1][0].as_deref(), Some("{\"a\":\"é€ż\"}"), "oid {oid}");
    }
}

/// The LATIN9 fall-back is only for the JSON types: a text row of another
/// type (VARCHAR 1043, NVARCHAR 2530) stays strict UTF-8.
#[cfg(unix)]
#[test]
fn text_row_of_another_type_stays_strict() {
    for oid in [1043, 2530, 25] {
        let mut input = text_answer(oid, &[L9]);
        input.extend(select_answer("42"));
        let (_s, mut c) = scripted(&input);
        assert_eq!(c.query("SELECT V").unwrap_err().sqlstate(), Some("22021"), "oid {oid}");
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }
}

/// json_encoding utf8 is strict on both paths: 22021 with the column and
/// the option name; the connection stays open and in step.
#[cfg(unix)]
#[test]
fn utf8_option_refuses_latin9_bytes_with_22021() {
    for (k, mut input) in [dbos_text_answer(NZ_JSON, 40, &[L9]), text_answer(OID_JSONB, &[L9])].into_iter().enumerate() {
        input.extend(select_answer("42"));
        let (_s, mut c) = conn_json("utf8", &input);
        let e = c.query("SELECT V FROM T").unwrap_err();
        assert_eq!(e.sqlstate(), Some("22021"), "path {k}: {}", e.message());
        assert!(e.message().contains("column 1 (V)") && e.message().contains("json_encoding"), "{}", e.message());
        assert!(!c.is_closed());
        assert_eq!(first_value(c.query("SELECT 42")), "42");
    }
    let (_s, mut c) = conn_json("utf8", &dbos_text_answer(NZ_JSON, 40, &[U8]));
    assert_eq!(first_value(c.query("SELECT V FROM T")), "{\"a\":\"é€ż\"}");
}

/// json_encoding latin9 decodes every value as LATIN9, on both paths.
#[cfg(unix)]
#[test]
fn latin9_option_decodes_every_value_as_latin9() {
    for input in [dbos_text_answer(NZ_JSONPATH, 40, &[L9, b"\xc3\xa9"]), text_answer(OID_JSONPATH, &[L9, b"\xc3\xa9"])] {
        let (_s, mut c) = conn_json("latin9", &input);
        assert_eq!(c.json_encoding(), "latin9");
        let rows = c.query("SELECT V FROM T").unwrap().unwrap();
        assert_eq!(rows.rows[0][0].as_deref(), Some("{\"a\":\"é€\"}"));
        assert_eq!(rows.rows[1][0].as_deref(), Some("Ã©"));
    }
}

/// The decode-error rule: a 22021 of the client never fails the open
/// transaction when the server sent no error.
#[cfg(unix)]
#[test]
fn utf8_option_error_keeps_the_transaction() {
    let mut input = answer(&["BEGIN"]);
    input.extend(dbos_text_answer(NZ_JSON, 40, &[L9]));
    let (_s, mut c) = conn_json("utf8", &input);
    c.begin().unwrap();
    assert_eq!(c.query("SELECT V FROM T").unwrap_err().sqlstate(), Some("22021"));
    assert!(c.in_transaction() && !c.transaction_failed());
}

/// An unknown json_encoding is refused before any network I/O.
#[test]
fn unknown_json_encoding_is_refused_before_any_io() {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    l.set_nonblocking(true).unwrap();
    let mut o = ConnectOpts::new("127.0.0.1", "d", "u", "p");
    o.port = l.local_addr().unwrap().port();
    o.json_encoding = "latin1".into();
    let e = Connection::connect(&o).err().expect("must be refused");
    assert!(e.message().contains("json_encoding") && e.message().contains("not valid"), "{}", e.message());
    assert!(l.accept().is_err(), "no connection may be opened");
}
