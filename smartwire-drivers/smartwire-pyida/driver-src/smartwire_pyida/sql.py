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

""" Utility functions """
import decimal
import logging
import numpy as np
import os

import pandas as pd
from pandas.io.sql import read_sql

_log = logging.getLogger(__name__)


def _has_sql_statement(query):
    """
    Smart Associates (#159): True if the text has more than white space,
    ';' and comments. The scan follows the NPS lexer (checked live on 7.2
    and 11.2): a '--' comment ends at LF or CR; '/* ... */' comments nest.
    An unterminated '/*' comment counts as a statement, so that the server
    gives its own error ("Unterminated /* comment"). The scan stops at the
    first other character, so a '--' in a string literal after it does not
    matter.
    """
    i, n = 0, len(query)
    while i < n:
        c = query[i]
        if c.isspace() or c == ';':
            i += 1
        elif query.startswith('--', i):
            i += 2
            while i < n and query[i] not in '\n\r':
                i += 1
        elif query.startswith('/*', i):
            depth, i = 1, i + 2
            while i < n and depth:
                if query.startswith('/*', i):
                    depth, i = depth + 1, i + 2
                elif query.startswith('*/', i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
            if depth:
                return True
        else:
            return True
    return False


def _check_sql_statement(query):
    """
    Smart Associates (#159): refuse SQL with no statement before it reaches
    the server. NPS answers such text with no result description: upstream
    then raised "TypeError: 'NoneType' object is not subscriptable" (empty
    text) or returned None (comment-only text), and neither told the caller
    that the SQL was empty.
    """
    if not isinstance(query, str):
        raise TypeError("The SQL query must be a str, not %s." % type(query).__name__)
    if not _has_sql_statement(query):
        raise ValueError("no SQL statement: the query is empty, blank or "
                         "contains only comments: %r" % query[:80])


_ABORTED_TEXT = ("the transaction is aborted because an earlier statement "
                 "failed; call rollback(). The statement was not sent.")


def _refuse_if_aborted(idadb):
    """
    Smart Associates (#159): in manual-commit mode, after a failed statement
    NPS ignores every later statement of the transaction (tag *ABORT
    STATE*), and COMMIT rolls back. IBM nzjdbc3.jar and smartwire-python
    before #146 report no error for them: a SELECT read as an empty result
    and commit() as a success (live). So pyida refuses them until
    rollback().
    """
    if getattr(idadb, '_tx_failed', False):
        from smartwire_pyida.exceptions import IdaDataBaseError
        raise IdaDataBaseError(_ABORTED_TEXT)


def _execute(idadb, cursor, query):
    """Send one statement; in manual-commit mode, a failure marks the
    transaction as failed (#159)."""
    _refuse_if_aborted(idadb)
    try:
        cursor.execute(query)
    except Exception:
        if idadb._manual_commit():
            idadb._tx_failed = True
        raise


def _reconnect_after_error(idadb):
    """
    Reopen the session of a Netezza system after a failed statement, as
    upstream did, but only in autocommit mode.

    Smart Associates (#159): in manual-commit mode (autocommit=False) the
    failed statement can leave an open transaction. A new session would
    lose that transaction in silence, and a later commit() would read as a
    success with nothing in it. So the session stays: the caller gets the
    original error and must call rollback() (or reconnect() for a broken
    connection).
    """
    if not idadb._is_netezza_system():
        return
    if idadb._manual_commit():
        _log.warning("smartwire_pyida: a statement failed in manual-commit "
                     "mode; the session is kept, so that the open transaction "
                     "is not lost in silence. Call rollback() before the next "
                     "statement, or reconnect() if the connection is broken.")
        return
    idadb.reconnect()


def _prepare_query(query_string, silent = False):
    """
    Return a formatted query string and print query if verbose mode activated

    Parameters
    ----------
    query_string : str
        String to be printed
    silent : bool, default: False
        If True, the query will not be printed at all

    Returns
    -------
    querystring : str
    """
    if silent is False:
        if os.getenv('VERBOSE') == 'True':
            print("> " + query_string)
    return query_string

def _read_last_result_set(cursor, first_row_only=False):
    """
    Smart Associates (#173): read every result set of the last execute()
    and return (description, rows) of the LAST set that has a description,
    or (None, None) if no set has one.

    smartwire-python with #154 gives one result set per statement (PEP 249).
    Upstream read only the current (first) set: "SET ...; SELECT ..." gave
    None, and "SELECT 1; SELECT 2" gave the first SELECT. A driver without
    nextset() (smartwire-python before #154, jaydebeapi) has one set.
    With first_row_only, only the first row of each set is read; nextset()
    discards the rest.
    """
    last = (None, None)
    while True:
        if cursor.description is not None:
            if first_row_only:
                row = cursor.fetchone()
                rows = [] if row is None else [row]
            else:
                rows = list(cursor.fetchall())
            last = (list(cursor.description), rows)
        nextset = getattr(cursor, 'nextset', None)
        if nextset is None or not nextset():
            return last


def _prepare_and_execute(idaobject, query, autocommit = True, silent = False):
    """
    See IdaDataBase._prepare_and_execute
    """
    _check_sql_statement(query)
    # Open a cursor
    cursor = idaobject._con.cursor()

    try:
        query = _prepare_query(query, silent)
        #print(query)
        _execute(idaobject, cursor, query)
        if autocommit is True:
            idaobject._autocommit()
    except:
        _reconnect_after_error(idaobject)
        raise
    else:
        return True
    finally:
        cursor.close()

def ida_query(idadb, query, silent=False, first_row_only=False, autocommit = False):
    """
    See IdaDataBase.ida_query
    
    Notes
    -----
    This method calls as appropriate either 
    _ida_query_ODBC(), or 
    _ida_query_JDBC()
    """
    _check_sql_statement(query)
    if idadb._con_type == 'odbc':
        return _ida_query_ODBC_new(idadb, query, silent, first_row_only, autocommit)
    elif idadb._con_type == 'nzpy':
        return _ida_query_NZPY(idadb, query, silent, first_row_only, autocommit)
    else:
        return _ida_query_JDBC(idadb, query, silent, first_row_only, autocommit)

def _ida_query_ODBC_new(idadb, query, silent, first_row_only, autocommit):
    """
       For ODBC connections no further work needs to be done regarding
       CLOB retrieval because it's fixed with a configuration keyword at
       connection creation point. See IdaDataBase.__init__
       """

    if (query.strip()[:6].upper() == "SELECT") & first_row_only is True:
            query = "select * from (" + query + ") as T LIMIT 1"

    query = _prepare_query(query, silent)

    # Smart Associates (#259): this path reads through pandas read_sql, not
    # through _execute(), so it applies the #159 refusal here itself.
    _refuse_if_aborted(idadb)
    try:
        result = read_sql(query, idadb._con)
        if first_row_only is True:
            if result.shape[0] > 0:
                tuple_as_list = list(result.values[0])
                for index, element in enumerate(tuple_as_list):
                    if element is None:
                        tuple_as_list[index] = np.nan
                    if isinstance(element, decimal.Decimal):
                        tuple_as_list[index] = int(element)
                result = tuple(tuple_as_list)
            else:
                #first_row_only is True but the query retuned nothing
                result = tuple()
        else:
            if result.shape[1] == 1:
                #convert to Series if only one column
                # Note: This may solve problem in case the interface does not
                # get properly the column names. This is just a suggestion.
                # Uncomment it if you feel you need it, but so far it worked well without
                # result.columns = [column[0] for column in cursor.description]
                result = result[result.columns[0]]

        return result
    except Exception as e:

        str_to_check = "\'NoneType\' object is not iterable"

        if str(e) == str_to_check:
            # query is not a select-statement, but its execution succeeded
            if autocommit is True:
                # Smart Associates (#259): upstream called idadb.commit()
                # here in every mode, so it committed a manual connection
                # (autocommit=False) against its caller's wish. The #232
                # rule applies: commit only an autocommit connection.
                idadb._autocommit()
            return None
        # Smart Associates (#259, #159): the statement failed. In
        # manual-commit mode NPS aborts the open transaction, and pandas 2
        # also rolls the connection back itself. So the earlier statements
        # of the transaction are gone: mark it as failed, as _execute()
        # does, so that a later commit() raises instead of reading as a
        # success.
        if idadb._manual_commit():
            idadb._tx_failed = True
        raise


def _ida_query_ODBC(idadb, query, silent, first_row_only, autocommit):
    """
    For ODBC connections no further work needs to be done regarding
    CLOB retrieval because it's fixed with a configuration keyword at
    connection creation point. See IdaDataBase.__init__
    """
    cursor = idadb._con.cursor()
    try:
        query = _prepare_query(query, silent)
        _execute(idadb, cursor, query)

        if autocommit is True:
            idadb._autocommit()            
        # Smart Associates (#159): a statement with no result set has no
        # description. Upstream took any fetchone() error for "no result
        # set" and returned None, so a failed fetch read as success.
        if cursor.description is None:
            return None #non-SELECT query, didn't return anything
        firstRow = cursor.fetchone()
        #query with SELECT statement, mind that resultset might be empty
        if first_row_only is True:
            if firstRow is not None:
                #this following processing was proposed by Edouard
                tuple_as_list = list(tuple(firstRow))
                for index, element in enumerate(tuple_as_list):
                    if element is None:
                        tuple_as_list[index] = np.nan
                    if isinstance(element, decimal.Decimal):
                        tuple_as_list[index] = int(element)
                result = tuple(tuple_as_list)
            else:
                #first_row_only is True but the query retuned nothing
                return tuple()
        else:
            result = read_sql(query, idadb._con) 
            #convert to Series if only one column   
            
            # Note: This may solve problem in case the interface does not
            # get properly the column names. This is just a suggestion. 
            # Uncomment it if you feel you need it, but so far it worked well without
            # result.columns = [column[0] for column in cursor.description]
            
            if len(result.columns) == 1:
                result = result[result.columns[0]]                        
        return result
    except:
        raise
    finally:
        cursor.close()

def _ida_query_NZPY(idadb, query, silent, first_row_only, autocommit):
    """
    """
    cursor = idadb._con.cursor()
    try:
        query = _prepare_query(query, silent)
        _execute(idadb, cursor, query)

        if autocommit is True:
            idadb._autocommit()
        # Smart Associates (#173): the last result set with a description.
        description, rows = _read_last_result_set(cursor, first_row_only)
        if description is None:
            return None #non-SELECT query, didn't return anything
        #query with SELECT statement, mind that resultset might be empty
        if first_row_only is True:
            if rows:
                #this following processing was proposed by Edouard
                tuple_as_list = list(tuple(rows[0]))
                for index, element in enumerate(tuple_as_list):
                    if element is None:
                        tuple_as_list[index] = np.nan
                    if isinstance(element, decimal.Decimal):
                        tuple_as_list[index] = int(element)
                result = tuple(tuple_as_list)
            else:
                #first_row_only is True but the query retuned nothing
                return tuple()
        else:
            colnames=[]
            if type(description[0][0]) == bytes:
                colnames = [column[0].decode() for column in description]
            else:
                colnames = [column[0] for column in description]
            result = pd.DataFrame(rows, columns= colnames)
            #convert to Series if only one column
            if len(result.columns) == 1:
                result = result[result.columns[0]]
        return result
    except:
        raise
    finally:
        cursor.close()

def _ida_query_JDBC(idadb, query, silent, first_row_only, autocommit):
    """
    For JDBC connections, the CLOBs are retrieved as handles from which
    strings need to be manually extracted. 

    The retrieval is done row by row due to progressiveStreaming feature of 
    Db2 Warehouse which closes a CLOB handle as soon as the cursor moves to
    the next row.
    
    Efforts to disable the progressiveStreaming feature where done but had
    no success. See IdaDataBase.__init__
    Were it possible to disable the feature, no separate method for ida_query 
    for JDBC would be needed, as the CLOB would be retrieved as actual strings
    instead of handles.
    
    If there are no CLOB columns, Pandas' read_sql method is used
    """
    cursor = idadb._con.cursor()
    try:
        query = _prepare_query(query, silent)
        _execute(idadb, cursor, query)
        if autocommit is True:
            idadb._autocommit()
        # Smart Associates (#159): a statement with no result set has no
        # description. Upstream took any fetchone() error for "no result
        # set" and returned None, so a failed fetch read as success.
        if cursor.description is None:
            return None #non-SELECT query, didn't return anything
        firstRow = cursor.fetchone()
        #query with SELECT statement, mind that resultset might be empty
        colNumbersWithCLOBs = []
        if firstRow is not None:
           #identify CLOB columns               
           for index, col in enumerate(firstRow):
               if hasattr(col, "getSubString") and hasattr(col, "length"):
                   colNumbersWithCLOBs.append(index)
           
           firstRow = list(firstRow)
           #replace CLOB's (if any) in the first row
           if colNumbersWithCLOBs:
               for colNum in colNumbersWithCLOBs:
                   firstRow[colNum] = firstRow[colNum].getSubString(1, firstRow[colNum].length())
        if first_row_only is True:
            if firstRow is None:
                return tuple()
            else:
                #this following processing was proposed by Edouard
                for index, element in enumerate(firstRow):
                    if element is None:
                        firstRow[index] = np.nan
                    if isinstance(element, decimal.Decimal):
                        firstRow[index] = int(element)
                result = tuple(firstRow)
        else:
            #first_row_only is False
            #get the column names for the DataFrame
            colNames = [column[0] for column in cursor.description]
            data = [firstRow]
            if firstRow is None:
                # return an empty data frame
                result = pd.DataFrame(columns=colNames)
            elif colNumbersWithCLOBs:
                #use the already retrieved row and retrieve the remaining
                data = []
                row = firstRow
                while row is not None:
                    data.append(row)
                    row = cursor.fetchone() #this returns a tuple
                    if row is not None:
                        row = list(row)
                        for colNum in colNumbersWithCLOBs:
                            try:
                                # Check needed because some DB2GSE functions
                                # return Null, which is then interpreted as
                                # None, which doesn't have getSubString method
                                row[colNum] = row[colNum].getSubString(
                                                    1, row[colNum].length())
                            except:
                                pass
                result = pd.DataFrame(data, columns = colNames)
            else:
                # fetch the remaining rows
                data.extend(cursor.fetchall())
                result = pd.DataFrame(data, columns= colNames)

            #convert to Series if only one column
            if len(result.columns) == 1:
                result = result[result.columns[0]]
        return result                       
        
    except:
        _reconnect_after_error(idadb)
        raise
    finally:
        cursor.close()
            
def ida_scalar_query(idadb, query, silent = False, autocommit = False):
    """
    See IdaDataBase.ida_scalar_query
    """
    _check_sql_statement(query)
    # Open a cursor
    cursor = idadb._con.cursor()

    try:
        query = _prepare_query(query, silent)
        _execute(idadb, cursor, query)
        
        if autocommit is True:
            idadb._autocommit()
            
        # Smart Associates (#173): the first value of the last result set
        # with a description.
        description, rows = _read_last_result_set(cursor, first_row_only=True)
        if description is None:
            from smartwire_pyida.exceptions import IdaDataBaseError
            raise IdaDataBaseError("ida_scalar_query: the SQL returned no result set")
        if not rows:
            from smartwire_pyida.exceptions import IdaDataBaseError
            raise IdaDataBaseError("ida_scalar_query: the SQL returned no row")
        result = rows[0][0]
        if result is None:
            result = np.nan
    except:
        _reconnect_after_error(idadb)
        raise
    finally:
        cursor.close()
    return result
