#!/usr/bin/env python
# -*- coding: utf-8 -*-
# Modified by Smart Associates Limited, 2026: the package is smartwire_pyida
# (upstream: nzpyida). Also: the single-column results of
# quantile, mad, count, count_distinct, std, var, mean, ida_sum and median are
# read by position (.iloc[0]), which pandas 3 needs; mad measures the
# deviation from the mean, not from its absolute value; the parameters of
# train_test_split are one SQL literal (smartwire_pyida.utils.quote_string).
# -----------------------------------------------------------------------------
# Copyright (c) 2015-2023, IBM Corp.
# All rights reserved.
#
# Distributed under the terms of the BSD Simplified License.
#
# The full license is in the LICENSE file, distributed with this software.
# -----------------------------------------------------------------------------
from collections import OrderedDict
import itertools
import math
import warnings
from numbers import Number

import pandas as pd
import numpy as np
import six

import smartwire_pyida
from smartwire_pyida.utils import chunklist, quote_identifier, quote_names

"""
Statistics module for IdaDataFrames
"""


def _as_row(value):
    """
    Smart Associates (#436): one list value for each column. One column gives
    a scalar, and a string is a scalar, not a sequence of characters.
    """
    if isinstance(value, six.string_types) or not hasattr(value, "__iter__"):
        return [value]
    return list(value)


def _numeric_stats(idadf, stat, columns):
    """
    Compute various stats from one or several numerical columns of an IdaDataFrame.

    Parameters
    ----------
    idadf : IdaDataFrame
        Data source.
    stat : str
        Name of the statistic to be computed.
    columns : str or list of str
        Name of the columns that belong to the IdaDataFrame.

    Returns
    -------
    Tuple or float64
        One value for each column. For a one column input a float64 value is returned except for median

    Notes
    -----
    Currently, the following functions are supported: count, mean, median, std,
    var, min, max, sum. Should return a tuple. Only available for numerical
    columns.
    """
    # Calculate count, mean, median, std, var, min, max
    if isinstance(columns, six.string_types):
        columns = [columns]

    if isinstance(stat, six.string_types):
        if stat == "count":
            select_string = ', '.join('COUNT(%s)' % quote_identifier(c) for c in columns)
        elif stat == "mean":
            select_string = ', '.join('AVG(CAST(%s AS FLOAT))' % quote_identifier(c)
                                      for c in columns)
        elif stat == "median":
            return _get_percentiles(idadf, 0.5, columns).values[0]
        elif stat == "std":
            tuple_count = _numeric_stats(idadf, 'count', columns)
            # in case of only one column, ensure tuple_count is iterable
            if len(columns) == 1:
                tuple_count = [tuple_count]
            count_dict = dict((x, y) for x, y in zip(columns, tuple_count))
            agg_list = []
            for column in columns:
                if idadf._idadb._is_netezza_system():
                    # workaround for error on Netezza related to "/"
                    # ERROR:  Function 'QRT(INT4)' does not exist
                    # sqrt_term = "SQRT(%s) * POW(SQRT(%s), -1)" %(count_dict[column], count_dict[column]-1)
                    sqrt_term = 1
                else:
                    sqrt_term = "SQRT(%s)/SQRT(%s)" % (count_dict[column], count_dict[column] - 1)
                # agg_list.append("STDDEV(\"%s\")*(SQRT(%s)/SQRT(%s))"
                agg_list.append("STDDEV(%s)*( %s )" % (quote_identifier(column), sqrt_term))
            select_string = ', '.join(agg_list)
        elif stat == "var":
            tuple_count = _numeric_stats(idadf, 'count', columns)
            if len(columns) == 1:
                tuple_count = [tuple_count]
            count_dict = dict((x, int(y)) for x, y in zip(columns, tuple_count))
            agg_list = []
            for column in columns:
                if idadf._idadb._is_netezza_system():
                    # workaround for error on Netezza related to "/"
                    # ERROR:  Unable to identify an operator '//' ..
                    # div_term = "%s.0 * POW(%s.0, -1)" %(count_dict[column], count_dict[column]-1)
                    div_term = 1
                else:
                    div_term = "%s.0/%s.0" % (count_dict[column], count_dict[column] - 1)
                agg_list.append("VARIANCE(%s)*(%s)" % (quote_identifier(column), div_term))
            select_string = ', '.join(agg_list)
        elif stat == "min":
            select_string = ', '.join('MIN(%s)' % quote_identifier(c) for c in columns)
        elif stat == "max":
            select_string = ', '.join('MAX(%s)' % quote_identifier(c) for c in columns)
        elif stat == "sum":
            select_string = ', '.join('SUM(%s)' % quote_identifier(c) for c in columns)

        name = idadf.internal_state.current_state

        return idadf.ida_query("SELECT %s FROM %s" % (select_string, name)).values[0]


def _get_percentiles(idadf, percentiles, columns):
    """
    Return percentiles over all entries of a column or list of columns in the
    IdaDataFrame.

    Parameters
    ----------
    idadf : IdaDataFrame
    percentiles: Float or list of floats.
        All values in percentiles must be > 0  and < 1
    columns: String or list of string
        Name of columns belonging to the IdaDataFrame.

    Returns
    -------
        DataFrame
    """

    if isinstance(columns, six.string_types):
        columns = [columns]
    if isinstance(percentiles, Number):
        percentiles = [percentiles]

    name = idadf.internal_state.current_state

    # Get na values for each columns
    tuple_na = _get_number_of_nas(idadf, columns)
    nrow = idadf.shape[0]
    data = pd.DataFrame()
    for index_col, column in enumerate(columns):
        nb_not_missing = nrow - tuple_na[index_col]
        indexes = [float(x) * float(nb_not_missing - 1) + 1 for x in percentiles]
        low = [math.floor(x) for x in indexes]
        high = [math.ceil(x) for x in indexes]
        # Smart Associates (#436): a row number can serve two percentiles on a
        # small table, so the rows are looked up by number. Upstream paired
        # the rows by position in a list of unique numbers and raised
        # IndexError when two percentile windows shared a row.
        wanted = sorted(set(low + high))
        indexes_string = ",".join(str(x) for x in wanted)
        qcol = quote_identifier(column)
        if nb_not_missing < 1:
            # No value, no percentile and no query. Say NaN, as pandas does.
            data[column] = [np.nan for _ in percentiles]
            continue
        # ORDER BY rn: without it the appliance may return the rows in any
        # order (NPS 7.2 returned them reversed), and a percentile then reads
        # the wrong value.
        df = idadf.ida_query("(SELECT " + qcol + " AS " + qcol + " FROM (SELECT " +
                             "ROW_NUMBER() OVER(ORDER BY " + qcol + ") as rn, " +
                             qcol + " FROM (SELECT * FROM " + name +
                             " WHERE " + qcol + " IS NOT NULL " +
                             ") AS T1) AS T2 WHERE rn  in(" + indexes_string +
                             ") ORDER BY rn)")

        indexvalues = list(df)
        if len(indexvalues) != len(wanted):
            raise RuntimeError(
                "percentile query for column %s returned %d rows, expected %d"
                % (column, len(indexvalues), len(wanted)))
        by_row = dict(zip(wanted, indexvalues))
        indexfinal = [(float(str(by_row[lo])) + float(str(by_row[hi]))) / 2
                      for lo, hi in zip(low, high)]
        data[column] = indexfinal

    percentile_names = [x for x in percentiles]
    data.index = percentile_names
    return data


def _categorical_stats(idadf, stat, columns):
    # TODO:
    """
    Computes various stats from one or several categorical columns of the IdaDataFrame.
    This is not implemented.

    Parameters
    ----------
    idadf : IdaDataFrame
    stat : str
        Name of the statistic function to be computed.
    columns : str or list of str
        Name of columns belonging to the IdaDataFrame.

    Returns
    -------
        Tuple.
    """
    # Calculates count, unique, top, freq
    raise NotImplementedError("TODO")


def _get_number_of_nas(idadf, columns):
    """
    Return the count of missing values for a list of columns in the IdaDataFrame.

    Parameters
    ----------
    idadf : IdaDataFrame
    columns : str or list
        One column as a string or a list of columns in the idaDataFrame.

    Returns
    -------
        Tuple
    """
    if isinstance(columns, six.string_types):
        columns = [columns]

    name = idadf.internal_state.current_state

    query_list = list()
    for column in columns:
        string = ("(SELECT COUNT(*) AS " + quote_identifier(column) + " FROM " +
                  name + " WHERE " + quote_identifier(column) + " IS NULL) AS " +
                  quote_identifier("T_" + column))
        query_list.append(string)

    query_string = ', '.join(query_list)

    # TODO: Improvement idea : Get nrow (shape) and substract by count("COLUMN")
    return idadf.ida_query("SELECT * FROM " + query_string, first_row_only=True)


def _count_level(idadf, columnlist=None):
    """
    Count distinct levels across a list of columns of an IdaDataFrame grouped
    by themselves.


    Parameters
    ----------
    columnlist : list
        List of column names that exist in the IdaDataFrame. By default, these
        are all columns in IdaDataFrame.

    Returns
    -------
        Tuple

    Notes
    -----
    The function assumes the following:

        * The columns given as parameter exists in the IdaDataframe.
        * The parameter columnlist is an optional list.
        * Columns are referenced by their own name (character string).
    """
    if columnlist is None:
        columnlist = idadf.columns

    name = idadf.internal_state.current_state

    query_list = []
    for column in columnlist:
        # Here cast ?
        qcol = quote_identifier(column)
        query_list.append("(SELECT COUNT(*) AS " + qcol + " FROM (" +
                          "SELECT " + qcol + " FROM " + name +
                          " GROUP BY " + qcol + " ) AS " + quote_identifier("T1_" + column) +
                          ") AS " + quote_identifier("T2_" + column))
        # query_list.append("(SELECT CAST(COUNT(*) AS BIGINT) AS \"" + column +"\" FROM (" +
        #                  "SELECT \"" + column + "\" FROM " + name + " ))")

    query_string = ', '.join(query_list)
    column_string = quote_names(columnlist)
    return idadf.ida_query("SELECT " + column_string + " FROM " + query_string, first_row_only=True)


def _count_level_groupby(idadf, columnlist=None):
    """
    Count distinct levels across a list of columns in the IdaDataFrame grouped
    by themselves. This is used to get the dimension of the resulting cross table.

    Parameters
    ----------
    columnlist : list
        List of column names existing in the IdaDataFrame. By default, these
        are columns of self

    Returns
    -------
        Tuple

    Notes
    -----
    The function assumes the follwing:

        * The columns given as parameter exists in the IdaDataframe.
        * The parameter columnlist is a optional and is a list.
        * Columns are referenced by their own name (character string).
    """
    if columnlist is None:
        columnlist = idadf.columns

    name = idadf.internal_state.current_state

    column_string = quote_names(columnlist)
    query = (("SELECT COUNT(*) FROM (SELECT %s, COUNT(*) as COUNT " +
              "FROM %s GROUP BY %s ORDER BY %s, COUNT ASC) AS T ")
             % (column_string, name, column_string, column_string))
    return idadf.ida_query(query, first_row_only=True)


# TODO: REFACTORING: factors function should maybe return a tuple ?
def _factors_count(idadf, columnlist, valuelist=None):
    """
    Count non-missing values for all columns in a list (valuelist) over the
    IdaDataFrame grouped by a list of columns(columnlist).

    Parameters
    ----------
    columnlist : list
        List of column names that exist in self.
    valuelist : list
        List of column names that exist in self.

     Notes
     -----
     The function assumes the following:

        * The columns given as parameter exists in the IdaDataframe
        * The parameter columnlist is a optional and is a list
        * Columns are referenced by their own name (character string)

    Returns
    -------
        DataFrame
    """
    column_string = quote_names(columnlist)

    name = idadf.internal_state.current_state

    if valuelist is None:
        query = (("SELECT %s, COUNT(*) as COUNT FROM %s GROUP BY %s ORDER BY %s, COUNT ASC")
                 % (column_string, name, column_string, column_string))
    else:
        agg_list = []
        for value in valuelist:
            query = "COUNT(%s) as %s" % (quote_identifier(value), quote_identifier(value))
            agg_list.append(query)

        agg_string = ', '.join(agg_list)
        value_string = quote_names(valuelist)

        query = (("SELECT %s,%s FROM %s GROUP BY %s ORDER BY %s,%s ASC")
                 % (column_string, agg_string, name, column_string, column_string, value_string))

    return idadf.ida_query(query)


def _factors_sum(idadf, columnlist, valuelist):
    """
    Compute the arithmetic sum over for all columns in a list (valuelist)
    over the IdaDataFrame grouped by a list of columns (columnlist).

    Parameters
    ----------
    columnlist : list
        List of column names that exist in self.
    valuelist : list
        List of column names that exist in self.

    Notes
    -----
    The function assumes the following:

        * The columns given as parameter exists in the IdaDataframe
        * The parameter columnlist is a optional and is a list
        * Columns are referenced by their own name (character string)

    Returns
    -------
        DataFrame
    """
    column_string = quote_names(columnlist)

    name = idadf.internal_state.current_state

    agg_list = []
    for value in valuelist:
        query = "SUM(%s) as %s" % (quote_identifier(value), quote_identifier(value))
        agg_list.append(query)

    agg_string = ', '.join(agg_list)
    value_string = quote_names(valuelist)

    query = (("SELECT %s,%s FROM %s GROUP BY %s ORDER BY %s,%s ASC")
             % (column_string, agg_string, name, column_string, column_string, value_string))

    return idadf.ida_query(query)


def _factors_avg(idadf, columnlist, valuelist):
    """
    Compute the arithmetic average for all columns in a list (valuelist) over
    the IdaDataFrame grouped by a list of columns (columnlist).

    Parameters
    ----------
    columnlist : list
        List of column names that exist in self.
    valuelist : list
        List of column names that exist in self.

    Notes
    -----
    The function assumes the following:

        * The columns given as parameter exists in the IdaDataframe
        * The parameter columnlist and valuelist are array-like
        * Columns are referenced by their own name (character string)

    Returns
    -------
        DataFrame
    """
    column_string = quote_names(columnlist)

    name = idadf.internal_state.current_state

    agg_list = []
    for value in valuelist:
        agg = (("CAST(AVG(CAST(%s AS DECIMAL(10,6))) AS DECIMAL(10,6)) %s")
               % (quote_identifier(value), quote_identifier(value)))
        agg_list.append(agg)

    agg_string = ', '.join(agg_list)
    value_string = quote_names(valuelist)

    query = (("SELECT %s,%s FROM %s GROUP BY %s ORDER BY %s,%s ASC")
             % (column_string, agg_string, name, column_string, column_string, value_string))

    return idadf.ida_query(query)


###############################################################################
### Pivot Table
###############################################################################

def pivot_table(idadf, values=None, columns=None, max_entries=1000, sort=None,
                factor_threshold=None, interactive=False, aggfunc='count'):
    """
    See IdaDataFrame.pivot_table
    """

    # TODO : Support index

    if aggfunc.lower() not in ['count', 'sum', 'avg', 'average', 'mean']:
        print("For now only 'count' and 'sum' and 'mean' as aggregation function is supported")
        return

    if (columns is None) & (factor_threshold is None):
        print("Please provide parameter factor_threshold for automatic selection of columns")
        return

    if isinstance(columns, six.string_types):
        columns = [columns]

    if isinstance(values, six.string_types):
        values = [values]

    if (values is None) and (aggfunc.lower() != "count"):
        raise ValueError("Cannot aggregate using another function than count if" +
                         "no value(s) was/were given")

    ####### Identify automatically categorical fields #########
    # Load distinct count for each and evaluate categorical or not
    data = idadf._table_def(factor_threshold)  #
    if columns is None:
        factors = data.loc[data['VALTYPE'] == "CATEGORICAL", ['TYPENAME', 'FACTORS']]
        if len(factors) == 0:
            print("No categorical columns to tabulate")
            return
    else:
        factors = data.loc[columns, ['TYPENAME', 'FACTORS']]

    if sort == "alpha":
        factors.sort_index(inplace=True, ascending=1)
    elif sort == "factor":
        factors.sort(['FACTORS'], inplace=True, ascending=1)

    if columns is None:
        print("Automatic selection of columns :", factors.index.values)
        columns = factors.index.values

    nb_row = _count_level_groupby(idadf, factors.index.values)[0] * len(columns)
    nb_col = len(factors.index.values)

    nb_entries = nb_row * nb_col

    if nb_entries > max_entries:  # Overflow risk
        print("Number of entries :", nb_entries)
        print("Value counts for factors:")
        factor_values = factors[['FACTORS']]
        factor_values.columns = ['']
        print(factor_values.T)
        print("WARNING :Attempt to make a table with more than " +
              str(max_entries) + " elements. Either increase max_entries " +
              "parameter or remove columns with too many levels.")
        return

    print("Output dataframe has dimensions", nb_row, "x", (nb_col + 1))
    if interactive is True:
        display_yes = smartwire_pyida.utils.query_yes_no("Do you want to download it in memory ?")
        if not display_yes:
            return

    categorical_columns = list(factors.index)
    if aggfunc.lower() == 'count':
        dataframe = _factors_count(idadf, categorical_columns, values)  # Download dataframe
    if aggfunc.lower() == 'sum':
        dataframe = _factors_sum(idadf, categorical_columns, values)  # Download dataframe
    if aggfunc.lower() in ['avg', 'average', 'mean']:
        dataframe = _factors_avg(idadf, categorical_columns, values)  # Download dataframe

    if values is not None:
        agg_values = values
    else:
        agg_values = aggfunc.upper()

    if isinstance(agg_values, six.string_types):
        agg_values = [agg_values]
    dataframe.columns = categorical_columns + agg_values  # Name the aggregate column

    # Formatting result
    if len(agg_values) == 1:
        dataframe[None] = agg_values[0]
    else:
        catdataframe = dataframe[categorical_columns]
        dataframe = catdataframe.join(dataframe[agg_values].stack().reset_index(1))
        dataframe['level_1'] = pd.Categorical(dataframe['level_1'], agg_values)
        dataframe = dataframe.rename(columns={'level_1': None})
        dataframe = dataframe.sort([None] + categorical_columns)

    dataframe.set_index([None] + categorical_columns, inplace=True)
    dataframe = dataframe.astype(float)

    result = pd.Series(dataframe[dataframe.columns[0]])
    result.name = None

    return result


###############################################################################
### Descriptive statistics
###############################################################################

def summary(idadf):
    table_name = idadf.internal_state.current_state
    outtable_name = idadf._idadb._get_valid_tablename(prefix="pyida_describe")
    idadf._idadb._call_stored_procedure("SUMMARY1000 ", intable=table_name, outtable=outtable_name)
    result_query = "SELECT * FROM " + outtable_name + " ORDER BY columnname; "
    result_df = idadf.ida_query(result_query)
    idadf._idadb._call_stored_procedure("DROP_SUMMARY1000", intable=outtable_name)
    return result_df


def describe(idadf, percentiles=[0.25, 0.50, 0.75]):
    """
    See IdaDataFrame.describe
    """
    if percentiles is not None:
        if isinstance(percentiles, Number):
            percentiles = [percentiles]
        if True in [(not isinstance(x, Number)) for x in percentiles]:
            raise TypeError("Argument 'percentiles' should be either a number or " +
                            "a list of numbers between 0 and 1")
        elif True in [((x >= 1) | (x <= 0)) for x in percentiles]:
            raise ValueError("Numbers in argument 'percentiles' should be between 0 and 1")

    # Improvement idea : We could use dtypes instead of calculating this everytime
    columns = idadf._get_numerical_columns()
    data = []
    if not columns:
        columns = idadf._get_categorical_columns()
        if not columns:
            raise NotImplementedError("No numerical and no categorical columns")
        else:
            raise NotImplementedError("Categorical only idaDataFrame are not handled currently")
            # TODO : Handle categorical columns
            data.append(_categorical_stats(idadf, "count", columns))
            data.append(_categorical_stats(idadf, "unique", columns))
            data.append(_categorical_stats(idadf, "top", columns))
            data.append(_categorical_stats(idadf, "freq", columns))
    else:
        for stat in ("count", "mean", "std", "min"):
            data.append(_as_row(_numeric_stats(idadf, stat, columns)))
        if percentiles is not None:
            perc = (_get_percentiles(idadf, percentiles, columns))
            # Smart Associates (#436): plain lists. itertuples() gave
            # namedtuples, which became the cell value when there was one column.
            for row in perc.values.tolist():
                data.append(row)
        data.append(_as_row(_numeric_stats(idadf, "max", columns)))

    data = pd.DataFrame(data)
    data.columns = columns
    if percentiles is not None:
        percentile_names = [(str(int(x * 100)) + "%") for x in percentiles]
    else:
        percentile_names = []
    data.index = ['count', 'mean', 'std', 'min'] + percentile_names + ['max']

    # quick fix -> JDBC problems
    # for column in data.columns:
    #    data[[column]] = data[[column]].astype(float)

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        data = pd.Series(data[data.columns[0]])

    return data


def quantile(idadf, q=0.5):
    """
    See IdaDataFrame.quantile
    """

    if isinstance(q, Number):
        q = [q]

    # Sanity check
    if True in [(not isinstance(x, Number)) for x in q]:
        raise TypeError("Argument 'q' should be either a number or " +
                        "a list of numbers between 0 and 1")
    elif True in [((x >= 1) | (x <= 0)) for x in q]:
        raise ValueError("Numbers in argument 'percentiles' should be between 0 and 1")

    columns = idadf._get_numerical_columns()
    if not columns:
        print(idadf.name + " has no numeric columns")
        return

    result = _get_percentiles(idadf, q, columns)

    if isinstance(q, list):
        if len(q) > 1:
            return result

    result = result.T
    result = result[result.columns[0]]
    result.name = q[0]
    result = result.astype('float')

    if len(result) == 1:
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


# Note : Not casting to double can lead to SQL overflow
# TODO: Has to be modified in ibmdbR


def cov(idadf, other=None):
    if not idadf._idadb._is_netezza_system():
        return cov_old(idadf, other)

    numerical_columns = idadf._get_numerical_columns()
    if len(numerical_columns) < 2:
        print(idadf.name + " has less than two numeric columns")
        return
    column_string = ""
    for column in numerical_columns:
        column_string += quote_identifier(column) + ";"

    result_df = pd.DataFrame(columns=numerical_columns, index=numerical_columns)

    table_name = idadf.internal_state.current_state
    outtable = idadf._idadb._get_valid_tablename(prefix="cov_")

    idadf._idadb._call_stored_procedure("COVARIANCE1000MATRIX",
                                        intable=table_name,
                                        incolumn=column_string,
                                        outtable=outtable)

    # the calls of substring remove the surrounding double quotes
    result_query = ("SELECT substring(VARXNAME,2,length(VARXNAME)-2) as VARXNAME, " +
                    "substring(VARYNAME,2,length(VARYNAME)-2) as VARYNAME, " +
                    "COVARIANCE, CNTX " +
                    "FROM " + outtable + " ORDER BY varxname, varyname;")

    cov_df = idadf.ida_query(result_query)

    for index in cov_df.index.values:

        col_list = []
        for column in cov_df.columns.values:
            col_list.append(cov_df.at[index, column])

        result_df.at[col_list[0], col_list[1]] = col_list[2]

    for column in result_df.columns:
        result_df[column] = result_df[column].astype(float)
    value = idadf._idadb.drop_table(outtable)

    return result_df


def _check_function_installed(idadb, function_name, probe_query):
    """
    Raise NotImplementedError when a Netezza aggregate is not installed.

    Smart Associates (#542): the check used to count rows in _V_OBJECT. A
    least-privilege user cannot read that system table, so the check failed
    with a permission error before the statistic ran. The probe now calls the
    function with constant arguments. Any user may call it.

    Only a "does not exist" answer means the function is missing. Any other
    error, such as a permission error, is raised as it is. A failed probe must
    never read as a missing or a present function.
    """
    try:
        idadb.ida_scalar_query(probe_query)
    except Exception as e:
        message = str(e).lower()
        if function_name.lower() in message and "does not exist" in message:
            raise NotImplementedError(
                "The %s function is not installed on the Netezza database." % function_name)
        raise


def cov_old(idadf, other=None):
    """
    See IdaDataFrame.cov
    """
    if isinstance(idadf, smartwire_pyida.IdaSeries):
        raise TypeError("cov() missing 1 required positional argument: 'other'")

    # check if the covariance function is installed on the Netezza system
    if idadf._idadb._is_netezza_system():
        _check_function_installed(idadf._idadb, "COVAR_SAMP", "SELECT COVAR_SAMP(1, 2)")

    columns = idadf._get_numerical_columns()
    if len(columns) < 2:
        print(idadf.name + " has less than two numeric columns")
        return

    tuple_count = _numeric_stats(idadf, 'count', columns)
    count_dict = dict((x, int(y)) for x, y in zip(columns, tuple_count))

    agg_list = []

    combinations = [x for x in itertools.combinations_with_replacement(columns, 2)]
    columns_set = [{x[0], x[1]} for x in combinations]

    if idadf._idadb._is_netezza_system():
        for column_pair in combinations:
            agg_list.append("COVAR_SAMP(" + quote_identifier(column_pair[0]) + "," +
                            quote_identifier(column_pair[1]) + ")")
    else:
        for column_pair in combinations:
            agg_list.append("COVARIANCE(" + quote_identifier(column_pair[0]) + "," +
                            quote_identifier(column_pair[1]) + ")*(" +
                            str(min([count_dict[column_pair[0]],
                                     count_dict[column_pair[1]]])) + ".0/" +
                            str(min([count_dict[column_pair[0]],
                                     count_dict[column_pair[1]]]) - 1) + ".0)")

    agg_string = ', '.join(agg_list)

    name = idadf.internal_state.current_state

    data = idadf.ida_query("SELECT %s FROM %s" % (agg_string, name), first_row_only=True)

    tuple_list = []

    for column1 in columns:
        list_value = []
        for column2 in columns:
            for index, column_set in enumerate(columns_set):
                if {column1, column2} == column_set:
                    list_value.append(data[index])
                    break
        tuple_list.append(tuple(list_value))

    result = pd.DataFrame(tuple_list)
    result.index = columns
    result.columns = columns

    if len(result) == 1:
        result = result[0]

    return result


def corr(idadf):
    if not idadf._idadb._is_netezza_system():
        return corr_old(idadf)

    numerical_columns = idadf._get_numerical_columns()
    if len(numerical_columns) < 2:
        print(idadf.name + " has less than two numeric columns")
        return
    column_string = ""
    for column in numerical_columns:
        column_string += quote_identifier(column) + ";"

    result_df = pd.DataFrame(columns=numerical_columns, index=numerical_columns)

    # print(result_df)

    table_name = idadf.internal_state.current_state
    outtable = idadf._idadb._get_valid_tablename(prefix="corr_")

    idadf._idadb._call_stored_procedure("CORRELATION1000MATRIX ",
                                        intable=table_name,
                                        incolumn=column_string,
                                        outtable=outtable)

    # the calls of substring remove the surrounding double quotes
    result_query = ("SELECT substring(VARXNAME,2,length(VARXNAME)-2) as VARXNAME, " +
                    "substring(VARYNAME,2,length(VARYNAME)-2) as VARYNAME, " +
                    "CORRELATION " +
                    "FROM " + outtable + " ORDER BY varxname, varyname;")

    corr_df = idadf.ida_query(result_query)

    for index in corr_df.index.values:

        col_list = []
        for column in corr_df.columns.values:
            col_list.append(corr_df.at[index, column])

        result_df.at[col_list[0], col_list[1]] = col_list[2]

    for column in result_df.columns:
        result_df[column] = result_df[column].astype(float)
    value = idadf._idadb.drop_table(outtable)
    return result_df


def train_test_split(idadf, train_table, test_table, id, fraction, seed):
    table_name = idadf.internal_state.current_state

    # Smart Associates: the parameter string is one SQL literal; upstream
    # wrote id, train_table and test_table into it unquoted.
    # GH #60: INZA splits the parameter string at each comma, so a comma in
    # a name would add or override a parameter.
    # GH #70: fraction and seed pass the same check.
    for _key, _val in (("intable", table_name), ("id", id),
                       ("traintable", train_table), ("testtable", test_table),
                       ("fraction", fraction), ("seed", seed)):
        smartwire_pyida.utils.inza_value(_key, _val)
    params = ("intable = " + table_name + ",id = " + id + ",traintable = " + train_table +
              ",testtable= " + test_table + ",fraction= " + str(fraction) + ",seed=" + str(seed) +
              ",outtabletype=table")
    query = "CALL nza..SPLIT_DATA(%s);" % smartwire_pyida.utils.quote_string(params)

    df = idadf.ida_query(query)
    # #303: commit only on an autocommit connection (the #232 rule); upstream
    # committed the caller's manual transaction here.
    idadf._idadb._autocommit()

    return df


def corr_old(idadf, features=None, ignore_indexer=True):
    """
    See IdaDataFrame.corr
    """
    if isinstance(idadf, smartwire_pyida.IdaSeries):
        raise TypeError("corr() missing 1 required positional argument: 'other'")

    # check if the corr function is installed on the Netezza system
    if idadf._idadb._is_netezza_system():
        _check_function_installed(idadf._idadb, "CORR", "SELECT CORR(1, 2)")

    numerical_columns = idadf._get_numerical_columns()
    if len(numerical_columns) < 2:
        print(idadf.name + " has less than two numeric columns")
        return

    if ignore_indexer is True:
        if idadf.indexer:
            if idadf.indexer in numerical_columns:
                numerical_columns.remove(idadf.indexer)

    # print(features)
    # target, features = ibmdbpy.utils._check_input(target, features)
    if features is not None:
        for feature in features:
            if feature not in numerical_columns:
                raise TypeError("Correlation-based measure not available for non-numerical columns %s" % feature)
    else:
        features = numerical_columns

    # if target not in columns:
    #    raise ValueError("%s is not a column of numerical type in %s"%(target, idadf.name))

    values = OrderedDict()

    combinations = [x for x in itertools.combinations(features, 2)]
    # columns_set = [{x[0], x[1]} for x in combinations]

    if idadf._idadb._is_netezza_system():
        corr_function = "CORR"
    else:
        corr_function = "CORRELATION"

    if len(features) < 64:  # the limit of variables for an SQL statement is 4096, i.e 64^2
        agg_list = []
        for column_pair in combinations:
            agg = corr_function + "(%s,%s)" % (quote_identifier(column_pair[0]),
                                                 quote_identifier(column_pair[1]))
            agg_list.append(agg)

        agg_string = ', '.join(agg_list)

        name = idadf.internal_state.current_state

        data = idadf.ida_query("SELECT %s FROM %s" % (agg_string, name), first_row_only=True)

        for i, element in enumerate(combinations):
            if element[0] not in values:
                values[element[0]] = {}
            if element[1] not in values:
                values[element[1]] = {}
            values[element[0]][element[1]] = data[i]
            values[element[1]][element[0]] = data[i]

        result = pd.DataFrame(values).fillna(1)
    else:
        chunkgen = chunklist(combinations, 100)

        for chunk in chunkgen:
            agg_list = []
            for column_pair in chunk:
                agg = corr_function + "(%s,%s)" % (quote_identifier(column_pair[0]),
                                                 quote_identifier(column_pair[1]))
                agg_list.append(agg)

            agg_string = ', '.join(agg_list)

            name = idadf.internal_state.current_state

            data = idadf.ida_query("SELECT %s FROM %s" % (agg_string, name), first_row_only=True)

            for i, element in enumerate(chunk):
                if element[0] not in values:
                    values[element[0]] = OrderedDict()
                if element[1] not in values:
                    values[element[1]] = OrderedDict()
                values[element[0]][element[1]] = data[i]
                values[element[1]][element[0]] = data[i]

        result = pd.DataFrame(values).fillna(1)

    result = result.reindex(result.columns)
    if len(result) == 1:
        result = result[0]

    return result


### corrwith


def mad(idadf):
    """
    See IdaDataFrame.mad
    """
    columns = idadf._get_numerical_columns()
    if len(columns) < 2:
        print(idadf.name + " has less than two numeric columns")
        return

    mean_tuple = _numeric_stats(idadf, "mean", columns)
    # Smart Associates: the deviation is from the mean, not from abs(mean):
    # upstream gave a wrong value for each column with a negative mean.
    mean_dict = dict(zip(columns, mean_tuple))
    tuple_na = _get_number_of_nas(idadf, columns)

    agg_list = []
    for index_col, column in enumerate(columns):
        if idadf._idadb._is_netezza_system():
            # workaround for error on Netezza related to "/"
            # ERROR:  Unable to identify an operator '//'
            div_term = "* pow(" + str(idadf.shape[0] - tuple_na[index_col]) + ", -1)"
        else:
            div_term = "/" + str(idadf.shape[0] - tuple_na[index_col])
        agg_list.append("SUM(ABS(" + quote_identifier(column) + " - (" +
                        repr(float(mean_dict[column])) + ")))" +
                        div_term)

    agg_string = ', '.join(agg_list)

    name = idadf.internal_state.current_state

    mad_tuple = idadf.ida_query("SELECT %s FROM %s" % (agg_string, name))
    result = pd.Series(mad_tuple.values[0])
    result.index = columns
    result = result.astype('float')

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def ida_min(idadf):
    """
    See idadataFrame.min
    """
    min_tuple = _numeric_stats(idadf, "min", idadf.columns)
    min_tuple = _as_row(min_tuple)
    # Smart Associates (#436): SQL MIN ignores NULL, so a non-numeric
    # result with NULLs in the column is a real value. Upstream turned it
    # into NaN. NaN stays only when no value exists.
    min_list = [np.nan if x is None else x for x in min_tuple]
    min_tuple = tuple(min_list)
    result = pd.Series(min_tuple)
    result.index = idadf.columns

    # if isinstance(idadf, ibmdbpy.IdaSeries):
    #   result = result[0]

    return result


def ida_max(idadf):
    """
    See idadataFrame.max
    """
    max_tuple = _numeric_stats(idadf, "max", idadf.columns)
    max_tuple = _as_row(max_tuple)
    # Smart Associates (#436): SQL MAX ignores NULL, so a non-numeric
    # result with NULLs in the column is a real value. Upstream turned it
    # into NaN. NaN stays only when no value exists.
    max_list = [np.nan if x is None else x for x in max_tuple]
    max_tuple = tuple(max_list)
    result = pd.Series(max_tuple)
    result.index = idadf.columns

    # if isinstance(idadf, ibmdbpy.IdaSeries):
    #  result = result[0]

    return result


def count(idadf):
    """
    See IdaDataFrame.count
    """
    count_tuple = _numeric_stats(idadf, "count", idadf.columns)
    result = pd.Series(count_tuple)
    result.index = idadf.columns
    result = result.astype(int)

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def count_distinct(idadf):
    """
    See IdaDataFrame.count_distinct
    """
    result = pd.Series(_count_level(idadf))
    result.index = idadf.columns
    result = result.astype(int)

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def std(idadf):
    """
    See IdaDataFrame.std
    """
    columns = idadf._get_numerical_columns()
    if not columns:
        warnings.warn("%s has no numeric columns" % idadf.name)
        return pd.Series()

    std_tuple = _numeric_stats(idadf, "std", columns)

    result = pd.Series(std_tuple)
    result.index = columns

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def var(idadf):
    """
    See IdaDataFrame.var
    """
    columns = idadf._get_numerical_columns()
    if not columns:
        warnings.warn("%s has no numeric columns" % idadf.name)
        return pd.Series()

    var_tuple = _numeric_stats(idadf, "var", columns)

    result = pd.Series(var_tuple)
    result.index = columns

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def mean(idadf):
    """
    See IdaDataFrame.mean
    """
    columns = idadf._get_numerical_columns()
    if not columns:
        warnings.warn("%s has no numeric columns" % idadf.name)
        return pd.Series()

    mean_tuple = _numeric_stats(idadf, "mean", columns)

    result = pd.Series(mean_tuple)
    result.index = columns

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def ida_sum(idadf):
    """
    See IdaDataFrame.sum
    """
    # Behave like having the option "numeric only" to true
    columns = idadf._get_numerical_columns()
    if not columns:
        warnings.warn("%s has no numeric columns" % idadf.name)
        return pd.Series()

    sum_tuple = _numeric_stats(idadf, "sum", columns)

    result = pd.Series(sum_tuple)
    result.index = columns

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result


def median(idadf):
    """
    See IdaDataFrame.median
    """
    # Behave like having the option "numeric only" to true
    columns = idadf._get_numerical_columns()
    if not columns:
        warnings.warn("%s has no numeric columns" % idadf.name)
        return pd.Series()

    median_tuple = _numeric_stats(idadf, "median", columns)

    result = pd.Series(median_tuple)
    result.index = columns

    if isinstance(idadf, smartwire_pyida.IdaSeries):
        # Smart Associates: by position; pandas 3 reads result[0] as a label.
        result = result.iloc[0]

    return result
