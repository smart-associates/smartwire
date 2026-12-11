// Differential runner for smartwire-go (driver-src) through database/sql.
//
// usage: go run . TARGET_JSON CORPUS_JSON  -> result JSON on stdout
//
// It converts each value that database/sql returns to the canonical text
// form (testing/differential/README.md). It never reads the expected values
// and never repairs a driver value.
package main

import (
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"os"
	"strconv"
	"strings"
	"time"

	_ "github.com/smart-associates/smartwire/smartwire-drivers/smartwire-go/driver-src/v12"
)

type param struct {
	Type  string  `json:"type"`
	Value *string `json:"value"`
}
type tcase struct {
	ID     string  `json:"id"`
	Kind   string  `json:"kind"`
	SQL    string  `json:"sql"`
	Params []param `json:"params"`
}

func canonTime(t time.Time, dbType string) string {
	y, bc := t.Year(), ""
	if y <= 0 {
		y, bc = 1-y, " BC"
	}
	frac := ""
	if t.Nanosecond() != 0 {
		frac = fmt.Sprintf(".%09d", t.Nanosecond())
	}
	hms := fmt.Sprintf("%02d:%02d:%02d%s", t.Hour(), t.Minute(), t.Second(), frac)
	d := fmt.Sprintf("%04d-%02d-%02d", y, int(t.Month()), t.Day())
	switch dbType {
	case "DATE":
		return d + bc
	case "TIME":
		return hms
	case "TIMETZ":
		_, off := t.Zone()
		s := "+"
		if off < 0 {
			s, off = "-", -off
		}
		return fmt.Sprintf("%s%s%02d:%02d", hms, s, off/3600, off%3600/60)
	}
	return d + " " + hms + bc
}

func canon(v interface{}, dbType string) interface{} {
	switch x := v.(type) {
	case nil:
		return nil
	case bool:
		if x {
			return "true"
		}
		return "false"
	case int64:
		return strconv.FormatInt(x, 10)
	// database/sql drivers should return int64; the driver also returns
	// narrower integers. Show their value, not their Go type.
	case int32:
		return strconv.FormatInt(int64(x), 10)
	case int16:
		return strconv.FormatInt(int64(x), 10)
	case int8:
		return strconv.FormatInt(int64(x), 10)
	case uint8:
		return strconv.FormatInt(int64(x), 10)
	case float64:
		if dbType == "FLOAT4" {
			return strconv.FormatFloat(x, 'g', -1, 32)
		}
		return strconv.FormatFloat(x, 'g', -1, 64)
	case float32:
		return strconv.FormatFloat(float64(x), 'g', -1, 32)
	case time.Time:
		return canonTime(x, dbType)
	case []byte:
		// database/sql gives []byte for text and numeric too; only binary
		// types are bytes.
		if dbType == "VARBINARY" || dbType == "BYTEA" || dbType == "ST_GEOMETRY" {
			return hex.EncodeToString(x)
		}
		return string(x)
	case string:
		return x
	case *big.Int:
		return x.String()
	}
	return fmt.Sprintf("<%T>%v", v, v)
}

func readRows(rows *sql.Rows) ([][]interface{}, error) {
	cts, err := rows.ColumnTypes()
	if err != nil {
		return nil, err
	}
	out := [][]interface{}{}
	for rows.Next() {
		vals := make([]interface{}, len(cts))
		ptrs := make([]interface{}, len(cts))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, err
		}
		r := make([]interface{}, len(cts))
		for i, v := range vals {
			r[i] = canon(v, cts[i].DatabaseTypeName())
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func arg(p param) interface{} {
	if p.Value == nil {
		return nil
	}
	v := *p.Value
	switch {
	case strings.HasPrefix(p.Type, "int"):
		n, _ := strconv.ParseInt(v, 10, 64)
		return n
	case strings.HasPrefix(p.Type, "float"):
		f, _ := strconv.ParseFloat(v, 64)
		return f
	case p.Type == "bool":
		return v == "true"
	case p.Type == "date":
		t, _ := time.Parse("2006-01-02", v)
		return t
	case p.Type == "timestamp":
		t, _ := time.Parse("2006-01-02 15:04:05.999999", v)
		return t
	}
	return v // numeric and text as string
}

func errJSON(err error) map[string]interface{} {
	return map[string]interface{}{"error": map[string]interface{}{
		"type": fmt.Sprintf("%T", err), "sqlstate": nil, "message": err.Error()}}
}

func main() {
	var tgt struct {
		Host, User, Password, Database string
		Port                           int
	}
	var corpus struct {
		Cases []tcase `json:"cases"`
	}
	b, _ := os.ReadFile(os.Args[1])
	if err := json.Unmarshal(b, &tgt); err != nil {
		panic(err)
	}
	b, _ = os.ReadFile(os.Args[2])
	if err := json.Unmarshal(b, &corpus); err != nil {
		panic(err)
	}
	out := map[string]interface{}{"driver": "go"}
	cases := map[string]interface{}{}
	out["cases"] = cases
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	q := func(s string) string {
		return "'" + strings.ReplaceAll(strings.ReplaceAll(s, `\`, `\\`), "'", `\'`) + "'"
	}
	dsn := fmt.Sprintf("host=%s port=%d dbname=%s user=%s password=%s",
		q(tgt.Host), tgt.Port, q(tgt.Database), q(tgt.User), q(tgt.Password))
	db, err := sql.Open("smartwire", dsn)
	if err == nil {
		db.SetMaxOpenConns(1)
		err = db.Ping()
	}
	if err != nil {
		out["connect_error"] = errJSON(err)["error"]
		enc.Encode(out)
		return
	}
	defer db.Close()
	for _, c := range corpus.Cases {
		args := []interface{}{}
		for _, p := range c.Params {
			args = append(args, arg(p))
		}
		rows, err := db.Query(c.SQL, args...)
		if err != nil {
			cases[c.ID] = errJSON(err)
			continue
		}
		sets := []interface{}{}
		var rerr error
		for {
			r, e := readRows(rows)
			if e != nil {
				rerr = e
				break
			}
			sets = append(sets, r)
			if c.Kind != "multi" || !rows.NextResultSet() {
				break
			}
		}
		if e := rows.Close(); rerr == nil && e != nil {
			rerr = e
		}
		switch {
		case rerr != nil:
			cases[c.ID] = errJSON(rerr)
		case c.Kind == "multi":
			cases[c.ID] = map[string]interface{}{"resultsets": sets}
		default:
			cases[c.ID] = map[string]interface{}{"rows": sets[0]}
		}
	}
	enc.Encode(out)
}
