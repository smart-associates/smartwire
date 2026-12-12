package smartwire

// Offline tests for #999: NCHAR, NVARCHAR, JSON, JSONB and JSONPATH values of
// a DBOS row, and the text values of a 'D' row, that are not valid UTF-8 fail
// the statement with SQLSTATE 22021 and name the column. The driver reads the
// answer to its 'Z' before it returns the error, a server error in the rest of
// the answer wins, the transaction state does not change, and rows that the
// caller never fetched do not raise. No appliance, no network.

import (
	"context"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"io"
	"strings"
	"testing"

	"github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12/oid"
)

// i999Bad is "caf" + 0xE9 (LATIN1 é): not valid UTF-8.
var i999Bad = []byte{'c', 'a', 'f', 0xE9}

const i999Good = "café ż €"

// dbosRow999 is one DBOS row of one variable-length field of type typ, then
// the end of the answer (tail).
func dbosConn999(typ int, val []byte, tail ...[]byte) (*conn, *rows) {
	d := oneField(typ, len(val), 0, 0, 0)
	d.fixedFieldsSize = 3
	rec := []byte{0, 0, 0}
	rec = binary.LittleEndian.AppendUint16(rec, uint16(len(val)+2))
	rec = append(rec, val...)
	parts := append([][]byte{dbosRow(rec)}, tail...)
	elog.Initialize("OFF", "", "")
	cn := &conn{c: newFeedConn(wireJoin(parts...)), respOpen: true}
	return cn, &rows{cn: cn, dbosTupleDescriptor: d, rowsHeader: rowsHeader{colNames: []string{"V999"}}}
}

var i999DbosTypes = map[string]int{
	"NCHAR": NzTypeNChar, "NVARCHAR": NzTypeNVarChar,
}

// i1063DbosTypes: the JSON types left the strict rule with #1063 (see
// jsonenc_1063_test.go).
var i1063DbosTypes = map[string]int{
	"JSON": NzTypeJson, "JSONB": NzTypeJsonb, "JSONPATH": NzTypeJsonpath,
}

func want22021(t *testing.T, what string, err error, col string) {
	t.Helper()
	wantCode(t, what, err, sqlStateBadChar)
	if !errors.Is(err, errInvalidUTF8) {
		t.Errorf("%s: errors.Is(err, errInvalidUTF8) is false: %v", what, err)
	}
	if !strings.Contains(err.Error(), "column 1 ("+col+")") || !strings.Contains(err.Error(), "0xe9") {
		t.Errorf("%s: the error does not name the column and the byte: %v", what, err)
	}
}

func TestInvalidUTF8InDbosRowIs22021_999(t *testing.T) {
	for name, typ := range i999DbosTypes {
		cn, res := dbosConn999(typ, i999Bad, wireTag("SELECT"), wireReady())
		dest := []driver.Value{"untouched"}
		err := guarded(t, name, cn, func() error { return res.Next(dest) })
		want22021(t, name, err, "V999")
		if cn.bad || cn.respOpen {
			t.Errorf("%s: bad=%v respOpen=%v; the answer must be read to its 'Z'", name, cn.bad, cn.respOpen)
		}
		if err := res.Next(dest); err != io.EOF {
			t.Errorf("%s: Next after the error = %v, want io.EOF", name, err)
		}
		// Valid UTF-8 still reads unchanged.
		cn, res = dbosConn999(typ, []byte(i999Good), wireTag("SELECT"), wireReady())
		dest = make([]driver.Value, 1)
		if err := guarded(t, name, cn, func() error { return res.Next(dest) }); err != nil {
			t.Fatalf("%s valid: %v", name, err)
		}
		got, _ := dest[0].(string)
		if strings.TrimRight(got, " ") != i999Good {
			t.Errorf("%s valid: got %q", name, dest[0])
		}
	}
}

// The coordinator rule: a server error in the rest of the answer wins over
// the decode error.
func TestInvalidUTF8KeepsTheServerError999(t *testing.T) {
	cn, res := dbosConn999(NzTypeNVarChar, i999Bad, wireError("ERROR:  Divide by 0"), wireReady())
	err := guarded(t, "server error", cn, func() error { return res.Next(make([]driver.Value, 1)) })
	if err == nil || !strings.Contains(err.Error(), "Divide by 0") || errors.Is(err, errInvalidUTF8) {
		t.Fatalf("err = %v, want the server error", err)
	}
}

// Rows that the caller never fetched (rows.Close discards them) do not raise.
func TestInvalidUTF8InDiscardedRowDoesNotRaise999(t *testing.T) {
	for name, typ := range i999DbosTypes {
		cn, res := dbosConn999(typ, i999Bad, wireTag("SELECT"), wireReady())
		if err := guarded(t, name, cn, res.Close); err != nil || cn.bad {
			t.Errorf("%s: Close = %v, bad=%v", name, err, cn.bad)
		}
	}
	cn, _ := scriptedConn(wireRowDescOid999("N", oid.T_nvarchar), wireDataRow(string(i999Bad)), wireTag("SELECT"), wireReady())
	cn.respOpen = false
	err := guarded(t, "text close", cn, func() error {
		r, err := cn.QueryContext(context.Background(), "SELECT N FROM T", nil)
		if err != nil {
			return err
		}
		return r.Close()
	})
	if err != nil || cn.bad {
		t.Fatalf("text row Close = %v, bad=%v", err, cn.bad)
	}
}

// wireRowDescOid999 describes one text column of type typ.
func wireRowDescOid999(name string, typ oid.Oid) []byte {
	b := []byte{0, 1}
	b = append(b, wireCstr(name)...)
	b = append(b, be32(int(typ))...)
	b = append(b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0)
	return wireFrame('T', b)
}

func TestInvalidUTF8InTextRowIs22021_999(t *testing.T) {
	for _, typ := range []oid.Oid{oid.T_nvarchar, oid.T_nchar, oid.T_varchar, oid.T_bpchar, oid.T_text} {
		name := oid.TypeName[typ]
		cn, _ := scriptedConn(
			wirePortal(), wireRowDescOid999("C999", typ), wireDataRow("ok"), wireDataRow(string(i999Bad)),
			wireDataRow("never"), wireTag("SELECT"), wireReady(),
			wireSelect("A", "42"), wireReady())
		var first []driver.Value
		err := guarded(t, name, cn, func() error {
			r, err := cn.QueryContext(context.Background(), "SELECT C999", nil)
			if err != nil {
				return err
			}
			first = make([]driver.Value, 1)
			if err := r.Next(first); err != nil {
				return err
			}
			err = r.Next(make([]driver.Value, 1))
			if cerr := r.Close(); cerr != nil {
				t.Errorf("%s: Close after the error = %v", name, cerr)
			}
			return err
		})
		want22021(t, name, err, "C999")
		if first[0] != "ok" {
			t.Errorf("%s: first row %q", name, first[0])
		}
		if cn.bad || cn.respOpen {
			t.Errorf("%s: bad=%v respOpen=%v", name, cn.bad, cn.respOpen)
		}
		// The connection is in step: the next statement works.
		if got := queryOne(t, cn, "SELECT 42"); len(got) != 1 || got[0] != "42" {
			t.Errorf("%s: next statement got %v", name, got)
		}
	}
}

// The coordinator rule: a 22021 inside a transaction does not fail the
// transaction; the next statement and COMMIT work.
func TestInvalidUTF8DoesNotFailTheTransaction999(t *testing.T) {
	cn, _ := scriptedConn(
		wirePortal(), wireRowDescOid999("N", oid.T_nvarchar), wireDataRow(string(i999Bad)), wireTag("SELECT"), wireReady(),
		wireSelect("A", "42"), wireReady(),
		wireTagReady("COMMIT"))
	cn.txnStatus = txnStatusIdleInTransaction
	err := guarded(t, "tx", cn, func() error {
		r, err := cn.QueryContext(context.Background(), "SELECT N", nil)
		if err != nil {
			return err
		}
		defer r.Close()
		return r.Next(make([]driver.Value, 1))
	})
	wantCode(t, "tx", err, sqlStateBadChar)
	if cn.txnStatus != txnStatusIdleInTransaction {
		t.Fatalf("txnStatus = %v after a decode error, want in transaction", cn.txnStatus)
	}
	if got := queryOne(t, cn, "SELECT 42"); len(got) != 1 || got[0] != "42" {
		t.Fatalf("next statement got %v", got)
	}
	if err := guarded(t, "commit", cn, cn.Commit); err != nil {
		t.Fatalf("COMMIT after a decode error: %v", err)
	}
}

// #946 under utf8 now has SQLSTATE 22021 too, and errors.Is still sees
// errCharDecode.
func TestCharVarcharUTF8DecodeErrorIs22021_999(t *testing.T) {
	elog.Initialize("OFF", "", "")
	_, err := readRow946(t, NzTypeVarChar, i999Bad, encUTF8, make([]driver.Value, 1))
	wantCode(t, "VARCHAR utf8", err, sqlStateBadChar)
	if !errors.Is(err, errCharDecode) {
		t.Fatalf("errors.Is(err, errCharDecode) is false: %v", err)
	}
}
