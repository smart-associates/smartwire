#!/usr/bin/env python3
"""(#948) Copy smartwire-drivers/catalog-queries.json into src/smartwire.c.

The C library is one vendorable .c/.h pair, so it cannot ship the catalog
as a separate file. This script writes the file text, byte for byte, as a
C string between the GENERATED markers of src/smartwire.c. The library
parses that text with its JSON reader, so every catalog query and DDL rule
is data of the shared file, and the code holds no catalog SQL.

  python3 tools/gen_catalog_queries.py          rewrite the block
  python3 tools/gen_catalog_queries.py --check  fail when the copy differs
                                                from the source file
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "src", "smartwire.c")
CATALOG = os.path.join(HERE, "..", "..", "catalog-queries.json")
BEGIN = "/* BEGIN GENERATED catalog queries (tools/gen_catalog_queries.py) */"
END = "/* END GENERATED catalog queries */"


def c_line(raw):
    """One line of the file as a C string literal. Octal escapes (at most
    three digits) for every byte outside printable ASCII: a hex escape would
    also eat a hex digit that follows it."""
    out = []
    for b in raw:
        ch = chr(b)
        if ch == "\\" or ch == '"':
            out.append("\\" + ch)
        elif 0x20 <= b < 0x7F and ch != "?":      # '?' : no trigraphs
            out.append(ch)
        else:
            out.append("\\%03o" % b)
    return '"' + "".join(out) + '"'


def block():
    with open(CATALOG, "rb") as f:
        data = f.read()
    lines = [BEGIN, "static const char sw_catalog_queries_json[] ="]
    for raw in data.splitlines(keepends=True):
        lines.append("    " + c_line(raw))
    lines[-1] += ";"
    lines.append(END)
    return "\n".join(lines)


def main():
    with open(SRC, encoding="utf-8") as f:
        src = f.read()
    a, b = src.find(BEGIN), src.find(END)
    if a < 0 or b < 0:
        sys.exit("src/smartwire.c: the catalog queries GENERATED markers are missing")
    new = src[:a] + block() + src[b + len(END):]
    if "--check" in sys.argv:
        if new != src:
            sys.exit("FAIL src/smartwire.c: the catalog queries copy differs from "
                     "smartwire-drivers/catalog-queries.json; run "
                     "python3 tools/gen_catalog_queries.py")
        print("ok   catalog queries copy matches catalog-queries.json")
        return
    with open(SRC, "w", encoding="utf-8") as f:
        f.write(new)


if __name__ == "__main__":
    main()
