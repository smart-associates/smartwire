# Modified by Smart Associates (2026) from IBM/nzalchemy — see README-SMART.md
# for the list of changes. Original work Copyright (c) IBM; licensed under the
# Apache License 2.0 (see LICENSE).

# This is the MIT license: http://www.opensource.org/licenses/mit-license.php
#
# Copyright (c) 2005-2012 the SQLAlchemy authors and contributors <see AUTHORS file>.
# SQLAlchemy is a trademark of Michael Bayer.
#
# Permission is hereby granted, free of charge, to any person obtaining a copy of this
# software and associated documentation files (the "Software"), to deal in the Software
# without restriction, including without limitation the rights to use, copy, modify, merge,
# publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons
# to whom the Software is furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all copies or
# substantial portions of the Software.

# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
# INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR
# PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
# FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
# OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
# DEALINGS IN THE SOFTWARE.

from sqlalchemy.dialects import registry as _registry

from .base import(
     BOOLEAN,
     BOOL,

     BIGINT,
     INTEGER,
     SMALLINT,
     INT,
     INT1,
     INT2,
     INT4,
     INT8,
     BYTEINT,

     VARCHAR,
     CHAR,
     BPCHAR,
     NCHAR,
     NVARCHAR,

     FLOAT,
     FLOAT4,
     FLOAT8,
     REAL,
     DOUBLE,
     DOUBLE_PRECISION,
     NUMERIC,
     DECIMAL,

     ST_GEOMETRY,
     VARBINARY,

     TIME,
     TIMESTAMP,
     DATETIME,
     TIMETZ,
     DATE,

     INTERVAL,

     OID,
     NAME,
     BYTEA,
     TEXT,
     ABSTIME,
    
     UNICODE,
 
     CreateTableAs,
)
'''
from .dml import Insert
from .dml import insert
from .ext import aggregate_order_by
from .hstore import HSTORE
from .hstore import hstore
from .json import JSON
from .json import JSONB
'''

# #941: the SmartWire release number, the same for every SmartWire Python
# package on PyPI (PyPI refuses a "+smart.N" local version). setup.py reads
# this line. The IBM base (nzalchemy master a844fbe, after 11.1.1) is in the
# package description.
__version__ = "0.2.12"

_registry.register(
    "smartwire.pyodbc", "smartwire_sqlalchemy.pyodbc", "NetezzaDialect_pyodbc"
)
_registry.register(
    "smartwire.python", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire"
)
# The dialect name is 'nzdbapi'. SQLAlchemy loads a dialect by this name to
# check table options such as nzdbapi_distribute_on (#500). Without this
# entry the check failed, and Table accepted any nzdbapi_* option in silence.
_registry.register(
    "nzdbapi", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire"
)
# Bare `smartwire://` defaults to the pure-Python smartwire driver (no ODBC
# needed). Registering it here (not only via entry points) means create_engine
# resolves the dialect even on a source install whose entry points didn't
# register — the IBM/nzalchemy #15/#8 "Can't load plugin" class.
_registry.register(
    "smartwire", "smartwire_sqlalchemy.smartwire", "NetezzaDialect_smartwire"
)

# Only names that this module defines. The old list had a missing comma
# ("UNICODE" "ARRAY" joined into one string) and names that were never
# imported here, so "from smartwire_sqlalchemy import *" raised AttributeError
# (#891).
__all__ = (
    "BOOLEAN",
    "BOOL",
    "INTEGER",
    "BIGINT",
    "SMALLINT",
    "INT",
    "INT1",
    "INT2",
    "INT4",
    "INT8",
    "BYTEINT",

    "VARCHAR",
    "CHAR",
    "BPCHAR",
    "NCHAR",
    "NVARCHAR",
    
    "FLOAT",
    "FLOAT4",
    "FLOAT8",
    "REAL",
    "DOUBLE",
    "DOUBLE_PRECISION",
    "NUMERIC",
    "DECIMAL",

    "TIMESTAMP",
    "DATETIME",
    "TIME",
    "TIMETZ",
    "DATE",

    "ST_GEOMETRY",
    "VARBINARY",
  
    "INTERVAL",
    
    "OID",
    "NAME",
    "BYTEA",
    "TEXT",
    "ABSTIME",

    "UNICODE",
    "CreateTableAs",
)
