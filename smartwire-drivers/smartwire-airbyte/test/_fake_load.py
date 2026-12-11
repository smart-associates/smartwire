"""Read a load file of target-smartwire and destination-smartwire as NPS reads it (#991, #992).

Measured on NPS 7.2 and 11.2 with DELIMITER '|' ESCAPECHAR '\\' NULLVALUE
'NULL': a '\\' makes the next character plain text (also '|', LF and CR),
and a field that is the NULL token with no escape, in any case, is NULL.
"""
import re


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
        return parse(fh.read())
