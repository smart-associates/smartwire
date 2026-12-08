package smartwire

// Offline regression test for #376: NCHAR pads to the declared width in
// CHARACTERS. Measured on NPS 7.2 and 11.2: the server strips the blanks of
// NCHAR on the wire, and the DBOS field size of NCHAR(n) is n, not 4*n.

import (
	"database/sql/driver"
	"encoding/binary"
	"testing"
)

func TestNcharPadsToDeclaredChars376(t *testing.T) {
	elog.Initialize("OFF", "", "")
	for _, tc := range []struct {
		val  string
		size int
		want string
	}{
		{"ab", 4, "ab  "},
		{"日本語", 4, "日本語 "},
		{"😀 𝄞", 4, "😀 𝄞 "},
		{"", 4, "    "},
		{"abcd", 4, "abcd"},
	} {
		rec := []byte{0, 0, 0}
		rec = binary.LittleEndian.AppendUint16(rec, uint16(len(tc.val)+2))
		rec = append(rec, tc.val...)
		d := oneField(NzTypeNChar, tc.size, 0, 0, 0)
		d.fixedFieldsSize = 3
		dest := make([]driver.Value, 1)
		cn, err := readRow(t, "nchar", d, rec, dest)
		if err != nil || cn.bad {
			t.Fatalf("%q: err=%v bad=%v", tc.val, err, cn.bad)
		}
		if dest[0] != tc.want {
			t.Fatalf("NCHAR(%d) %q: got %q, want %q", tc.size, tc.val, dest[0], tc.want)
		}
	}
}
