// The encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes (the same rules as
// the char_varchar_encoding key of the other smartwire drivers).
//
// The appliance sends CHAR and VARCHAR values of a table scan (a DBOS row)
// in the stored encoding of the database, not in the session encoding.
// LATIN9 is the default of the appliance, so it is the default here. A
// database that stores LATIN1 or raw UTF-8 bytes needs the option, or every
// non-ASCII character reads wrong with no sign. NCHAR and NVARCHAR are
// always UTF-8. A text row ('D') carries the session encoding, UTF-8, so the
// option does not apply there. JSON, JSONB and JSONPATH have no fixed
// encoding on the wire: see decodeJson.

import { SmartWireError } from "./errors";
import type { CharVarcharEncoding, JsonEncoding } from "./types";

// The accepted spellings, the same as the other drivers. The match ignores
// case and blanks at the ends.
const NAMES: Record<string, CharVarcharEncoding> = {
  "latin9": "latin9", "latin-9": "latin9", "iso-8859-15": "latin9",
  "latin1": "latin1", "latin": "latin1", "iso-8859-1": "latin1",
  "utf8": "utf8", "utf-8": "utf8",
};

/**
 * The encoding of an option value. undefined is the default, latin9. Any
 * other value, an empty value too, fails before any network I/O: a silent
 * fall back to latin9 would decode a UTF-8 database wrong with no error.
 * The message does not repeat the value: a connection string with an
 * unquoted password can put the password there.
 */
export function parseCharVarcharEncoding(value: unknown): CharVarcharEncoding {
  if (value === undefined) return "latin9";
  if (typeof value === "string") {
    const e = NAMES[value.trim().toLowerCase()];
    if (e !== undefined) return e;
  }
  throw new SmartWireError(
    "charVarcharEncoding must be latin9, latin1 or utf8 (also latin-9, iso-8859-15, latin, " +
    "iso-8859-1, utf-8); no connection was opened");
}

// LATIN9 (ISO 8859-15) is LATIN1 except at these eight positions.
const LATIN9: Record<number, string> = {
  0xa4: "€", 0xa6: "Š", 0xa8: "š", 0xb4: "Ž",
  0xb8: "ž", 0xbc: "Œ", 0xbd: "œ", 0xbe: "Ÿ",
};

export function decodeLatin9(b: Buffer): string {
  let out = "";
  for (let i = 0; i < b.length; i++) {
    const x = b[i];
    out += LATIN9[x] ?? String.fromCharCode(x);
  }
  return out;
}

const LATIN9_BYTE = new Map(Object.entries(LATIN9).map(([b, ch]) => [ch, Number(b)]));

/**
 * The LATIN9 bytes of a text, or the first character that LATIN9 cannot
 * hold. Never a replacement character: the bulk load must name the value
 * that it cannot write (contract section 7.2).
 */
export function encodeLatin9(text: string): Buffer | { bad: string } {
  const out = Buffer.alloc(text.length);
  let n = 0;
  for (const ch of text) {
    const mapped = LATIN9_BYTE.get(ch);
    const code = ch.codePointAt(0) as number;
    if (mapped !== undefined) out[n++] = mapped;
    // The eight Latin-1 characters that LATIN9 replaced are not in LATIN9.
    else if (code <= 0xff && LATIN9[code] === undefined) out[n++] = code;
    else return { bad: ch };
  }
  return out.subarray(0, n);
}

export function decodeLatin1(b: Buffer): string {
  return b.toString("latin1");
}

const strictUtf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** Thrown by decodeChar; the reader keeps it and raises after the 'Z'. */
export class CharDecodeError extends Error {}

/**
 * Strict UTF-8 for the types that are always UTF-8 (NCHAR, NVARCHAR and
 * text-row cells). Returns undefined for bytes that are
 * not UTF-8: a replacement character in their place would read as data.
 */
export function strictUtf8Text(b: Buffer): string | undefined {
  try {
    return strictUtf8.decode(b);
  } catch {
    return undefined;
  }
}

/**
 * The text of the bytes of one CHAR or VARCHAR value. Under utf8, bytes
 * that are not valid UTF-8 throw: a replacement character in their place
 * would read as data.
 */
export function decodeChar(enc: CharVarcharEncoding, b: Buffer): string {
  if (enc === "latin1") return decodeLatin1(b);
  if (enc === "utf8") {
    try {
      return strictUtf8.decode(b);
    } catch {
      throw new CharDecodeError(
        "the bytes of a CHAR or VARCHAR value are not valid UTF-8; set charVarcharEncoding " +
        "to the encoding of the database (latin9 or latin1)");
    }
  }
  return decodeLatin9(b);
}

/**
 * The jsonEncoding option. undefined is "auto". Any other value fails
 * before any network I/O. The message does not repeat the value.
 */
export function parseJsonEncoding(value: unknown): JsonEncoding {
  if (value === undefined) return "auto";
  if (typeof value === "string") {
    const v = value.trim().toLowerCase();
    if (v === "auto") return "auto";
    if (v === "utf8" || v === "utf-8") return "utf8";
    if (v === "latin9" || v === "latin-9" || v === "iso-8859-15") return "latin9";
  }
  throw new SmartWireError("jsonEncoding must be auto, utf8 or latin9; no connection was opened");
}

/**
 * The text of a JSON, JSONB or JSONPATH value (session-settings.md 9.11,
 * #1063). NPS 11.2 has no fixed wire encoding for these types: a value
 * whose characters all exist in LATIN9 comes in LATIN9, any other value in
 * UTF-8, and the wire has no marker. "auto": UTF-8, and when the bytes are
 * not valid UTF-8, LATIN9; never an error. "latin9": always LATIN9.
 * "utf8": strict UTF-8; undefined for other bytes (the caller raises 22021).
 *
 * Limit of the server: a LATIN9 value whose bytes are also valid UTF-8
 * (for example the two characters "Ã©", bytes c3 a9) reads as the UTF-8
 * character ("é"). The bytes cannot show this case.
 */
export function decodeJson(mode: JsonEncoding, b: Buffer): string | undefined {
  if (mode === "latin9") return decodeLatin9(b);
  const s = strictUtf8Text(b);
  if (s !== undefined || mode === "utf8") return s;
  return decodeLatin9(b);
}
