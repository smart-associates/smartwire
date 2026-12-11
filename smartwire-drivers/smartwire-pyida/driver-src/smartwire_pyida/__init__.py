#!/usr/bin/env python
# -*- coding: utf-8 -*-
#-----------------------------------------------------------------------------
# Copyright (c) 2015-2023, IBM Corp.
# All rights reserved.
#
# Distributed under the terms of the BSD Simplified License.
#
# The full license is in the LICENSE file, distributed with this software.
#-----------------------------------------------------------------------------

# Smart Associates: upstream 1.2 plus the changes listed in the fork README
# (smartwire-drivers/smartwire-pyida/README.md).
# #941: the SmartWire release number, the same for every SmartWire Python
# package on PyPI (PyPI refuses a "+smart.N" local version). pyproject.toml
# reads this line. The IBM base (nzpyida 1.2) is in the package description.
__version__ = "0.2.12"

from .base import IdaDataBase
from .frame import IdaDataFrame
from .series import IdaSeries
from .geo_frame import IdaGeoDataFrame
from .geo_series import IdaGeoSeries
from .join_tables import concat, merge


__all__ = ['sampledata', 'aggregation', 'base', 'exceptions', 'filtering', 
           'frame', 'indexing', 'internals', 'series', 'sql', 'statistics', 
           'utils', 'analytics', 'geo_frame', 'geo_series']
