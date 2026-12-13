# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

import os
import re

from setuptools import setup, find_packages

v = open(
    os.path.join(os.path.dirname(__file__), "smartwire_sqlalchemy", "__init__.py")
)
VERSION = re.compile(r'.*__version__ = "(.*?)"', re.S).match(v.read()).group(1)
v.close()

# IBM/nzalchemy #4: upstream setup.py read ../README.md, which is absent
# from the sdist, so every source install crashed. Deliberately NOT read from
# upstream's README.md either: its prose is written throughout as
# "nzalchemy" with `netezza://` URLs and links to IBM's tracker.
# #941: PYPI.md is the PyPI page, a complete user guide. It sits next to this
# file, and MANIFEST.in puts it in the sdist. It names the IBM base release,
# because the version is our own release number. scripts/ci/python_packages.py
# checks its product names, its last line and its links.
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "PYPI.md"),
          encoding="utf-8") as f:
    LONG_DESCRIPTION = f.read()

GITHUB = "https://github.com/smart-associates/smartwire"


setup(
    name="smartwire-sqlalchemy",
    version=VERSION,
    description=("SQLAlchemy dialect for IBM Netezza Performance Server (NPS) "
                 "and IBM PureData System for Analytics, with no ODBC layer "
                 "and no vendor client install."),
    long_description=LONG_DESCRIPTION,
    long_description_content_type='text/markdown',
    url="https://smart-associates.biz",
    author="Smart Associates",
    author_email="smartwire-support@smart.associates",
    maintainer="Smart Associates",
    maintainer_email="smartwire-support@smart.associates",
    # Upstream wrote license="IBM", but the repo's LICENSE is Apache-2.0.
    # Declare the real licence and ship the LICENSE file in the wheel
    # (Apache-2.0 §4(a) requires distributing a copy with derivative works;
    # upstream's own wheels omit it because LICENSE sat one directory above
    # setup.py where setuptools never finds it — hence the local copy here).
    # #941: a PEP 639 licence expression (pyproject.toml requires setuptools
    # 77 or later), and no licence classifier: PEP 639 forbids both. The
    # code is derived from Apache-2.0 work, so the licence is not MIT.
    license_expression="Apache-2.0",
    license_files=["LICENSE"],
    # #941: the smartwire driver needs Python 3.9 or later, so this dialect
    # does too. Before, no limit was declared.
    python_requires=">=3.9",
    # #941: only valid trove classifiers (scripts/ci/python_packages.py checks
    # them), and only the Python versions that CI or the lab runs. There is
    # no "Framework :: SQLAlchemy" classifier.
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
    # #941: the search terms of every SmartWire package, plus the dialect terms.
    keywords=["netezza", "ibm-netezza", "nps", "netezza-performance-server",
              "puredata", "puredata-system-for-analytics", "ibm",
              "data-warehouse", "database", "driver", "dbapi", "pep-249",
              "sql", "kerberos", "tls", "sqlalchemy", "sqlalchemy-dialect",
              "orm"],
    # Upstream's URLs pointed consumers of OUR build at IBM's own tracker.
    project_urls={
        "Homepage": "https://smart-associates.biz",
        "Source": GITHUB,
        "Documentation": GITHUB + "/blob/main/smartwire-drivers/"
                                  "smartwire-sqlalchemy/README.md",
        "Issues": GITHUB + "/issues",
        "Changelog": GITHUB + "/blob/main/smartwire-drivers/"
                              "smartwire-sqlalchemy/driver-src/README-SMART.md",
    },
    packages=find_packages(include=["smartwire_sqlalchemy"]),
    include_package_data=True,
    # Our renamed driver, not upstream's: "nzpy>=1.17" would have resolved
    # to IBM's package on PyPI and silently bypassed every fix in this fork.
    # #941: the driver distribution is "smartwire" from 0.2.12. The old
    # "smartwire-python>=1.17.6" can never match the new version numbers.
    # #1019: the dialect reads the catalog through smartwire.catalog, which
    # the driver has from 0.2.13; the dialect quotes every stored name, which
    # needs the fold of a plain name that smartwire has from 0.2.14.
    install_requires=["SQLAlchemy>=1.4", "smartwire>=0.2.14"],
    zip_safe=False,
    # Registers `smartwire://` and `smartwire+pyodbc://`. The upstream entry
    # points claimed the bare `netezza`, `netezza.nzpy` and `netezza.pyodbc`
    # dialect names -- a global SQLAlchemy namespace built from an IBM product
    # mark plus upstream's package name, neither of which Apache-2.0 sec.6
    # licenses to us. BREAKING: `netezza://` URLs become `smartwire://`.
    entry_points={
        "sqlalchemy.dialects": [
            "smartwire = smartwire_sqlalchemy.smartwire:NetezzaDialect_smartwire",
            "smartwire.python = smartwire_sqlalchemy.smartwire:NetezzaDialect_smartwire",
            "smartwire.pyodbc = smartwire_sqlalchemy.pyodbc:NetezzaDialect_pyodbc"
        ]
    },
)
