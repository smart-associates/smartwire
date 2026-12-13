// The literal function is the injection boundary: each rule has a test.

import { strict as assert } from "node:assert";
import { describe, it } from "node:test";
import { literal, renderParams } from "../src/sql";

describe("literal()", () => {
  it("doubles a single quote", () => {
    assert.equal(literal("O'Brien"), "'O''Brien'");
    assert.equal(literal("'; DROP TABLE t; --"), "'''; DROP TABLE t; --'");
  });

  it("keeps a backslash as one literal character (NPS has no backslash escape)", () => {
    assert.equal(literal("a\\'b"), "'a\\''b'");
    assert.equal(literal("C:\\dir\\"), "'C:\\dir\\'");
  });

  it("refuses a NUL, which would cut the query on the wire", () => {
    assert.throws(() => literal("abc\0' OR 1=1 --"), /NUL/);
  });

  it("keeps non-ASCII text unchanged (the query goes as UTF-8)", () => {
    assert.equal(literal("€uro Š ž œ Ÿ"), "'€uro Š ž œ Ÿ'");
    assert.equal(literal("café ż 日本 😀"), "'café ż 日本 😀'");
  });

  it("refuses NaN and both infinities", () => {
    for (const v of [NaN, Infinity, -Infinity]) assert.throws(() => literal(v), /not a finite number/);
  });

  it("gives a number a leading blank, so '100-?' with -1 is never a comment", () => {
    assert.equal(literal(-1), " -1");
    assert.equal(renderParams("SELECT 100-?", [-1]), "SELECT 100- -1");
    assert.equal(literal(5n), " 5");
    assert.equal(literal(-123456789012345678901234567890n), " -123456789012345678901234567890");
  });

  it("sends a non-integer number through a DOUBLE cast of its round-trip text", () => {
    assert.equal(literal(0.1), " CAST('0.1' AS DOUBLE PRECISION)");
    assert.equal(literal(1.7976931348623157e308), " CAST('1.7976931348623157e+308' AS DOUBLE PRECISION)");
    assert.equal(literal(2 ** 60), " CAST('1152921504606847000' AS DOUBLE PRECISION)");
  });

  it("gives booleans, NULL, bytes and JSON", () => {
    assert.equal(literal(true), "true");
    assert.equal(literal(null), "NULL");
    assert.equal(literal(Buffer.from([0, 0xff, 0x27])), "x'00ff27'");
    assert.equal(literal(new Uint8Array([1, 2])), "x'0102'");
    assert.equal(literal({ a: "it's", b: [1, null] }), `'{"a":"it''s","b":[1,null]}'`);
  });

  it("refuses undefined, a Date, NaN inside JSON and other types", () => {
    assert.throws(() => literal(undefined), /undefined/);
    assert.throws(() => literal(new Date()), /Date/);
    assert.throws(() => literal({ x: NaN }), /no JSON form/);
    assert.throws(() => literal(Symbol("s")), /unsupported parameter type/);
    assert.throws(() => literal(new Map()), /unsupported parameter type Map/);
  });
});

describe("renderParams()", () => {
  it("leaves '?' inside literals, quoted identifiers and comments alone", () => {
    const sql = `SELECT '?', "a?b", ? -- ?\n/* ? */ FROM t WHERE x = ?`;
    assert.equal(renderParams(sql, [1, "z"]), `SELECT '?', "a?b",  1 -- ?\n/* ? */ FROM t WHERE x = 'z'`);
  });

  it("handles doubled quotes in the template", () => {
    assert.equal(renderParams("SELECT 'it''s ?', ?", ["x"]), "SELECT 'it''s ?', 'x'");
  });

  it("refuses too few and too many parameters", () => {
    assert.throws(() => renderParams("SELECT ?, ?", [1]), /parameter 2 not supplied/);
    assert.throws(() => renderParams("SELECT ?", [1, 2]), /2 parameters supplied but 1 placeholders/);
  });

  it("refuses an unterminated literal and an unterminated comment", () => {
    assert.throws(() => renderParams("SELECT 'abc", []), /unterminated string literal/);
    assert.throws(() => renderParams("SELECT /* a /* b */ ?", [1]), /unterminated \/\* comment/);
  });

  it("block comments nest, as they do on NPS: a '?' in the comment is no placeholder, the '?' after it is", () => {
    assert.match(renderParams("SELECT /* a /* b ? */ c ? */ ?", [1]), /^SELECT \/\* a \/\* b \? \*\/ c \? \*\/ +1$/);
  });

  it("names the parameter of a refused value", () => {
    assert.throws(() => renderParams("SELECT ?, ?", [1, "a\0b"]), /parameter 2: .*NUL/);
  });
});
