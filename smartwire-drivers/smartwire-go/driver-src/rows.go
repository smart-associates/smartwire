package smartwire

import (
	"reflect"
	"time"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// The typmod of a column holds the declared size or the numeric precision and
// scale PLUS a header. The header is 16 on NPS 11.2 and 12 on NPS 7.2 (#312),
// so the driver measures it for each session (measureTypmodHeader) and never
// uses a constant. A header of 0 means "not known": the length, precision and
// scale are then not reported, never guessed.

type fieldDesc struct {
	// The object ID of the data type.
	OID oid.Oid
	// The data type size (see pg_type.typlen).
	// Note that negative values denote variable-width types.
	Len int
	// The type modifier (see pg_attribute.atttypmod).
	// The meaning of the modifier is type-specific.
	Mod int
}

// Type names the Go type that the driver returns for the column. GH #428:
// it must match the values of BOTH paths, the text rows of an expression and
// the DBOS tuples of a table: the integers are int64 (#374), FLOAT4 and
// FLOAT8 are float64, the character types and NUMERIC are string, and the
// date and time types are time.Time.
func (fd fieldDesc) Type() reflect.Type {
	switch fd.OID {
	case oid.T_int8, oid.T_int4, oid.T_int2, oid.T_int1:
		return reflect.TypeOf(int64(0))
	case oid.T_float4, oid.T_float8:
		return reflect.TypeOf(float64(0))
	case oid.T_varchar, oid.T_text, oid.T_bpchar, oid.T_char, oid.T_nvarchar, oid.T_nchar, oid.T_numeric:
		return reflect.TypeOf("")
	case oid.T_bool:
		return reflect.TypeOf(false)
	case oid.T_date, oid.T_time, oid.T_timetz, oid.T_timestamp:
		return reflect.TypeOf(time.Time{})
	case oid.T_bytea, oid.T_varbinary:
		return reflect.TypeOf([]byte(nil))
	default:
		return reflect.TypeOf(new(interface{})).Elem()
	}
}

func (fd fieldDesc) Name() string {
	return oid.TypeName[fd.OID]
}

func (fd fieldDesc) Length(header int) (length int64, ok bool) {
	switch fd.OID {
	case oid.T_text, oid.T_bytea, oid.T_json, oid.T_jsonb, oid.T_jsonpath:
		return -1, true
	case oid.T_varchar, oid.T_bpchar, oid.T_nvarchar, oid.T_nchar, oid.T_st_geometry, oid.T_varbinary:
		if header <= 0 {
			return 0, false // the header of this session is not known
		}
		return int64(fd.Mod - header), true
	case oid.T_name:
		return 256, true
	default:
		return 0, false
	}
}

func (fd fieldDesc) PrecisionScale(header int) (precision, scale int64, ok bool) {
	switch fd.OID {
	case oid.T_numeric:
		if header <= 0 {
			return 0, 0, false // the header of this session is not known
		}
		mod := fd.Mod - header
		precision = int64((mod >> 16) & 0xffff)
		scale = int64(mod & 0xffff)
		return precision, scale, true
	default:
		return 0, 0, false
	}
}

// ColumnTypeScanType returns the value type that can be used to scan types into.
func (rs *rows) ColumnTypeScanType(index int) reflect.Type {
	return rs.colTyps[index].Type()
}

// ColumnTypeDatabaseTypeName return the database system type name.
func (rs *rows) ColumnTypeDatabaseTypeName(index int) string {
	return rs.colTyps[index].Name()
}

// ColumnTypeLength returns the length of the column type if the column is a
// variable length type. If the column is not a variable length type ok
// should return false.
func (rs *rows) ColumnTypeLength(index int) (length int64, ok bool) {
	return rs.colTyps[index].Length(rs.typmodHeader())
}

// ColumnTypePrecisionScale should return the precision and scale for decimal
// types. If not applicable, ok should be false.
func (rs *rows) ColumnTypePrecisionScale(index int) (precision, scale int64, ok bool) {
	return rs.colTyps[index].PrecisionScale(rs.typmodHeader())
}

func (rs *rows) typmodHeader() int {
	if rs.cn == nil {
		return 0
	}
	return rs.cn.typmodHeader
}
