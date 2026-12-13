//! The one rule for block comments and the one rule for line comments,
//! shared by every statement scanner of the driver.

/// `b[i..]` starts with `--`. Return the index of the character that ends
/// the comment: the first CR or LF after the `--`, or `b.len()` when the
/// comment runs to the end of the text.
///
/// NPS ends a `--` comment at the first CR OR LF (proven live on NPS 7.2 and
/// 11.2: `SELECT 1 AS a --x\r, 2 AS b` returns two columns). A scanner that
/// waits for LF only reads the text after a lone CR as a comment, while the
/// server runs it as SQL: a `;`, a `?` or a quote there would escape the
/// scanner. Every scanner calls this one function, so the rule is in one
/// place.
pub(crate) fn line_comment_end(b: &[u8], i: usize) -> usize {
    debug_assert!(b[i..].starts_with(b"--"));
    b[i + 2..].iter().position(|c| matches!(c, b'\r' | b'\n')).map_or(b.len(), |e| i + 2 + e)
}

/// `b[i..]` starts with `/*`. Return the index after the matching `*/`, or
/// `None` when the comment has no end.
///
/// NPS block comments NEST (proven live on NPS 7.2 and 11.2): in
/// `/* a /* b */ c */` the first `*/` closes only the inner comment. A
/// scanner that stops at the first `*/` would read `c */` as SQL text, so a
/// `;` or a `?` in it would count as code. Every scanner calls this one
/// function, so the depth is counted in one place.
pub(crate) fn skip_block_comment(b: &[u8], i: usize) -> Option<usize> {
    debug_assert!(b[i..].starts_with(b"/*"));
    let (mut depth, mut i) = (0usize, i);
    while i < b.len() {
        if b[i] == b'/' && b.get(i + 1) == Some(&b'*') { depth += 1; i += 2; }
        else if b[i] == b'*' && b.get(i + 1) == Some(&b'/') {
            depth -= 1;
            i += 2;
            if depth == 0 { return Some(i); }
        } else { i += 1; }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::skip_block_comment as skip;
    use super::line_comment_end as line_end;

    #[test]
    fn line_comment_ends_at_cr_or_lf() {
        assert_eq!(line_end(b"--a\rb", 0), 3);
        assert_eq!(line_end(b"--a\nb", 0), 3);
        assert_eq!(line_end(b"x --a\r\nb", 2), 5);
        assert_eq!(line_end(b"--abc", 0), 5);
        assert_eq!(line_end(b"--", 0), 2);
        assert_eq!(line_end(b"--\r", 0), 2);
    }

    #[test]
    fn nested_comments_are_counted() {
        assert_eq!(skip(b"/* a */x", 0), Some(7));
        assert_eq!(skip(b"/* a /* b */ c */x", 0), Some(17));
        assert_eq!(skip(b"/* a /* b */ c", 0), None);
        assert_eq!(skip(b"/* a /* b /* c */ */ d */", 0), Some(25));
        assert_eq!(skip(b"/* open", 0), None);
    }
}
