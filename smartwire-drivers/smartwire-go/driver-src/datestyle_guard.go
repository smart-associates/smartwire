package smartwire

// #488: the driver sets DateStyle ISO at connect and parses ISO date text
// only. A SQL SET DATESTYLE changes the text of every later DATE and
// TIMESTAMP, and the reads then fail with an unclear error, also for the next
// user of a pooled connection. The driver refuses the statement before the
// send, as the datestyle connect option already refuses other styles.

// errSetDatestyle is the error for a SET DATESTYLE statement.
var errSetDatestyle = &Error{Severity: "ERROR", Code: "0A000",
	Message: "SET DATESTYLE is refused: the driver reads DATE and TIMESTAMP text in the ISO style only, and another DateStyle makes it decode dates wrongly (#488); format a date in SQL with TO_CHAR"}

// setsDatestyle reports whether a statement of q is SET [SESSION | LOCAL]
// DATESTYLE. Statements are split at a ';' outside literals, quoted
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
				w, j = nextWord(q, j)
				if w == "SESSION" || w == "LOCAL" {
					w, _ = nextWord(q, j)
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
