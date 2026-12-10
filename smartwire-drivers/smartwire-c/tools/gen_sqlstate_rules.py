#!/usr/bin/env python3
"""(#817) Write the SQLSTATE rule table of src/smartwire.c from error-rules.json.

NPS sends no SQLSTATE in its error frame. The sync Python driver maps the
server text with the rows of error-rules.json (#337). The C library has no
JSON reader, so this script copies the ACTIVE rows, in rule_order, into the
block between the GENERATED markers of src/smartwire.c.

  python3 tools/gen_sqlstate_rules.py          rewrite the block
  python3 tools/gen_sqlstate_rules.py --check  fail when the block is stale
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "src", "smartwire.c")
RULES = os.path.join(HERE, "..", "..", "smartwire-python", "driver-src",
                     "smartwire", "error-rules.json")
BEGIN = "/* BEGIN GENERATED sqlstate rules (tools/gen_sqlstate_rules.py) */"
END = "/* END GENERATED sqlstate rules */"


def c_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def block():
    with open(RULES, encoding="utf-8") as f:
        rows = json.load(f)["rules"]
    rows = sorted((r for r in rows if r["is_active"]), key=lambda r: r["rule_order"])
    lines = [BEGIN,
             "static const struct { int rule_order; const char *match; const char *sqlstate; }",
             "sw_sqlstate_rules[] = {"]
    for r in rows:
        if not r["match"].isascii() or len(r["sqlstate"]) != 5:
            sys.exit("error-rules.json: rule %s cannot be copied" % r["rule_order"])
        lines.append("    { %d, %s, %s }," % (r["rule_order"], c_str(r["match"]), c_str(r["sqlstate"])))
    lines += ["};", END]
    return "\n".join(lines)


def main():
    with open(SRC, encoding="utf-8") as f:
        src = f.read()
    a, b = src.find(BEGIN), src.find(END)
    if a < 0 or b < 0:
        sys.exit("src/smartwire.c: the GENERATED markers are missing")
    new = src[:a] + block() + src[b + len(END):]
    if "--check" in sys.argv:
        if new != src:
            sys.exit("FAIL src/smartwire.c: the SQLSTATE rules differ from error-rules.json; "
                     "run python3 tools/gen_sqlstate_rules.py")
        print("ok   sqlstate rules match error-rules.json")
        return
    with open(SRC, "w", encoding="utf-8") as f:
        f.write(new)


if __name__ == "__main__":
    main()
