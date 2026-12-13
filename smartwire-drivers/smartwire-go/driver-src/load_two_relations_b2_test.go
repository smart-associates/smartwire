package smartwire

import (
	"errors"
	"strings"
	"testing"
)

// The review of PR #1113, NOTE 3: a temporary table of this session and a
// permanent table of another session with the same name both answer the
// columns query (live on 11.2). The load refuses, names both relation
// types, and sends no INSERT.
func TestLoadRefusesTwoRelationsOfOneName_B2(t *testing.T) {
	f := newLoadFake()
	f.addTable("ADMIN", "ICX_DUP", "TABLE", fakeDef{"A", "INTEGER"}, fakeDef{"B", "INTEGER"})
	f.shadow = map[fakeKey][]fakeDef{{"ADMIN", "ICX_DUP"}: {{"X", "VARCHAR(3)"}}}
	c := loadConn(t, f, nil)
	_, err := LoadRows(bctx, c, "ICX_DUP", [][]any{{1, 2}}, nil)
	if !errors.Is(err, ErrLoadArgument) || !strings.Contains(err.Error(), "a TABLE and a TEMP TABLE") {
		t.Fatalf("err %v, want ErrLoadArgument that names both", err)
	}
	// The same relation type twice (two attnum 1) is refused too.
	f.addTable("ADMIN", "ICX_DUP2", "TABLE", fakeDef{"A", "INTEGER"})
	f.shadow = map[fakeKey][]fakeDef{{"ADMIN", "ICX_DUP2"}: {{"X", "INTEGER"}}}
	f.kinds[fakeKey{"ADMIN", "ICX_DUP2"}] = "TEMP TABLE"
	_, err = LoadRows(bctx, c, "ICX_DUP2", [][]any{{1}}, nil)
	if !errors.Is(err, ErrLoadArgument) {
		t.Fatalf("same type twice: err %v", err)
	}
	if len(f.inserts) != 0 || len(f.created) != 0 {
		t.Fatalf("sent %q %q", f.inserts, f.created)
	}
	// One relation loads.
	f.shadow = nil
	if res, err := LoadRows(bctx, c, "ICX_DUP", [][]any{{1, 2}}, nil); err != nil || res.Inserted != 1 {
		t.Fatalf("%+v %v", res, err)
	}
}
