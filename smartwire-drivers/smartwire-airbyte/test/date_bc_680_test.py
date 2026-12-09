"""Offline regression test for #680. The source must emit a BC date as ISO 8601
with an astronomical year ('-0043-03-15'), as the Singer tap does. The
destination must turn that form back into NPS text ('0044-03-15 BC').
Run (from smartwire-drivers): python3 smartwire-airbyte/test/date_bc_680_test.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
sys.path.insert(0, os.path.join(HERE, "..", "..", "smartwire-python-async"))
from smartwire_airbyte import connector  # noqa: E402

DATE = 1082
SRC = {
    "0044-03-15 BC": "-0043-03-15",
    "0001-01-01 BC": "0000-01-01",  # 1 BC is year 0,
    "-043-03-15": "-0043-03-15",       # table-scan form
    "2026-02-03": "2026-02-03",
    "0001-01-01": "0001-01-01",
}
for text, want in SRC.items():
    got = connector._coerce(DATE, text)
    assert got == want, (text, got, want)
assert connector._coerce(DATE, None) is None

# Destination: the source form must load back to the same NPS date.
DST = {"-0043-03-15": "0044-03-15 BC", "-0000-01-01": "0001-01-01 BC", "0000-01-01": "0001-01-01 BC",
       "2026-02-03": "2026-02-03", "0001-01-01": "0001-01-01"}
for iso, want in DST.items():
    got = connector._bind_value("d", "date", iso)
    assert got == want, (iso, got, want)
# Round trip of every source form.
for text in ("0044-03-15 BC", "0001-01-01 BC", "2026-02-03"):
    back = connector._bind_value("d", "date", connector._coerce(DATE, text))
    assert back == text, (text, back)
print("ok date_bc_680")
