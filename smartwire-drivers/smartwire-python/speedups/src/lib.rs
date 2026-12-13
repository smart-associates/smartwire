//! Optional native row decoder for the smartwire Python driver.
//!
//! One rule governs this file: the decoder may only return a row when it is
//! SURE that the pure-Python decoder (`Connection.Res_read_dbos_tuple` in
//! smartwire/core.py) gives the same row. In every other case it returns
//! None, and the driver decodes the same frame with the Python code. So all
//! errors (bad bytes, BC dates, a malformed record) and all rare types come
//! from one place, the Python code, and the two paths cannot differ in an
//! error. The differential test in test/native_decode_diff_test.py checks it.
use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyList, PyString};

// The kind codes. smartwire/core.py (_NATIVE_KIND) uses the same numbers.
const K_NONE: u8 = 0; // the Python code decodes the whole row
const K_CHAR: u8 = 1;
const K_NCHAR: u8 = 2;
const K_NVARCHAR: u8 = 3;
const K_BINARY: u8 = 4;
const K_VARCHAR: u8 = 5; // also VARFIXEDCHAR and VECTOR
const K_JSON: u8 = 6;
const K_INT8: u8 = 7;
const K_INT4: u8 = 8;
const K_INT2: u8 = 9;
const K_INT1: u8 = 10;
const K_DOUBLE: u8 = 11;
const K_FLOAT: u8 = 12;
const K_DATE: u8 = 13;
const K_TIME: u8 = 14;
const K_TIMESTAMP: u8 = 15;
const K_NUMERIC: u8 = 16;
const K_BOOL: u8 = 17;

// Text modes. 0 = a codec that this file does not know: row goes to Python.
const M_OTHER: u8 = 0;
const M_LATIN9: u8 = 1;
const M_UTF8: u8 = 2;
// JSON modes: the same as json_encoding in the driver.
#[allow(dead_code)]
const J_AUTO: u8 = 0;
const J_LATIN9: u8 = 1;
const J_UTF8: u8 = 2;

const US_PER_DAY: i64 = 86_400_000_000;
const J2000: i128 = 2_451_545; // date2j(2000, 1, 1)
const NUMERIC_MAX_PRECISION: i32 = 38;

struct Col {
    kind: u8,
    fldlen: i64,
    offset: i64,
    fixed: bool,
    phys: i64,
    prec: i64,
    scale: i64,
    count: i64,
}

#[pyclass(frozen)]
struct Plan {
    cols: Vec<Col>,
    fixed_fields_size: i64,
    nulls_allowed: bool,
    char_mode: u8,
    client_mode: u8,
    json_mode: u8,
    latin9: Vec<char>,
    decimal: PyObject,
    date: PyObject,
    datetime: PyObject,
    time: PyObject,
}

/// Where a field starts, or None when the Python code must decide.
/// Same bounds as CTable_i_varFieldPtr; the Python code raises the error.
struct Walk {
    pos: Vec<usize>, // pos[k] = start of varying field k
}

impl Walk {
    fn upto(&mut self, data: &[u8], fixed_offset: i64, var_dex: usize) -> Option<usize> {
        if self.pos.is_empty() {
            if fixed_offset < 0 {
                return None;
            }
            self.pos.push(fixed_offset as usize);
        }
        while self.pos.len() <= var_dex {
            let p = *self.pos.last().unwrap();
            if p + 2 > data.len() {
                return None;
            }
            let len = u16::from_le_bytes([data[p], data[p + 1]]) as usize;
            if len < 2 {
                return None;
            }
            self.pos.push(p + if len % 2 == 0 { len } else { len + 1 });
        }
        Some(self.pos[var_dex])
    }
}

fn le_signed(b: &[u8]) -> i64 {
    // b.len() is 1..=8
    let mut v: u64 = 0;
    for (i, x) in b.iter().enumerate() {
        v |= (*x as u64) << (8 * i);
    }
    let bits = 8 * b.len() as u32;
    if bits < 64 && (v >> (bits - 1)) & 1 == 1 {
        v |= !0u64 << bits;
    }
    v as i64
}

/// j2date of the driver (smartwire/core.py), in 128-bit integers with floor
/// division, as Python does.
fn j2date(jd: i128) -> (i128, i128, i128) {
    let f = |a: i128, b: i128| a.div_euclid(b);
    let mut l = jd + 68569;
    let n = f(4 * l, 146097);
    l -= f(146097 * n + 3, 4);
    let i = f(4000 * (l + 1), 1461001);
    l += 31 - f(1461 * i, 4);
    let j = f(80 * l, 2447);
    let day = l - f(2447 * j, 80);
    let l2 = f(j, 11);
    let month = (j + 2) - 12 * l2;
    let year = 100 * (n - 49) + i + l2;
    (year, month, day)
}

impl Plan {
    fn text_str<'a>(&self, raw: &'a [u8], mode: u8) -> Option<std::borrow::Cow<'a, str>> {
        match mode {
            M_UTF8 => std::str::from_utf8(raw).ok().map(std::borrow::Cow::Borrowed),
            M_LATIN9 => {
                if raw.is_ascii() {
                    return Some(std::borrow::Cow::Borrowed(unsafe { std::str::from_utf8_unchecked(raw) }));
                }
                Some(std::borrow::Cow::Owned(raw.iter().map(|b| self.latin9[*b as usize]).collect()))
            }
            _ => None,
        }
    }

    fn text<'py>(&self, py: Python<'py>, raw: &[u8], mode: u8) -> Option<Bound<'py, PyString>> {
        match mode {
            M_UTF8 => std::str::from_utf8(raw).ok().map(|s| PyString::new(py, s)),
            M_LATIN9 => {
                if raw.is_ascii() {
                    // ASCII bytes are the same text in LATIN9 and UTF-8.
                    return Some(PyString::new(py, unsafe { std::str::from_utf8_unchecked(raw) }));
                }
                let s: String = raw.iter().map(|b| self.latin9[*b as usize]).collect();
                Some(PyString::new(py, &s))
            }
            _ => None,
        }
    }

    fn json<'py>(&self, py: Python<'py>, raw: &[u8]) -> Option<Bound<'py, PyString>> {
        match self.json_mode {
            J_LATIN9 => self.text(py, raw, M_LATIN9),
            J_UTF8 => self.text(py, raw, M_UTF8),
            _ => match std::str::from_utf8(raw) {
                Ok(s) => Some(PyString::new(py, s)),
                Err(_) => self.text(py, raw, M_LATIN9),
            },
        }
    }

    fn decode_inner<'py>(&self, py: Python<'py>, data: &[u8]) -> PyResult<Option<Bound<'py, PyList>>> {
        let n = self.cols.len();
        let bitmaplen = (n + 7) / 8;
        if 2 + bitmaplen > data.len() {
            return Ok(None);
        }
        let out = PyList::empty(py);
        let mut walk = Walk { pos: Vec::new() };
        for (ci, col) in self.cols.iter().enumerate() {
            if col.kind == K_NONE {
                return Ok(None);
            }
            // The field position is worked out for NULL fields too: the
            // Python code does it before the NULL test, and it can raise.
            let start = if col.fixed {
                if col.offset < 0 {
                    return Ok(None);
                }
                col.offset as usize
            } else {
                if col.offset < 0 || col.offset as usize > n {
                    return Ok(None);
                }
                match walk.upto(data, self.fixed_fields_size, col.offset as usize) {
                    Some(p) => p,
                    None => return Ok(None),
                }
            };
            if self.nulls_allowed {
                if col.phys < 0 || col.phys as usize >= bitmaplen * 8 {
                    return Ok(None);
                }
                let ph = col.phys as usize;
                if (data[2 + ph / 8] >> (ph % 8)) & 1 == 1 {
                    out.append(py.None())?;
                    continue;
                }
            }
            let _ = ci;
            let f: &[u8] = if start <= data.len() { &data[start..] } else { &[] };
            let fl = col.fldlen;
            let v: Option<PyObject> = match col.kind {
                K_INT8 | K_INT4 | K_INT2 | K_INT1 => {
                    if !(1..=8).contains(&fl) || f.len() < fl as usize {
                        None
                    } else {
                        Some(le_signed(&f[..fl as usize]).into_pyobject(py)?.into_any().unbind())
                    }
                }
                K_DOUBLE => {
                    if fl != 8 || f.len() < 8 {
                        None
                    } else {
                        let x = f64::from_le_bytes(f[..8].try_into().unwrap());
                        Some(x.into_pyobject(py)?.into_any().unbind())
                    }
                }
                K_FLOAT => {
                    if fl != 4 || f.len() < 4 {
                        None
                    } else {
                        let x = f32::from_le_bytes(f[..4].try_into().unwrap());
                        Some((x as f64).into_pyobject(py)?.into_any().unbind())
                    }
                }
                K_BOOL => {
                    let take = std::cmp::min(fl.max(0) as usize, f.len());
                    let b = take == 1 && f[0] == 1;
                    Some(pyo3::types::PyBool::new(py, b).to_owned().into_any().unbind())
                }
                K_DATE => {
                    if !(1..=8).contains(&fl) || f.len() < fl as usize {
                        None
                    } else {
                        let ws = le_signed(&f[..fl as usize]) as i128;
                        let (y, m, d) = j2date(ws + J2000);
                        if (1..=9999).contains(&y) {
                            Some(self.date.call1(py, (y as i32, m as i32, d as i32))?)
                        } else {
                            None
                        }
                    }
                }
                K_TIME => {
                    if !(1..=8).contains(&fl) || f.len() < fl as usize {
                        None
                    } else {
                        let ws = le_signed(&f[..fl as usize]);
                        if (0..US_PER_DAY).contains(&ws) {
                            let us = ws % 1_000_000;
                            let s = ws / 1_000_000;
                            Some(self.time.call1(py, (s / 3600, (s / 60) % 60, s % 60, us))?)
                        } else {
                            None
                        }
                    }
                }
                K_TIMESTAMP => {
                    if fl != 8 || f.len() < 8 {
                        None
                    } else {
                        let ws = i64::from_le_bytes(f[..8].try_into().unwrap());
                        let days = ws.div_euclid(US_PER_DAY) as i128;
                        let tod = ws.rem_euclid(US_PER_DAY);
                        let (y, m, d) = j2date(days + J2000);
                        // Before 4713 BC and BC: the Python text path decides.
                        if days < -J2000 || !(1..=9999).contains(&y) {
                            None
                        } else {
                            let secs = tod / 1_000_000;
                            let frac = tod % 1_000_000;
                            Some(self.datetime.call1(
                                py,
                                (y as i32, m as i32, d as i32, secs / 3600, (secs / 60) % 60, secs % 60, frac),
                            )?)
                        }
                    }
                }
                K_NUMERIC => {
                    let prec = col.prec;
                    let parts: i64 = if prec <= 9 { 1 } else if prec <= 18 { 2 } else { 4 };
                    if col.count != parts
                        || !(0..NUMERIC_MAX_PRECISION as i64).contains(&col.scale)
                        || (f.len() as i64) < 4 * parts
                    {
                        None
                    } else {
                        let mut val: u128 = 0;
                        for i in 0..parts as usize {
                            let w = u32::from_le_bytes(f[4 * i..4 * i + 4].try_into().unwrap());
                            val = (val << 32) | w as u128;
                        }
                        let neg;
                        let mag: u128;
                        if parts == 4 {
                            neg = (val >> 127) & 1 == 1;
                            mag = if neg { val.wrapping_neg() } else { val };
                        } else {
                            let top = 1u128 << (32 * parts - 1);
                            neg = val & top != 0;
                            mag = if neg { (1u128 << (32 * parts)) - val } else { val };
                        }
                        if mag >= 10u128.pow(NUMERIC_MAX_PRECISION as u32) {
                            None
                        } else {
                            let mut digits = mag.to_string();
                            let scale = col.scale as usize;
                            if scale > 0 {
                                if digits.len() <= scale {
                                    digits = "0".repeat(scale + 1 - digits.len()) + &digits;
                                }
                                digits.insert(digits.len() - scale, '.');
                            }
                            if neg {
                                digits.insert(0, '-');
                            }
                            Some(self.decimal.call1(py, (digits,))?)
                        }
                    }
                }
                K_CHAR => {
                    if fl < 0 || f.len() < fl as usize {
                        None
                    } else {
                        self.text(py, &f[..fl as usize], self.char_mode)
                            .map(|s| s.into_any().unbind())
                    }
                }
                K_NCHAR | K_NVARCHAR | K_VARCHAR | K_JSON | K_BINARY => {
                    if f.len() < 2 {
                        None
                    } else {
                        let cur = u16::from_le_bytes([f[0], f[1]]) as usize;
                        if cur < 2 || 2 + (cur - 2) > f.len() {
                            None
                        } else {
                            let raw = &f[2..cur];
                            match col.kind {
                                K_BINARY => Some(PyBytes::new(py, raw).into_any().unbind()),
                                K_JSON => self.json(py, raw).map(|s| s.into_any().unbind()),
                                K_VARCHAR => self
                                    .text(py, raw, self.char_mode)
                                    .map(|s| s.into_any().unbind()),
                                K_NVARCHAR => self
                                    .text(py, raw, self.client_mode)
                                    .map(|s| s.into_any().unbind()),
                                _ => {
                                    // NCHAR: pad with blanks to fldlen CODE POINTS (#376).
                                    match self.text_str(raw, self.client_mode) {
                                        None => None,
                                        Some(st) => {
                                            let cp = st.chars().count() as i64;
                                            let mut t = st.into_owned();
                                            for _ in cp..fl {
                                                t.push(' ');
                                            }
                                            Some(PyString::new(py, &t).into_any().unbind())
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                _ => None,
            };
            match v {
                Some(o) => out.append(o)?,
                None => return Ok(None),
            }
        }
        Ok(Some(out))
    }
}

#[pymethods]
impl Plan {
    /// cols: list of (kind, fldlen, offset, fixed, phys, precision, scale, count).
    #[new]
    #[pyo3(signature = (cols, fixed_fields_size, nulls_allowed, char_mode, client_mode, json_mode, latin9, decimal, date, datetime, time))]
    #[allow(clippy::too_many_arguments)]
    fn new(
        cols: Vec<(u8, i64, i64, bool, i64, i64, i64, i64)>,
        fixed_fields_size: i64,
        nulls_allowed: bool,
        char_mode: u8,
        client_mode: u8,
        json_mode: u8,
        latin9: &str,
        decimal: PyObject,
        date: PyObject,
        datetime: PyObject,
        time: PyObject,
    ) -> PyResult<Self> {
        let table: Vec<char> = latin9.chars().collect();
        if table.len() != 256 {
            return Err(pyo3::exceptions::PyValueError::new_err("latin9 table needs 256 characters"));
        }
        let mut kinds: Vec<Col> = Vec::with_capacity(cols.len());
        for (kind, fldlen, offset, fixed, phys, prec, scale, count) in cols {
            // A text kind whose codec this file does not know goes to Python.
            let k = match kind {
                K_CHAR | K_VARCHAR if char_mode == M_OTHER => K_NONE,
                K_NCHAR | K_NVARCHAR if client_mode == M_OTHER => K_NONE,
                k => k,
            };
            kinds.push(Col { kind: k, fldlen, offset, fixed, phys, prec, scale, count });
        }
        Ok(Plan {
            cols: kinds,
            fixed_fields_size,
            nulls_allowed,
            char_mode,
            client_mode,
            json_mode,
            latin9: table,
            decimal,
            date,
            datetime,
            time,
        })
    }

    /// The row of one 'Y' frame body, or None when Python must decode it.
    fn decode<'py>(&self, py: Python<'py>, data: &[u8]) -> PyResult<Option<Bound<'py, PyList>>> {
        self.decode_inner(py, data)
    }
}

#[pymodule]
fn smartwire_speedups(m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add_class::<Plan>()?;
    m.add("ABI", 1)?;
    Ok(())
}
