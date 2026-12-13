package catalog

// Keys must tell "no such table" from "a table with no keys". The key
// queries give no row in both cases, so Keys reads the table query first
// (as the Python, Rust, Node and .NET drivers do). A missing table is an
// error that wraps ErrNotFound, never four empty lists.

import (
	"database/sql/driver"
	"errors"
	"reflect"
	"strings"
	"testing"
)

func keysServer(t *testing.T, tableExists bool, sent *[]string) *Catalog {
	return open1012(t, func(q string, _ []driver.Value) (*fakeAnswer, error) {
		cols := columnsOf(t, q)
		if strings.EqualFold(strings.Join(cols, ","), strings.Join(tableColumns, ",")) {
			*sent = append(*sent, "table")
			if tableExists {
				return answer(tableColumns, tableRow("T", "TABLE")), nil
			}
			return answer(tableColumns), nil
		}
		*sent = append(*sent, "key")
		return answer(cols), nil // no key rows
	})
}

func TestKeysOfMissingTableIsNotFound_B2(t *testing.T) {
	var sent []string
	cat := keysServer(t, false, &sent)
	k, err := cat.Keys(ctx, "", "S", "T")
	if !errors.Is(err, ErrNotFound) || k != nil {
		t.Fatalf("Keys = %v, %v; want ErrNotFound and no keys", k, err)
	}
	if !reflect.DeepEqual(sent, []string{"table"}) {
		t.Fatalf("queries %v; want the table query first and no key query", sent)
	}
}

func TestKeysOfTableWithNoKeysIsEmpty_B2(t *testing.T) {
	var sent []string
	cat := keysServer(t, true, &sent)
	k, err := cat.Keys(ctx, "", "S", "T")
	if err != nil {
		t.Fatal(err)
	}
	for name, rows := range map[string][]Row{"primary": k.Primary, "unique": k.Unique, "foreign": k.Foreign, "referencing": k.Referencing} {
		if rows == nil || len(rows) != 0 {
			t.Errorf("%s: %v, want an empty list that is not nil", name, rows)
		}
	}
	if !reflect.DeepEqual(sent, []string{"table", "key", "key", "key", "key"}) {
		t.Fatalf("queries %v", sent)
	}
}
