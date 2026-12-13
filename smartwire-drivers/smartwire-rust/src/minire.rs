//! A small regular-expression matcher for the patterns of
//! `bulk-load.json` (CATALOG-AND-LOAD.md section 7.3).
//!
//! The crate has no runtime dependency, so it has no regex crate. The rules
//! file keeps its patterns to the features that every language has (the
//! gate `packaging/bulk_load.py` refuses `\d`, `(?` and backreferences):
//! `^`, `$`, `.`, a literal, an escaped character, a class `[...]` with
//! ranges and `^`, a group `( | )`, and the quantifiers `?`, `*`, `+`,
//! `{n}`, `{n,}` and `{n,m}`. This module matches exactly that set and
//! refuses every other feature with an error, never a guess.
//!
//! Semantics, as Python `re` with `re.S` reads these patterns: `.` matches
//! every character (newlines too); `$` matches only at the end of the text;
//! quantifiers are greedy with backtracking. [`Regex::full_match`] is
//! `re.fullmatch` and [`Regex::prefix_match`] is `re.match`.

#[derive(Debug, Clone)]
enum Node {
    Lit(char),
    Any,
    Class { ranges: Vec<(char, char)>, negated: bool },
    Start,
    End,
    Group(Vec<Vec<Node>>),
    Repeat { node: Box<Node>, min: usize, max: Option<usize> },
}

impl Node {
    /// True for a node that matches exactly one character.
    fn is_single(&self) -> bool { matches!(self, Node::Lit(_) | Node::Any | Node::Class { .. }) }
}

/// One compiled pattern.
#[derive(Debug, Clone)]
pub(crate) struct Regex {
    alts: Vec<Vec<Node>>,
    ignore_case: bool,
}

struct Parser<'a> { p: &'a [char], i: usize, pattern: &'a str }

impl Parser<'_> {
    fn fail(&self, what: &str) -> String {
        format!("the pattern {:?} {what} (at character {})", self.pattern, self.i + 1)
    }

    fn alts(&mut self, depth: usize) -> Result<Vec<Vec<Node>>, String> {
        let mut out = vec![self.seq(depth)?];
        while self.p.get(self.i) == Some(&'|') {
            self.i += 1;
            out.push(self.seq(depth)?);
        }
        Ok(out)
    }

    fn seq(&mut self, depth: usize) -> Result<Vec<Node>, String> {
        let mut out = Vec::new();
        while let Some(&c) = self.p.get(self.i) {
            if c == '|' || c == ')' { break; }
            let atom = self.atom(depth)?;
            out.push(self.quantified(atom)?);
        }
        Ok(out)
    }

    fn atom(&mut self, depth: usize) -> Result<Node, String> {
        let c = self.p[self.i];
        self.i += 1;
        Ok(match c {
            '^' => Node::Start,
            '$' => Node::End,
            '.' => Node::Any,
            '(' => {
                if self.p.get(self.i) == Some(&'?') { return Err(self.fail("uses '(?', which this reader does not support")); }
                if depth > 32 { return Err(self.fail("nests groups too deep")); }
                let alts = self.alts(depth + 1)?;
                if self.p.get(self.i) != Some(&')') { return Err(self.fail("has a '(' with no ')'")); }
                self.i += 1;
                Node::Group(alts)
            }
            ')' => return Err(self.fail("has a ')' with no '('")),
            '[' => self.class()?,
            '\\' => Node::Lit(self.escaped()?),
            '*' | '+' | '?' | '{' => return Err(self.fail("has a quantifier with nothing before it")),
            other => Node::Lit(other),
        })
    }

    /// The character after a backslash. A letter or a digit is a class
    /// (`\d`, `\w`), an anchor (`\b`) or a backreference (`\1`) in other
    /// readers: refused. `\n`, `\r` and `\t` are the control characters.
    fn escaped(&mut self) -> Result<char, String> {
        let Some(&c) = self.p.get(self.i) else { return Err(self.fail("ends with a backslash")); };
        self.i += 1;
        match c {
            'n' => Ok('\n'),
            'r' => Ok('\r'),
            't' => Ok('\t'),
            c if c.is_ascii_alphanumeric() => Err(self.fail(&format!("uses \\{c}, which this reader does not support"))),
            c => Ok(c),
        }
    }

    fn class(&mut self) -> Result<Node, String> {
        let negated = self.p.get(self.i) == Some(&'^');
        if negated { self.i += 1; }
        let mut ranges = Vec::new();
        let mut first = true;
        loop {
            let Some(&c) = self.p.get(self.i) else { return Err(self.fail("has a '[' with no ']'")); };
            self.i += 1;
            if c == ']' && !first { break; }
            first = false;
            let lo = if c == '\\' { self.escaped()? } else { c };
            if self.p.get(self.i) == Some(&'-') && self.p.get(self.i + 1).is_some_and(|n| *n != ']') {
                self.i += 1;
                let h = self.p[self.i];
                self.i += 1;
                let hi = if h == '\\' { self.escaped()? } else { h };
                if hi < lo { return Err(self.fail("has a range whose end is before its start")); }
                ranges.push((lo, hi));
            } else {
                ranges.push((lo, lo));
            }
        }
        Ok(Node::Class { ranges, negated })
    }

    fn number(&mut self) -> Option<usize> {
        let start = self.i;
        while self.p.get(self.i).is_some_and(|c| c.is_ascii_digit()) { self.i += 1; }
        if self.i == start { return None; }
        self.p[start..self.i].iter().collect::<String>().parse().ok()
    }

    fn quantified(&mut self, atom: Node) -> Result<Node, String> {
        let (min, max) = match self.p.get(self.i) {
            Some('*') => { self.i += 1; (0, None) }
            Some('+') => { self.i += 1; (1, None) }
            Some('?') => { self.i += 1; (0, Some(1)) }
            Some('{') => {
                self.i += 1;
                let min = self.number().ok_or_else(|| self.fail("has a '{' with no count"))?;
                let max = if self.p.get(self.i) == Some(&',') {
                    self.i += 1;
                    self.number()
                } else { Some(min) };
                if self.p.get(self.i) != Some(&'}') { return Err(self.fail("has a '{' with no '}'")); }
                self.i += 1;
                if max.is_some_and(|m| m < min) { return Err(self.fail("has a count whose maximum is below its minimum")); }
                (min, max)
            }
            _ => return Ok(atom),
        };
        if matches!(self.p.get(self.i), Some('?' | '+' | '*' | '{')) {
            return Err(self.fail("has a lazy, possessive or second quantifier, which this reader does not support"));
        }
        if matches!(atom, Node::Start | Node::End) { return Err(self.fail("puts a quantifier on an anchor")); }
        Ok(Node::Repeat { node: Box::new(atom), min, max })
    }
}

impl Regex {
    /// Compile `pattern`. `ignore_case` compares each character in upper
    /// and in lower case (the `ignore_case` flag of a rules row).
    pub(crate) fn new(pattern: &str, ignore_case: bool) -> Result<Regex, String> {
        let chars: Vec<char> = pattern.chars().collect();
        let mut p = Parser { p: &chars, i: 0, pattern };
        let alts = p.alts(0)?;
        if p.i != chars.len() { return Err(p.fail("has a ')' with no '('")); }
        Ok(Regex { alts, ignore_case })
    }

    /// True when the pattern matches the WHOLE text (`re.fullmatch`).
    pub(crate) fn full_match(&self, text: &str) -> bool {
        let t: Vec<char> = text.chars().collect();
        self.alts.iter().any(|a| self.m(a, 0, &t, &|j| j == t.len()))
    }

    /// True when the pattern matches at the start of the text (`re.match`).
    pub(crate) fn prefix_match(&self, text: &str) -> bool {
        let t: Vec<char> = text.chars().collect();
        self.alts.iter().any(|a| self.m(a, 0, &t, &|_| true))
    }

    fn one(&self, n: &Node, c: char) -> bool {
        let same = |a: char, b: char| a == b || (self.ignore_case && fold_eq(a, b));
        match n {
            Node::Lit(l) => same(*l, c),
            Node::Any => true,
            Node::Class { ranges, negated } => {
                let hit = |x: char| ranges.iter().any(|(lo, hi)| *lo <= x && x <= *hi);
                let mut found = hit(c);
                if !found && self.ignore_case {
                    found = c.to_lowercase().any(hit) || c.to_uppercase().any(hit);
                }
                found != *negated
            }
            _ => false,
        }
    }

    /// Match `seq` at `i`, then call `k` with the end position. Backtracks
    /// through the alternatives and the counts of each quantifier.
    fn m(&self, seq: &[Node], i: usize, t: &[char], k: &dyn Fn(usize) -> bool) -> bool {
        let Some((first, rest)) = seq.split_first() else { return k(i); };
        match first {
            Node::Start => i == 0 && self.m(rest, i, t, k),
            Node::End => i == t.len() && self.m(rest, i, t, k),
            Node::Group(alts) => alts.iter().any(|a| self.m(a, i, t, &|j| self.m(rest, j, t, k))),
            Node::Repeat { node, min, max } if node.is_single() => {
                // One character per step: count the run, then give back one
                // at a time. No recursion per character, so a long value
                // cannot exhaust the stack.
                let limit = max.unwrap_or(usize::MAX);
                let mut n = 0;
                while n < limit && i + n < t.len() && self.one(node, t[i + n]) { n += 1; }
                if n < *min { return false; }
                (*min..=n).rev().any(|c| self.m(rest, i + c, t, k))
            }
            Node::Repeat { node, min, max } => self.rep(node, *min, *max, 0, rest, i, t, k),
            single => i < t.len() && self.one(single, t[i]) && self.m(rest, i + 1, t, k),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn rep(&self, node: &Node, min: usize, max: Option<usize>, count: usize, rest: &[Node], i: usize, t: &[char],
           k: &dyn Fn(usize) -> bool) -> bool {
        let more = max.is_none_or(|m| count < m)
            && self.m(std::slice::from_ref(node), i, t, &|j| {
                // An empty match cannot repeat: it would loop for ever.
                j != i && self.rep(node, min, max, count + 1, rest, j, t, k)
            });
        more || (count >= min && self.m(rest, i, t, k))
    }
}

fn fold_eq(a: char, b: char) -> bool {
    a.to_lowercase().eq(b.to_lowercase()) || a.to_uppercase().eq(b.to_uppercase())
}

#[cfg(test)]
mod tests {
    use super::Regex;

    fn full(p: &str, t: &str) -> bool { Regex::new(p, false).unwrap().full_match(t) }

    /// Every pattern of the shipped bulk-load.json, with values that match
    /// and values that do not, as Python re.fullmatch / re.match read them.
    #[test]
    fn the_patterns_of_the_rules_file() {
        let int = "^[+-]?(0|[1-9][0-9]*)$";
        for (t, want) in [("0", true), ("-12", true), ("+7", true), ("00123", false), ("1.5", false), ("", false),
                          ("12\n", false), ("1 ", false)] {
            assert_eq!(full(int, t), want, "{t:?}");
        }
        let dec = "^[+-]?(0|[1-9][0-9]*)\\.[0-9]+$";
        assert!(full(dec, "1.50") && full(dec, "-0.25") && !full(dec, "1.") && !full(dec, ".5") && !full(dec, "1e5"));
        let flt = "^[+-]?(0|[1-9][0-9]*)(\\.[0-9]+)?[eE][+-]?[0-9]+$";
        assert!(full(flt, "1e-07") && full(flt, "1.5E+300") && !full(flt, "1.5") && !full(flt, "e5"));
        let ts = "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?$";
        assert!(full(ts, "2024-01-02 03:04:05") && full(ts, "2024-01-02 03:04:05.123456"));
        assert!(!full(ts, "2024-01-02 03:04:05.1234567") && !full(ts, "2024-01-02T03:04:05") && !full(ts, "2024-01-02"));
        assert!(full("^.*$", "") && full("^.*$", "a\nb\r") && full("^.*$", &"x".repeat(100_000)));
        let enc = Regex::new("^(NATIONAL CHARACTER|NCHAR|NVARCHAR)", false).unwrap();
        assert!(enc.prefix_match("NATIONAL CHARACTER VARYING(20)") && enc.prefix_match("NVARCHAR(5)"));
        assert!(!enc.prefix_match("CHARACTER VARYING(20)"));
        let json = Regex::new("^(JSON|JSONB|JSONPATH)$", false).unwrap();
        assert!(json.prefix_match("JSONB") && json.prefix_match("JSON") && !json.prefix_match("JSONX"));
        let inf = Regex::new("^[+-]?(inf|infinity)$", true).unwrap();
        assert!(inf.full_match("inf") && inf.full_match("-Infinity") && inf.full_match("INF") && !inf.full_match("nan"));
    }

    /// A feature outside the set is an error, never a guess.
    #[test]
    fn unsupported_features_are_refused() {
        for p in ["\\d+", "(?i)a", "(a)\\1", "a*?", "[a", "(a", "a)", "*a", "a{2,1}", "\\w", "^*"] {
            assert!(Regex::new(p, false).is_err(), "{p:?}");
        }
    }

    #[test]
    fn groups_quantifiers_and_classes() {
        assert!(full("(ab|a)c", "ac") && full("(ab|a)c", "abc") && !full("(ab|a)c", "abbc"));
        assert!(full("(a|b){2,3}", "aba") && !full("(a|b){2,3}", "a") && !full("(a|b){2,3}", "abab"));
        assert!(full("[^0-9]+", "ab") && !full("[^0-9]+", "a1"));
        assert!(full("a\\.b", "a.b") && !full("a\\.b", "axb"));
        assert!(full("[]a]+", "]a]") && full("[a-]+", "a-a"));
        assert!(full("(a*)*b", "aaab"), "an empty repeat must not loop for ever");
    }
}
