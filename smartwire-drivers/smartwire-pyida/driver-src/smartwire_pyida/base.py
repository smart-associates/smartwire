#!/usr/bin/env python
# -*- coding: utf-8 -*-
# Modified by Smart Associates Limited, 2026: the package is smartwire_pyida
# (upstream: nzpyida). Also: uses the smartwire-python driver
# (import smartwire as nzpy) in the place of IBM nzpy; quotes each uploaded
# value in one place (utils.sql_literal); chooses column types with
# pandas.api.types (_column_datatype) and splits an append into row slices,
# which pandas 3 needs; writes each text in a catalog query or a procedure
# call through utils.quote_string, and each uploaded column name through
# utils.quote_identifier; reconnect() keeps the autocommit setting; reads
# the message of a pyodbc error from args; fixes a %-format in a TypeError;
# says how to install pyodbc, which is now optional; writes a list parameter
# of a stored procedure as its values, joined by the separator that the
# procedures read (_list_parameter); keeps the autocommit mode in each
# IdaDataBase, not in the process-wide variable AUTOCOMMIT (#232).
#-----------------------------------------------------------------------------
# Copyright (c) 2015-2023, IBM Corp.
# All rights reserved.
#
# Distributed under the terms of the BSD Simplified License.
#
# The full license is in the LICENSE file, distributed with this software.
#-----------------------------------------------------------------------------

# For local installation do "pip install -e" in the ibmdbpy-master directory
###############################################################################

"""
An IdaDataBase instance represents a reference to a remote Netezza Warehouse database
maintaining attributes and methods for administration of the database.
"""
import numbers
import os
import re
#from os import path
import sys
import math
import random
from time import time
import logging
import warnings
from copy import deepcopy

from collections import OrderedDict


import numpy as np
import pandas as pd
from pandas.io.sql import read_sql

from lazy import lazy
import six

import smartwire_pyida
from smartwire_pyida import sql
# set_autocommit stays importable from here for old code (#232).
from smartwire_pyida.utils import timed, set_verbose, set_autocommit  # noqa: F401
from smartwire_pyida.exceptions import IdaDataBaseError, PrimaryKeyError

_log = logging.getLogger(__name__)


_JDBC_DRIVER_JARS = ("smartwirejdbc.jar", "nzjdbc3.jar", "db2jcc4.jar", "db2jcc.jar")


def _find_jdbc_jars(classpath, package_folder):
    """Every known JDBC driver jar named on CLASSPATH or found in its folders
    (with or without a trailing '*') or in the package folder, in that order,
    without duplicates. (#139)"""
    found = []

    def add(path):
        path = os.path.abspath(path)
        if os.path.isfile(path) and path not in found:
            found.append(path)

    folders = []
    for entry in [e for e in classpath.split(os.pathsep) if e]:
        if os.path.basename(entry) in _JDBC_DRIVER_JARS:
            add(entry)
        else:
            folders.append(entry[:-1] if entry.endswith('*') else entry)
    folders.append(package_folder)
    for folder in folders:
        for jar in _JDBC_DRIVER_JARS:
            add(os.path.join(folder, jar))
    return found


def _is_missing_driver_class(exc):
    """True when a JDBC connect failed because the driver class is not on the
    class path: JayDeBeApi's "Class <name> is not found" or Java's
    ClassNotFoundException. Not for a server message that says "not found",
    such as Kerberos "Server not found in Kerberos database" (#139, live)."""
    text = str(exc)
    return 'ClassNotFoundException' in text or bool(
        re.search(r'\bClass [\w.$]+ is not found', text))


def _major_version(version):
    """Major number of a version string such as '1.8.1' or '0.6.3'; -1 if unreadable."""
    try:
        return int(str(version).split('.')[0])
    except ValueError:
        return -1

class IdaDataBase(object):
    """
    An IdaDataBase instance represents a reference to a remote Netezza Warehouse
    database. This is an abstraction layer for the remote connection. The
    IdaDataBase interface provides several functions that enable basic database 
    administration in pythonic syntax.

    You can use either ODBC or JDBC or NZPY to connect to the database. The default
    connection type is ODBC, which is the standard connection type for Windows 
    users. To establish an ODBC connection, download an IBM Netezza driver and set
    up your ODBC connection by specifying your connection protocol, port, and 
    hostname. An ODBC connection on Linux or Mac might require more settings. 
    For more information about how to establish an ODBC connection, see the 
    pypyodbc documentation.

    To connect with JDBC, install the optional external package jaydebeapi, 
    download the ibm jdbc driver, and save it in your local smartwire_pyida folder.
    If you put the jdbc driver in the CLASSPATH variable or the folder that
    contains it, it will work too. A C++ compiler adapted to the current python 
    version, operating system, and architecture may also be required to install
    jaydebeapi.

    To connect with NZPY, specify the required parameters in dict format, there is
    no need to install any drivers.

    The instantiation of an IdaDataBase object is a mandatory step before 
    creating IdaDataFrame objects because IdaDataFrames require an IdaDataBase 
    as a parameter to be initialized. By convention, use only one instance of 
    IdaDataBase per database. However, you can use several instances of 
    IdaDataFrame per connection.
    """

    def __init__(self, dsn, uid='', pwd='', autocommit=True, verbose=False):
        """
        Open a database connection.

        Parameters
        ----------
        dsn : str
            Data Source Name (as specified in your ODBC settings) or JDBC URL 
            string or NZPY dict

        uid : str, optional
            User ID.

        pwd : str, optional
            User password.

        autocommit : bool, default: True
            If True, automatically commits all operations.

        verbose : bool, defaukt: True
            If True, prints all SQL requests that are sent to the database. 

        Attributes
        ----------
        data_source_name : str
            Name of the referring DataBase.

        _con_type : str
            Type of the connection, either 'odbc' or 'jdbc' or 'nzpy'.

        _connection_string : str
            Connection string use for connecting via ODBC or JDBC or NZPY.

        _con : connection object
            Connection object to the remote Database.

        _database_system: str
            Underlying database system, either 'db2' or 'netezza'

        _database_name: str
            The name of the database the application is connected to.

        _idadfs : list
            List of IdaDataFrame objects opened under this connection.

        Returns
        -------
        IdaDataBase object

        Raises
        ------
        ImportError
            JayDeBeApi is not installed.
        IdaDataBaseError
            * uid and pwd are defined both in uid, pwd parameters and dsn.
            * The 'db2jcc4.jar' file is not in the ibmdbpy site-package repository.

        Examples
        --------

        ODBC connection, userID and password are stored in ODBC settings:

        >>> IdaDataBase(dsn="BLUDB") # ODBC Connection
        <ibmdbpy.base.IdaDataBase at 0x9bec860>

        ODBC connection, userID and password are not stored in ODBC settings:

        >>> IdaDataBase(dsn="BLUDB", uid="<UID>", pwd="<PWD>")
        <ibmdbpy.base.IdaDataBase at 0x9bec860>
        
        JDBC connection, full JDBC string:

        >>> jdbc='jdbc:db2://<HOST>:<PORT>/<DBNAME>:user=<UID>;password=<PWD>'
        >>> IdaDataBase(dsn=jdbc)
        <ibmdbpy.base.IdaDataBase at 0x9bec860>

        JDBC connectiom, JDBC string and seperate userID and password:

        >>> jdbc = 'jdbc:db2://<HOST>:<PORT>/<DBNAME>'
        >>> IdaDataBase(dsn=jdbc, uid="<UID>", pwd="<PWD>")
        <ibmdbpy.base.IdaDataBase at 0x9bec860>


         NZPY connection, userID and password are stored in NZPY dict:

         nzpy_dsn ={
        "database":"<DBNAME>",
         "port" :<PORT>,
        "host" : "<HOST>",
        "securityLevel":<SECURITYLEVEL>,
        "logLevel":<LOGLEVEL>,
        "user":"<UID>",
        "password":"<PWD>"
        }

        >>> IdaDataBase(dsn=nzpy_dsn)
        <ibmdbpy.base.IdaDataBase at 0x9bec860>


        NZPY connection, NZPY dict and seperate userID and password

         nzpy_dsn ={
        "database":"<DBNAME>",
         "port" :<PORT>,
        "host" : "<HOST>",
        "securityLevel":<SECURITYLEVEL>,
        "logLevel":<LOGLEVEL>

        }

        >>> IdaDataBase(dsn=nzpy_dsn, uid="<UID>", pwd="<PWD>")



        """

        if isinstance(dsn, dict)==False:
            for arg,name in zip([dsn, uid, pwd],['dsn','uid','pwd']):
              if not isinstance(arg, six.string_types):
                # Smart Associates: "%s," (upstream "%," raised ValueError:
                # unsupported format character, in the place of this TypeError).
                raise TypeError("Argument '%s' of type %s, expected : string type."%(name,type(arg)))

        self.data_source_name = dsn

        # Smart Associates: kept for reconnect(), which upstream left at the
        # driver's default (autocommit on for smartwire, off for pyodbc).
        self._autocommit_setting = autocommit


        # default value for _database_system is db2
        self._database_system = 'db2'
        # first delimiter before the parameters in the jdbc-url
        url_1stparam_del = ':'


        # Detect if user attempt to connection with ODBC or JDBC
        if isinstance(dsn,str):
            if dsn.startswith('jdbc:'):
              self._con_type = "jdbc"
              if dsn.startswith('jdbc:netezza:'):
                  self._database_system = 'netezza'
                  # Smart Associates (#159): the URL option sets the mode of
                  # the IBM driver; with autocommit=False its connection is in
                  # manual-commit mode (live: getAutoCommit() is False).
                  if not autocommit:
                    dsn += ';autocommit=false'
                  url_1stparam_del = ';'
              elif dsn.startswith('jdbc:smartwire:'):
                  # Smart Associates (#139): the smartwire JDBC jar, so no IBM
                  # jar is needed. Its channel is auto-commit only: commit()
                  # and rollback() do nothing, so a request for manual
                  # transactions must fail here, not lose a rollback later.
                  self._database_system = 'netezza'
                  if not autocommit:
                      raise IdaDataBaseError(
                          "autocommit=False is not supported with jdbc:smartwire: "
                          "(the smartwire JDBC driver runs in auto-commit mode). "
                          "Use autocommit=True, or the default smartwire connection (a dict DSN).")
              elif dsn.startswith('jdbc:db2:'):
                  self._database_system = 'db2'
              else:
                  raise IdaDataBaseError(("The JDBC connection string is invalid for Db2 and Netezza. " +
                                          "It has to start with 'jdbc:db2:', 'jdbc:netezza:' or 'jdbc:smartwire:'."))

            else:
                self._con_type='odbc'

        elif isinstance(dsn, dict):
            self._con_type = "nzpy"


        self._idadfs = []



        if self._con_type == 'nzpy':
            # #89: forward EVERY smartwire.connect option in the dict (ssl,
            # local_data_dir, kerberos, timeout, ...). An unknown key raises
            # IdaDataBaseError, so a requested security control is never
            # silently absent. ssl_verify / ssl_root_cert are accepted as
            # top-level convenience keys and are merged into the ssl dict
            # that smartwire.connect expects ({'ssl_verify', 'ca_certs'}).
            import inspect as _inspect
            import smartwire as nzpy
            _allowed = set(_inspect.signature(nzpy.connect).parameters)
            conn_kwargs = {}
            ssl_extra = {}
            for key, value in dsn.items():
                if key == 'ssl_verify':
                    ssl_extra['ssl_verify'] = value
                elif key == 'ssl_root_cert':
                    ssl_extra['ca_certs'] = value
                elif key in _allowed:
                    conn_kwargs[key] = value
                else:
                    raise IdaDataBaseError(
                        "Unknown key %r in the smartwire connection dict; "
                        "valid keys: %s" % (key, ', '.join(
                            sorted(_allowed | {'ssl_verify', 'ssl_root_cert'}))))
            if ssl_extra:
                base_ssl = conn_kwargs.get('ssl')
                if base_ssl is None:
                    base_ssl = {}
                elif not isinstance(base_ssl, dict):
                    raise IdaDataBaseError(
                        "ssl must be a dict when ssl_verify or ssl_root_cert "
                        "is given")
                merged = dict(base_ssl)
                for k, v in ssl_extra.items():
                    if k in merged and merged[k] != v:
                        raise IdaDataBaseError(
                            "Ambiguous TLS option %r: given both in ssl and "
                            "as a top-level key" % k)
                    merged[k] = v
                conn_kwargs['ssl'] = merged
            user = conn_kwargs.get('user', '')
            password = conn_kwargs.get('password', '')
            port = conn_kwargs.get('port', 0)

            missingCredentialsMsg = ("Missing credentials to connect via NZPY.")
            ambiguousDefinitionMsg = ("Ambiguous definition of userID or password: " +
                                      "Cannot be defined in uid and pwd parameters " +
                                      "and in nzpy dict at the same time.")


            uidSpecified = uid != ''
            pwdSpecified = pwd != ''

            if not ('user' in dsn):
                if (uidSpecified):
                    user= uid
            elif (uidSpecified):
                raise IdaDataBaseError(ambiguousDefinitionMsg)
            uidSpecified = uidSpecified | ('user' in dsn)

            if not ('password' in dsn):
                if (pwdSpecified):
                   password= pwd
            elif (pwdSpecified):
                raise IdaDataBaseError(ambiguousDefinitionMsg)
            pwdSpecified = pwdSpecified | ('password' in dsn)

            # throw an exception if either uid or pwd are specified,
            # i.e. not both or none of the two
            # kerberos=True authenticates from the ticket cache: no password.
            if (uidSpecified ^ pwdSpecified) and not conn_kwargs.get('kerberos'):
                raise IdaDataBaseError(missingCredentialsMsg)



            try:
                if not port or port <= 0:
                    port = 5480
                conn_kwargs['user'] = user
                conn_kwargs['password'] = password
                conn_kwargs['port'] = port
                conn_kwargs.setdefault('host', '')
                conn_kwargs.setdefault('database', '')
                conn_kwargs.setdefault('securityLevel', 0)
                # #636: no logLevel default here. 0 means DEBUG, and the
                # driver default (-1, #567) leaves the application's logging
                # configuration in charge. Forcing DEBUG wrote SQL text to
                # the application's log.
                self._con = nzpy.connect(**conn_kwargs)
            except IdaDataBaseError:
                raise
            except Exception as e:
                raise IdaDataBaseError(str(e))
            # reconnect() passes this same dict to nzpy.connect (#89).
            self._connection_string = dict(conn_kwargs)
            self._database_system = 'netezza'
            self._con.autocommit = autocommit

        if self._con_type == 'odbc' :

            self._connection_string = "DSN=%s; UID=%s; PWD=%s;LONGDATACOMPAT=1;"%(dsn,uid,pwd)
            """
            Workaround for CLOB retrieval: 
            Set the CLI/ODBC LongDataCompat keyword to 1. 
            Doing so will force the CLI driver to make the 
            following data type mappings
            SQL_CLOB to SQL_LONGVARCHAR
            SQL_BLOB to SQL_LONGVARBINARY
            SQL_DBCLOB to SQL_WLONGVARCHAR
            """

            try:
                self._con = self._connect_odbc()
            except Exception as e:
                raise IdaDataBaseError(str(e))
            try:
                # Smart Associates (#437): _v_dual needs no right. Upstream
                # read _V_OBJECT, which a least-privilege user cannot read
                # ("Permission denied on _T_OBJECT"), so that user could not
                # connect. Db2 has no _v_dual, so the probe still tells them apart.
                self.ida_query("select count(*) from _v_dual")
                self._database_system = 'netezza'
            except  Exception as e1:
                # Smart Associates (#259): the failed Netezza probe marks a
                # manual-commit connection as failed (#159), which would
                # refuse the Db2 probe. The new connection has no work of
                # the caller yet, so end the failed transaction here.
                if getattr(self, '_tx_failed', False):
                    self.rollback()
                try:
                    self.ida_query("select CURRENT_SERVER from SYSIBM.SYSDUMMY1")
                    self._database_system = 'db2'
                except Exception as e2:
                    errorMsg = ("The following errors occurred when trying to determine " +
                                "if the database system is Netezza or Db2:\n" +
                                "%s\n%s") % (str(e1), str(e2))
                    raise IdaDataBaseError(errorMsg)

        if self._con_type == 'jdbc':

            missingCredentialsMsg = ("Missing credentials to connect via JDBC.")
            ambiguousDefinitionMsg = ("Ambiguous definition of userID or password: " +
                                      "Cannot be defined in uid and pwd parameters " +
                                      "and in jdbc_url_string at the same time.")

            # Smart Associates (#139): on Netezza (IBM nzjdbc3.jar or the
            # smartwire jar) uid and pwd go to the driver as connection
            # properties. Upstream appended ";user=...;password=..." to the
            # URL, so a ";" in a password added URL options of its own, and
            # the password became part of the stored connection string.
            # Db2 keeps upstream's URL form: no Db2 system is available to
            # test a change.
            self._jdbc_driver_args = None
            if self._is_netezza_system():
                url_l = dsn.lower()
                if (uid or pwd) and ('user=' in url_l or 'password=' in url_l):
                    raise IdaDataBaseError(ambiguousDefinitionMsg)
                if bool(uid) != bool(pwd):
                    raise IdaDataBaseError(missingCredentialsMsg +
                                           " Give both uid and pwd, or put both in the JDBC URL.")
                if uid:
                    self._jdbc_driver_args = {'user': uid, 'password': pwd}
            else:
                # remove trailing ":" or ";" or spaces on dsn, we will replace.
                dsn = dsn.rstrip(';: ')
                # find parameters on dsn; if any exist, there will be an equals sign.
                ix = dsn.find("=")

                # if no parameters exist, then this is the complete dsn
                if (ix < 0):
                    # nothing needs to be done, if uid and pwd are missing
                    # (uid and pwd are not needed for local database connections)
                    # otherwise both uid and pwd have to be specified
                    if uid and pwd:
                        dsn = dsn + url_1stparam_del + 'user={};password={};'.format(uid, pwd)
                    elif not uid and not pwd:
                       # Neither UID nor PWD have to be specified for local connections.
                       # This assumes that if they're missing, the connection is local.
                        pass
                    else:
                        raise IdaDataBaseError(missingCredentialsMsg)
                else:
                    # if we know there is at least one parameter; we can assume there exists a ":" before the parameter
                    # portion of the string in a correctly formatted dsn.  Therefore, just check for the existence of 
                    # the uid and pwd and add if they are missing.  If they are on the string, IGNORE the string as-is.

                    uidSpecified = uid != ''
                    pwdSpecified = pwd != ''

                    if not ('user=' in dsn):
                        if (uidSpecified):
                           dsn = dsn + ';user=' + uid
                    elif (uidSpecified):
                        raise IdaDataBaseError(ambiguousDefinitionMsg)
                    uidSpecified = uidSpecified | ('user=' in dsn)

                    if not ('password=' in dsn):
                        if (pwdSpecified):
                            dsn = dsn + ';password=' + pwd
                    elif (pwdSpecified):
                        raise IdaDataBaseError(ambiguousDefinitionMsg)
                    pwdSpecified = pwdSpecified | ('password=' in dsn)

                    # throw an exception if either uid or pwd are specified,
                    # i.e. not both or none of the two
                    if (uidSpecified^pwdSpecified):
                        raise IdaDataBaseError(missingCredentialsMsg)

                     # add trailing ";" to dsn.
                    dsn = dsn + ';'

            jdbc_url = dsn

            try:
                import jaydebeapi
                import jpype
            except ImportError:
                raise ImportError("Please install optional dependency jaydebeapi "+
                            "to work with JDBC.")

            # check versions
            if jaydebeapi.__version__.startswith('0'):
                # Older JaydeBeAPi versions where the connection information is specified through a list
                # are not supported anymore.
                # The connection information has to be included now in a single connection string.
                message = ("Your JayDeBeApi module is not supported anymore.  Please install version 1.x or higher.")
                raise IdaDataBaseError(message)

            # Smart Associates (#139): upstream refused every JPype except
            # 0.6.3, so with the pinned 1.x the JDBC path never connected.
            # JayDeBeApi 1.x needs JPype 1.0 or later.
            if _major_version(jpype.__version__) < 1:
                message = ("JPype1 %s is too old for JayDeBeApi 1.x. Install the extra: "
                           "pip install 'smartwire-pyida[jdbc]'." % jpype.__version__)
                raise IdaDataBaseError(message)

            here = os.path.abspath(os.path.dirname(__file__))
            driver_not_found = ""

            # Smart Associates (#139): the JVM starts once per process with
            # one class path. Upstream put only the first jar that matched
            # the current URL on it, so a later connection that needed the
            # other jar (smartwire or IBM) failed with "class not found".
            # Now every known driver jar found on CLASSPATH or in the
            # package folder goes on the class path.
            if (not jpype.isJVMStarted()):
                classpath = os.getenv('CLASSPATH', '')
                if verbose: print("Looking for JDBC driver jars in CLASSPATH (%s) and in %s." % (classpath, here))
                jars = _find_jdbc_jars(classpath, here)
                if verbose: print("JDBC class path: %s" % (jars or "(none found)"))
                # convertStrings=True: JPype 1.x returns java.lang.String
                # otherwise, and numpy/pandas then fail on the values (found
                # live, #139: the upload's table cache raised ValueError).
                jpype.startJVM(jpype.getDefaultJVMPath(),
                               '-Djava.class.path=%s' % os.pathsep.join(jars),
                               convertStrings=True)


            if jdbc_url.startswith('jdbc:smartwire:'):
                driver_not_found = ("HELP: The smartwire JDBC driver 'smartwirejdbc.jar' could not be found. "+
                                    "Put the file 'smartwirejdbc.jar' (from the smartwire-jdbc installer) in the "+
                                    "CLASSPATH variable or in a folder that is in the CLASSPATH variable, "+
                                    "or in the folder '%s'."%here)
            elif self._is_netezza_system():
                driver_not_found = ("HELP: The Netezza JDBC driver library 'nzjdbc3.jar' could not be found. "+
                                    "Please, follow the instructions on "+
                                    "'https://www.ibm.com/support/knowledgecenter/en/SS5FPD_1.0.0/com.ibm.ips.doc/postgresql/odbc/c_datacon_plg_overview.html' "+
                                    "for downloading and installing the JDBC driver "+
                                    "and put the file 'nzjdbc3.jar' in the CLASSPATH variable "+
                                    "or in a folder that is in the CLASSPATH variable. Alternatively place "+
                                    "it in the folder '%s'."%here)

            else:
                driver_not_found = ("HELP: The JDBC driver for IBM Db2 could "+
                                    "not be found. Please download the latest JDBC Driver at the "+
                                    "following address: 'https://www.ibm.com/support/pages/node/382667' "+
                                    "and put the file 'db2jcc.jar' or 'db2jcc4.jar' in the CLASSPATH variable "+
                                    "or in a folder that is in the CLASSPATH variable. Alternatively place "+
                                    "it in the folder '%s'."%here)

            self._connection_string = jdbc_url

            try:
                self._con = self._connect_jdbc()
            except  Exception as e:
                # Smart Associates (#139): upstream printed the "jar not
                # found" help on every error, also on a refused login.
                if _is_missing_driver_class(e):
                    print(driver_not_found)
                raise IdaDataBaseError(e)
             
            if verbose: print("Connection successful!")
                
            #add DB2GSE to the database FUNCTION PATH            
            #query = "SET CURRENT FUNCTION PATH = CURRENT FUNCTION PATH, db2gse"
            #self.ida_query(query)
            #not anymore, reported problems with ODBC
            #better mention DB2GSE explicitly when accessing its functions

        # determine name of database
        if self._is_netezza_system():
            # Smart Associates: CURRENT_CATALOG needs no right on the system table
            # _T_OBJECT, which a least-privilege account cannot read.
            self._database_name = self.ida_scalar_query('select CURRENT_CATALOG;')
            # Smart Associates (#139): CAST, because IBM nzjdbc3.jar cannot
            # read the CHAR (bpchar) that identifier_case returns (live, 7.2).
            self._upper_cased = str(self.ida_scalar_query(
                'select cast(identifier_case as varchar(32));')).strip() == 'UPPERCASE'
        else:
            self._database_name = self.ida_scalar_query('select CURRENT_SERVER from SYSIBM.SYSDUMMY1')

        # Smart Associates (#232): upstream wrote the autocommit argument to
        # the process-wide environment variable AUTOCOMMIT here, and
        # _autocommit() and close() read it. So the LAST IdaDataBase opened
        # decided the commit for every connection of the process (live: a
        # manual connection lost its rollback). The mode now belongs to this
        # object only (_manual_commit()). The driver never writes AUTOCOMMIT,
        # and a value that the user sets has no effect on a connection.
        set_verbose(verbose)

    ###########################################################################
    #### Data Exploration
    ###########################################################################

    @lazy
    def current_schema(self):
        """
        Get the current user schema name as a string.

        Returns
        -------
        str
            User's schema name.

        Examples
        --------
        >>> idadb.current_schema()
        'DASHXXXXXX'
        """
        if self._is_netezza_system():
          query = 'select TRIM(CURRENT_SCHEMA)'
        else:
          query = "SELECT TRIM(CURRENT_SCHEMA) FROM SYSIBM.SYSDUMMY1"
        return self.ida_scalar_query(query)

    def show_tables(self, show_all=False):
        """
        Show tables and views that are available in self. By default, this 
        function shows only tables that belong to a user’s specific schema.

        Parameters
        ----------
        show_all : bool
            If True, all table and view names in the database are returned, 
            not only those that belong to the user's schema.

        Returns
        -------
        DataFrame
             A data frame containing tables and views names in self with some 
             additional information (TABSCHEMA, TABNAME, OWNER, TYPE). 

        Examples
        --------
        >>> ida_db.show_tables()
             TABSCHEMA           TABNAME       OWNER TYPE
        0    DASHXXXXXX            SWISS  DASHXXXXXX    T
        1    DASHXXXXXX             IRIS  DASHXXXXXX    T
        2    DASHXXXXXX     VIEW_TITANIC  DASHXXXXXX    V
        ...
        >>> ida_db.show_tables(show_all = True)
             TABSCHEMA           TABNAME       OWNER TYPE
        0    DASHXXXXXX            SWISS  DASHXXXXXX    T
        1    DASHXXXXXX             IRIS  DASHXXXXXX    T
        2    DASHXXXXXX     VIEW_TITANIC  DASHXXXXXX    V
        2      SYSTOOLS      IDAX_MODELS  DASH101631    A
        ...

        Notes
        -----
        show_tables implements a cache strategy. The cache is stored when the 
        user calls the method with the argument show_all set to True. This 
        improves performance because database table look ups are a very common 
        operation. The cache gets updated each time a table or view is created 
        or refreshed, each time a table or view is deleted, or when a new 
        IdaDataFrame is opened.

        """
        #### DEVELOPERS FIX: UNCOMMENT WHEN DEAD LOCK
        #show_all = False
        ####

        # Try to retrieve the cache
        if show_all and not self._is_netezza_system():
            cache = self._retrieve_cache("cache_show_tables")
            if cache is not None:
                return cache

        where_part = ""
        if not show_all:
            where_part = ("AND TABSCHEMA = %s " % smartwire_pyida.utils.quote_string(self.current_schema))

        if self._is_netezza_system():
            query = ("SELECT SCHEMA as TABSCHEMA, OBJNAME as TABNAME, OWNER, " +
                             "CASE WHEN UPPER(OBJTYPE) = 'TABLE' THEN 'T' ELSE 'V' END AS TYPE " +
                      "FROM _V_OBJECTS  " +
                      "WHERE UPPER(OBJTYPE) in ('TABLE', 'VIEW') " + where_part +
                      "ORDER BY TABSCHEMA, TABNAME")
        else:
            query = ("SELECT DISTINCT TABSCHEMA, TABNAME, OWNER, TYPE " +
                     "FROM SYSCAT.TABLES " +
                     "WHERE OWNERTYPE = 'U' " + where_part +
                     "ORDER BY TABSCHEMA, TABNAME")

        data = self.ida_query(query)
        
        # Workaround for some ODBC version which does not get the entire
        # string of the column name in the cursor descriptor. 
        # This is hardcoded, so be careful
        data.columns = ['TABSCHEMA', 'TABNAME', 'OWNER', 'TYPE']
        
        #data = self._upper_columns(data)

        # Db2 Warehouse FIX: schema "SAMPLES" and "GOSALES" saved with an extra blank,
        # By doing so, we delete the extra blank.
        # Note that this works because all cells are of type string.

        # OLD version, created an unexpected bug in some wrong ODBC version
        # TypeError: unorderable types: bytes() > int()
        # less pythonic, do not use anymore 
        #for col in data:
        #    for index, val in enumerate(data[col]):
        #        data[col][index] = val.strip()

        # Can be done with a one liner :) 
        data = data.apply(lambda x: x.apply(lambda x: x.strip()))

        # Cache the result
        if show_all is True:
            self.cache_show_tables = data

        return data

    def show_models(self):
        """
        Show models that are available in the database.

        Returns
        -------
        DataFrame

        Examples
        --------
        >>> idadb.show_models()
            MODELSCHEMA               MODELNAME       OWNER
        0   DASHXXXXXX  KMEANS_10857_1434974511  DASHXXXXXX
        1   DASHXXXXXX  KMEANS_11726_1434977692  DASHXXXXXX
        2   DASHXXXXXX  KMEANS_11948_1434976568  DASHXXXXXX
        """
        if self._is_netezza_system():
            list_models_stmt = ("SELECT MODELNAME, OWNER, CREATED, STATE, MININGFUNCTION, ALGORITHM, USERCATEGORY " +
                                "FROM INZA.V_NZA_MODELS")
            #result_columns =  ['modelname', 'owner', 'created', 'state','miningfunction', 'algorithm', 'usercategory']
        else:
            list_models_stmt = "call IDAX.LIST_MODELS()"
            result_columns = ['modelschema', 'modelname', 'owner', 'created', 'state',
                              'miningfunction', 'algorithm', 'usercategory']

        data = self.ida_query(list_models_stmt)

        #data.columns = result_columns

        # Workaround for some ODBC version which does not get the entire
        # string of the column name in the cursor descriptor. 
        # This is hardcoded, so be careful
        #data = self._upper_columns(data)
        return data

    def exists_table_or_view(self, objectname):
        """
        Check if a table or view exists in self.

        Parameters
        ----------
        objectname : str
            Name of the table or view to check.

        Returns
        -------
        bool

        Raises
        ------
        TypeError
            The object exists but is not of the expected type.

        Examples
        --------
        >>> idadb.exists_table_or_view("NOT_EXISTING")
        False
        >>> idadb.exists_table_or_view("TABLE_OR_VIEW")
        True
        >>> idadb.exists_table_or_view("NO_TABLE_NOR_VIEW")
        TypeError : "NO_TABLE_NOR_VIEW" exists in schema '?' but of type '?'
        """
        return self._exists(objectname,['T', 'V'])

    def exists_table(self, tablename):
        """
        Check if a table exists in self.

        Parameters
        ----------
        tablename : str
            Name of the table to check.

        Returns
        -------
        bool

        Raises
        ------
        TypeError
            The object exists but is not of the expected type.

        Examples
        --------
        >>> idadb.exists_table("NOT_EXISTING")
        False
        >>> idadb.exists_table("TABLE")
        True
        >>> idadb.exists_table("NO_TABLE")
        TypeError : "tablename" exists in schema "?" but of type '?'
        """
        return self._exists(tablename,['T'])

    def exists_view(self, viewname):
        """
        Check if a view exists in self.

        Parameters
        ----------
        viewname : str
            Name of the view to check.

        Returns
        -------
        bool

        Raises
        ------
        TypeError
            The object exists but is not of the expected type.

        Examples
        --------
        >>> idadb.exists_view("NOT_EXISTING")
        False
        >>> idadb.exists_view("VIEW")
        True
        >>> idadb.exists_view("NO_VIEW")
        TypeError : "viewname" exists in schema "?" but of type '?'
        """
        return self._exists(viewname,['V'])

    def exists_model(self, modelname):
        """
        Check if a model exists in self.

        Parameters
        ----------
        modelname : str
            Name of the model to check. It should contain only alphanumeric
            characters and underscores. All lower case characters will be
            converted to upper case characters.

        Returns
        -------
        bool

        Raises
        ------
        TypeError
            The object exists but is not of the expected type.

        Examples
        --------
        >>> idadb.exists_model("MODEL")
        True
        >>> idadb.exists_model("NOT_EXISTING")
        False
        >>> idadb.exists_model("NO_MODEL")
        TypeError : NO_MODEL exists but is not a model (of type '?')
        """
        modelname = smartwire_pyida.utils.check_modelname(modelname, self._upper_cased)
        if '.' in modelname:
            modelschema, modelname = modelname.split('.')
        else:
            modelschema = self.current_schema

        if self._is_netezza_system():
            # on Netezza the model schema part of the model name is ignored
            modelquery = "SELECT count(*) FROM INZA.V_NZA_MODELS WHERE MODELNAME = %s" % smartwire_pyida.utils.quote_string(modelname)
            modelexists = self.ida_scalar_query(modelquery) >= 1
            if modelexists:
                return True
        else:
            # check if schema exists to avoid exception thrown by idax.list_models
            schemaquery = "SELECT count(*) FROM SYSCAT.SCHEMATA WHERE SCHEMANAME = %s" % smartwire_pyida.utils.quote_string(modelschema)
            schemaexists = self.ida_scalar_query(schemaquery) >= 1
            if not schemaexists:
                return False
            data = self.ida_query("call idax.list_models(%s)" % smartwire_pyida.utils.quote_string(
                "schema=%s, where=MODELNAME=%s" % (modelschema, smartwire_pyida.utils.quote_string(modelname))))
            if not data.empty:
                return True

        tablelist = self.show_tables(show_all=True)
        tablelist = tablelist[(tablelist['TABSCHEMA']==modelschema) & (tablelist['TABNAME']==modelname)]
        if len(tablelist):
             tabletype = tablelist['TYPE'].values[0]
             raise TypeError("%s.%s exists, but is not a model (of type '%s')"
                             % (modelschema, modelname, tabletype))

        else:
            return False

    def is_table_or_view(self, objectname):
        """
        Check if an object is a table or a view in self.

        Parameters
        ----------
        objectname : str
            Name of the object to check.

        Returns
        -------
        bool

        Raises
        ------
        ValueError
            objectname doesn't exist in the database.


        Examples
        --------
        >>> idadb.is_table_or_view("NO_TABLE")
        False
        >>> idadb.is_table_or_view("TABLE")
        True
        >>> idadb.is_table_or_view("NOT_EXISTING")
        ValueError : NO_EXISTING does not exist in database
        """
        return self._is(objectname,['T','V'])

    def is_table(self, tablename):
        """
        Check if an object is a table in self.

        Parameters
        ----------
        tablename : str
            Name of the table to check.

        Returns
        -------
        bool

        Raises
        ------
        ValueError
            The object doesn't exist in the database.


        Examples
        --------
        >>> idadb.is_table("NO_TABLE")
        False
        >>> idadb.is_table("TABLE")
        True
        >>> idadb.is_table("NOT_EXISTING")
        ValueError : NO_EXISTING does not exist in database
        """
        return self._is(tablename,['T'])

    def is_view(self, viewname):
        """
        Check if an object is a view in self.

        Parameters
        ----------
        viewname : str
            Name of the view to check.

        Returns
        -------
        bool

        Raises
        ------
        ValueError
            The object doesn't exist in the database.

        Examples
        --------
        >>> idadb.is_view("NO_VIEW")
        False
        >>> idadb.is_view("VIEW")
        True
        >>> idadb.is_view("NOT_EXISTING")
        ValueError : NO_EXISTING does not exist in database
        """
        return self._is(viewname,['V'])

    def is_model(self, modelname):
        """
        Check if an object is a model in self.

        Parameters
        ----------
        modelname : str
            Name of the model to check. It should contain only alphanumeric
            characters and underscores. All lower case characters will be
            converted to upper case characters.

        Returns
        -------
        bool

        Raises
        ------
        ValueError
            The object doesn't exist in the database.

        Examples
        --------
        >>> idadb.is_model("MODEL")
        True
        >>> idadb.is_model("NO_MODEL")
        False
        >>> idadb.is_model("NOT_EXISTING")
        ValueError : NOT_EXISTING doesn't exist in database
        """
        modelname = smartwire_pyida.utils.check_modelname(modelname, self._upper_cased)

        if '.' in modelname:
            modelname_noschema = modelname.split('.')[-1]
        else:
            modelname_noschema = modelname
        data = self.show_models()
        if not data.empty:
            if modelname_noschema in data[self.to_def_case('MODELNAME')].values:
                return True

        # This part is executed if data is empty or model is not in data
        try:
            self.is_table_or_view(modelname)
        except:
            raise
        else:
            return False

    def ida_query(self, query, silent=False, first_row_only=False, autocommit = False):
        """
        Prepare, execute and format the result of a query in a dataframe or
        in a Tuple. If nothing is expected to be returned for the SQL command,
        nothing is returned. 

        Parameters
        ----------
        query : str
            Query to be executed.
        silent: bool, default: False
             If True, the query is not printed in the python console even if 
             the verbosity mode is activated (VERBOSE environment variable is 
             equal to “True”). 
        first_row_only : bool, default: False
             If True, only the first row of the result is returned as a Tuple.
        autocommit: bool, default: False
            If True, the autocommit function is available.

        Returns
        -------
        DataFrame or Tuple (if first_row_only=False)

        Examples
        --------
        >>> idadb.ida_query("SELECT * FROM IRIS LIMIT 5")
           sepal_length  sepal_width  petal_length  petal_width species
        0           5.1          3.5           1.4          0.2  setosa
        1           4.9          3.0           1.4          0.2  setosa
        2           4.7          3.2           1.3          0.2  setosa
        3           4.6          3.1           1.5          0.2  setosa
        4           5.0          3.6           1.4          0.2  setosa

        >>> idadb.ida_query("SELECT COUNT(*) FROM IRIS")
        (150, 150, 150, 150)

        Notes
        -----
        If first_row_only argument is True, then even if the actual result of 
        the query is composed of several rows, only the first row will be 
        returned.
        """
        # Smart Associates (#159): check the SQL text and the transaction
        # state before the probe, which sends "select 1".
        sql._check_sql_statement(query)
        sql._refuse_if_aborted(self)
        self._check_connection()
        return sql.ida_query(self, query, silent, first_row_only, autocommit)

    def ida_scalar_query(self, query, silent=False, autocommit = False):
        """
        Prepare and execute a query and return only the first element as a 
        string. If nothing is returned from the SQL query, an error occurs.

        Parameters
        ----------
        query : str
            Query to be executed.
        silent: bool, default: False
            If True, the query will not be printed in python console even if
            verbosity mode is activated.
        autocommit: bool, default: False
            If True, the autocommit function is available.

        Returns
        -------
        str or Number

        Examples
        --------
        >>> idadb.ida_scalar_query("SELECT TRIM(CURRENT_SCHEMA) from SYSIBM.SYSDUMMY1")
        'DASHXXXXX'

        Notes
        -----
        Even if the actual result of the query is composed of several columns
        and several rows, only the first element (top-left) will be returned.
        """
        # Smart Associates (#159): check the SQL text and the transaction
        # state before the probe, which sends "select 1".
        sql._check_sql_statement(query)
        sql._refuse_if_aborted(self)
        self._check_connection()
        return sql.ida_scalar_query(self, query, silent, autocommit)

    ###############################################################################
    #### Upload DataFrames
    ###############################################################################

    @timed
    def as_idadataframe(self, dataframe, tablename=None, clear_existing=False, primary_key=None, indexer=None):
        """
        Upload a dataframe and return its corresponding IdaDataFrame. The target
        table (tablename) will be created or replaced if the option clear_existing
        is set to True.
        
        To add data to an existing tables, see IdaDataBase.append

        Parameters
        ----------
        dataframe : DataFrame
            Data to be uploaded, contained in a Pandas DataFrame.
        tablename : str, optional
            Name to be given to the table created in the database.
            It should contain only alphanumeric characters and underscores.
            All lower case characters will be converted to upper case characters.
            If not given, a valid tablename is generated (for example, DATA_FRAME_X
            where X is a random number).
        clear_existing : bool
            If set to True, a table will be replaced when a table with the same 
            name already exists  in the database.
        primary_key : str
            Name of a column to be used as primary key.

        Returns
        -------
        IdaDataFrame

        Raises
        ------
        TypeError
            * Argument dataframe is not of type pandas.DataFrame.
            * The primary key argument is not a string.

        NameError
            * The name already exists in the database and clear_existing is False.
            * The primary key argument doesn't correspond to a column.

        PrimaryKeyError
            The primary key contains non unique values.

        Examples
        --------
        >>> from smartwire_pyida.sampledata.iris import iris
        >>> idadb.as_idadataframe(iris, "IRIS")
        <ibmdbpy.frame.IdaDataFrame at 0xb34a898>
        >>> idadb.as_idadataframe(iris, "IRIS")
        NameError: IRIS already exists, choose a different name or use clear_existing option.
        >>> idadb.as_idadataframe(iris, "IRIS2")
        <ibmdbpy.frame.IdaDataFrame at 0xb375940>
        >>> idadb.as_idadataframe(iris, "IRIS", clear_existing = True)
        <ibmdbpy.frame.IdaDataFrame at 0xb371cf8>
        
        Notes
        -----
        This function is not intended to be used to add data to an existing table,
        rather to create a new table from a dataframe. To add data to an existing
        table, please consider using IdaDataBase.append 
        """
        if not isinstance(dataframe, pd.DataFrame):
            raise TypeError("Argument dataframe is not of type Pandas.DataFrame")

        if tablename is None:
                tablename = self._get_valid_tablename(prefix="DATA_FRAME_")

        tablename = smartwire_pyida.utils.check_tablename(tablename, self._upper_cased)

        if primary_key is not None:
            if not isinstance(primary_key, six.string_types):
                raise TypeError("The primary key argument should be a string")
            if primary_key not in dataframe.columns:
                raise ValueError("The primary key should be the name of a column" +
                                 " in the given dataframe")
            if len(dataframe[primary_key]) != len(set(dataframe[primary_key])):
                raise PrimaryKeyError(primary_key + " cannot be a primary key for" +
                                      "table " + tablename + " because it contains" +
                                      " non unique values")

        if self.exists_table_or_view(tablename):
            if clear_existing:
                try:
                    self.drop_table(tablename)
                except:
                    self.drop_view(tablename)
            else:
                raise NameError(("%s already exists, choose a different name "+
                                "or use clear_existing option.")%tablename)

        self._create_table(dataframe, tablename, primary_key=primary_key)
        idadf = smartwire_pyida.frame.IdaDataFrame(self, tablename, indexer)
        self.append(idadf, dataframe)

        ############## Experimental ##################
        # dataframe.to_sql(tablename, self._con, index=False)
        # idadf = ibmdbpy.frame.IdaDataFrame(self, tablename, flavor='mysql',
        #                                    schema = self.current_schema)

        self._autocommit()

        if primary_key:
            idadf._indexer=primary_key
        return idadf
        
    ###########################################################################
    #### Delete DataBase objects
    ###########################################################################

    def drop_table(self, tablename):
        """
        Drop a table in the database.

        Parameters
        ----------
        tablename : str
            Name of the table to drop.

        Raises
        ------
        ValueError
            If the object does not exist.
        TypeError
            If the object is not a table.

        Examples
        --------
        >>> idadb.drop_table("TABLE")
        True
        >>> idadb.drop_table("NO_TABLE")
        TypeError : NO_TABLE  exists in schema '?' but of type '?'
        >>> idadb.drop_table("NOT_EXISTING")
        ValueError : NO_EXISTING doesn't exist in database

        Notes
        -----
            This operation cannot be undone if autocommit mode is activated.
        """
        return self._drop(tablename, "T")

    def drop_view(self, viewname):
        """
        Drop a view in the database.

        Parameters
        ----------
        viewname : str
            Name of the view to drop.

        Raises
        ------
        ValueError
            If the object does not exist.
        TypeError
            If the object is not a view.

        Examples
        --------
        >>> idadb.drop_view("VIEW")
        True
        >>> idadb.drop_view("NO_VIEW")
        TypeError : NO_VIEW exists in schema '?' but of type '?'
        >>> idadb.drop_view("NOT_EXISTING")
        ValueError : NO_EXISTING doesn't exist in database

        Notes
        -----
            This operation cannot be undone if autocommit mode is activated.
        """
        return self._drop(viewname, "V")

    def drop_model(self, modelname):
        """
        Drop a model in the database.

        Parameters
        ----------
        modelname : str
            Name of the model to drop.

        Raises
        ------
        ValueError
            If the object does not exist.
        TypeError
            if the object exists but is not a model.

        Examples
        --------
        >>> idadb.drop_model("MODEL")
        True
        >>> idadb.drop_model("NO_MODEL")
        TypeError : NO_MODEL exists in schema '?' but of type '?'
        >>> idadb.drop_model("NOT_EXISTING")
        ValueError : NOT_EXISTING does not exist in database

        Notes
        -----
            This operation cannot be undone if autocommit mode is activated.

        """

        try:
            self._call_stored_procedure("DROP_MODEL ", model = modelname)
        except Exception as e:
            try:
                flag = self.exists_table(modelname)
            except TypeError:
                # Exists but is not a model (nor a table)
                raise
            else:
                if flag:
                    # It is a table so make it raise by calling exists_view
                    self.exists_view(modelname)
            value_error = ValueError(modelname + " does not exist in database")
            six.raise_from(value_error, e)
        else:
            tables = self.show_tables()
            if not tables.empty:
                for table in tables['TABNAME']:
                    if modelname in table:
                        self.drop_table(table)
            return True

    @timed
    def rename(self, idadf, newname):
        """
        Rename a table referenced by an IdaDataFrame in Db2 Warehouse.

        Parameters
        ----------
        idadf : IdaDataFrame
            IdaDataFrame object referencing the table to rename.
        newname : str
            Name to be given to self. It should contain only alphanumeric
            characters and underscores. All lower case characters will be 
            converted to upper case characters. The new name should not already 
            exist in the database.

        Raises
        ------
        ValueError
            The new tablename is not valid.
        TypeError
            Rename function is supported only for table type.
        NameError
            The name of the object to be created is identical to an existing name.

        Notes
        -----
            Upper case characters and numbers, optionally separated by 
            underscores “_”, are valid characters.
        """
        # Actually we could support it for views too
        # Question : Is it better to accept an idadf as argument or rather the name of the table?
        oldname = idadf._name
        newname = smartwire_pyida.utils.check_tablename(newname, self._upper_cased)

        if self.is_table(idadf._name):
            if self._is_netezza_system():
                query = "ALTER TABLE %s RENAME TO %s"%(idadf._name, newname)
            else:
                query = "RENAME TABLE %s TO %s"%(idadf._name, newname)
            try:
                self._prepare_and_execute(query)
            except Exception as e:
                if self._con_type == "odbc":
                    # Smart Associates: args, not value: a pyodbc error has no
                    # .value (pypyodbc's had), so this raised AttributeError.
                    raise NameError(e.args[-1] if e.args else str(e))
                else:
                    if self._is_netezza_system():
                        if "ERROR:  relation does not exist" in str(e.args[0]):
                            raise ValueError("Object does not exist.")
                        elif 'ERROR:  ALTER TABLE: object "%s" already exists'%newname in str(e.args[0]):  # lint: not-an-identifier (server message)
                            raise NameError("The new name is identical to the old one")
                        else:
                            raise e
                    else:
                        sql_code = int(str(e.args[0]).split("SQLCODE=")[-1].split(",")[0])
                        if sql_code == -601:
                            raise NameError("The new name is identical to the old one")
                        else:
                            raise e

            idadf._name = newname
            idadf.tablename = newname
            idadf.internal_state.name = newname
            self._reset_attributes("cache_show_tables")

            # Update name of all IdaDataFrame that were opened on this table
            for idadf in self._idadfs:
                if idadf._name == oldname:
                    idadf._name = newname
                    idadf.internal_state.name = newname # to refactor
        else:
            raise TypeError("Rename function is supported only for table type")

    def add_column(self, idadf, column = None, colname = None, ncat=10):
        """
        Add physically a column to the dataset.
        If column argument is set to None, a random column is generated which 
        can take values for 1 to ncat.
        Used for benchmark purpose. 
        Note: This method is deprecated. Can probably be removed without impact 
        """
        # #303: check ncat before anything is sent; it goes into the SQL.
        if isinstance(ncat, bool) or not isinstance(ncat, numbers.Integral) or ncat < 1:
            raise ValueError("ncat must be a positive integer, got %r" % (ncat,))
        if column is not None:
            if column not in idadf.columns:
                raise ValueError("Unknown column %s"%column)
            dtype = idadf.dtypes['TYPENAME'][column]
            if dtype == "VARCHAR":
                dtype = dtype + "(255)"
        else:
            dtype = "INTEGER"
        
        if colname is None:
            i = 0
            colname = "COL%s"%i
            while colname in idadf.columns:
                i += 1
                colname = "COL%s"%i
        else:
            if colname in idadf.columns:
                raise ValueError("Column %s already exists"%colname)
        
        # #303: NPS refuses ALTER TABLE ... ADD COLUMN inside a transaction
        # block ("Add column may not be called in a transaction block", live
        # on NPS 7.2 and 11.2). Upstream therefore committed first, which
        # committed the caller's open manual transaction. A manual-commit
        # connection cannot run this helper without that commit, so refuse
        # it before anything is sent or committed.
        if self._manual_commit():
            raise IdaDataBaseError(
                "add_column() needs an autocommit connection: NPS does not "
                "allow ALTER TABLE ... ADD COLUMN in a transaction block, and a "
                "commit here would commit your open transaction. Commit or roll "
                "back yourself, then use an IdaDataBase with autocommit=True")
        self._autocommit()
        query = "ALTER TABLE %s ADD %s %s"%(idadf._name, smartwire_pyida.utils.quote_identifier(colname), dtype) 
        print(query)         
        try:
            self._prepare_and_execute(query)
        except:
            # Smart Associates (#159): in manual-commit mode the failed
            # statement aborted the transaction; a retry cannot succeed and
            # would replace the first error.
            if self._manual_commit():
                raise
            print("Failed ! Trying again in 5 seconds")
            #query2 = "REORG TABLE %s"%idadf._name
            #print(query2)
            import time
            time.sleep(5)
            self._prepare_and_execute(query)
        self._autocommit()  # #303
        
        # force sleep 2 sec
        
        
        if column is None:
            # Random column
            # #303: NPS has RANDOM(), not the Db2 function RAND(); upstream
            # sent RAND() to both, so this path failed on every NPS.
            # NPS rounds a FLOAT8 to the nearest integer in an INTEGER
            # column (Db2 truncates), so FLOOR keeps the values in 1..ncat.
            if self._is_netezza_system():
                query = "UPDATE %s SET %s = FLOOR(RANDOM() * %d) + 1"%(idadf._name, smartwire_pyida.utils.quote_identifier(colname), ncat)
            else:
                query = "UPDATE %s SET %s = RAND() * %d + 1"%(idadf._name, smartwire_pyida.utils.quote_identifier(colname), ncat)
        else:
            query = "UPDATE %s SET %s = %s"%(idadf._name, smartwire_pyida.utils.quote_identifier(colname),
                                              smartwire_pyida.utils.quote_identifier(column))
        
        print(query)
        
        try:
            self._prepare_and_execute(query)
        except:
            # Smart Associates (#159): in manual-commit mode the failed
            # statement aborted the transaction; a retry cannot succeed and
            # would replace the first error.
            if self._manual_commit():
                raise
            print("Failed ! Trying again in 5 seconds")
            import time
            time.sleep(5)
            self._prepare_and_execute(query)
                
            
        self._autocommit()  # #303
        idadf._reset_attributes(["get_columns", "dtypes", "shape", 'org_columns_names'])
        
            
    
    @timed
    def add_column_id(self, idadf, column_id="ID", destructive=False):
        # TODO: Base the creation of the idea on the sorting of several columns
        # (or all columns in case there are duplicated rows) so that the ID
        # can be created in a determinstic and reproducible way
        """
        Add an ID column to an IdaDataFrame.

        Parameters
        ----------
        idadf : IdaDataFrame
            IdaDataFrame object to which an ID column will be added
        column_id : str
            Name of the ID column to add
        destructive : bool
            If set to True, the column will be added phisically in the database.
            This can take time. If set to False, the column will be added virtually
            in a view and a new IdaDataFrame is returned.

        Raises
        ------
        TypeError
            idadf is not an IdaDataFrame.
        ValueError
            The given column name already exists in the DataBase.

        Notes
        -----
            The non-destructive creation of column IDs is not reliable, because row IDs are recalculated on the fly in a non-deterministic 
            way each time a new view is produced. On the contrary, creating them destructively i.e physically is reliable but can take time. 
            If no sorting has been done whatsoever before, row IDs will be created at random.
            Improvement idea: create ID columns in a non-destructive way and base them on the sorting of a set of columns, 
            defined by the user, or all columns if no column combination results in unique identifiers.
        """
        if isinstance(idadf, smartwire_pyida.IdaSeries):
            raise TypeError("Adding column ID is not supported for IdaSeries")
        if not isinstance(idadf, smartwire_pyida.IdaDataFrame):
            raise TypeError("idadf is not an IdaDataFrame, type: %s"%type(idadf))
        if column_id in idadf.columns:
            raise ValueError("A column named '"+column_id+"' already exists." +
                             " Please define a new column name using"+
                             " column_id argument")

        if destructive is True:

            viewname = self._get_valid_tablename(prefix="VIEW_")
            if self._is_netezza_system():
                order_by = "ORDER BY NULL"
            else:
                order_by = ""
            self._prepare_and_execute("CREATE VIEW " + viewname + " AS SELECT ((ROW_NUMBER() OVER("+ order_by +"))-1)" +
                                      " AS " + smartwire_pyida.utils.quote_identifier(column_id) + ", " +
                                      smartwire_pyida.utils.quote_names(idadf._get_all_columns_in_table()) +
                                      " FROM " + idadf._name)

            # Initiate the modified table under a random name
            tablename = self._get_valid_tablename(prefix="DATA_FRAME_")
            if self._is_netezza_system():
                 self._prepare_and_execute("CREATE TABLE %s AS (SELECT * FROM %s)"%(tablename,viewname))
            else:
                self._prepare_and_execute("CREATE TABLE %s LIKE %s"%(tablename,viewname))
                self._prepare_and_execute("INSERT INTO %s (SELECT * FROM %s)"%(tablename,viewname))

            # Drop the view and old table
            self.drop_view(viewname)
            self.drop_table(idadf._name)

            # Give it the original name back
            self._reset_attributes("cache_show_tables")
            new_idadf = smartwire_pyida.IdaDataFrame(self, tablename)
            self.rename(new_idadf, idadf.tablename)

            # Updating internal state
            # prepend the columndict OrderedDict
            items = idadf.internal_state.columndict.items()
            idadf.internal_state.columndict = OrderedDict()
            idadf.internal_state.columndict[column_id] = smartwire_pyida.utils.quote_identifier(column_id)
            for item in items:
                idadf.internal_state.columndict[item[0]] = item[1]

            idadf.internal_state.update()
            idadf._reset_attributes(["get_columns", "org_columns_names"])
            idadf.indexer = column_id
        else:
            # prepend the columndict OrderedDict
            items = idadf.internal_state.columndict.items()
            idadf.internal_state.columndict = OrderedDict()
            if self._is_netezza_system():
                order_by = "ORDER BY NULL"
            else:
                order_by = ""
            idadf.internal_state.columndict[column_id] = "((ROW_NUMBER() OVER("+ order_by +"))-1)"
            for item in items:
                idadf.internal_state.columndict[item[0]] = item[1]
            newColumndict = idadf.internal_state.columndict
            idadf.internal_state.update()
            idadf._reset_attributes(["get_columns"])
            idadf.internal_state.columndict = newColumndict
            idadf.indexer = column_id

        # Reset attributes
        idadf._reset_attributes(['shape', 'axes', 'dtypes'])

    def delete_column(self, idadf, column_name, destructive=False):
        """
        Delete a column in an idaDataFrame.

        Parameters
        ----------
        idadf : IdaDataFrame
            The IdaDataframe in which a column should be deleted.
        column_name : str
            Name of the column to delete.
        destructive : bool
            If set to True, the column is deleted in the database. Otherwise, 
            it is deleted virtually, creating a view for the IdaDataFrame.

        Raises
        ------
        TypeError
            column_name should be a string.
        ValueError
            column_name refers to a column that doesn't exist in self.
        """
        if not isinstance(column_name, six.string_types):
            raise TypeError("column_name is not of string type")
        if column_name not in idadf.columns:
            raise ValueError("%s refers to a columns that doesn't exists in self"%(column_name))

        if destructive is True:
            if column_name not in idadf._get_all_columns_in_table():
                # Detect it is a virtual ID, the deletion cannot be destructive
                return self.delete_column(idadf, column_name, destructive=False)

            viewname = self._get_valid_tablename(prefix="VIEW_")
            columnlist = list(idadf._get_all_columns_in_table())
            columnlist.remove(column_name)

            self._prepare_and_execute("CREATE VIEW " + viewname + " AS SELECT " +
                                      smartwire_pyida.utils.quote_names(columnlist) +
                                      " FROM " + idadf._name)

            tablename = self._get_valid_tablename(prefix="DATA_FRAME_")

            if self._is_netezza_system():
                self._prepare_and_execute("CREATE TABLE %s AS (SELECT * FROM %s)"%(tablename,viewname))
            else:
                self._prepare_and_execute("CREATE TABLE " + tablename + " LIKE " + viewname)
                self._prepare_and_execute("INSERT INTO " + tablename + " (SELECT * FROM " + viewname + ")")

            # Drop the view and old table
            self.drop_view(viewname)
            self.drop_table(idadf._name)

            # Give it the original name back
            self._reset_attributes("cache_show_tables") # normally, no needed
            new_idadf = smartwire_pyida.IdaDataFrame(self, tablename, idadf.indexer)
            self.rename(new_idadf, idadf.tablename)

            # updating internal state
            del idadf.internal_state.columndict[column_name]
            idadf.internal_state.update()
            self._reset_attributes("cache_show_tables")
            idadf._reset_attributes(['shape', 'get_columns', 'dtypes', 'org_columns_names'])

        else:
            del idadf.internal_state.columndict[column_name]
            newColumndict = idadf.internal_state.columndict
            idadf.internal_state.update()
            idadf._reset_attributes(["get_columns", "shape", "dtypes"])
            idadf.internal_state.columndict = newColumndict

        if column_name == idadf.indexer:
            idadf._reset_attributes(["_indexer"])


    def append(self, idadf, df, maxnrow=None):
        """
        Append rows of a DataFrame to an IdaDataFrame. The DataFrame must have 
        the same structure (same column names and datatypes). Optionally, the 
        DataFrame to be added can be splitted into several chunks. This 
        improves performance and prevents SQL overflows. By default, chunks are 
        limited to 100.000 cells.

        Parameters
        ----------
        idadf : IdaDataFrame
            IdaDataFrame that receives data from dataframe df.
        df : DataFrame
            Dataframe whose rows are added to IdaDataFrame idadf.
        maxnrow : int, optional
            number corresponding to the maximum number of rows for each chunks.

        Raises
        ------
        TypeError
            * maxnrow should be an interger.
            * Argument idadf should be an IdaDataFrame.
            * Argument df should be a pandas DataFrame.
        ValueErrpr
            * maxnrow should be greater than 1 or nleft blank.
            * Other should be a Pandas DataFrame.
            * Other dataframe has not the same number of columns as self.
            * Some columns in other have different names that are different from the names of the columns in self.
        """
        # SANITY CHECK : maxnrow
        if maxnrow is None:
            # Note : it has been measured on a big dataset (>1 million rows) that int(100000 / len(df.columns)) 
            # performs better than the previous empirical value int(8000 / len(df.columns)) 
            maxnrow = int(100000 / len(df.columns))
        else:
            if not isinstance(maxnrow, six.integer_types):
                raise TypeError("maxnrow is not an integer")
            if maxnrow < 1:
                raise ValueError("maxnrow should be stricly positive or omitted")
            if maxnrow > 15000:
                warnings.warn("Performance may decrease if maxnrow is bigger than 15000", UserWarning)

        # SANITY CHECK : idadf & other
        if not isinstance(idadf, smartwire_pyida.frame.IdaDataFrame):
            raise TypeError("Argument idadf is not an IdaDataFrame")
        if not isinstance(df, pd.DataFrame):
            raise TypeError("Argument df is not of type pPandas.DataFrame")
        if len(df.columns) != len(idadf.columns):
            raise ValueError("(Ida)DataFrames don't have the same number of columns")
        if any([column not in idadf.columns for column in [str(x).strip() for x in df.columns]]):
            raise ValueError("Some column names do not match current object columns: \n" +
                             "Expected : \t" + str(idadf.columns) + "\n" +
                             "Found : \t" + str([x.strip() for x in df.columns]) + "\n")
        if any([str(column_idadf) != str(column_other).strip() for column_idadf, column_other in
                zip(idadf.columns, df.columns)]):
            raise ValueError("Order or columns in other and" + idadf._name + "does not match.")

        if df.shape[0] > 1.5 * maxnrow:
            split_into = math.ceil(df.shape[0] / maxnrow)
            # Smart Associates: row slices, not np.array_split, which relied
            # on DataFrame.swapaxes and under pandas 3 returns plain arrays.
            split = [df.iloc[start:start + maxnrow]
                     for start in range(0, df.shape[0], maxnrow)]
            print("DataFrame will be splitted into " + str(split_into) +
                  " chunks. (" + str(maxnrow) + " rows per chunk)")
            for i, chunk in enumerate(split, 0):
                percentage = int(i / split_into * 100)
                print("Uploaded: " + str(percentage) + "%... ", end="\r")
                try:
                    self._insert_into_database(chunk, idadf.schema, idadf.tablename, silent=True)
                except:
                    raise
            print("Uploaded: %s/%s... "%(split_into,split_into), end="")
            print("[DONE]")
        else:
            print("Uploading %s rows (maxnrow was set to %s)"%(df.shape[0], maxnrow))
            try:
                self._insert_into_database(df, idadf.schema, idadf.tablename, silent=True)
            except:
                raise

        idadf._reset_attributes(['shape', 'axes', 'dtypes', 'index'])

    ###############################################################################
    #### Connection management
    ###############################################################################

    def commit(self):
        """
        Commit operations in the database.

        Notes
        -----

        All changes that are made in the database after the last commit, 
        including those in the child IdaDataFrames, are commited.

        If the environment variable ‘VERBOSE’ is set to True, the commit 
        operations are notified in the console.
        """
        if getattr(self, '_tx_failed', False):
            # Smart Associates (#159): a statement of this transaction failed.
            # NPS would answer COMMIT with the tag COMMIT and roll back, so
            # roll back here and say so.
            try:
                self._con.rollback()
            finally:
                self._tx_failed = False
                self._reset_attributes("cache_show_tables")
            raise IdaDataBaseError("commit() did not commit: a statement of the "
                                   "transaction failed, and the transaction is "
                                   "rolled back.")
        self._check_connection()  # Important
        if not self._jdbc_autocommit_on():
            self._con.commit()
        if os.getenv('VERBOSE') == 'True':
            print("<< COMMIT >>")
        self._reset_attributes("cache_show_tables")

    def rollback(self):
        """
        Rollback operations in the database.

        Notes
        -----

        All changes that are made in the database after the last commit, 
        including those in the child IdaDataFrames, are discarded.
        """
        # Smart Associates (#159): no _check_connection() probe here. The
        # probe sends "select 1". A driver that raises in an aborted
        # transaction (smartwire-python after #146) makes the probe fail
        # there, so the rollback that ends that transaction (and close())
        # could not run. The driver's rollback() raises by itself on a broken
        # connection.
        if not self._jdbc_autocommit_on():
            self._con.rollback()
        self._tx_failed = False
        if os.getenv('VERBOSE') == 'True':
            print("<< ROLLBACK >>")
        self._reset_attributes("cache_show_tables")

    def _manual_commit(self):
        """
        Smart Associates (#159): True when the connection runs in
        manual-commit mode, so a failed statement can leave an open
        transaction. The one source is the driver connection itself
        (jconn.getAutoCommit() for JDBC, .autocommit for smartwire and
        pyodbc); _autocommit_setting only tells reconnect() what to restore.
        If the driver cannot answer, the constructor setting is used.
        """
        try:
            if self._con_type == 'jdbc':
                return not self._jdbc_autocommit_on()
            return not bool(self._con.autocommit)
        except Exception as e:
            _log.warning("smartwire_pyida: cannot read the autocommit mode of "
                         "the connection (%s: %s); the constructor setting "
                         "autocommit=%s is used", type(e).__name__, e,
                         self._autocommit_setting)
            return not self._autocommit_setting

    def _jdbc_autocommit_on(self):
        """Smart Associates (#139): True for a JDBC connection in auto-commit
        mode. Every statement is already committed, so commit() and rollback()
        have nothing to do; IBM nzjdbc3.jar raises "The connection object is in
        auto-commit mode" on them (live, 7.2), which made close() fail."""
        if self._con_type != 'jdbc':
            return False
        return bool(self._con.jconn.getAutoCommit())

    def close(self):
        """
        Close the IdaDataBase connection.

        Notes
        -----

        If this connection is in autocommit mode, then all changes after
        the last commit are committed, otherwise they are discarded.

        After the commit or rollback, close() drops the temporary views
        that the IdaDataFrames of this connection still hold (a failure
        between the creation and the drop of a view leaves one). Each drop
        is committed alone; in manual-commit mode close() never commits the
        caller's work. A failed drop is a WARNING, and the connection still
        closes.

        """
        # Smart Associates (#159): the connection closes even when the
        # commit or rollback fails (a failed transaction makes commit()
        # raise); the first error still reaches the caller.
        error = None
        try:
            # #232: the mode of THIS connection, not the process-wide
            # AUTOCOMMIT variable, which another IdaDataBase could set.
            if not self._manual_commit():
                self.commit()
            else:
                self.rollback()
        except Exception as e:
            error = e
        # An unexpected error of the view cleanup must not skip the driver
        # close, nor replace the first error.
        try:
            self._drop_leftover_views(error is None)
        except Exception as e:
            _log.warning("smartwire_pyida: close(): the drop of the temporary "
                         "views failed: %s: %s", type(e).__name__, e)
        self._reset_attributes("cache_show_tables")
        try:
            self._con.close()
        except Exception as e:
            if error is None:
                raise
            _log.warning("smartwire_pyida: close() after a failed commit or "
                         "rollback: the driver close also failed: %s: %s",
                         type(e).__name__, e)
        if error is not None:
            raise error
        print("Connection closed.")

    def _drop_leftover_views(self, transaction_ended):
        """
        Smart Associates: drop the temporary views that the IdaDataFrames
        of self still hold (an error between _create_view() and
        _delete_view() leaves one). close() calls this after its commit or
        rollback. Upstream close() left these views in the database, and
        the later __del__ of the frame failed on the closed connection.

        NPS DDL is transactional. In manual-commit mode, the rollback of
        close() removes a view made in the open transaction, and keeps a
        view that an earlier commit made. So the catalog tells which views
        still exist, and each DROP VIEW is committed alone, after the
        caller's transaction has ended. close() never commits the caller's
        work. When the commit or rollback failed (transaction_ended is
        False), no statement is sent: a commit could take the caller's work
        with it. Each failure is a WARNING; close() goes on.
        """
        views = []
        for idadf in list(getattr(self, "_idadfs", [])):
            # Read the state that exists; the lazy attribute would make one.
            state = vars(idadf).get("internal_state")
            stack = vars(state).get("viewstack") if state is not None else None
            if not stack:
                continue
            # idadf_state puts "(SELECT ...) AS TEMP" text on the stack while
            # it runs; only a view name can be dropped.
            views.extend(v for v in stack if not v.startswith("(") and v not in views)
            # The frame's __del__ must not try again on the closed connection.
            del stack[:]
        if not views:
            return
        if not transaction_ended:
            _log.warning("smartwire_pyida: close(): the commit or rollback "
                         "failed, so these temporary views are not dropped: %s",
                         ", ".join(views))
            return
        manual = self._manual_commit()
        names = ", ".join(smartwire_pyida.utils.quote_string(v) for v in views)
        if self._is_netezza_system():
            # _V_VIEW lists the views of all schemas of the database; an
            # unqualified CREATE VIEW puts the view in the current schema.
            # NPS 7.2 and 11.2 both have the SCHEMA column and CURRENT_SCHEMA.
            query = ("SELECT VIEWNAME FROM _V_VIEW WHERE VIEWNAME IN (%s)"
                     " AND SCHEMA = CURRENT_SCHEMA" % names)
        else:
            query = ("SELECT VIEWNAME FROM SYSCAT.VIEWS WHERE VIEWNAME IN (%s)"
                     " AND VIEWSCHEMA = CURRENT SCHEMA" % names)
        try:
            cursor = self._con.cursor()
            try:
                cursor.execute(query)
                existing = set(str(row[0]).strip() for row in cursor.fetchall())
            finally:
                cursor.close()
            if manual:
                self._con.rollback()    # end the transaction of the read
        except Exception as e:
            _log.warning("smartwire_pyida: close() cannot read which temporary "
                         "views exist (%s: %s); these views are not dropped: %s",
                         type(e).__name__, e, ", ".join(views))
            return
        for view in views:
            if view not in existing:
                continue    # the rollback removed it, or it is gone already
            try:
                cursor = self._con.cursor()
                try:
                    cursor.execute("DROP VIEW " + smartwire_pyida.utils.quote_identifier(view))
                finally:
                    cursor.close()
                if manual:
                    self._con.commit()
                else:
                    self._autocommit()
            except Exception as e:
                _log.warning("smartwire_pyida: close() cannot drop the temporary "
                             "view %s: %s: %s", view, type(e).__name__, e)
                if manual:
                    try:
                        self._con.rollback()
                    except Exception as e2:
                        _log.warning("smartwire_pyida: close(): the rollback "
                                     "after the failed drop also failed: %s: %s",
                                     type(e2).__name__, e2)

    def reconnect(self):
        """
        Try to reopen the connection.
        """
        try:
            self._check_connection()
        except IdaDataBaseError:
            # Smart Associates: a reconnected session keeps the autocommit
            # setting (and, for ODBC, the UTF-8 setup) of the first one.
            # (#159) Close the old session first: an open one keeps its
            # transaction and its locks. Its uncommitted work is lost.
            try:
                self._con.close()
            except Exception as e:
                _log.warning("smartwire_pyida: reconnect(): the old connection "
                             "did not close: %s: %s", type(e).__name__, e)
            self._tx_failed = False
            if self._con_type == 'odbc':
                try:
                    self._con = self._connect_odbc()
                except:
                    raise
                else:
                    print("The connection was successfully restored")
            elif self._con_type == 'nzpy':
                import smartwire as nzpy
                try:
                    self._con = nzpy.connect(**(self._connection_string))
                    self._con.autocommit = self._autocommit_setting
                except:
                    raise
                else:
                    print("The connection was successfully restored")
            elif self._con_type == 'jdbc':
                try:
                    self._con = self._connect_jdbc()
                except:
                    raise
                else:
                    print("The connection was successfully restored")
        else:
            print("The connection for current IdaDataBase is valid")

        ###############################################################################
        #### Private methods
        ###############################################################################

    def __enter__(self):
        """
        Allow the object to be used with a "with" statement
        """
        return self

    def __exit__(self, exc_type, exc, tb):
        """
        Allow the object to be used with a "with" statement. Make sure the
        connection is closed when the object get out of scope
        """
        # Smart Associates (#892): Python calls __exit__(exc_type, exc, tb).
        # Upstream nzpyida 3d889d0 has __exit__(self), so every with-block
        # raised TypeError on exit, hid the real error and skipped close().
        # Return False so an exception from the block propagates unchanged.
        if exc_type is None:
            self.close()
            return False
        try:
            self.close()
        except Exception as e:
            # Do not let a failed close replace the error of the block.
            _log.warning("smartwire_pyida: close() on leaving a with-block "
                         "that raised %s failed: %s: %s",
                         exc_type.__name__, type(e).__name__, e)
        return False

    def _exists(self, objectname, typelist):
        """
        Check if an object of a certain type exists in Db2 Warehouse.

        Notes
        -----
        For more information, see exists_table_or_view, exists_table, 
        exists_view functions.
        """
        objectname = smartwire_pyida.utils.check_tablename(objectname, self._upper_cased)

        tablelist = self.show_tables(show_all=True)
        schema, name = self._get_name_and_schema(objectname)
        tablelist = tablelist[tablelist['TABSCHEMA'] == schema]

        if len(tablelist):
            if name in tablelist['TABNAME'].values:
                tabletype = tablelist[tablelist['TABNAME'] == name]['TYPE'].values[0]
                if tabletype in typelist:
                    return True
                else:
                    raise TypeError("%s exists in schema %s but of type \"%s\""  # lint: not-an-identifier (message)
                                    %(objectname,schema,tabletype))
            else:
                return False
        else:
            return False

    def _is(self, objectname, typelist):
        """
        Check if an existing object is of a certain type or in a list of types.

        Notes
        -----
        For more information, see is_table_or_view, is_table, is_view functions.
        """
        objectname = smartwire_pyida.utils.check_tablename(objectname, self._upper_cased)

        tablelist = self.show_tables(show_all=True)
        schema, name = self._get_name_and_schema(objectname)
        tablelist = tablelist[tablelist['TABSCHEMA'] == schema]

        if len(tablelist):
            if name in tablelist['TABNAME'].values:
                tabletype = tablelist[tablelist['TABNAME'] == name]['TYPE'].values[0]
                if tabletype in typelist:
                    return True
                else:
                    return False

        raise ValueError("%s does not exist in database"%(objectname))

    def _drop(self, objectname, object_type = "T"):
        """
        Drop an object in the table depending on its type.
        Admissible type values are "T" (table) and "V" (view)

        Notes
        -----
        For more information, seedrop_table and drop_view functions.

        """
        objectname = smartwire_pyida.utils.check_tablename(objectname, self._upper_cased)

        if object_type == "T":
            to_drop = "TABLE"
        elif object_type == "V":
            to_drop = "VIEW"
        else:
            raise ValueError("Unknown type to drop")

        try:
            self._prepare_and_execute("DROP %s %s"%(to_drop,objectname))
        except Exception as e:
            if self._con_type == "odbc":
                if e.value[0] == "42S02":
                    raise ValueError(e.value[1])  # does not exist
                if e.value[0] == "42809":
                    raise TypeError(e.value[1])  # object is not of expected type
            else:
                if self._is_netezza_system():
                    if "ERROR:  relation does not exist" in str(e.args[0]):
                        raise ValueError("Object does not exist.")
                    else:
                        raise e
                else:
                    sql_code = int(str(e.args[0]).split("SQLCODE=")[-1].split(",")[0])
                    if sql_code == -204:
                        raise ValueError("Object does not exist.")
                    elif sql_code == -159:
                        raise TypeError("Object is not of expected type")
                    else:
                        raise e # let the expection raise anyway
        else:
            self._reset_attributes("cache_show_tables")
            return True

    def _upper_columns(self, dataframe):
        # Could be moved to utils (then move in the test too)
        """
        Put every column name of a Pandas DataFrame in upper case.

        Parameters
        ----------
        dataframe : DataFrame

        Returns
        -------
        DataFrame
        """
        data = deepcopy(dataframe)
        if len(data):
            data.columns = [x.upper() for x in data.columns]
        return data

    def _get_name_and_schema(self, objectname):
        """
        Helper function that returns the name and the schema from an object 
        name. Implicitly, if no schema name was given, it is assumed that user 
        refers to the current schema.

        Parameters
        ----------
        objectname : str
            Name of the object to process. Can be either under the form
            "SCHEMA.TABLE" or just "TABLE"

        Returns
        -------
        tuple
            A tuple composed of 2 strings containing the schema and the name.

        Examples
        --------
        >>> _get_name_and_schema(SCHEMA.TABLE)
        (SCHEMA, TABLE)
        >>> _get_name_and_schema(TABLE)
        (<current schema>, TABLE)
        """
        if '.' in objectname:
            name = objectname.split('.')[-1]
            schema = objectname.split('.')[0]
        else:
            name = objectname
            schema = self.current_schema
        return (schema, name)

    def _get_valid_tablename(self, prefix="DATA_FRAME_"):
        """
        Generate a valid database table name.

        Parameters
        ----------
        prefix : str, default: "DATA_FRAME_"
            Prefix used to create the table name. The name is constructed using 
            this pattern : <prefix>_X where <prefix> corresponds to the string 
            parameter “prefix” capitalized and X corresponds to a pseudo 
            randomly generated number (0-100000).

        Returns
        -------
        str

        Examples
        --------
        >>> idadb._get_valid_tablename()
        'DATA_FRAME_49537_1434978215'
        >>> idadb._get_valid_tablename("MYDATA_")
        'MYDATA_65312_1434978215'
        >>> idadb._get_valid_tablename("mydata_")
        'MYDATA_78425_1434978215'
        >>> idadb._get_valid_tablename("mydata$")
        ValueError: Table name is not valid, only alphanumeric characters and underscores are allowed.
        """
        prefix = smartwire_pyida.utils.check_tablename(prefix, self._upper_cased)
        # We may assume that the generated name is unlikely to exist
        name = "%s%s_%s" % (prefix, random.randint(0, 100000), int(time()))
        return name

    def _get_valid_viewname(self, prefix="VIEW_"):
        """
        Convenience function : Alternative name for _get_valid_tablename.

        The parameter prefix has its optional value changed to "VIEW\_"".

        Examples
        --------
        >>> idadb._get_valid_viewname()
        'VIEW_49537_1434978215'
        >>> idadb._get_valid_viewname("MYVIEW_")
        'MYVIEW_65312_1434978215'
        >>> idadb._get_valid_viewname("myview_")
        'MYVIEW_78425_1434978215'
        >>> idadb._get_valid_modelname("myview$")
        ValueError: View name is not valid, only alphanumeric characters and underscores are allowed.
        """
        return self._get_valid_tablename(prefix)

    def _get_valid_modelname(self, prefix="MODEL_"):
        """
        Convenience function : Alternative name for _get_valid_tablename.

        Parameter prefix has its optional value changed to "MODEL\_".

        Examples
        --------
        >>> idadb._get_valid_modelname()
        'MODEL_49537_1434978215'
        >>> idadb._get_valid_modelname("TEST_")
        'TEST_65312_1434996318'
        >>> idadb._get_valid_modelname("test_")
        'TEST_78425_1435632423'
        >>> idadb._get_valid_tablename("mymodel$")
        ValueError: Table name is not valid, only alphanumeric characters and underscores are allowed.
        """
        return self._get_valid_tablename(prefix)

    def _create_table(self, dataframe, tablename, primary_key=None):
        """
        Create a new table in the database by declaring its name and columns 
        based on an existing DataFrame. It is possible declare a column as 
        primary key.

        Parameters
        ----------
        dataframe : DataFrame
            Pandas DataFrame be used to initiate the table.
        tablename : str
            Name to be given to the table at its creation.
        primary_key: str
            Name of a column to declare as primary key.

        Notes
        -----
        The columns and their data type is deducted from the Pandas DataFrame 
        given as parameter.

        Examples
        --------
        >>> from smartwire_pyida.sampledata.iris import iris
        >>> idadb._create_table(iris, "IRIS")
        'IRIS'
        >>> idadb._create_table(iris)
        'DATA_FRAME_4956'
        """
        # TODO : Handle more types
        # integer_attributes =
        # ['int_', 'intc','BIGINT','REAL','DOUBLE','FLOAT','DECIMAL','NUMERIC']
        # double_attributes =
        # ['SMALLINT', 'INTEGER','BIGINT','REAL','DOUBLE','FLOAT','DECIMAL','NUMERIC']
        # self._check_connection()

        if not isinstance(dataframe, pd.DataFrame):
            raise TypeError("_create_table is valid only for DataFrame objects")

        if primary_key is not None:
            if not isinstance(primary_key, six.string_types):
                raise TypeError("primary_key argument should be a string")

        # Check the tablename
        tablename = smartwire_pyida.utils.check_tablename(tablename, self._upper_cased)

        # for Netezza we have to check if the schema exists already
        # otherwise we have to create it
        if self._is_netezza_system() & ("." in tablename):
            schemaname, tabname = tablename.split(".")
            if self.ida_scalar_query("SELECT COUNT(*) FROM _V_SCHEMA WHERE SCHEMA=%s" % smartwire_pyida.utils.quote_string(schemaname)) == 0:
                self.ida_query("CREATE SCHEMA " + schemaname)

        column_string = ''
        for column in dataframe.columns:
            # Smart Associates: a name from the DataFrame is quoted with
            # utils.quote_identifier, so a " in it cannot change the DDL.
            datatype = _column_datatype(dataframe[column])
            name = smartwire_pyida.utils.quote_identifier(str(column).strip())
            if column == primary_key:
                column_string += "%s %s NOT NULL, PRIMARY KEY (%s)," % (name, datatype, name)
            else:
                column_string += "%s %s," % (name, datatype)
        if column_string[-1] == ',':
            column_string = column_string[:-1]

        if '.' in tablename:
            schema, tablename2 = tablename.split('.')
        else:
            schema = self.current_schema
            tablename2 = tablename

        create_table = "CREATE TABLE %s.%s (%s)" % (smartwire_pyida.utils.quote_identifier(schema),
                                                  smartwire_pyida.utils.quote_identifier(tablename2), column_string)

        self._prepare_and_execute(create_table, autocommit=False)

        # Save new table in cache
        if hasattr(self, "cache_show_tables"):
            record = (schema, tablename2, self.current_schema, 'T')
            self.cache_show_tables.loc[len(self.cache_show_tables)] = np.array(record)

        return "%s.%s" % (smartwire_pyida.utils.quote_identifier(schema), smartwire_pyida.utils.quote_identifier(tablename2))

    def _create_view(self, idadf, viewname = None):
        """
        Create a new view in the database from an existing table.

        Parameters
        ----------

        idadf : IdaDataFrame
            IdaDataFrame to be duplicated as view.

        viewname : str, optional
            Name to be given to the view at its creation. If not given, a 
            random name will be generated automatically 

        Returns
        -------
        str
            View name.

        Examples
        --------
        >>> idadf = IdaDataFrame(idadb, "IRIS")
        >>> idadb._create_view(idadf)
        'IDAR_VIEW_4956'
        """
        if not isinstance(idadf, smartwire_pyida.frame.IdaDataFrame):
            raise TypeError("_create_view is valid only for IdaDataFrame objects")

        # Check the viewname
        if viewname is not None:
            viewname = smartwire_pyida.utils.check_viewname(viewname, self._upper_cased)
        else:
            viewname = self._get_valid_viewname()

        self._prepare_and_execute("CREATE VIEW %s AS SELECT * FROM %s" % (smartwire_pyida.utils.quote_identifier(viewname), idadf._name))
    
        # Save new view in cache
        if hasattr(self, "cache_show_tables"):
            record = (self.current_schema, viewname, self.current_schema, 'V')
            self.cache_show_tables.loc[len(self.cache_show_tables)] = np.array(record)
    
        return viewname
        
    def _create_view_from_expression(self, expression, viewname = None):
        """
        Create a new view in the database from an expression.

        Parameters
        ----------

        expression : str
            Expression that defines the view to be created

        viewname : str, optional
            Name to be given to the view at its creation. If not given, a 
            random name will be generated automatically 

        Returns
        -------
        str
            View name.

        Examples
        --------
        TODO
        """
        if not isinstance(expression, six.string_types):
            raise TypeError("expression argument expected to be of string type")

        # Check the viewname
        if viewname is not None:
            viewname = smartwire_pyida.utils.check_viewname(viewname, self._upper_cased)
        else:
            viewname = self._get_valid_viewname()

        self._prepare_and_execute("CREATE VIEW %s AS %s" % (smartwire_pyida.utils.quote_identifier(viewname), expression))
    
        # Save new view in cache
        if hasattr(self, "cache_show_tables"):
            record = (self.current_schema, viewname, self.current_schema, 'V')
            self.cache_show_tables.loc[len(self.cache_show_tables)] = np.array(record)
    
        return viewname

    def _insert_into_database(self, dataframe, schema, tablename, silent=True):
        """
        Populate an existing table with data from a dataframe.

        Parameters
        ----------
        dataframe: DataFrame
            Data to be inserted into an existing table, contained in a Pandas 
            DataFrame. It is assumed that the structure matches.
        schema: str
            Schema of the table in which the data is inserted.
        tablename: str
            Name of the table in which the data is inserted.
        silent : bool, default: True
            If True, the INSERT statement is not printed. Avoids flooding the 
            console.

        """
        # TODO : Handle more datatypes
        if schema is None or schema.strip() == '':
            schema = self.current_schema
        tablename = smartwire_pyida.utils.check_tablename(tablename, self._upper_cased)
        # Smart Associates: names from the DataFrame, quoted with
        # utils.quote_names (see _create_table).
        column_string = smartwire_pyida.utils.quote_names([str(x).strip() for x in dataframe.columns])
        row_string = ''

        # Save in a list columns that are booleans
        # Smart Associates: the same rule that chose SMALLINT in _create_table.
        boolean_flaglist = [_column_datatype(dataframe[column]) == "SMALLINT"
                            for column in dataframe.columns]

        if self._is_netezza_system():
            sepstr1 = 'SELECT '
            sepstr2 = ' UNION ALL SELECT '
            sepstr3 = ' '
        else:
            sepstr1 = 'VALUES ('
            sepstr2 = '), ('
            sepstr3 = ') '

        row_separator = sepstr1
        for rows in dataframe.values:
            # Smart Associates: each value becomes a literal in one place,
            # smartwire_pyida.utils.sql_literal. Upstream replaced each backslash with an
            # apostrophe (C:\temp was stored as C:'temp) and put every value
            # that was not a str, bool or datetime into the SQL unquoted, so
            # the str() of such a value ran as SQL.
            value_string = ','.join(smartwire_pyida.utils.sql_literal(value, boolean_flaglist[colindex])
                                    for colindex, value in enumerate(rows))
            row_string += (row_separator + " %s ") % value_string
            row_separator = sepstr2
        row_string = row_string +  sepstr3
        if row_string[-2:] == '),':
            row_string = row_string[:-2]
        if row_string[0] == '(':
            row_string = row_string[1:]
        query = ("INSERT INTO %s.%s (%s) (%s)" % (smartwire_pyida.utils.quote_identifier(schema), smartwire_pyida.utils.quote_identifier(tablename),
                                                 column_string, row_string))

        # print(query)
        # TODO: Good idea : create a savepoint before creating the table
        # Rollback in to savepoint in case of failure
        self._prepare_and_execute(query, autocommit=False, silent=silent)

        for idadf in self._idadfs:
            if idadf._name == tablename:
                idadf._reset_attributes(["shape", "index"])

    def _prepare_and_execute(self, query, autocommit=True, silent=False):
        """
        Prepare and execute a query by using the cursor of an idaobject.

        Parameters
        ----------
        idaobject: IdaDataBase or IdaDataFrame
        query: str
            Query to be executed.
        autocommit: bool, default: True
            If True, the autocommit function is available.
        silent: bool, default: False
            If True, the SQL statement is not printed.
        """
        # Smart Associates (#159): check the SQL text and the transaction
        # state before the probe, which sends "select 1".
        sql._check_sql_statement(query)
        sql._refuse_if_aborted(self)
        self._check_connection()
        return sql._prepare_and_execute(self, query, autocommit, silent)

    def _check_procedure(self, proc_name, alg_name=None):
        """
        Check if a procedure is available in the database.

        Parameters
        ----------
        proc_name : str
            Name of the procedure to be checked as defined in the underlying
            database management system.
        alg_name : str
            Name of the algorithm, human readable.

        Returns
        -------
        bool

        Examples
        --------
        >>> idadb._check_procedure('KMEANS')
        True
        >>> idadb._check_procedure('NOT_EXISTING')
        IdaDatabaseError: Function 'NOT_EXISTING' is not available.
        """

        if alg_name is None:
            alg_name = proc_name
        if self._is_netezza_system():
            query = ("SELECT COUNT(*) FROM NZA.._V_PROCEDURE WHERE UPPER(PROCEDURE)=%s") % smartwire_pyida.utils.quote_string(proc_name)
        else:
            query = ("SELECT COUNT(*) FROM SYSCAT.ROUTINES WHERE ROUTINENAME=%s" +
                     " AND ROUTINEMODULENAME = 'IDAX'") % smartwire_pyida.utils.quote_string(proc_name)
        flag = self.ida_scalar_query(query)

        if int(flag) == False:
            raise IdaDataBaseError("Function '%s' is not available." % alg_name)
        else:
            return True

    def _list_parameter(self, key, values):
        """
        Return the text of a list parameter of a stored procedure: the values
        in one string, separated by ";" (INZA and Db2 IDAX both name the
        entries of incolumn and quantiles that way, e.g. incolumn=A;B). Upstream
        wrote " ".join(str(values)), the characters of the repr of the list.
        A value that holds the separator, a comma (it ends the parameter) or
        a double quote cannot be written, so it raises ValueError.
        """
        if not values:
            raise ValueError("Parameter %s: an empty list has no value" % key)
        separator = ";"
        items = [smartwire_pyida.utils.inza_list_item(key, value, separator) for value in values]
        return separator.join(items)

    def _scalar_parameter(self, key, value):
        """
        GH #60: check a scalar string parameter of a stored procedure. INZA
        splits the parameter string at each comma, also inside double quotes,
        so a comma in a table name, a model name or a column name in
        incolumn would add or override a parameter (for example outtable).
        A value written as key="value" also must not hold a double quote.
        Table names and incolumn keep their identifier double quotes.
        Raises ValueError; nothing is sent.
        """
        raw = key in ("intable", 'model', 'outtable', 'incolumn', 'nametable',
                      'colPropertiesTable') or " " in value
        smartwire_pyida.utils.inza_value(key, value, quoted=not raw)

    def _call_stored_procedure(self, sp_name, **kwargs):
        """
        Call a specific IDAX/INZA stored procedure and return its result.

        Parameters
        ----------
        sp_name : str
            Name of the stored procedure.
        **kwargs : ...
            Additional parameters, specific to the called stored procedure.
        """
        tmp = []
        views = []
        if self._is_netezza_system():
            sp_schema = 'NZA.'
        else:
            sp_schema = 'IDAX'

        for key, value in six.iteritems(kwargs):
            if value is None:
                continue  # Go to next iteration
            if isinstance(value, six.string_types):
                self._scalar_parameter(key, value)
            if isinstance(value, smartwire_pyida.frame.IdaDataFrame):
                tmp_view_name = self._create_view(value)
                tmp.append("%s=%s" % (key, tmp_view_name))
                views.append(tmp_view_name)
            elif isinstance(value, six.string_types) and all([x != " " for x in value]):
                if key in ("intable", 'model', 'outtable', 'incolumn', 'nametable', 'colPropertiesTable'):
                    tmp.append("%s=%s"% (key, value))  # no " in the case it is a table name
                else:
                    tmp.append("%s=\"%s\"" % (key, value))  # lint: not-an-identifier (INZA parameter, quoted by quote_string below)
            elif isinstance(value, list):
                tmp.append("%s=\"%s\"" % (key, self._list_parameter(key, value)))  # lint: not-an-identifier
            else:
                # GH #70: a non-string scalar is written with str(); check it too.
                tmp.append("%s=%s" % (key, smartwire_pyida.utils.inza_value(key, value)))
        try:
            # Smart Associates: the parameter string is one SQL literal, so a
            # quote in a name or a value (legal in a Netezza identifier)
            # cannot end it early.
            call = "CALL %s.%s(%s)" % (sp_schema, sp_name, smartwire_pyida.utils.quote_string(",".join(tmp)))
            result = self._prepare_and_execute(call)
        except:
            if self._is_netezza_system():
                error_msg = "Error"
            else:
                error_msg = self.ida_scalar_query("values idax.last_message")
            raise IdaDataBaseError(error_msg)
        finally:
            for view in views:
                self.drop_view(view)

        return result

    def _autocommit(self):
        """
        Commit changes made to the database in the connection automatically.
        If this connection is in autocommit mode, then commit. In
        manual-commit mode, do nothing: the caller commits or rolls back.

        Notes
        -----
        In the case of a commit operation, all changes that are made in the
        Database after the last commit, including those in the children
        IdaDataFrames, will be commited.

        If the environment variable 'VERBOSE' is not set to 'True', the
        autocommit operations will not be notified in the console to the user.
        """
        # Smart Associates (#232): the mode of THIS connection decides. The
        # process-wide AUTOCOMMIT variable made the last IdaDataBase opened
        # decide for all of them: a manual connection was committed against
        # its caller's wish, or an autocommit one was not committed.
        if not self._manual_commit():
            # #139: nothing to commit on a JDBC connection in auto-commit
            # mode; IBM nzjdbc3.jar raises on commit() there.
            if not self._jdbc_autocommit_on():
                self._con.commit()
            if os.getenv('VERBOSE') == 'True':
                print("<< AUTOCOMMIT >>")

    def _check_connection(self):
        """
        Check if the connection still exists by trying to open a cursor.
        """
        if self._con_type == "odbc":
            try:
                self._con.cursor()
            except Exception as e:
                # Smart Associates: args, not value (see rename).
                raise IdaDataBaseError(e.args[-1] if e.args else str(e))
        elif self._con_type == "nzpy":
            try:
                self._con.cursor().execute("select 1")
            except Exception as e:
                # Smart Associates (#159): smartwire-python (#146) raises
                # TransactionAbortedError (25P02) for every statement in a
                # failed transaction. The session is alive: a reconnect would
                # hide the failed transaction and leak the old session.
                if _is_aborted_transaction_error(e):
                    return
                raise IdaDataBaseError(e)
        elif self._con_type == "jdbc":
            # This avoids infinite recursions on Netezza due to reconnect calls in
            # sql.ida_query, sql.ida_scalar_query and sql._prepare_and_execute
            if self._con._closed:
                raise IdaDataBaseError("The connection is closed")
            try:
                # Avoid infinite recursion
                if self._is_netezza_system():
                    # On Netezza no result sets are returned after the first database error
                    # (#159: with IBM nzjdbc3.jar in manual-commit mode, live,
                    # the probe gets an empty result and passes; pyida refuses
                    # the statements of a failed transaction itself.)
                    if read_sql("SELECT OBJID FROM _V_TABLE LIMIT 1", self._con) is None:
                        raise IdaDataBaseError("The connection is closed")
                else:
                    read_sql("SELECT TABLEID FROM SYSCAT.TABLES LIMIT 1", self._con)
            except Exception as e:
                raise IdaDataBaseError("The connection is closed")

    # Smart Associates (#139): one JDBC connect for __init__ and reconnect().
    _JDBC_DRIVER_CLASSES = (
        ('jdbc:smartwire:', 'biz.smartassociates.smartwire.jdbc.SmartWireDriver'),
        ('jdbc:netezza:', 'org.netezza.Driver'),
        ('jdbc:db2:', 'com.ibm.db2.jcc.DB2Driver'),
    )

    def _connect_jdbc(self):
        """Open the JDBC connection for self._connection_string."""
        import jaydebeapi
        url = self._connection_string
        for prefix, driver_class in self._JDBC_DRIVER_CLASSES:
            if url.startswith(prefix):
                return jaydebeapi.connect(driver_class, url,
                                          getattr(self, '_jdbc_driver_args', None))
        raise IdaDataBaseError("No JDBC driver class for the URL prefix of %r" % url.split('//')[0])

    def _connect_odbc(self):
        """
        Open an ODBC connection with the autocommit setting given to
        __init__ and UTF-8 text in both directions.
        """
        # Smart Associates: one place for __init__ and reconnect(). Upstream
        # reconnected with neither the autocommit setting nor the UTF-8 setup.
        try:
            import pyodbc
        except ImportError:
            raise ImportError("An ODBC connection needs pyodbc, which is the "
                              "'odbc' extra of this package: pip install "
                              "'smartwire-pyida[odbc]'. A connection with a dict uses "
                              "smartwire-python and needs no ODBC driver.")
        con = pyodbc.connect(self._connection_string,
                             autocommit=self._autocommit_setting)
        con.setdecoding(pyodbc.SQL_CHAR, encoding='utf-8')
        con.setdecoding(pyodbc.SQL_WCHAR, encoding='utf-8')
        con.setencoding(encoding='utf-8')
        return con

    def _retrieve_cache(self, cache):
        """
        Helper function that retrieve cache if available.
        Cache are just string type values stored in private attributes.
        """
        if not isinstance(cache, six.string_types):
            raise TypeError("cache is not of string type")

        self._check_connection()

        if hasattr(self, cache):
            return getattr(self,cache)
        else:
            return None

    def _reset_attributes(self, attributes):
        """
        Helper function that delete attributes given as parameter if they
        exists in self. This is used to refresh lazy attributes and caches.
        """
        smartwire_pyida.utils._reset_attributes(self, attributes)


    def _is_netezza_system(self):
         """
         Checks if the underlying database system is Netezza.
         """
         return self._database_system == 'netezza'

    def to_def_case(self, text):
        """
        Converts the given object to the default case on this database.
        The object can be a string or list of strings.
        """
        if isinstance(text, str):
            return text.upper() if self._upper_cased else text.lower()
        elif isinstance(text, list):
            return [x.upper() if self._upper_cased else x.lower() for x in text]
        else:
            return text


# Smart Associates: the column type of a new table, from the pandas dtype.
# Upstream compared dtypes by identity (`in [object, bool]`,
# `== np.dtype('datetime64[ns]')`, a list of four integer types). pandas 3
# gives text the dtype `str` and may give dates `datetime64[us]`, so both fell
# through to DOUBLE and the upload failed ("Bad float8 input format"). The
# pandas.api.types predicates hold for every pandas version and also cover
# int16, unsigned, nullable and categorical columns. The mapping itself is
# upstream's: 0/1 and True/False -> SMALLINT, dates and text -> VARCHAR(255),
# integers -> INT or BIGINT, other numbers -> DOUBLE.
def _column_datatype(series):
    """
    Return the Netezza column type for a pandas Series.
    """
    dtype = series.dtype
    if pd.api.types.is_bool_dtype(dtype):
        return "SMALLINT"
    if pd.api.types.is_datetime64_any_dtype(dtype):
        # TODO (upstream): dates as TIMESTAMP in the database
        return "VARCHAR(255)"
    if pd.api.types.is_integer_dtype(dtype):
        if series.notna().any():
            # Both ends: upstream checked only abs(max), so a large negative
            # minimum chose INT and overflowed on insert. The margin of half
            # the INT range is upstream's ("might get bigger" by append).
            largest = max(abs(int(series.min())), abs(int(series.max())))
        else:
            largest = 0
        return "INT" if largest < 2147483647/2 else "BIGINT"
    if pd.api.types.is_numeric_dtype(dtype):
        return "DOUBLE"
    values = series.dropna().unique()
    if len(values) and set(values).issubset([True, False, 0, 1]):
        return "SMALLINT"
    return "VARCHAR(255)"


def _is_aborted_transaction_error(e):
    """Smart Associates (#159): True for the error of a statement in a failed
    transaction (smartwire.TransactionAbortedError, SQLSTATE 25P02)."""
    try:
        import smartwire
        cls = getattr(smartwire, 'TransactionAbortedError', None)
    except ImportError:
        cls = None
    if cls is not None and isinstance(e, cls):
        return True
    return '25P02' in str(e)
