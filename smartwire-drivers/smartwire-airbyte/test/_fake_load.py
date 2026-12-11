"""Read a load file of target-smartwire and destination-smartwire as NPS reads it (#991, #992).

Measured on NPS 7.2 and 11.2 with DELIMITER '|' ESCAPECHAR '\\' NULLVALUE
'NULL': a '\\' makes the next character plain text (also '|', LF and CR),
and a field that is the NULL token with no escape, in any case, is NULL.
A CR with no '\\' before it ends the record (CRINSTRING is off by
default, NPS documentation; not measured), so the row is rejected.
Without CTRLCHARS 'TRUE', a field with a control character other than TAB,
LF and CR rejects the row, and MAXERRORS 1 ends the load with an error.
"""
import re

import smartwire_async

_CTRL = {chr(i) for i in range(1, 32)} - {"\t", "\n", "\r"}


def load_path(sql):
    m = re.search(r"EXTERNAL '((?:[^']|'')*)'", sql)
    return m.group(1).replace("''", "'") if m else None


def parse(data):
    rows, row, field, escaped_start, i = [], [], [], None, 0

    def end_field():
        text = "".join(field)
        row.append(None if escaped_start is False and text.upper() == "NULL" else text)

    while i < len(data):
        ch = data[i]
        if escaped_start is None:
            escaped_start = ch == "\\"
        if ch == "\\":
            field.append(data[i + 1])
            i += 2
            continue
        if ch == "\r":
            # NPS ends the record at a CR that has no escape (CRINSTRING is
            # off by default), so the row has too few fields and is
            # rejected. A loader that forgot to escape CR must fail here.
            raise smartwire_async.SmartWireError(
                "ERROR:  External Table : count of bad input rows reached maxerrors limit"
                " (an unescaped CR ends the record)")
        if ch == "|":
            end_field()
            field, escaped_start = [], None
        elif ch == "\n":
            end_field()
            rows.append(row)
            row, field, escaped_start = [], [], None
        else:
            field.append(ch)
        i += 1
    assert not field and not row, "the file does not end with a newline"
    return rows


def read_rows(sql):
    with open(load_path(sql), encoding="utf-8", newline="") as fh:
        rows = parse(fh.read())
    if not re.search(r"CTRLCHARS 'TRUE'", sql, re.I) and any(
            v is not None and _CTRL & set(v) for row in rows for v in row):
        raise smartwire_async.SmartWireError(
            "ERROR:  External Table : count of bad input rows reached maxerrors limit")
    return rows
