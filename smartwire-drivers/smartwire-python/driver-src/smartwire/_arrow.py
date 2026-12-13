"""Apache Arrow and pandas for the SmartWire Python driver.

load_arrow and load_dataframe load an Arrow table or a pandas DataFrame
through the bulk load of load.py (CATALOG-AND-LOAD.md section 7). The two
Cursor methods fetch_arrow and fetch_dataframe build typed columns from the
decoded rows.

pyarrow and pandas are optional extras (smartwire[arrow], smartwire[pandas]).
This module imports neither at load time, so "import smartwire" works
without them. Each function that needs one raises ImportError with the pip
command.

Rule for every Arrow type: it maps to an NPS type with no change of value,
or the load refuses it with a ProgrammingError that names the column and
the type. Nothing is rounded, widened, truncated or turned into text.

The Arrow type of an NPS column (see _OID_TYPES) mirrors the mapping of the
smartwire-arrow package (smartwire_arrow). That package sits on the async
transport and cannot be a dependency of this wheel, so the table is copied.
"""
import decimal

from smartwire import core, load

_OID_INT = {2500: "int8", 21: "int16", 23: "int32", 20: "int64"}
_OID_FLOAT = {700: "float32", 701: "float64"}
_OID_NUMERIC = 1700
_OID_BOOL = 16
_OID_DATE = 1082
_OID_TIME = 1083
# NPS reports TIMESTAMP as 1184 (the PG TIMESTAMPTZ number) with no zone.
_OID_TIMESTAMPS = (1114, 1184)
_OID_BINARIES = (2568, 2569, 2552)
_NUMERIC_PRECISION = 38
# A column with no value at all: the bulk load cannot size a text type from
# nothing, so the load gives a fixed length (CATALOG-AND-LOAD.md 7.1).
_EMPTY_TEXT = "NVARCHAR(255)"
_EMPTY_BINARY = "VARBINARY(255)"


def _need(module, extra):
    """Import an optional module, or raise ImportError that names the extra."""
    try:
        return __import__(module)
    except ImportError as exc:
        raise ImportError(
            "This function needs the %s package, which is not installed. "
            "Install it with: pip install 'smartwire[%s]'" % (module, extra)
        ) from exc


def _pa():
    return _need("pyarrow", "arrow")


# ---------------------------------------------------------------- load

def _refuse(name, field_type, why):
    return core.ProgrammingError(
        "load_arrow: column %r has the Arrow type %s: %s. Cast the column "
        "to a supported type first (int8 to int64, float32, float64, "
        "decimal128 with precision up to 38 and scale 0 or more, string, "
        "large_string, bool, date32, time64[us], timestamp[us] with or "
        "without a time zone, binary, large_binary)."
        % (name, field_type, why))


def _column_plan(pa, name, column):
    """(sql_type or None, pyarrow ChunkedArray to read) for one column.
    Raises ProgrammingError for a type that cannot map exactly."""
    import pyarrow.compute as pc
    t = column.type
    types = pa.types
    if not isinstance(name, str):
        raise core.ProgrammingError(
            "load_arrow: a column name must be a string, got %r" % (name,))
    if types.is_integer(t):
        if not types.is_signed_integer(t):
            raise _refuse(name, t, "NPS has no unsigned integer type")
        return {8: "BYTEINT", 16: "SMALLINT", 32: "INTEGER",
                64: "BIGINT"}[t.bit_width], column
    if types.is_float32(t) or types.is_float64(t):
        # The server refuses NaN as a bad row. Refuse it here, with the
        # column name, before any row goes out.
        if pc.any(pc.is_nan(column)).as_py():
            raise core.ProgrammingError(
                "load_arrow: column %r holds NaN. NPS cannot store NaN; "
                "replace it with a null first." % (name,))
        return ("REAL" if types.is_float32(t) else "DOUBLE PRECISION"), column
    if types.is_float16(t):
        raise _refuse(name, t, "NPS has no half-precision type")
    if types.is_decimal128(t):
        if t.precision > _NUMERIC_PRECISION or t.scale < 0:
            raise _refuse(name, t, "NUMERIC takes a precision up to 38 and "
                          "a scale of 0 or more")
        return "NUMERIC(%d,%d)" % (t.precision, t.scale), column
    if types.is_decimal(t):
        raise _refuse(name, t, "NUMERIC holds at most 38 digits")
    if types.is_string(t) or types.is_large_string(t):
        return (None if column.null_count < len(column) else _EMPTY_TEXT,
                column)
    if types.is_binary(t) or types.is_large_binary(t):
        return (None if column.null_count < len(column) else _EMPTY_BINARY,
                column)
    if types.is_boolean(t):
        return "BOOLEAN", column
    if types.is_date32(t):
        return "DATE", column
    if types.is_time64(t) and t.unit == "us":
        return "TIME", column
    if types.is_timestamp(t):
        # NPS TIMESTAMP has microseconds and no zone. A zone-aware column
        # holds UTC instants, and the load stores that UTC wall time. A
        # coarser unit widens with no loss. Nanoseconds narrow only when
        # every value is a whole number of microseconds (safe cast).
        try:
            return "TIMESTAMP", column.cast(pa.timestamp("us"), safe=True)
        except pa.ArrowInvalid as exc:
            raise _refuse(name, t, "a value has nanoseconds, which NPS "
                          "TIMESTAMP cannot keep (%s)" % exc) from None
    if types.is_null(t):
        # A column of only None (Arrow type null, also an all-None pandas
        # object column). There is no value to refuse or to change. An
        # existing table keeps its own column type (the given type is
        # ignored). A new table gets the type of an empty text column.
        return _EMPTY_TEXT, column
    if types.is_dictionary(t):
        raise _refuse(name, t, "a dictionary column; cast it to its value "
                      "type")
    raise _refuse(name, t, "no NPS type holds it with no change")


def _arrow_table(pa, data, label):
    if isinstance(data, pa.Table):
        return data
    if isinstance(data, pa.RecordBatch):
        return pa.Table.from_batches([data])
    if isinstance(data, pa.RecordBatchReader):
        return data.read_all()
    raise core.ProgrammingError(
        "%s: give a pyarrow Table, RecordBatch or RecordBatchReader, got %s"
        % (label, type(data).__name__))


def load_arrow(conn, table, target, schema=None, create="if_missing",
               max_errors=0):
    """Load a pyarrow Table (or RecordBatch, or RecordBatchReader) into the
    NPS table `target` with the bulk load (load_rows, section 7). A new
    table gets the NPS type that each Arrow type maps to; an existing
    table's own types decide. A column that cannot map with no change is
    refused with ProgrammingError, before any row goes out. Needs
    pip install 'smartwire[arrow]'. Returns LoadResult.

    Arrow -> NPS: int8 BYTEINT, int16 SMALLINT, int32 INTEGER, int64 BIGINT,
    float32 REAL, float64 DOUBLE PRECISION, decimal128(p,s) NUMERIC(p,s),
    string and large_string NVARCHAR(n), bool BOOLEAN, date32 DATE,
    time64[us] TIME, timestamp[us] TIMESTAMP (a zone: stored as UTC),
    binary and large_binary VARBINARY(n)."""
    pa = _pa()
    data = _arrow_table(pa, table, "load_arrow")
    names = data.schema.names
    if len(set(names)) != len(names):
        raise core.ProgrammingError(
            "load_arrow: the column names are not unique: %s" % (names,))
    pairs, lists = [], []
    for i, name in enumerate(names):
        sql_type, column = _column_plan(pa, name, data.column(i))
        pairs.append((name, sql_type))
        try:
            lists.append(column.to_pylist())
        except (ValueError, OverflowError) as exc:
            raise core.ProgrammingError(
                "load_arrow: column %r has a value that Python cannot hold "
                "(%s); NPS cannot load it" % (name, exc)) from None
    rows = list(zip(*lists)) if lists else []
    return load.load_rows(conn, target, rows, columns=pairs, schema=schema,
                          create=create, max_errors=max_errors)


def load_dataframe(conn, df, target, schema=None, create="if_missing",
                   max_errors=0):
    """Load a pandas DataFrame into the NPS table `target` (see load_arrow
    for the type map). The index is not loaded: call df.reset_index() first
    to load it. As in pandas, NaN in a float column is a missing value and
    loads as NULL. A datetime64[ns] column loads when every value is a whole
    number of microseconds. Needs pip install 'smartwire[pandas]'."""
    pa = _pa()
    pd = _need("pandas", "pandas")
    if not isinstance(df, pd.DataFrame):
        raise core.ProgrammingError(
            "load_dataframe: give a pandas DataFrame, got %s"
            % type(df).__name__)
    if isinstance(df.columns, pd.MultiIndex):
        raise core.ProgrammingError(
            "load_dataframe: the columns have more than one level; flatten "
            "them to strings first")
    for name in df.columns:
        if not isinstance(name, str):
            raise core.ProgrammingError(
                "load_dataframe: the column name %r is not a string" % (name,))
    try:
        data = pa.Table.from_pandas(df, preserve_index=False)
    except (pa.ArrowInvalid, pa.ArrowTypeError, pa.ArrowNotImplementedError) \
            as exc:
        raise core.ProgrammingError(
            "load_dataframe: a column has values of no single type that "
            "Arrow can read (%s)" % exc) from None
    return load_arrow(conn, data, target, schema=schema, create=create,
                      max_errors=max_errors)


# ---------------------------------------------------------------- fetch

def _decimal_type(pa, values):
    """decimal128(38, s): s is the largest scale among the values. The
    row description of NPS gives no precision or scale."""
    scale = 0
    for v in values:
        if v is not None:
            scale = max(scale, -v.as_tuple().exponent
                        if isinstance(v.as_tuple().exponent, int) else 0)
    return pa.decimal128(_NUMERIC_PRECISION, scale)


def _column_array(pa, name, oid, values):
    if oid in _OID_INT:
        return pa.array(values, type=getattr(pa, _OID_INT[oid])())
    if oid in _OID_FLOAT:
        return pa.array(values, type=getattr(pa, _OID_FLOAT[oid])())
    if oid == _OID_NUMERIC:
        values = [v if v is None or isinstance(v, decimal.Decimal)
                  else decimal.Decimal(v) for v in values]
        return pa.array(values, type=_decimal_type(pa, values))
    if oid == _OID_BOOL:
        return pa.array(values, type=pa.bool_())
    if oid == _OID_DATE:
        return pa.array(values, type=pa.date32())
    if oid == _OID_TIME:
        return pa.array(values, type=pa.time64("us"))
    if oid in _OID_TIMESTAMPS:
        return pa.array(values, type=pa.timestamp("us"))
    if oid in _OID_BINARIES:
        return pa.array([None if v is None else bytes(v) for v in values],
                        type=pa.binary())
    # Text types, and any type with no Arrow twin (INTERVAL, JSON, ...):
    # the text form.
    return pa.array([None if v is None else
                     (v if isinstance(v, str) else str(v)) for v in values],
                    type=pa.string())


def fetch_arrow(cursor):
    """The rest of the result set of `cursor` as a pyarrow Table, one typed
    column for each column (the decoded rows, as fetchall gives them)."""
    pa = _pa()
    desc = cursor.description
    if desc is None:
        raise core.ProgrammingError(
            "fetch_arrow: the last statement gave no result set")
    rows = cursor.fetchall()
    arrays, names = [], []
    for i, col in enumerate(desc):
        name, oid = col[0], col[1]
        try:
            arrays.append(_column_array(pa, name, oid,
                                        [r[i] for r in rows]))
        except (pa.ArrowInvalid, pa.ArrowTypeError, OverflowError,
                decimal.InvalidOperation) as exc:
            raise core.DataError(
                "fetch_arrow: column %r (type OID %s) does not fit its Arrow "
                "type: %s" % (name, oid, exc)) from None
        names.append(name)
    return pa.table(arrays, names=names)


def fetch_dataframe(cursor):
    """The rest of the result set as a pandas DataFrame. Every column has an
    Arrow-backed dtype, so an integer column with NULL stays an exact
    integer (a plain numpy column would turn it into float64 and lose big
    values), and NUMERIC and TIMESTAMP keep their exact form."""
    _pa()
    pd = _need("pandas", "pandas")
    table = fetch_arrow(cursor)
    return table.to_pandas(types_mapper=pd.ArrowDtype)
