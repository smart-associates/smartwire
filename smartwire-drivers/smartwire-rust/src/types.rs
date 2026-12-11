//! (#980) Typed values: reading a column as a Rust type ([`FromSql`]) and
//! the exact types that the crate gives for NPS values with no std
//! equivalent ([`Numeric`], [`Date`], [`Time`], [`Timestamp`], [`TimeTz`],
//! [`Interval`]). The crate keeps zero runtime dependencies: these types
//! are small and exact, and convert to and from their text form.
//!
//! The driver decodes every value to the text form that the server itself
//! prints (`Rows::rows`). A typed read parses that text. A value that does
//! not fit the requested type is an error, never a default or a zero.

use std::fmt;
use std::str::FromStr;

use crate::conn::{Column, Error, Result};

fn err(what: &str, text: &str) -> Error { Error::new(format!("{text:?} is not a valid {what}")) }

// ---------------------------------------------------------------- Numeric

/// An exact NUMERIC value: `unscaled * 10^-scale`. NPS NUMERIC has at most
/// 38 digits, which an `i128` holds. Equality compares the value, so
/// `1.50 == 1.5`.
#[derive(Debug, Clone, Copy)]
pub struct Numeric { unscaled: i128, scale: u32 }

/// The NPS limit of NUMERIC digits and of the scale.
const MAX_DIGITS: usize = 38;

impl Numeric {
    /// `unscaled * 10^-scale`. The scale must be 0 to 38.
    pub fn new(unscaled: i128, scale: u32) -> Result<Numeric> {
        if scale as usize > MAX_DIGITS {
            return Err(Error::new(format!("NUMERIC scale {scale} is more than {MAX_DIGITS}")));
        }
        if unscaled.unsigned_abs() >= 10u128.pow(MAX_DIGITS as u32) {
            return Err(Error::new(format!("NUMERIC value {unscaled} has more than {MAX_DIGITS} digits")));
        }
        Ok(Numeric { unscaled, scale })
    }
    /// The digits without the decimal point, with the sign.
    pub fn unscaled(&self) -> i128 { self.unscaled }
    /// The count of digits after the decimal point.
    pub fn scale(&self) -> u32 { self.scale }
    /// The nearest `f64`. This conversion can lose digits: use it only
    /// where an approximate value is correct.
    pub fn to_f64(&self) -> f64 { self.to_string().parse().unwrap_or(f64::NAN) }
    fn normalised(&self) -> (i128, u32) {
        let (mut u, mut s) = (self.unscaled, self.scale);
        while s > 0 && u % 10 == 0 { u /= 10; s -= 1; }
        (u, s)
    }
}

impl PartialEq for Numeric { fn eq(&self, o: &Numeric) -> bool { self.normalised() == o.normalised() } }
impl Eq for Numeric {}

impl fmt::Display for Numeric {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let abs = self.unscaled.unsigned_abs().to_string();
        let scale = self.scale as usize;
        let sign = if self.unscaled < 0 { "-" } else { "" };
        if scale == 0 { return write!(f, "{sign}{abs}"); }
        let digits = if abs.len() <= scale { format!("{}{abs}", "0".repeat(scale + 1 - abs.len())) } else { abs };
        let split = digits.len() - scale;
        write!(f, "{sign}{}.{}", &digits[..split], &digits[split..])
    }
}

impl FromStr for Numeric {
    type Err = Error;
    /// `[+-]digits[.digits]` with at most 38 digits; no exponent.
    fn from_str(t: &str) -> Result<Numeric> {
        let (neg, body) = match t.as_bytes().first() {
            Some(b'-') => (true, &t[1..]),
            Some(b'+') => (false, &t[1..]),
            _ => (false, t),
        };
        let (int, frac) = body.split_once('.').unwrap_or((body, ""));
        if (int.is_empty() && frac.is_empty()) || !int.bytes().chain(frac.bytes()).all(|b| b.is_ascii_digit()) {
            return Err(err("NUMERIC", t));
        }
        let all = format!("{int}{frac}");
        let trimmed = all.trim_start_matches('0');
        // Numeric::new refuses more than 38 digits or a scale above 38.
        let u: i128 = if trimmed.is_empty() { 0 } else { trimmed.parse().map_err(|_| err("NUMERIC (38 digits at most)", t))? };
        let scale = u32::try_from(frac.len()).map_err(|_| err("NUMERIC", t))?;
        Numeric::new(if neg { -u } else { u }, scale).map_err(|_| err("NUMERIC (38 digits at most)", t))
    }
}

// ---------------------------------------------------------------- Date

/// A calendar date in the proleptic Gregorian calendar, as NPS stores it.
/// The year is astronomical: year 0 is 1 BC, year -43 is 44 BC. The text
/// form is the server's: `2024-02-29`, `0044-03-15 BC`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Date { year: i32, month: u8, day: u8 }

fn leap(y: i64) -> bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }
fn days_in_month(y: i64, m: u32) -> u32 {
    match m { 1 | 3 | 5 | 7 | 8 | 10 | 12 => 31, 4 | 6 | 9 | 11 => 30, 2 if leap(y) => 29, 2 => 28, _ => 0 }
}

impl Date {
    /// A date; `None` when the month or the day does not exist.
    pub fn new(year: i32, month: u32, day: u32) -> Option<Date> {
        (day >= 1 && day <= days_in_month(year as i64, month)).then_some(Date { year, month: month as u8, day: day as u8 })
    }
    /// The astronomical year (0 = 1 BC).
    pub fn year(&self) -> i32 { self.year }
    pub fn month(&self) -> u32 { self.month as u32 }
    pub fn day(&self) -> u32 { self.day as u32 }
    fn parse_parts(t: &str) -> Option<(Date, &str)> {
        // YYYY-MM-DD; the year has 4 or more digits.
        let (y, rest) = t.split_once('-')?;
        if y.len() < 4 || !y.bytes().all(|b| b.is_ascii_digit()) { return None; }
        let (m, rest) = rest.split_at_checked(2)?;
        let rest = rest.strip_prefix('-')?;
        let (d, rest) = rest.split_at_checked(2)?;
        if !m.bytes().chain(d.bytes()).all(|b| b.is_ascii_digit()) { return None; }
        let date = Date::new(y.parse().ok()?, m.parse().ok()?, d.parse().ok()?)?;
        Some((date, rest))
    }
    fn bc_year(&self) -> (i64, &'static str) {
        let y = self.year as i64;
        if y <= 0 { (1 - y, " BC") } else { (y, "") }
    }
    fn with_bc(self, bc: bool) -> Option<Date> {
        if !bc { return Some(self); }
        if self.year < 1 { return None; }
        Date::new(1 - self.year, self.month as u32, self.day as u32)
    }
}

impl fmt::Display for Date {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (y, bc) = self.bc_year();
        write!(f, "{y:04}-{:02}-{:02}{bc}", self.month, self.day)
    }
}

impl FromStr for Date {
    type Err = Error;
    fn from_str(t: &str) -> Result<Date> {
        let (body, bc) = match t.strip_suffix(" BC") { Some(b) => (b, true), None => (t, false) };
        match Date::parse_parts(body) {
            Some((d, "")) => d.with_bc(bc).ok_or_else(|| err("DATE", t)),
            _ => Err(err("DATE", t)),
        }
    }
}

// ---------------------------------------------------------------- Time

/// A time of day with microseconds: `12:34:56.5`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Time { micros: i64 }

const DAY_MICROS: i64 = 86_400_000_000;

impl Time {
    /// A time; `None` for an hour above 23, a minute or second above 59,
    /// or a microsecond above 999999.
    pub fn new(hour: u32, minute: u32, second: u32, micro: u32) -> Option<Time> {
        (hour < 24 && minute < 60 && second < 60 && micro < 1_000_000).then(|| Time {
            micros: ((hour as i64 * 60 + minute as i64) * 60 + second as i64) * 1_000_000 + micro as i64 })
    }
    /// Microseconds since midnight.
    pub fn micros_since_midnight(&self) -> i64 { self.micros }
    pub fn hour(&self) -> u32 { (self.micros / 3_600_000_000) as u32 }
    pub fn minute(&self) -> u32 { (self.micros / 60_000_000 % 60) as u32 }
    pub fn second(&self) -> u32 { (self.micros / 1_000_000 % 60) as u32 }
    pub fn microsecond(&self) -> u32 { (self.micros % 1_000_000) as u32 }
}

/// `HH:MM[:SS[.f]]` as micros; the server leaves out zero seconds in some
/// text forms (measured: a BC timestamp prints `10:00 BC`).
fn parse_clock(t: &str, max_hour: i64) -> Option<i64> {
    let mut it = t.splitn(3, ':');
    let (h, m, s) = (it.next()?, it.next()?, it.next().unwrap_or("00"));
    let (s, frac) = s.split_once('.').unwrap_or((s, ""));
    let num = |x: &str, w: usize| (x.len() == w && x.bytes().all(|b| b.is_ascii_digit())).then(|| x.parse::<i64>().ok()).flatten();
    let h: i64 = (!h.is_empty() && h.len() <= 9 && h.bytes().all(|b| b.is_ascii_digit())).then(|| h.parse().ok()).flatten()?;
    let (m, s) = (num(m, 2)?, num(s, 2)?);
    if h > max_hour || m > 59 || s > 59 || frac.len() > 6 || !frac.bytes().all(|b| b.is_ascii_digit()) { return None; }
    if t.contains('.') && frac.is_empty() { return None; }
    let us: i64 = if frac.is_empty() { 0 } else { format!("{frac:0<6}").parse().ok()? };
    Some(((h * 60 + m) * 60 + s) * 1_000_000 + us)
}

pub(crate) fn fmt_clock(micros: i64) -> String {
    let s = micros / 1_000_000;
    let frac = micros % 1_000_000;
    let t = format!("{:02}:{:02}:{:02}", s / 3600, (s % 3600) / 60, s % 60);
    if frac == 0 { t } else { format!("{t}.{}", format!("{frac:06}").trim_end_matches('0')) }
}

impl fmt::Display for Time {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&fmt_clock(self.micros)) }
}

impl FromStr for Time {
    type Err = Error;
    fn from_str(t: &str) -> Result<Time> {
        parse_clock(t, 23).map(|micros| Time { micros }).ok_or_else(|| err("TIME", t))
    }
}

// ---------------------------------------------------------------- Timestamp

/// A date and a time with microseconds, with no time zone (NPS TIMESTAMP).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Timestamp { date: Date, time: Time }

impl Timestamp {
    pub fn new(date: Date, time: Time) -> Timestamp { Timestamp { date, time } }
    pub fn date(&self) -> Date { self.date }
    pub fn time(&self) -> Time { self.time }
}

impl fmt::Display for Timestamp {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let (y, bc) = self.date.bc_year();
        write!(f, "{y:04}-{:02}-{:02} {}{bc}", self.date.month, self.date.day, self.time)
    }
}

impl FromStr for Timestamp {
    type Err = Error;
    fn from_str(t: &str) -> Result<Timestamp> {
        let (body, bc) = match t.strip_suffix(" BC") { Some(b) => (b, true), None => (t, false) };
        let parsed = Date::parse_parts(body).and_then(|(d, rest)| {
            let clock = rest.strip_prefix(' ').or_else(|| rest.strip_prefix('T'))?;
            Some(Timestamp { date: d.with_bc(bc)?, time: Time { micros: parse_clock(clock, 23)? } })
        });
        parsed.ok_or_else(|| err("TIMESTAMP", t))
    }
}

// ---------------------------------------------------------------- TimeTz

/// A time of day with a UTC offset (NPS TIME WITH TIME ZONE):
/// `12:00:00+02`, `12:00:00-05:30`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct TimeTz { time: Time, offset_seconds: i32 }

impl TimeTz {
    /// `offset_seconds` is east of UTC (Warsaw in winter is +3600). The
    /// offset must be below 24 hours and a whole minute.
    pub fn new(time: Time, offset_seconds: i32) -> Option<TimeTz> {
        (offset_seconds.abs() < 86_400 && offset_seconds % 60 == 0).then_some(TimeTz { time, offset_seconds })
    }
    pub fn time(&self) -> Time { self.time }
    /// Seconds east of UTC.
    pub fn offset_seconds(&self) -> i32 { self.offset_seconds }
}

impl fmt::Display for TimeTz {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let o = self.offset_seconds;
        let (zh, zm) = (o.abs() / 3600, o.abs() % 3600 / 60);
        let sign = if o >= 0 { '+' } else { '-' };
        if zm != 0 { write!(f, "{}{sign}{zh:02}:{zm:02}", self.time) } else { write!(f, "{}{sign}{zh:02}", self.time) }
    }
}

impl FromStr for TimeTz {
    type Err = Error;
    fn from_str(t: &str) -> Result<TimeTz> {
        let at = t.rfind(['+', '-']).ok_or_else(|| err("TIME WITH TIME ZONE", t))?;
        let (clock, zone) = t.split_at(at);
        let sign = if zone.starts_with('-') { -1 } else { 1 };
        let (zh, zm) = zone[1..].split_once(':').unwrap_or((&zone[1..], "00"));
        let ok = |x: &str| x.len() == 2 && x.bytes().all(|b| b.is_ascii_digit());
        if !ok(zh) || !ok(zm) { return Err(err("TIME WITH TIME ZONE", t)); }
        let off = sign * (zh.parse::<i32>().unwrap() * 3600 + zm.parse::<i32>().unwrap() * 60);
        let time = Time::from_str(clock).map_err(|_| err("TIME WITH TIME ZONE", t))?;
        TimeTz::new(time, off).ok_or_else(|| err("TIME WITH TIME ZONE", t))
    }
}

// ---------------------------------------------------------------- Interval

/// An NPS INTERVAL: a count of months and a count of microseconds (a day
/// is 24 hours of the microseconds, as NPS stores it). The text form is the
/// server's: `1 year 2 mons 3 days 04:05:06.5`, `-1 day`, `00:00:00`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Interval { months: i32, micros: i64 }

impl Interval {
    pub fn new(months: i32, micros: i64) -> Interval { Interval { months, micros } }
    pub fn months(&self) -> i32 { self.months }
    pub fn micros(&self) -> i64 { self.micros }
}

/// (#980) The server's text of an interval. Measured on NPS 7.2 and 11.2:
/// a part is printed only when it is not zero, a count of 1 is singular
/// ("1 year", "1 mon", "1 day"), years and months carry their own sign
/// ("-1 year -2 mons"), and the time part is printed when it is not zero
/// or when the whole interval is zero ("00:00:00").
pub(crate) fn fmt_interval(months: i32, micros: i64) -> String {
    let unit = |n: i64, one: &str, many: &str| format!("{n} {}", if n.abs() == 1 { one } else { many });
    let mut parts = Vec::new();
    let (years, mons) = (months / 12, months % 12);
    if years != 0 { parts.push(unit(years as i64, "year", "years")); }
    if mons != 0 { parts.push(unit(mons as i64, "mon", "mons")); }
    let (days, rem) = (micros / DAY_MICROS, micros % DAY_MICROS);
    if days != 0 { parts.push(unit(days, "day", "days")); }
    if rem != 0 || parts.is_empty() {
        parts.push(format!("{}{}", if rem < 0 { "-" } else { "" }, fmt_clock(rem.abs())));
    }
    parts.join(" ")
}

impl fmt::Display for Interval {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&fmt_interval(self.months, self.micros)) }
}

impl FromStr for Interval {
    type Err = Error;
    fn from_str(t: &str) -> Result<Interval> {
        let bad = || err("INTERVAL", t);
        let (mut months, mut micros) = (0i64, 0i64);
        let mut toks = t.split_whitespace().peekable();
        if toks.peek().is_none() { return Err(bad()); }
        while let Some(tok) = toks.next() {
            if tok.contains(':') {
                let (neg, clock) = match tok.strip_prefix('-') { Some(c) => (true, c), None => (false, tok.strip_prefix('+').unwrap_or(tok)) };
                let us = parse_clock(clock, i64::MAX / 3_600_000_000 - 1).ok_or_else(bad)?; // no overflow
                micros = micros.checked_add(if neg { -us } else { us }).ok_or_else(bad)?;
                continue;
            }
            let n: i64 = tok.parse().map_err(|_| bad())?;
            let unit = toks.next().ok_or_else(bad)?;
            match unit {
                "year" | "years" => months = n.checked_mul(12).and_then(|v| months.checked_add(v)).ok_or_else(bad)?,
                "mon" | "mons" => months = months.checked_add(n).ok_or_else(bad)?,
                "day" | "days" => micros = n.checked_mul(DAY_MICROS).and_then(|v| micros.checked_add(v)).ok_or_else(bad)?,
                _ => return Err(bad()),
            }
        }
        Ok(Interval { months: i32::try_from(months).map_err(|_| bad())?, micros })
    }
}

// ---------------------------------------------------------------- FromSql

/// A Rust type that a column value can be read as. `Option<T>` reads SQL
/// NULL as `None`; every other type refuses NULL with an error.
///
/// Implemented for the integer types, `f32`, `f64`, `bool`, `String`,
/// `Vec<u8>` (BINARY and VARBINARY), [`Numeric`], [`Date`], [`Time`],
/// [`Timestamp`], [`TimeTz`] and [`Interval`]. Implement it for your own
/// type to read a column straight into that type.
pub trait FromSql: Sized {
    /// `value` is the text of the value (see `Rows::rows`), `None` for NULL.
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self>;
}

fn not_null<'a>(column: &Column, value: Option<&'a str>, ty: &str) -> Result<&'a str> {
    value.ok_or_else(|| Error::new(format!(
        "column {} is NULL and cannot be read as {ty}; read it as Option<{ty}>", column.name)))
}

fn parse_as<T: FromStr>(column: &Column, value: Option<&str>, ty: &str) -> Result<T> {
    let t = not_null(column, value, ty)?;
    t.parse::<T>().map_err(|_| Error::new(format!("column {}: the value {t:?} cannot be read as {ty}", column.name)))
}

impl<T: FromSql> FromSql for Option<T> {
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> {
        match value { None => Ok(None), Some(_) => T::from_sql(column, value).map(Some) }
    }
}

macro_rules! from_sql_parse {
    ($($t:ty),*) => {$(
        impl FromSql for $t {
            fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> { parse_as(column, value, stringify!($t)) }
        }
    )*};
}
// Integers parse the exact digits: "1.5" or "1e3" is an error, and a value
// out of the range of the type is an error, never a wrapped number.
from_sql_parse!(i8, i16, i32, i64, i128, u8, u16, u32, u64, Numeric, Date, Time, Timestamp, TimeTz, Interval);

fn parse_float(column: &Column, value: Option<&str>, ty: &str) -> Result<f64> {
    let t = not_null(column, value, ty)?;
    match t {
        "NaN" => Ok(f64::NAN),
        "Infinity" => Ok(f64::INFINITY),
        "-Infinity" => Ok(f64::NEG_INFINITY),
        // Rust also reads "inf" and "nan"; the server never prints them, so
        // they are refused like any other text that is not a number.
        _ if t.bytes().any(|b| b.is_ascii_alphabetic() && b != b'e' && b != b'E') =>
            Err(Error::new(format!("column {}: the value {t:?} cannot be read as {ty}", column.name))),
        _ => t.parse::<f64>().map_err(|_| Error::new(format!("column {}: the value {t:?} cannot be read as {ty}", column.name))),
    }
}

impl FromSql for f64 {
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> { parse_float(column, value, "f64") }
}
impl FromSql for f32 {
    /// A REAL reads back exactly. A wider value that does not fit is an
    /// error, never infinity.
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> {
        let v = parse_float(column, value, "f32")?;
        let f = v as f32;
        if f.is_infinite() && v.is_finite() {
            return Err(Error::new(format!("column {}: the value {v} is out of the range of f32", column.name)));
        }
        // (#1054) A non-zero value below the smallest f32 would become 0.0:
        // a silent change of the value, so refuse it as the overflow is refused.
        if f == 0.0 && v != 0.0 {
            return Err(Error::new(format!("column {}: the value {v} is too small for f32 (it would read as 0)", column.name)));
        }
        Ok(f)
    }
}

impl FromSql for bool {
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> {
        match not_null(column, value, "bool")? {
            "true" | "t" => Ok(true),
            "false" | "f" => Ok(false),
            t => Err(Error::new(format!("column {}: the value {t:?} cannot be read as bool", column.name))),
        }
    }
}

impl FromSql for String {
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> { not_null(column, value, "String").map(str::to_string) }
}

impl FromSql for Vec<u8> {
    /// The bytes of a BINARY or VARBINARY value (text `X'C3A9FF00'`).
    fn from_sql(column: &Column, value: Option<&str>) -> Result<Self> {
        let t = not_null(column, value, "Vec<u8>")?;
        crate::conn::parse_binary(t).map_err(|_| Error::new(format!(
            "column {}: the value {t:?} cannot be read as Vec<u8> (a BINARY or VARBINARY value is needed)", column.name)))
    }
}

// ---------------------------------------------------------------- rows

/// A column position or a column name (case-insensitive: NPS folds an
/// unquoted name to upper case).
///
/// (#1054) A name that two or more columns have (`SELECT 1, 2` gives two
/// columns `?COLUMN?`) is an error in [`Row::get`] and [`Row::text`]: the
/// driver cannot know which one you mean. Read such a column by position,
/// or give the columns distinct names with `AS`.
pub trait ColumnIndex {
    fn index_in(&self, columns: &[Column]) -> Option<usize>;
    fn describe(&self) -> String;
    /// True when the index names more than one column. A position never does.
    fn is_ambiguous(&self, _columns: &[Column]) -> bool { false }
}
impl ColumnIndex for usize {
    fn index_in(&self, columns: &[Column]) -> Option<usize> { (*self < columns.len()).then_some(*self) }
    fn describe(&self) -> String { format!("column {self}") }
}
impl ColumnIndex for &str {
    fn index_in(&self, columns: &[Column]) -> Option<usize> { columns.iter().position(|c| c.name.eq_ignore_ascii_case(self)) }
    fn describe(&self) -> String { format!("column {self:?}") }
    fn is_ambiguous(&self, columns: &[Column]) -> bool {
        columns.iter().filter(|c| c.name.eq_ignore_ascii_case(self)).nth(1).is_some()
    }
}

/// One row with its columns, for typed reads: `row.get::<i64, _>("ID")?`.
/// [`crate::Rows::iter`] gives them; wrap a [`crate::QueryIter`] item with
/// [`Row::new`].
#[derive(Debug, Clone, Copy)]
pub struct Row<'a> { columns: &'a [Column], values: &'a [Option<String>] }

impl<'a> Row<'a> {
    pub fn new(columns: &'a [Column], values: &'a [Option<String>]) -> Row<'a> { Row { columns, values } }
    pub fn columns(&self) -> &'a [Column] { self.columns }
    pub fn len(&self) -> usize { self.values.len() }
    pub fn is_empty(&self) -> bool { self.values.is_empty() }
    /// The text of a value; `None` for SQL NULL. An unknown column is an error.
    pub fn text<I: ColumnIndex>(&self, idx: I) -> Result<Option<&'a str>> {
        let i = self.position(&idx)?;
        Ok(self.values[i].as_deref())
    }
    /// The value as `T`. NULL needs `Option<T>`; a value that does not fit
    /// `T` and an unknown column are errors.
    pub fn get<T: FromSql, I: ColumnIndex>(&self, idx: I) -> Result<T> {
        let i = self.position(&idx)?;
        T::from_sql(&self.columns[i], self.values[i].as_deref())
    }
    fn position<I: ColumnIndex>(&self, idx: &I) -> Result<usize> {
        // (#1054) Never give the first of two equal names in silence.
        if idx.is_ambiguous(self.columns) {
            return Err(Error::new(format!("{} is ambiguous: two or more columns have this name; read it by \
                                           position or give the columns distinct names with AS", idx.describe())));
        }
        idx.index_in(self.columns).filter(|i| *i < self.values.len())
            .ok_or_else(|| Error::new(format!("no {} in this row ({} columns)", idx.describe(), self.values.len())))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn col(name: &str) -> Column { Column { name: name.into(), oid: 0 } }
    fn get<T: FromSql>(v: Option<&str>) -> Result<T> { T::from_sql(&col("C"), v) }

    #[test]
    fn numeric_is_exact_980() {
        for t in ["0", "1.50", "-0.000000000000000000000000000000000001", "99999999999999999999999999999999999999",
                  "-12345678901234567890.123456789012345678", "123.4500"] {
            let n: Numeric = t.parse().unwrap();
            assert_eq!(n.to_string(), t, "round trip");
        }
        assert_eq!("1.50".parse::<Numeric>().unwrap(), "1.5".parse::<Numeric>().unwrap());
        assert_eq!("+.5".parse::<Numeric>().unwrap().to_string(), "0.5");
        for bad in ["", "-", ".", "1e5", "1.2.3", "abc", " 1", "100000000000000000000000000000000000000", "NaN"] {
            assert!(bad.parse::<Numeric>().is_err(), "{bad:?}");
        }
        assert!(Numeric::new(1, 39).is_err());
        assert_eq!(Numeric::new(-5, 3).unwrap().to_string(), "-0.005");
    }

    #[test]
    fn dates_times_and_timestamps_980() {
        let d: Date = "0044-03-15 BC".parse().unwrap();
        assert_eq!((d.year(), d.month(), d.day()), (-43, 3, 15));
        assert_eq!(d.to_string(), "0044-03-15 BC");
        assert_eq!("2024-02-29".parse::<Date>().unwrap().to_string(), "2024-02-29");
        for bad in ["2023-02-29", "2024-13-01", "2024-1-01", "24-01-01", "0000-01-01 BC", "2024-01-01x", ""] {
            assert!(bad.parse::<Date>().is_err(), "{bad:?}");
        }
        let t: Time = "12:34:56.5".parse().unwrap();
        assert_eq!((t.hour(), t.minute(), t.second(), t.microsecond()), (12, 34, 56, 500_000));
        assert_eq!(t.to_string(), "12:34:56.5");
        for bad in ["24:00:00", "12:60:00", "12:00:00.", "12:00:00.1234567", "1:2:3", "noon"] {
            assert!(bad.parse::<Time>().is_err(), "{bad:?}");
        }
        // Measured: a BC timestamp in a text row has no seconds.
        let ts: Timestamp = "0044-03-15 10:00 BC".parse().unwrap();
        assert_eq!(ts.to_string(), "0044-03-15 10:00:00 BC");
        let ts: Timestamp = "2024-01-02 03:04:05.123456".parse().unwrap();
        assert_eq!(ts.to_string(), "2024-01-02 03:04:05.123456");
        assert_eq!(ts.time().microsecond(), 123_456);
        assert!("2024-01-02".parse::<Timestamp>().is_err());
        let tz: TimeTz = "12:00:00-05:30".parse().unwrap();
        assert_eq!((tz.offset_seconds(), tz.to_string()), (-19_800, "12:00:00-05:30".to_string()));
        assert_eq!("12:00:00+02".parse::<TimeTz>().unwrap().offset_seconds(), 7200);
        assert!("12:00:00".parse::<TimeTz>().is_err());
    }

    /// The interval text of the server, measured on NPS 7.2 and 11.2.
    #[test]
    fn interval_text_980() {
        for (t, months, micros) in [("1 year 2 mons 2 days 19:54:53.5", 14, 2 * DAY_MICROS + 71_693_500_000),
                                    ("-1 year -2 mons", -14, 0), ("1 day 01:00:00", 0, DAY_MICROS + 3_600_000_000),
                                    ("-1 day", 0, -DAY_MICROS), ("00:00:00", 0, 0), ("1 mon", 1, 0),
                                    ("-00:00:00.5", 0, -500_000), ("-2 days -03:00:00", 0, -2 * DAY_MICROS - 10_800_000_000)] {
            let i: Interval = t.parse().unwrap();
            assert_eq!((i.months(), i.micros()), (months, micros), "{t}");
            assert_eq!(i.to_string(), t, "round trip");
        }
        for bad in ["", "1", "1 week", "x days", "1 day 25:61:00"] {
            assert!(bad.parse::<Interval>().is_err(), "{bad:?}");
        }
    }

    #[test]
    fn from_sql_reads_and_refuses_980() {
        assert_eq!(get::<i64>(Some("-42")).unwrap(), -42);
        assert_eq!(get::<Option<i32>>(None).unwrap(), None);
        let e = get::<i32>(None).unwrap_err();
        assert!(e.message().contains("is NULL") && e.message().contains("Option<i32>"), "{}", e.message());
        assert!(get::<i8>(Some("128")).is_err(), "out of range is an error, never a wrap");
        assert!(get::<i64>(Some("1.5")).is_err());
        assert!(get::<u32>(Some("-1")).is_err());
        assert_eq!(get::<f64>(Some("1e+20")).unwrap(), 1e20);
        assert!(get::<f64>(Some("NaN")).unwrap().is_nan());
        assert_eq!(get::<f64>(Some("-Infinity")).unwrap(), f64::NEG_INFINITY);
        assert!(get::<f64>(Some("inf")).is_err());
        assert!(get::<f32>(Some("1e300")).is_err(), "no silent infinity");
        // (#1054) No silent zero; a subnormal f32 and a real zero still read.
        assert!(get::<f32>(Some("1e-50")).unwrap_err().message().contains("too small for f32"));
        assert!(get::<f32>(Some("-1e-50")).is_err());
        assert_eq!(get::<f32>(Some("1e-40")).unwrap(), 1e-40f32);
        assert_eq!(get::<f32>(Some("-0")).unwrap(), 0.0f32);
        assert_eq!(get::<f32>(Some("0.1")).unwrap(), 0.1f32);
        assert!(get::<bool>(Some("true")).unwrap() && !get::<bool>(Some("f")).unwrap());
        assert!(get::<bool>(Some("yes")).is_err());
        assert_eq!(get::<Vec<u8>>(Some("X'C3A9'")).unwrap(), vec![0xC3, 0xA9]);
        assert!(get::<Vec<u8>>(Some("C3A9")).is_err());
        assert_eq!(get::<Numeric>(Some("1.50")).unwrap().scale(), 2);
        let e = get::<Date>(Some("hello")).unwrap_err();
        assert!(e.message().contains("column C") && e.message().contains("Date"), "{}", e.message());
    }

    #[test]
    fn row_by_index_and_name_980() {
        let cols = vec![col("ID"), col("Name")];
        let vals = vec![Some("7".to_string()), None];
        let r = Row::new(&cols, &vals);
        assert_eq!(r.get::<i64, _>(0).unwrap(), 7);
        assert_eq!(r.get::<i64, _>("id").unwrap(), 7);
        assert_eq!(r.get::<Option<String>, _>("NAME").unwrap(), None);
        assert!(r.get::<i64, _>(2).unwrap_err().message().contains("no column 2"));
        assert!(r.get::<i64, _>("nope").unwrap_err().message().contains("no column \"nope\""));
        assert_eq!(r.text(0).unwrap(), Some("7"));
        // (#1054) Two columns with one name: by name is an error, by position works.
        let cols = vec![col("?COLUMN?"), col("?column?"), col("X")];
        let vals = vec![Some("1".to_string()), Some("2".to_string()), Some("3".to_string())];
        let r = Row::new(&cols, &vals);
        assert!(r.get::<i64, _>("?COLUMN?").unwrap_err().message().contains("is ambiguous"));
        assert!(r.text("?column?").unwrap_err().message().contains("is ambiguous"));
        assert_eq!((r.get::<i64, _>(1).unwrap(), r.get::<i64, _>("x").unwrap()), (2, 3));
    }
}
