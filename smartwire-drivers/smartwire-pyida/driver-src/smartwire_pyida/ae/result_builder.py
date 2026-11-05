# Modified by Smart Associates Limited, 2026: the package is smartwire_pyida
# (upstream: nzpyida). Also: each output table name becomes SQL through
# table_sql(), which checks the name and quotes each part of it. The column
# list of compress_columns_string() is quoted and its 64-column blocks are
# sliced correctly (#13).
from smartwire_pyida import IdaDataFrame
from smartwire_pyida.utils import check_tablename, quote_identifier


def table_sql(db, name):
    """
    Return the table name as SQL: the name is checked as IdaDataFrame checks it
    (upper or lower case as the database folds it; only letters, digits, "_"
    and one "."), then each part is a delimited identifier. A name that
    check_tablename refuses raises ValueError and no SQL is built.
    """
    checked = check_tablename(name, db._upper_cased)
    return ".".join(quote_identifier(part) for part in checked.split("."))


def build_result(output_table, merge_output, db, df, output_signature, table_name, query, id):

    if output_table and merge_output is False:
        if db.exists_table(output_table):
            raise NameError("table name already exists..choose a different name")

        create_string = "create table " + table_sql(db, output_table) + " as "
        query = create_string + query
        result = df.ida_query(query, autocommit=True)
        idadf = IdaDataFrame(db, output_table)
        return idadf
    if output_table and merge_output is True:
        if db.exists_table(output_table):
            raise NameError("table name already exists..choose a different name")

        # check for duplicate columns

        for column in output_signature:



            if column in df.columns.tolist():
                if (column == id):
                    continue

                raise ValueError("column " + column + " duplicated in the output table")


        # create a random table for merging the two tables
        output_table_tmp = db._get_valid_tablename(prefix="pyida_")
        create_string = "create table " + table_sql(db, output_table_tmp) + " as "
        query = create_string + query
        result = df.ida_query(query, autocommit=True)

        # join the two
        columns_str = ""
        for column in output_signature:

            if column == id:
                continue
            columns_str = columns_str + "link." + column + ","
        #if len(columns_str) > 0:
            #columns_str = columns_str[:-1]

        query = "create table " + table_sql(db, output_table) + " as  select  " + columns_str + " base.*  from  " + table_sql(db, output_table_tmp) + " as link INNER JOIN " \
                                                                                                                             " " + table_name + "  as base on link." + id + " = base." + id + ";"


        result = df.ida_query(query, autocommit=True)
        db.drop_table(output_table_tmp)
        idadf = IdaDataFrame(db, output_table)
        return idadf
    if output_table is None and merge_output is True:

        # create a random table and store query results
        output_table_tmp = db._get_valid_tablename(prefix="pyida_")
        create_string = "create table " + table_sql(db, output_table_tmp) + " as "
        query = create_string + query
        result = df.ida_query(query, autocommit=True)


        # join the two

        # check if there are duplicate columns in the two tables

        for column in output_signature:

            if column in df.columns.tolist():
                if (column == id):
                    continue
                raise ValueError("column "+column+" duplicated in the output table")

        columns_str = ""
        for column in output_signature:
            if column == id:
                continue
            columns_str = columns_str + "link. " + column + ","
        if len(columns_str) > 0:
            columns_str = columns_str[:-1]
        df_output_table = db._get_valid_tablename(prefix="df_")

        query = "create table "+table_sql(db, df_output_table)+" as  select  " + columns_str + " , base.*  from  " + table_sql(db, output_table_tmp) + " as link INNER JOIN " \
                                                                                                                        " " + table_name+"  as base on link." + id + " = base." +id + ";"


        result = df.ida_query(query, autocommit=True)


        idadf = IdaDataFrame(db, df_output_table)

        db.drop_table(output_table_tmp)

        return idadf

    df_output_table = db._get_valid_tablename(prefix="df_")
    query = "create table " + table_sql(db, df_output_table) + " as " + query
    result = df.ida_query(query)

    idadf = IdaDataFrame(db, df_output_table)
    return idadf


def compress_columns_string(columns):
    """
    Return the column list for an AE call: each name quoted, in blocks of 64
    inside NZAEMULTIARG(...), then the rest. (#13) Upstream sliced block i as
    columns[i*64 : i+64], which repeats or drops columns from the second block
    on, and put the names into SQL unquoted.
    """
    quoted = [quote_identifier(c) for c in columns]
    full_blocks = len(quoted) // 64
    parts = ["NZAEMULTIARG(" + ",".join(quoted[i * 64:(i + 1) * 64]) + "),  "
             for i in range(full_blocks)]
    return "".join(parts) + ",".join(quoted[full_blocks * 64:])
