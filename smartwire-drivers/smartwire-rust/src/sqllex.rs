//! The one rule for block comments, shared by every statement scanner of
//! the driver.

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

    #[test]
    fn nested_comments_are_counted() {
        assert_eq!(skip(b"/* a */x", 0), Some(7));
        assert_eq!(skip(b"/* a /* b */ c */x", 0), Some(17));
        assert_eq!(skip(b"/* a /* b */ c", 0), None);
        assert_eq!(skip(b"/* a /* b /* c */ */ d */", 0), Some(25));
        assert_eq!(skip(b"/* open", 0), None);
    }
}
