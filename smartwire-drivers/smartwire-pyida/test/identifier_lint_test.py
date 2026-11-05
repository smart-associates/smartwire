"""Offline lint: no SQL identifier is built from raw double quotes (issue #43).

Each name must become SQL only through utils.quote_identifier or
utils.quote_names, so that an embedded double quote is doubled. This test
reads every module of the package with the tokenizer and fails on:

  * a string literal that starts or ends with a double quote, next to a
    "+" operator or followed by ".join(": '"' + name + '"', '\\",\\"'.join()
  * a %-format or f-string that puts a value between double quotes:
    "\\"%s\\"", f'\\"{col}\\"'

A line that is not SQL identifier text (an error message, a Python code
string for the AE) carries the marker  # lint: not-an-identifier.
No appliance is necessary. Run: python3 test/identifier_lint_test.py
"""
import io
import os
import re
import sys
import tokenize

PKG = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "..", "driver-src", "smartwire_pyida")
MARKER = "lint: not-an-identifier"
# A value between double quotes: "%s", "%(x)s", "%d", "{expr}".
# Inside an f-string expression: {'"' + name + '"'}.
F_EXPR_QUOTE = re.compile(r"""\{[^{}]*("'\s*\+|\+\s*'")[^{}]*\}""")
FORMAT_IN_QUOTES = re.compile(r'"(%(\([^)]*\))?[sdr]|\{[^}"]*\})"')


def _value(tok):
    """The text of a string token without its prefix and quotes, or None."""
    m = re.match(r"(?is)^([rbuf]*)('''|\"\"\"|'|\")(.*)\2$", tok.string)
    if not m:
        return None, ""
    prefix, body = m.group(1).lower(), m.group(3)
    if "r" not in prefix:
        body = body.replace('\\"', '"')
    return body, prefix


def scan_source(source, filename="<src>"):
    """Return a list of (line, text) hits for one module source."""
    lines = source.splitlines()
    toks = [t for t in tokenize.generate_tokens(io.StringIO(source).readline)
            if t.type not in (tokenize.NL, tokenize.NEWLINE, tokenize.COMMENT,
                              tokenize.INDENT, tokenize.DEDENT)]
    hits = []
    for i, tok in enumerate(toks):
        # Python 3.12 splits an f-string into FSTRING_* tokens.
        if tok.type == getattr(tokenize, "FSTRING_START", -1):
            j = i
            parts = []
            while j < len(toks) and toks[j].type != tokenize.FSTRING_END:
                parts.append(toks[j].string)
                j += 1
            text = "".join(parts).replace('\\"', '"')
            if re.search(r'"\{[^}]*\}"', text) or F_EXPR_QUOTE.search(text):
                hits.append(tok.start[0])
            continue
        if tok.type != tokenize.STRING:
            continue
        body, prefix = _value(tok)
        if body is None or body.startswith(('"""', "''")) and len(body) > 60:
            continue
        prev = toks[i - 1].string if i else ""
        nxt = toks[i + 1].string if i + 1 < len(toks) else ""
        nxt2 = toks[i + 2].string if i + 2 < len(toks) else ""
        if "f" in prefix and F_EXPR_QUOTE.search(body):
            hits.append(tok.start[0])
            continue
        if FORMAT_IN_QUOTES.search(body) and ("f" in prefix or nxt in ("%", "+")
                                              or prev == "+"):
            hits.append(tok.start[0])
            continue
        if not body:
            continue
        if ((body.endswith('"') and nxt == "+")
                or (body.startswith('"') and prev == "+")
                or (('"' in body) and nxt == "." and nxt2 == "join")):
            hits.append(tok.start[0])
    out = []
    for n in sorted(set(hits)):
        text = lines[n - 1]
        if MARKER in text:
            continue
        out.append((n, text.strip()))
    return out


def test_scanner_finds_the_patterns():
    bad = [
        "q = 'COUNT(\"' + '\"), COUNT(\"'.join(cols) + '\")'\n",
        "q = \"\\\"\" + name + \"\\\"\"\n",
        "q = \"SUM(\\\"%s\\\")\" % col\n",
        "q = f'{m}(\\\"{col}\\\")'\n",
        "q = '\"' + name + '\"'\n",
        "q = f\"select {'\\\"' + col + '\\\", '} x\"\n",
    ]
    for src in bad:
        assert scan_source(src), "scanner missed: %r" % src
    good = [
        "q = 'COUNT(%s)' % quote_identifier(col)\n",
        "q = quote_names(cols)\n",
        "q = 'a' + b\n",
        "raise ValueError('bad \"%s\"' % x)  # lint: not-an-identifier\n",
    ]
    for src in good:
        assert not scan_source(src), "false hit: %r" % src
    print("ok   scanner finds the raw-quote patterns and passes the fixed form")


def test_package_has_no_raw_identifier_quotes():
    hits = []
    for dirpath, _, files in os.walk(PKG):
        if os.sep + "tests" in dirpath:
            continue
        for name in sorted(files):
            if not name.endswith(".py"):
                continue
            path = os.path.join(dirpath, name)
            with open(path, encoding="utf-8") as f:
                for n, text in scan_source(f.read(), path):
                    hits.append("%s:%d: %s" % (os.path.relpath(path, PKG),
                                               n, text))
    if hits:
        print("raw double-quote identifier composition (#43):")
        for h in hits:
            print("  " + h)
        raise SystemExit(1)
    print("ok   no raw double-quote identifier composition in the package")


if __name__ == "__main__":
    test_scanner_finds_the_patterns()
    test_package_has_no_raw_identifier_quotes()
