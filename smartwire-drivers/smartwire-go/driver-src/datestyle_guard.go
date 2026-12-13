package smartwire

import "strings"

// #488: the driver sets DateStyle ISO at connect and parses ISO date text
// only. A SQL SET DATESTYLE changes the text of every later DATE and
// TIMESTAMP, and the reads then fail with an unclear error, also for the next
// user of a pooled connection. The driver refuses the statement before the
// send, as the datestyle connect option already refuses other styles.

// errSetDatestyle is the error for a SET DATESTYLE statement.
var errSetDatestyle = &Error{Severity: "ERROR", Code: "0A000",
	Message: "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in the ISO style only, and another DateStyle makes it decode dates wrongly (#488); format a date in SQL with TO_CHAR"}

// setsDatestyle reports whether a statement of q is SET [SESSION | LOCAL]
// DATESTYLE. The name may be in double quotes (SET "datestyle"). Statements are split at a ';' outside literals, quoted
// identifiers and comments.
func setsDatestyle(q string) bool {
	start := true
	for i := 0; i < len(q); {
		if start {
			i = skipSpace(q, i)
			if i >= len(q) {
				return false
			}
			start = false
			w, j := nextWord(q, i)
			if w == "SET" {
				w, j = setName(q, j)
				if w == "SESSION" || w == "LOCAL" {
					w, _ = setName(q, j)
				}
				if w == "DATESTYLE" {
					return true
				}
			}
		}
		switch c := q[i]; {
		case c == '\'' || c == '"':
			j := i + 1
			for j < len(q) {
				if q[j] == c {
					if j+1 < len(q) && q[j+1] == c {
						j += 2
						continue
					}
					break
				}
				j++
			}
			i = j + 1
		case c == ';':
			start = true
			i++
		case c == '-' && i+1 < len(q) && q[i+1] == '-', c == '/' && i+1 < len(q) && q[i+1] == '*':
			// Skip the comment only. skipSpace would also skip a ';' after
			// it, and then "SELECT 1 /* c */; SET DATESTYLE SQL" would not
			// read the SET as the start of a statement.
			i = skipComment(q, i)
		default:
			i++
		}
	}
	return false
}

// setName returns the word after SET (or after SET SESSION) in upper case,
// and the index after it. QUOTED SET NAME (review of #1126): NPS accepts
// SET "DATESTYLE" TO 'SQL' and SET "datestyle" TO 'SQL' (proven live on
// 7.2 and 11.2), and the date reads then break. So a double-quoted name is
// read by its content ("" is one quote) and compared without case, like
// the plain word. A quoted SESSION or LOCAL is a parameter name, not the
// keyword, so it comes back with a leading quote mark.
func setName(q string, i int) (string, int) {
	w, j := nextWord(q, i)
	if w != "" || j >= len(q) || q[j] != '"' {
		return w, j
	}
	var b strings.Builder
	for k := j + 1; k < len(q); k++ {
		if q[k] != '"' {
			b.WriteByte(q[k])
			continue
		}
		if k+1 < len(q) && q[k+1] == '"' {
			b.WriteByte('"')
			k++
			continue
		}
		name := strings.ToUpper(b.String())
		if name == "SESSION" || name == "LOCAL" {
			name = `"` + name
		}
		return name, k + 1
	}
	return "", len(q) // an unterminated quote: the server refuses the text
}
