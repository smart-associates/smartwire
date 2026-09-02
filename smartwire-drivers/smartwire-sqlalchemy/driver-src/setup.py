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

# IBM/nzalchemy #4: the README lives one dir UP from the package (../README.md),
# which is absent from the sdist/subdir, so `open(readme).read()` threw
# FileNotFoundError on any source install — which also aborts entry-point
# registration (feeding the #15/#8 "Can't load plugin" reports). Read it
# defensively: try the parent, then a local copy, else empty.
# Deliberately NOT read from upstream's README.md: its prose is written
# throughout as "nzalchemy" with `netezza://` URLs and links to IBM's tracker.
# Embedding it in our wheel metadata would put upstream's name and origin back
# on the distribution the moment we removed them from the name field.
# Provenance lives in README-SMART.md and in the repository NOTICE.
LONG_DESCRIPTION = """\
Smart Associates SQLAlchemy dialect for IBM Netezza (NPS).

Registers the `smartwire://` URL scheme and drives the appliance through the
pure-Python `smartwire-python` driver -- no ODBC layer and no vendor client
install. SQLAlchemy 2.0 and 1.4 are both supported.

Derived from IBM/nzalchemy 11.1.1 (Apache-2.0); see README-SMART.md for the
change log and the full provenance statement. IBM and Netezza are trademarks
of International Business Machines Corporation. Smart Associates Limited is
not affiliated with, endorsed by, or sponsored by IBM; these marks are used
only to describe compatibility.
"""


setup(
    name="smartwire-sqlalchemy",
    version=VERSION,
    description="Smart Associates SQLAlchemy 2.0 dialect for IBM Netezza (NPS).",
    long_description=LONG_DESCRIPTION,
    long_description_content_type='text/markdown',
    url="https://smart-associates.biz",
    author="Smart Associates Limited",
    author_email="info@smart-associates.biz",
    # Upstream wrote license="IBM", but the repo's LICENSE is Apache-2.0.
    # Declare the real licence and ship the LICENSE file in the wheel
    # (Apache-2.0 §4(a) requires distributing a copy with derivative works;
    # upstream's own wheels omit it because LICENSE sat one directory above
    # setup.py where setuptools never finds it — hence the local copy here).
    license="Apache-2.0",
    license_files=["LICENSE"],
    classifiers=[
        "Development Status :: 5 - Production/Stable",
        "Intended Audience :: Developers",
        "Programming Language :: Python",
        "Programming Language :: Python :: 3",
        "Programming Language :: Python :: Implementation :: CPython",
        "Topic :: Database :: Front-Ends",
        "Operating System :: OS Independent",
    ],
    keywords="SQLAlchemy Netezza NPS dialect database",
    # Upstream's URLs pointed consumers of OUR build at IBM's own tracker.
    project_urls={
        "Source": "https://smart-associates.biz",
    },
    packages=find_packages(include=["smartwire_sqlalchemy"]),
    include_package_data=True,
    # Our renamed driver, not upstream's: "nzpy>=1.17" would have resolved
    # to IBM's package on PyPI and silently bypassed every fix in this fork.
    install_requires=["SQLAlchemy>=1.4", "smartwire-python>=1.17.6"],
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
