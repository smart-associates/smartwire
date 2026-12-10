"""The JDBC runner must format values the same way in every JVM locale (#693).

String.format without Locale.ROOT uses the default locale. Under ar-SA or
th-TH the digits and the calendar change, and the comparator then reports
false differences. This test compiles RunJdbc.java with javac and calls its
formatting helpers in a JVM that runs under each locale. It skips when no
JDK is installed; CI has none, so the live run is the proof there.
"""
import os
import shutil
import subprocess
import sys

import pytest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNER = os.path.join(HERE, "runners", "RunJdbc.java")

PROBE = """
import java.time.*;
public class Probe {
    public static void main(String[] a) {
        System.out.println(RunJdbc.date(LocalDate.of(2026, 12, 9)));
        System.out.println(RunJdbc.date(LocalDate.of(-43, 3, 15)));
        System.out.println(RunJdbc.time(LocalTime.of(7, 5, 3, 120000000)));
        System.out.println(RunJdbc.pad2(7));
        System.out.println(RunJdbc.off(ZoneOffset.ofHoursMinutes(-8, 0)));
    }
}
"""

LOCALES = [("ar", "SA"), ("th", "TH"), ("fa", "IR"), ("hi", "IN")]


def _compile(tmp):
    if not (shutil.which("javac") and shutil.which("java")):
        pytest.skip("no JDK on this machine")
    shutil.copy(RUNNER, os.path.join(tmp, "RunJdbc.java"))
    with open(os.path.join(tmp, "Probe.java"), "w", encoding="utf-8") as f:
        f.write(PROBE)
    subprocess.run(["javac", "-d", tmp, os.path.join(tmp, "RunJdbc.java"),
                    os.path.join(tmp, "Probe.java")], check=True, capture_output=True)


@pytest.mark.parametrize("lang,country", LOCALES)
def test_formatting_is_locale_independent(tmp_path, lang, country):
    _compile(str(tmp_path))
    out = subprocess.run(
        ["java", "-Duser.language=%s" % lang, "-Duser.country=%s" % country,
         "-cp", str(tmp_path), "Probe"],
        check=True, capture_output=True, text=True).stdout.splitlines()
    assert out == [
        "2026-12-09",
        "0044-03-15 BC",
        "07:05:03.120000000",
        "07",
        "-08:00",
    ], "locale %s_%s changed the output: %r" % (lang, country, out)
