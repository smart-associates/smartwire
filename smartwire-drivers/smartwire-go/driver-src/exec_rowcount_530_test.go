package smartwire

import "testing"

// #530: Exec of several statements reported the count of the last one only.
// RowsAffected is now the total of the INSERT, UPDATE and DELETE statements.
func TestExecMultiStatementRowTotal530(t *testing.T) {
	for _, tc := range []struct {
		name string
		tags []string
		want int64
	}{
		{"3 inserts", []string{"INSERT 0 1", "INSERT 0 1", "INSERT 0 1"}, 3},
		{"update then delete", []string{"UPDATE 4", "DELETE 2"}, 6},
		{"delete then select", []string{"DELETE 7", "SELECT 1"}, 7},
		{"one select", []string{"SELECT 5"}, 5},
		{"ddl only", []string{"CREATE TABLE"}, 0},
	} {
		var parts [][]byte
		for _, tg := range tc.tags {
			parts = append(parts, wireTag(tg))
		}
		parts = append(parts, wireReady())
		cn, _ := scriptedConn(parts...)
		var n int64
		err := guarded(t, tc.name, cn, func() error {
			r, err := cn.Exec("x", nil)
			if err != nil {
				return err
			}
			n, err = r.RowsAffected()
			return err
		})
		if err != nil || n != tc.want {
			t.Errorf("%s: RowsAffected = %d, %v; want %d", tc.name, n, err, tc.want)
		}
	}
}
