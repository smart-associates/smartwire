// Value decoding: DBOS tuples ('X' and 'Y'), text rows ('D') and the row
// descriptor ('T'). The rules are those of smartwire-python-async.

import { CharDecodeError, decodeChar, decodeJson, strictUtf8Text } from "./charenc";
import { SmartWireError } from "./errors";
import type { CharVarcharEncoding, Column, JsonEncoding, Value } from "./types";

// DBOS field type codes (the engine enum, not PG OIDs).
export const T = {
  DOUBLE: 2, INT: 3, FLOAT: 4, DATE: 6, NUMERIC: 7, TIME: 8, TIMESTAMP: 9,
  INTERVAL: 10, TIMETZ: 11, BOOL: 12, INT1: 13, BINARY: 14, CHAR: 15,
  VARCHAR: 16, UNKNOWN: 18, INT2: 19, INT8: 20, VARFIXEDCHAR: 21,
  GEOMETRY: 22, VARBINARY: 23, NCHAR: 25, NVARCHAR: 26, JSON: 30,
  JSONB: 31, JSONPATH: 32,
} as const;

const US_PER_DAY = 86_400_000_000n;

// The OIDs whose atttypmod is a length (measured on NPS 7.2 and 11.2).
const LENGTH_OIDS = new Set([1042, 1043, 2522, 2530, 2568]);

/**
 * The column of a 'T' field. NPS adds a header to atttypmod: 12 on NPS 7.2
 * and 16 when the session uses 64-bit varlena. A value below the header
 * gives no size, never a guess.
 */
export function columnInfo(name: string, oid: number, typmod: number, varlena64: boolean): Column {
  const off = varlena64 ? 16 : 12;
  const col: Column = { name, typeOid: oid };
  if (oid === 1700 && typmod >= off) {
    const precision = typmod >> 16;
    const scale = (typmod & 0xffff) - off;
    if (scale >= 0 && scale <= precision) {
      col.precision = precision;
      col.scale = scale;
    }
  } else if (LENGTH_OIDS.has(oid) && typmod >= off) {
    col.length = typmod - off;
  }
  return col;
}

/** Parse a 'T' (row descriptor) body. */
export function parseRowDescription(body: Buffer, varlena64: boolean): Column[] {
  if (body.length < 2) throw new SmartWireError("malformed row descriptor: too short");
  const n = body.readInt16BE(0);
  let p = 2;
  const cols: Column[] = [];
  for (let i = 0; i < n; i++) {
    const z = body.indexOf(0, p);
    if (z < 0 || z + 11 > body.length) throw new SmartWireError("malformed row descriptor: field past its end");
    const name = body.toString("utf8", p, z);
    p = z + 1;
    const oid = body.readInt32BE(p);
    const typmod = body.readInt32BE(p + 6);
    p += 4 + 2 + 4 + 1; // oid, typlen, atttypmod, format
    cols.push(columnInfo(name, oid, typmod, varlena64));
  }
  return cols;
}

// ---- text formatting (the server's own text forms) -------------------------

function pad2(n: number): string {
  return n < 10 ? "0" + n : String(n);
}

/** A time of day from microseconds, as the server prints it. */
export function fmtTime(us: bigint): string {
  const s = us / 1_000_000n;
  const frac = us % 1_000_000n;
  const sec = Number(s);
  let t = `${pad2(Math.floor(sec / 3600))}:${pad2(Math.floor((sec % 3600) / 60))}:${pad2(sec % 60)}`;
  if (frac !== 0n) t += "." + frac.toString().padStart(6, "0").replace(/0+$/, "");
  return t;
}

// Julian day conversions (date2j and j2date). They need C-style truncation
// toward zero.
function date2j(y: number, m: number, d: number): number {
  const m12 = Math.trunc((m - 14) / 12);
  return Math.trunc((1461 * (y + 4800 + m12)) / 4)
    + Math.trunc((367 * (m - 2 - 12 * m12)) / 12)
    - Math.trunc((3 * Math.trunc((y + 4900 + m12) / 100)) / 4) + d - 32075;
}

function j2date(jd: number): [number, number, number] {
  let li = jd + 68569;
  const n = Math.trunc((4 * li) / 146097);
  li -= Math.trunc((146097 * n + 3) / 4);
  const i = Math.trunc((4000 * (li + 1)) / 1461001);
  li += 31 - Math.trunc((1461 * i) / 4);
  const j = Math.trunc((80 * li) / 2447);
  const day = li - Math.trunc((2447 * j) / 80);
  li = Math.trunc(j / 11);
  return [100 * (n - 49) + i + li, j + 2 - 12 * li, day];
}

const J2000 = date2j(2000, 1, 1);

/**
 * The date text and the BC suffix of a DBOS day number. The year always
 * has 4 digits; a BC year keeps the " BC" marker of the server, so a BC
 * date never reads as an AD date.
 */
export function isoDateParts(daysSince2000: number): [string, string] {
  const [y, m, d] = j2date(daysSince2000 + J2000);
  if (y <= 0) return [`${String(1 - y).padStart(4, "0")}-${pad2(m)}-${pad2(d)}`, " BC"];
  return [`${String(y).padStart(4, "0")}-${pad2(m)}-${pad2(d)}`, ""];
}

/** An INTERVAL as the server prints it ('-1 year -1 mon', '1 day', '-01:00:00'). */
export function fmtInterval(us: bigint, months: number): string {
  const years = Math.trunc(months / 12);
  const mons = months - 12 * years;
  const days = us / US_PER_DAY; // BigInt division truncates toward zero
  const rem = us - days * US_PER_DAY;
  const parts: string[] = [];
  const add = (n: number, unit: string): void => {
    if (n !== 0) parts.push(`${n} ${unit}${Math.abs(n) === 1 ? "" : "s"}`);
  };
  add(years, "year");
  add(mons, "mon");
  add(Number(days), "day");
  if (rem !== 0n || parts.length === 0) parts.push((rem < 0n ? "-" : "") + fmtTime(rem < 0n ? -rem : rem));
  return parts.join(" ");
}

/** A scaled integer as decimal text, with no loss. */
export function fmtDecimal(v: bigint, scale: number): string {
  if (scale === 0) return v.toString();
  const neg = v < 0n;
  const digits = (neg ? -v : v).toString().padStart(scale + 1, "0");
  return `${neg ? "-" : ""}${digits.slice(0, -scale)}.${digits.slice(-scale)}`;
}

// ---- DBOS tuples --------------------------------------------------------------

/**
 * The descriptor of the DBOS tuples of one statement ('X') and the row
 * decoder ('Y'). Records are LITTLE-endian. Fixed fields sit at byte
 * offsets; varying fields follow fixed_fields_size, each with an LE u16
 * length that INCLUDES its own two bytes, padded to an even length. The
 * null bitmap starts at record offset 2 (bit k = physical field k, LSB
 * first in each byte).
 */
export class DbosDescriptor {
  readonly nullsAllowed: boolean;
  readonly fixedFieldsSize: number;
  readonly numFields: number;
  readonly ftype: number[] = [];
  readonly fsize: number[] = [];
  readonly foffset: number[] = [];
  readonly fphys: number[] = [];
  readonly ffixed: boolean[] = [];
  /**
   * The first value that does not decode: its field index and the reason.
   * The reader raises 22021 after the 'Z', so the stream stays in step.
   */
  decodeError: { col: number; text: string } | undefined;

  constructor(body: Buffer, private readonly enc: CharVarcharEncoding, private readonly jsonEnc: JsonEncoding = "auto") {
    if (body.length < 36) throw new SmartWireError("malformed row descriptor: DBOS header too short");
    this.nullsAllowed = body.readInt32BE(4) !== 0;
    this.fixedFieldsSize = body.readInt32BE(24);
    this.numFields = body.readInt32BE(32);
    if (this.numFields < 0 || 36 + this.numFields * 36 > body.length) {
      throw new SmartWireError(`malformed row descriptor: ${this.numFields} fields do not fit`);
    }
    let pos = 36;
    for (let i = 0; i < this.numFields; i++) {
      const size = body.readInt32BE(pos + 4);
      // A row holds at most 64 KiB; the size drives the CHAR padding.
      if (size < 0 || size > 65536) throw new SmartWireError(`malformed row descriptor: field size ${size} out of range`);
      this.ftype.push(body.readInt32BE(pos));
      this.fsize.push(size);
      this.foffset.push(body.readInt32BE(pos + 12));
      this.fphys.push(body.readInt32BE(pos + 16));
      this.ffixed.push(body.readInt32BE(pos + 28) !== 0);
      pos += 36;
    }
  }

  private pos(rec: Buffer, i: number): number {
    if (this.ffixed[i]) return this.foffset[i];
    const idx = this.foffset[i]; // the offset holds the varying INDEX
    // Bound the index from the server, keep each step inside the record and
    // require each length word to be 2 or more, so the walk always moves on.
    if (idx < 0 || idx > this.numFields) throw new SmartWireError(`malformed row descriptor: varying index ${idx}`);
    let p = this.fixedFieldsSize;
    for (let k = 0; k < idx; k++) {
      if (p < 0 || p + 2 > rec.length) throw new SmartWireError("malformed dbos tuple: varying field past record end");
      const ln = rec[p] | (rec[p + 1] << 8);
      if (ln < 2) throw new SmartWireError(`malformed dbos tuple: varying length ${ln}`);
      p += ln % 2 === 0 ? ln : ln + 1;
    }
    return p;
  }

  private varying(rec: Buffer, p: number): Buffer {
    if (p < 0 || p + 2 > rec.length) throw new SmartWireError("malformed dbos tuple: varying field past record end");
    const ln = (rec[p] | (rec[p + 1] << 8)) - 2;
    if (ln < 0 || p + 2 + ln > rec.length) throw new SmartWireError("malformed dbos tuple: varying field past record end");
    return rec.subarray(p + 2, p + 2 + ln);
  }

  private need(rec: Buffer, p: number, n: number): void {
    if (p < 0 || p + n > rec.length) throw new SmartWireError("malformed dbos tuple: fixed field past record end");
  }

  /** Decode one 'Y' body into `cols` values. */
  decode(body: Buffer, cols: number): Value[] {
    if (body.length < 4) throw new SmartWireError("malformed dbos tuple: too short");
    const recLen = body.readInt32BE(0);
    if (recLen < 0 || 4 + recLen > body.length) throw new SmartWireError("malformed dbos tuple: record length");
    const rec = body.subarray(4, 4 + recLen);
    const row: Value[] = new Array<Value>(cols).fill(null);
    const n = Math.min(cols, this.numFields);
    for (let i = 0; i < n; i++) {
      const ph = this.fphys[i];
      if (this.nullsAllowed) {
        const at = 2 + (ph >> 3);
        if (ph < 0 || at >= rec.length) throw new SmartWireError("malformed dbos tuple: null bitmap");
        if ((rec[at] >> (ph & 7)) & 1) continue; // SQL NULL
      }
      row[i] = this.field(rec, i);
    }
    return row;
  }

  private field(rec: Buffer, i: number): Value {
    const p = this.pos(rec, i);
    const flen = this.fsize[i];
    const t = this.ftype[i];
    switch (t) {
      case T.INT1: this.need(rec, p, 1); return rec.readInt8(p);
      case T.INT2: this.need(rec, p, 2); return rec.readInt16LE(p);
      case T.INT: this.need(rec, p, 4); return rec.readInt32LE(p);
      case T.INT8: this.need(rec, p, 8); return rec.readBigInt64LE(p);
      case T.DOUBLE: this.need(rec, p, 8); return rec.readDoubleLE(p);
      // REAL is single precision: the float32 value, widened with no change.
      case T.FLOAT: this.need(rec, p, 4); return rec.readFloatLE(p);
      case T.BOOL: this.need(rec, p, 1); return rec[p] !== 0;
      case T.CHAR: this.need(rec, p, flen); return this.chars(rec.subarray(p, p + flen), i);
      case T.VARCHAR: return this.chars(this.varying(rec, p), i);
      case T.VARFIXEDCHAR: return this.chars(this.varying(rec, p), i).padEnd(flen);
      // The untyped literal (type 18) comes as VARCHAR in the database
      // encoding (measured on NPS 7.2 and 11.2), so it decodes as VARCHAR does.
      case T.UNKNOWN: return this.chars(this.varying(rec, p), i);
      case T.JSON: case T.JSONB: case T.JSONPATH: {
        // 9.11 (#1063): UTF-8, else LATIN9; 22021 only under jsonEncoding utf8.
        const s = decodeJson(this.jsonEnc, this.varying(rec, p));
        if (s !== undefined) return s;
        this.decodeError ??= { col: i, text: jsonErrorText(UTF8_TYPE_NAMES[t]) };
        return "";
      }
      case T.NCHAR: case T.NVARCHAR: {
        const s = this.utf8(this.varying(rec, p), i, UTF8_TYPE_NAMES[t]);
        // NCHAR(n) is fixed width, but the server sends it without the
        // trailing blanks. The field size is n characters, so pad to n
        // code points.
        if (t !== T.NCHAR) return s;
        const cps = [...s].length;
        return cps < flen ? s + " ".repeat(flen - cps) : s;
      }
      case T.BINARY: case T.VARBINARY: case T.GEOMETRY:
        // Binary data is a Buffer (a copy: the record buffer is reused).
        return Buffer.from(this.varying(rec, p));
      case T.DATE: {
        this.need(rec, p, 4);
        const [d, bc] = isoDateParts(rec.readInt32LE(p));
        return d + bc;
      }
      case T.TIME: this.need(rec, p, 8); return fmtTime(rec.readBigInt64LE(p));
      case T.TIMESTAMP: {
        this.need(rec, p, 8);
        const us = rec.readBigInt64LE(p);
        let days = us / US_PER_DAY;
        let rem = us % US_PER_DAY;
        if (rem < 0n) { rem += US_PER_DAY; days -= 1n; } // floor division
        const [d, bc] = isoDateParts(Number(days));
        return `${d} ${fmtTime(rem)}${bc}`;
      }
      case T.INTERVAL: this.need(rec, p, 12); return fmtInterval(rec.readBigInt64LE(p), rec.readInt32LE(p + 8));
      case T.TIMETZ: {
        this.need(rec, p, 12);
        const us = rec.readBigInt64LE(p);
        const zone = rec.readInt32LE(p + 8); // seconds west of UTC
        const az = Math.abs(zone);
        const zh = Math.floor(az / 3600);
        const zm = Math.floor((az % 3600) / 60);
        return fmtTime(us) + (zone <= 0 ? "+" : "-") + pad2(zh) + (zm ? ":" + pad2(zm) : "");
      }
      case T.NUMERIC: {
        // The size packs precision and scale. The value is 1, 2 or 4 LE
        // 32-bit words, the MOST significant word first, two's complement.
        // BigInt keeps every one of the 38 digits.
        const prec = (flen >> 8) & 0x7f;
        const scale = flen & 0xff;
        const words = prec <= 9 ? 1 : prec <= 18 ? 2 : 4;
        this.need(rec, p, words * 4);
        let acc = 0n;
        for (let w = 0; w < words; w++) acc = (acc << 32n) | BigInt(rec.readUInt32LE(p + w * 4));
        const bits = BigInt(32 * words);
        if (acc >= 1n << (bits - 1n)) acc -= 1n << bits;
        return fmtDecimal(acc, scale);
      }
      default:
        // Anything not handled: varying text, always UTF-8.
        return this.utf8(this.varying(rec, p), i, "text");
    }
  }

  private chars(b: Buffer, i: number): string {
    try {
      return decodeChar(this.enc, b);
    } catch (e) {
      if (e instanceof CharDecodeError) {
        // Keep the first error; the reader raises it after the 'Z', so the
        // connection stays in step. The value itself never reaches a caller.
        this.decodeError ??= { col: i, text: e.message };
        return "";
      }
      throw e;
    }
  }

  /**
   * NCHAR, NVARCHAR and types that the driver does not know are always UTF-8, whatever
   * charVarcharEncoding says. Bad bytes once became U+FFFD with no error,
   * so damaged data read as good data. Now they record a decode error.
   */
  private utf8(b: Buffer, i: number, kind: string): string {
    const s = strictUtf8Text(b);
    if (s !== undefined) return s;
    this.decodeError ??= { col: i, text: utf8ErrorText(kind) };
    return "";
  }
}

const UTF8_TYPE_NAMES: Record<number, string> = {
  [T.NCHAR]: "NCHAR", [T.NVARCHAR]: "NVARCHAR", [T.JSON]: "JSON", [T.JSONB]: "JSONB", [T.JSONPATH]: "JSONPATH",
};

function utf8ErrorText(kind: string): string {
  return `the bytes of a ${kind} value are not valid UTF-8`;
}

function jsonErrorText(kind: string): string {
  return `the bytes of a ${kind} value are not valid UTF-8; jsonEncoding is utf8: use auto (the default) or latin9`;
}

// The type OIDs of JSON, JSONB and JSONPATH in a text row (NPS 11.2).
const JSON_OIDS: Record<number, string> = { 2652: "JSON", 2653: "JSONB", 2654: "JSONPATH" };

// ---- text rows ('D') --------------------------------------------------------

// On the 'D' path (a query with no table) NPS sends VARBINARY, ST_GEOMETRY
// and a hex literal as the text X'00FF'.
const BINARY_TEXT_OIDS = new Set([2568, 2569, 2552]);

function binaryText(text: string): Buffer {
  if (text.length < 3 || (text[0] !== "X" && text[0] !== "x") || text[1] !== "'" || text[text.length - 1] !== "'") {
    throw new SmartWireError(`VARBINARY text is not X'..': ${JSON.stringify(text.slice(0, 40))}`);
  }
  const hex = text.slice(2, -1);
  if (hex.length % 2 !== 0 || !/^[0-9A-Fa-f]*$/.test(hex)) {
    throw new SmartWireError(`VARBINARY text is not X'..': ${JSON.stringify(text.slice(0, 40))}`);
  }
  return Buffer.from(hex, "hex");
}

/** The value of one text cell, by type OID (OIDs measured on NPS 7.2 and 11.2). */
export function textValue(oid: number, text: string): Value {
  switch (oid) {
    case 2500: case 21: case 23: return Number(text);
    case 20: return BigInt(text);
    case 700: return Math.fround(Number(text));
    case 701: return Number(text);
    case 16: return text === "t" || text === "true";
    default:
      if (BINARY_TEXT_OIDS.has(oid)) return binaryText(text);
      return text; // NUMERIC stays exact text; DATE, TIME and TIMESTAMP stay ISO text
  }
}

/**
 * Parse a 'D' body. Every length comes from the server and is checked.
 * Text cells are always UTF-8: `bad` gets the index of a cell that is not.
 * JSON, JSONB and JSONPATH cells follow jsonEnc (9.11).
 */
export function parseDataRow(body: Buffer, columns: Column[], bad?: (col: number, text: string) => void,
  jsonEnc: JsonEncoding = "auto"): Value[] {
  const n = columns.length;
  const bmLen = (n + 7) >> 3;
  if (body.length < bmLen) throw new SmartWireError("data row shorter than its null bitmap");
  let p = bmLen;
  const end = body.length;
  const row: Value[] = new Array<Value>(n).fill(null);
  for (let i = 0; i < n; i++) {
    if (!((body[i >> 3] >> (7 - (i & 7))) & 1)) continue;
    if (p + 4 > end) throw new SmartWireError(`data row ends before column ${i + 1}`);
    const incl = body.readInt32BE(p);
    if (incl < 4 || p + incl > end) {
      throw new SmartWireError(`column ${i + 1} value length ${incl} does not fit the row (${end - p} bytes left)`);
    }
    const cell = body.subarray(p + 4, p + incl);
    const json = JSON_OIDS[columns[i].typeOid];
    const text = json !== undefined ? decodeJson(jsonEnc, cell) : strictUtf8Text(cell);
    p += incl;
    if (text === undefined) {
      bad?.(i, json !== undefined ? jsonErrorText(json) : utf8ErrorText("text"));
      continue;
    }
    row[i] = textValue(columns[i].typeOid, text);
  }
  if (p !== end) throw new SmartWireError(`data row has ${end - p} bytes after its last column`);
  return row;
}
