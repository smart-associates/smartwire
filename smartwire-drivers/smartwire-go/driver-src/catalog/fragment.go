package catalog

import (
	"errors"
	"fmt"
	"strings"
)

// The DDL rules put some catalog values into the DDL text as they are:
// a column default, a view definition, a type name, a procedure body. Such
// a value is text of an object that another user can own. A value that
// ends its place in the statement would make the "DDL of one object" run
// other SQL when the caller runs it. So the renderer checks each raw value
// before it puts it in, and refuses the object when a check fails.

// ErrUnsafeDDL is in the chain of the error of a DDL request that the
// renderer refused because a catalog value could end its statement.
var ErrUnsafeDDL = errors.New("a catalog value could end its place in the DDL text")

// CheckFragment checks a catalog value that goes into a statement as raw
// SQL text. It reads the text with the rules of the lexer of the driver
// ('...' literals and "..." names with a doubled quote, -- comments that
// end at a line end, block comments). It refuses:
//
//   - a ';' outside literals, names and comments: a second statement.
//     With finalSemicolon, one ';' at the end of the text is allowed (NPS
//     keeps a view definition with it);
//   - a literal, a quoted name or a block comment with no end: it would
//     take the text after the value into itself;
//   - a -- comment that runs to the end of the value, for the same reason;
//   - a NUL byte.
//
// Block comments nest on NPS (proved live on NPS 7.2 and 11.2): the text
// "/* a /* b */ ; */" is ONE comment. The scan counts the depth of "/*"
// and "*/", so a ';' or a quote inside a nested comment is data, and a
// comment that is closed fewer times than it is opened has no end.
func CheckFragment(text string, finalSemicolon bool) error {
	if strings.IndexByte(text, 0) >= 0 {
		return errors.New("a NUL byte")
	}
	n := len(text)
	for i := 0; i < n; {
		ch := text[i]
		switch {
		case ch == '\'' || ch == '"':
			i++
			for {
				if i >= n {
					if ch == '\'' {
						return errors.New("a string literal with no end")
					}
					return errors.New("a quoted name with no end")
				}
				if text[i] == ch {
					i++
					if i < n && text[i] == ch {
						i++
						continue
					}
					break
				}
				i++
			}
		case ch == '-' && i+1 < n && text[i+1] == '-':
			for i < n && text[i] != '\n' && text[i] != '\r' {
				i++
			}
			if i >= n {
				return errors.New("a -- comment that runs to the end of the value")
			}
		case ch == '/' && i+1 < n && text[i+1] == '*':
			// NPS block comments nest: count the depth.
			depth := 0
			for {
				if i >= n {
					return errors.New("a block comment with no end")
				}
				if text[i] == '/' && i+1 < n && text[i+1] == '*' {
					depth++
					i += 2
				} else if text[i] == '*' && i+1 < n && text[i+1] == '/' {
					depth--
					i += 2
					if depth == 0 {
						break
					}
				} else {
					i++
				}
			}
		case ch == ';':
			if !finalSemicolon || strings.TrimRight(text[i+1:], " \t\r\n") != "" {
				return fmt.Errorf("a ';' outside literals at byte offset %d: a second statement", i)
			}
			i++
		default:
			i++
		}
	}
	return nil
}

// bodyOpen and bodyClose are the marks of a procedure body in NPS DDL.
// Between them the text is not SQL: only the close mark ends it.
const (
	bodyOpen  = "BEGIN_PROC"
	bodyClose = "END_PROC"
)

// checkBody checks a value that a template puts between BEGIN_PROC and
// END_PROC. The body ends at the first END_PROC, in any case, so a body
// that holds that text would end early and the rest would run as SQL. The
// check refuses the text anywhere in the body, also inside a longer word:
// the word rule of the server is not assumed.
func checkBody(text string) error {
	if strings.IndexByte(text, 0) >= 0 {
		return errors.New("a NUL byte")
	}
	if strings.Contains(strings.ToUpper(text), bodyClose) {
		return errors.New("the text " + bodyClose + " inside the procedure body")
	}
	return nil
}
