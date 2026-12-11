// The encoding of CHAR, VARCHAR and VARFIXEDCHAR bytes (the same rules as
// the char_varchar_encoding key of the other smartwire drivers).
//
// The appliance sends CHAR and VARCHAR values of a table scan (a DBOS row)
// in the stored encoding of the database, not in the session encoding.
// LATIN9 is the default of the appliance, so it is the default here. A
// database that stores LATIN1 or raw UTF-8 bytes needs the option, or every
// non-ASCII character reads wrong with no sign. NCHAR, NVARCHAR and JSON are
// always UTF-8. A text row ('D') carries the session encoding, UTF-8, so the
// option does not apply there.

import { SmartWireError } from "./errors";
import type { CharVarcharEncoding } from "./types";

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

export function decodeLatin1(b: Buffer): string {
  return b.toString("latin1");
}

const strictUtf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** Thrown by decodeChar; the reader keeps it and raises after the 'Z'. */
export class CharDecodeError extends Error {}

/**
 * Strict UTF-8 for the types that are always UTF-8 (NCHAR, NVARCHAR, JSON,
 * unknown types and text-row cells). Returns undefined for bytes that are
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
