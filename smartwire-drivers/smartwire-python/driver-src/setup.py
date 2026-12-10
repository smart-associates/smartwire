#!/usr/bin/env python
# Modified by Smart Associates (2026) from IBM/nzpy — see README-SMART.md
# for the list of changes. Original work Copyright (c) 2020 IBM; licensed
# under the Apache License, Version 2.0 (Apache-2.0 §4(b) modification notice).
from setuptools import setup

# Deliberately NOT read from README.md: that file is upstream's, and its prose
# is written throughout as "nzpy" with links to IBM's tracker. Embedding it in
# our wheel metadata would put upstream's name and origin back on the
# distribution the moment we removed it from the name field. Provenance lives
# in README-SMART.md and in the repository NOTICE.
LONG_DESCRIPTION = """\
Smart Associates Python DB-API 2.0 driver for IBM Netezza (NPS).

Speaks the NPS wire protocol directly -- no ODBC layer and no vendor client
install. Supports external tables on NPS 7.x as well as NPS 11.x, Kerberos
(GSSAPI) authentication, optional TLS certificate verification, and
injection-safe parameterised queries.

Derived from IBM/nzpy 1.17.6 (Apache-2.0); see README-SMART.md for the change
log and the full provenance statement. IBM and Netezza are trademarks of
International Business Machines Corporation. Smart Associates Limited is not
affiliated with, endorsed by, or sponsored by IBM; these marks are used only
to describe compatibility.
"""

setup(
    name="smartwire-python",
    # Derived from IBM/nzpy at master commit 76434bb (v1.17.6 + housekeeping)
    # plus our patches (see README-SMART.md). The base segment tracks the true
    # fork point; keep it in sync with smartwire/_version.py.
    #
    # The DISTRIBUTION and IMPORT names are ours (smartwire-python / smartwire).
    # Apache-2.0 sec.6 grants no licence to upstream's name, so shipping this as
    # "nzpy" would have asserted an origin we have no right to claim.
    version='1.17.6+smart.68',
    description="Smart Associates Python DB-API driver for IBM Netezza (NPS) — no ODBC, no vendor client install.",
    long_description=LONG_DESCRIPTION,
    long_description_content_type='text/markdown',
    author="Smart Associates Limited",
    author_email="info@smart-associates.biz",
    url="https://smart-associates.biz",
    # Upstream wrote license="IBM", but the repo's LICENSE is Apache-2.0
    # (Copyright 2020 IBM; portions 2007-2009 Mathieu Fenniak). Declare the
    # real licence so wheel metadata matches the shipped LICENSE file.
    license="Apache-2.0",
    python_requires='>=3.5',
    # Upstream pins scramp==1.4.12, which requires Python >= 3.10 and makes
    # the package uninstallable on 3.9 (pip then silently backtracks to old
    # nzpy releases). scramp is only used for SCRAM auth and 1.4.5+ works
    # fine on 3.9 — verified against NPS 7.2 and 11.2.
    install_requires=['scramp>=1.4.5', 'looseversion==1.3.0'],
    classifiers=[
        "Development Status :: 5 - Production/Stable",
        "Intended Audience :: Developers",
        "License :: OSI Approved :: Apache Software License",
        "Programming Language :: Python",
        "Programming Language :: Python :: 3",
        "Programming Language :: Python :: 3.5",
        "Programming Language :: Python :: 3.6",
        "Programming Language :: Python :: Implementation",
        "Programming Language :: Python :: Implementation :: CPython",
        "Programming Language :: Python :: Implementation :: Jython",
        "Programming Language :: Python :: Implementation :: PyPy",
        "Operating System :: OS Independent",
        "Topic :: Database :: Front-Ends",
        "Topic :: Software Development :: Libraries :: Python Modules",
    ],
    # Upstream's own URLs pointed a consumer of OUR build at IBM's issue
    # tracker. Provenance is recorded in README-SMART.md / NOTICE instead.
    project_urls={
        "Source": "https://smart-associates.biz",
    },

    keywords="Netezza NPS dbapi database driver",
    packages=("smartwire",),
    # The session settings catalog (#102): an exact copy of
    # smartwire-drivers/session-settings.json; a test checks it.
    package_data={"smartwire": ["session-settings.json",
                                "error-rules.json"]},
)
