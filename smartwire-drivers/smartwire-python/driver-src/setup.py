#!/usr/bin/env python
# Modified by Smart Associates (2026) from IBM/nzpy — see README-SMART.md
# for the list of changes. Original work Copyright (c) 2020 IBM; licensed
# under the Apache License, Version 2.0 (Apache-2.0 §4(b) modification notice).
import os
import re

from setuptools import setup

HERE = os.path.dirname(os.path.abspath(__file__))

# #941: smartwire/_version.py holds the version (smartwire.__version__ reads
# it too). Read it here, so the wheel and the module can never disagree.
with open(os.path.join(HERE, "smartwire", "_version.py"), encoding="utf-8") as f:
    VERSION = re.search(r'^version = "([^"]+)"$', f.read(), re.M).group(1)

GITHUB = "https://github.com/smart-associates/smartwire"
DOCS = GITHUB + "/blob/main/smartwire-drivers/smartwire-python/README.md"
CHANGELOG = (GITHUB + "/blob/main/smartwire-drivers/smartwire-python/"
             "driver-src/README-SMART.md")

# Deliberately NOT read from README.md: that file is upstream's, and its prose
# is written throughout as "nzpy" with links to IBM's tracker. Embedding it in
# our wheel metadata would put upstream's name and origin back on the
# distribution the moment we removed it from the name field. Provenance lives
# in README-SMART.md and in the repository NOTICE.
# #941: PYPI.md is the PyPI page, a complete user guide. It names the IBM
# base release (nzpy 1.17.6), because the version is our own release number.
# MANIFEST.in puts it in the sdist, so a build from the sdist reads it too.
# scripts/ci/python_packages.py checks its product names, its last line and
# that every link in it is absolute.
with open(os.path.join(HERE, "PYPI.md"), encoding="utf-8") as f:
    LONG_DESCRIPTION = f.read()

setup(
    # #941: the distribution is "smartwire", the same as the import name
    # (owner decision 2026-12-11). "smartwire-python" is now a separate alias
    # package (../alias-src) that depends on this one.
    #
    # The DISTRIBUTION and IMPORT names are ours. Apache-2.0 sec.6 grants no
    # licence to upstream's name, so shipping this as "nzpy" would have
    # asserted an origin we have no right to claim.
    name="smartwire",
    version=VERSION,
    description=("Python DB-API driver for IBM Netezza Performance Server "
                 "(NPS) and IBM PureData System for Analytics, with no ODBC "
                 "layer and no vendor client install."),
    long_description=LONG_DESCRIPTION,
    long_description_content_type='text/markdown',
    author="Smart Associates",
    author_email="smartwire-support@smart.associates",
    maintainer="Smart Associates",
    maintainer_email="smartwire-support@smart.associates",
    url="https://smart-associates.biz",
    # Upstream wrote license="IBM", but the repo's LICENSE is Apache-2.0
    # (Copyright 2020 IBM; portions 2007-2009 Mathieu Fenniak). Declare the
    # real licence so wheel metadata matches the shipped LICENSE file.
    # #941: a PEP 639 licence expression (pyproject.toml requires setuptools
    # 77 or later for it), and no licence classifier: PEP 639 forbids both.
    # The code is derived from Apache-2.0 work, so the licence is not MIT.
    license_expression="Apache-2.0",
    # #941: the code uses f-strings, and scramp 1.4.5 needs Python 3.8, so the
    # old ">=3.5" let pip install a driver that cannot import. 3.9 is the
    # oldest Python that the lab runs live (RHEL 9); CI runs 3.11 and 3.14.
    python_requires='>=3.9',
    # Upstream pins scramp==1.4.12, which requires Python >= 3.10 and makes
    # the package uninstallable on 3.9 (pip then silently backtracks to old
    # nzpy releases). scramp is only used for SCRAM auth and 1.4.5+ works
    # fine on 3.9 — verified against NPS 7.2 and 11.2.
    install_requires=['scramp>=1.4.5', 'looseversion==1.3.0'],
    # Optional: load_arrow, load_dataframe, Cursor.fetch_arrow and
    # Cursor.fetch_dataframe. "import smartwire" needs neither package.
    extras_require={
        "arrow": ["pyarrow>=14"],
        "pandas": ["pandas>=2.1", "pyarrow>=14"],
    },
    # #941: only valid trove classifiers (scripts/ci/python_packages.py checks
    # them), and only the Python versions that CI or the lab runs.
    classifiers=[
        "Development Status :: 5 - Production/Stable",
        "Intended Audience :: Developers",
        "Operating System :: OS Independent",
        "Programming Language :: Python :: 3",
        "Programming Language :: Python :: 3 :: Only",
        "Programming Language :: Python :: 3.9",
        "Programming Language :: Python :: 3.11",
        "Programming Language :: Python :: 3.14",
        "Programming Language :: Python :: Implementation :: CPython",
        "Topic :: Database",
        "Topic :: Database :: Front-Ends",
        "Topic :: Software Development :: Libraries :: Python Modules",
    ],
    # Upstream's own URLs pointed a consumer of OUR build at IBM's issue
    # tracker. Provenance is recorded in README-SMART.md / NOTICE instead.
    project_urls={
        "Homepage": "https://smart-associates.biz",
        "Source": GITHUB,
        "Documentation": DOCS,
        "Issues": GITHUB + "/issues",
        "Changelog": CHANGELOG,
    },
    # #941: the search terms of every SmartWire package (owner list).
    keywords=["netezza", "ibm-netezza", "nps", "netezza-performance-server",
              "puredata", "puredata-system-for-analytics", "ibm",
              "data-warehouse", "database", "driver", "dbapi", "pep-249",
              "sql", "kerberos", "tls"],
    packages=("smartwire",),
    # The session settings catalog (#102): an exact copy of
    # smartwire-drivers/session-settings.json; a test checks it.
    # The catalog queries and DDL rules (#944): an exact copy of
    # smartwire-drivers/catalog-queries.json; the packaging gate
    # packaging/catalog_queries.py and catalog_944_test.py check it.
    # The bulk-load rules (CATALOG-AND-LOAD.md 7.3): an exact copy of
    # smartwire-drivers/bulk-load.json; packaging/bulk_load.py checks it.
    package_data={"smartwire": ["session-settings.json",
                                "error-rules.json",
                                "catalog-queries.json",
                                "bulk-load.json"]},
)
