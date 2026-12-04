use super::{Node, NodeKind, ScalarStyle, MAX_DEPTH};

pub struct Parser<'a> {
    pub src: &'a str,
    pub bytes: &'a [u8],
    pub pos: usize,
}

impl<'a> Parser<'a> {
    pub fn new(src: &'a str) -> Self {
        Self { src, bytes: src.as_bytes(), pos: 0 }
    }

    pub fn eof(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    pub fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    pub fn peek_at(&self, offset: usize) -> Option<u8> {
        self.bytes.get(self.pos + offset).copied()
    }

    pub fn rest(&self) -> &'a str {
        &self.src[self.pos..]
    }

    pub fn skip_spaces(&mut self) {
        while let Some(b' ' | b'\t') = self.peek() {
            self.pos += 1;
        }
    }

    pub fn skip_comment_to_eol(&mut self) {
        if self.peek() == Some(b'#') {
            while let Some(b) = self.peek() {
                if b == b'\n' {
                    break;
                }
                self.pos += 1;
            }
        }
    }

    pub fn skip_line_rest(&mut self) {
        self.skip_spaces();
        self.skip_comment_to_eol();
        if self.peek() == Some(b'\n') {
            self.pos += 1;
        }
    }

    pub fn skip_blank_and_comments(&mut self) {
        loop {
            let line_start = self.pos;
            self.skip_spaces();
            match self.peek() {
                Some(b'\n') => {
                    self.pos += 1;
                }
                Some(b'#') => {
                    self.skip_comment_to_eol();
                    if self.peek() == Some(b'\n') {
                        self.pos += 1;
                    }
                }
                None => break,
                _ => {
                    self.pos = line_start;
                    break;
                }
            }
        }
    }

    pub fn column(&self) -> usize {
        let mut i = self.pos;
        while i > 0 && self.bytes[i - 1] != b'\n' {
            i -= 1;
        }
        self.pos - i
    }

    pub fn peek_indent_of_current_line(&self) -> Option<usize> {
        let mut i = self.pos;
        let mut indent = 0;
        while i < self.bytes.len() && self.bytes[i] == b' ' {
            indent += 1;
            i += 1;
        }
        if i >= self.bytes.len() || self.bytes[i] == b'\n' || self.bytes[i] == b'#' {
            None
        } else {
            Some(indent)
        }
    }

    pub fn is_doc_marker_at(&self, pos: usize) -> bool {
        let rem = &self.src[pos..];
        for marker in ["---", "..."] {
            if let Some(after) = rem.strip_prefix(marker) {
                if after.is_empty()
                    || matches!(after.as_bytes()[0], b' ' | b'\t' | b'\n')
                {
                    return true;
                }
            }
        }
        false
    }

    pub fn parse_single_quoted(&mut self) -> Result<String, String> {
        self.pos += 1; // opening '
        let mut out = String::new();
        while let Some(b) = self.peek() {
            if b == b'\'' {
                if self.peek_at(1) == Some(b'\'') {
                    out.push('\'');
                    self.pos += 2;
                } else {
                    self.pos += 1;
                    return Ok(out);
                }
            } else if b == b'\n' {
                self.pos += 1;
                while self.peek() == Some(b' ') || self.peek() == Some(b'\t') {
                    self.pos += 1;
                }
                if self.peek() == Some(b'\n') {
                    while self.peek() == Some(b'\n') {
                        out.push('\n');
                        self.pos += 1;
                        while self.peek() == Some(b' ') || self.peek() == Some(b'\t') {
                            self.pos += 1;
                        }
                    }
                } else {
                    out.push(' ');
                }
            } else {
                let ch = self.rest().chars().next().unwrap();
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err("Unterminated single-quoted YAML scalar.".into())
    }

    pub fn parse_double_quoted(&mut self) -> Result<String, String> {
        self.pos += 1; // opening "
        let mut out = String::new();
        while !self.eof() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = self
                    .peek()
                    .ok_or_else(|| "Unterminated escape in double-quoted YAML scalar.".to_owned())?;
                self.pos += 1;
                match esc {
                    b'0' => out.push('\0'),
                    b'a' => out.push('\x07'),
                    b'b' => out.push('\x08'),
                    b't' | b'\t' => out.push('\t'),
                    b'n' => out.push('\n'),
                    b'v' => out.push('\x0b'),
                    b'f' => out.push('\x0c'),
                    b'r' => out.push('\r'),
                    b'e' => out.push('\x1b'),
                    b' ' => out.push(' '),
                    b'"' => out.push('"'),
                    b'/' => out.push('/'),
                    b'\\' => out.push('\\'),
                    b'N' => out.push('\u{0085}'),
                    b'_' => out.push('\u{00A0}'),
                    b'L' => out.push('\u{2028}'),
                    b'P' => out.push('\u{2029}'),
                    b'\n' => {
                        while matches!(self.peek(), Some(b' ' | b'\t')) {
                            self.pos += 1;
                        }
                    }
                    b'x' => out.push(self.read_hex_char(2)?),
                    b'u' => out.push(self.read_hex_char(4)?),
                    b'U' => out.push(self.read_hex_char(8)?),
                    _ => return Err("Unsupported escape sequence in YAML double-quoted scalar.".into()),
                }
            } else if b == b'\n' {
                self.pos += 1;
                while matches!(self.peek(), Some(b' ' | b'\t')) {
                    self.pos += 1;
                }
                out.push(' ');
            } else {
                let ch = self.rest().chars().next().unwrap();
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err("Unterminated double-quoted YAML scalar.".into())
    }

    fn read_hex_char(&mut self, digits: usize) -> Result<char, String> {
        if self.pos + digits > self.bytes.len() {
            return Err("Incomplete hex escape in YAML scalar.".into());
        }
        let slice = &self.src[self.pos..self.pos + digits];
        let val = u32::from_str_radix(slice, 16)
            .map_err(|_| "Invalid hex escape in YAML scalar.".to_owned())?;
        self.pos += digits;
        char::from_u32(val).ok_or_else(|| "Invalid Unicode code point in YAML scalar.".to_owned())
    }

    pub fn parse_block_scalar(&mut self, parent_indent: isize) -> Result<(String, ScalarStyle), String> {
        let style = match self.peek() {
            Some(b'|') => ScalarStyle::Literal,
            Some(b'>') => ScalarStyle::Folded,
            _ => return Err("Expected block scalar indicator.".into()),
        };
        self.pos += 1;
        let mut chomp: i8 = 0; // -1 strip, 0 clip, +1 keep
        let mut explicit_indent: Option<usize> = None;
        for _ in 0..2 {
            match self.peek() {
                Some(b'-') => { chomp = -1; self.pos += 1; }
                Some(b'+') => { chomp = 1; self.pos += 1; }
                Some(d @ b'1'..=b'9') => {
                    explicit_indent = Some((d - b'0') as usize);
                    self.pos += 1;
                }
                _ => break,
            }
        }
        self.skip_spaces();
        self.skip_comment_to_eol();
        match self.peek() {
            Some(b'\n') => self.pos += 1,
            None => return Ok((String::new(), style)),
            _ => return Err("Unexpected characters in block scalar header.".into()),
        }

        let mut content_indent: Option<usize> = explicit_indent
            .map(|n| (parent_indent.max(0) as usize) + n);
        let mut raw_lines: Vec<Option<&'a str>> = Vec::new();

        while !self.eof() {
            let line_start = self.pos;
            let mut spaces = 0;
            while self.peek() == Some(b' ') {
                spaces += 1;
                self.pos += 1;
            }
            if self.peek() == Some(b'\n') {
                self.pos += 1;
                raw_lines.push(None);
                continue;
            }
            if self.eof() {
                break;
            }
            if content_indent.is_none() {
                if (spaces as isize) <= parent_indent {
                    self.pos = line_start;
                    break;
                }
                content_indent = Some(spaces);
            }
            let req = content_indent.unwrap();
            if spaces < req {
                self.pos = line_start;
                break;
            }
            let text_start = line_start + req;
            while let Some(b) = self.peek() {
                if b == b'\n' {
                    break;
                }
                self.pos += 1;
            }
            let text_end = self.pos;
            if self.peek() == Some(b'\n') {
                self.pos += 1;
            }
            raw_lines.push(Some(&self.src[text_start..text_end]));
        }

        let mut trailing_blanks = 0;
        while raw_lines.last() == Some(&None) {
            raw_lines.pop();
            trailing_blanks += 1;
        }
        let mut out = String::new();
        if style == ScalarStyle::Literal {
            for (i, line) in raw_lines.iter().enumerate() {
                if i > 0 {
                    out.push('\n');
                }
                if let Some(text) = line {
                    out.push_str(text);
                }
            }
        } else {
            let mut prev_non_empty = false;
            let mut pending_blanks = 0usize;
            for line in &raw_lines {
                match line {
                    None => pending_blanks += 1,
                    Some(text) => {
                        if pending_blanks > 0 {
                            for _ in 0..pending_blanks {
                                out.push('\n');
                            }
                            pending_blanks = 0;
                        } else if prev_non_empty {
                            out.push(' ');
                        }
                        out.push_str(text);
                        prev_non_empty = true;
                    }
                }
            }
        }
        match chomp {
            -1 => {}
            0 => {
                if !raw_lines.is_empty() {
                    out.push('\n');
                }
            }
            _ => {
                if !raw_lines.is_empty() {
                    out.push('\n');
                }
                for _ in 0..trailing_blanks {
                    out.push('\n');
                }
            }
        }
        Ok((out, style))
    }

    pub fn read_word(&mut self) -> String {
        let start = self.pos;
        while let Some(b) = self.peek() {
            if matches!(
                b,
                b' ' | b'\t' | b'\n' | b',' | b'[' | b']' | b'{' | b'}'
            ) {
                break;
            }
            self.pos += 1;
        }
        self.src[start..self.pos].to_owned()
    }

    pub fn parse_props(&mut self) -> Result<(Option<String>, Option<String>), String> {
        let mut anchor = None;
        let mut tag = None;
        loop {
            self.skip_spaces();
            match self.peek() {
                Some(b'&') => {
                    self.pos += 1;
                    let name = self.read_word();
                    if name.is_empty() {
                        return Err("Empty YAML anchor name.".into());
                    }
                    anchor = Some(name);
                }
                Some(b'!') => {
                    let t = self.read_word();
                    tag = Some(t);
                }
                _ => break,
            }
        }
        Ok((anchor, tag))
    }

    pub fn parse_flow_node(&mut self, depth: usize) -> Result<Node, String> {
        if depth >= MAX_DEPTH {
            return Err("YAML nesting depth exceeded.".into());
        }
        self.skip_flow_ws();
        let (anchor, tag) = self.parse_props()?;
        self.skip_flow_ws();
        let mut node = match self.peek() {
            Some(b'[') => self.parse_flow_seq(depth + 1)?,
            Some(b'{') => self.parse_flow_map(depth + 1)?,
            Some(b'*') => {
                self.pos += 1;
                let name = self.read_word();
                if name.is_empty() {
                    return Err("Empty YAML alias name.".into());
                }
                Node { anchor: None, tag: None, kind: NodeKind::Alias(name) }
            }
            Some(b'\'') => Node {
                anchor: None,
                tag: None,
                kind: NodeKind::Scalar(self.parse_single_quoted()?, ScalarStyle::Single),
            },
            Some(b'"') => Node {
                anchor: None,
                tag: None,
                kind: NodeKind::Scalar(self.parse_double_quoted()?, ScalarStyle::Double),
            },
            _ => {
                let s = self.read_flow_plain(false);
                Node { anchor: None, tag: None, kind: NodeKind::Scalar(s, ScalarStyle::Plain) }
            }
        };
        if anchor.is_some() { node.anchor = anchor; }
        if tag.is_some() { node.tag = tag; }
        Ok(node)
    }

    fn skip_flow_ws(&mut self) {
        loop {
            while matches!(self.peek(), Some(b' ' | b'\t' | b'\n')) {
                self.pos += 1;
            }
            if self.peek() == Some(b'#') {
                self.skip_comment_to_eol();
            } else {
                break;
            }
        }
    }

    fn parse_flow_seq(&mut self, depth: usize) -> Result<Node, String> {
        self.pos += 1; // [
        let mut items = Vec::new();
        loop {
            self.skip_flow_ws();
            if self.peek() == Some(b']') {
                self.pos += 1;
                return Ok(Node { anchor: None, tag: None, kind: NodeKind::Sequence(items, true) });
            }
            if self.eof() {
                return Err("Unterminated YAML flow sequence.".into());
            }
            items.push(self.parse_flow_node(depth)?);
            self.skip_flow_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Node { anchor: None, tag: None, kind: NodeKind::Sequence(items, true) });
                }
                _ => return Err("Expected ',' or ']' in YAML flow sequence.".into()),
            }
        }
    }

    fn parse_flow_map(&mut self, depth: usize) -> Result<Node, String> {
        self.pos += 1; // {
        let mut pairs = Vec::new();
        loop {
            self.skip_flow_ws();
            if self.peek() == Some(b'}') {
                self.pos += 1;
                return Ok(Node { anchor: None, tag: None, kind: NodeKind::Mapping(pairs, true) });
            }
            if self.eof() {
                return Err("Unterminated YAML flow mapping.".into());
            }
            let (ka, kt) = self.parse_props()?;
            self.skip_flow_ws();
            let key = match self.peek() {
                Some(b'\'') => Node {
                    anchor: ka, tag: kt,
                    kind: NodeKind::Scalar(self.parse_single_quoted()?, ScalarStyle::Single),
                },
                Some(b'"') => Node {
                    anchor: ka, tag: kt,
                    kind: NodeKind::Scalar(self.parse_double_quoted()?, ScalarStyle::Double),
                },
                _ => Node {
                    anchor: ka, tag: kt,
                    kind: NodeKind::Scalar(self.read_flow_plain(true), ScalarStyle::Plain),
                },
            };
            self.skip_flow_ws();
            let val = if self.peek() == Some(b':') {
                self.pos += 1;
                self.skip_flow_ws();
                if matches!(self.peek(), Some(b',' | b'}')) {
                    Node::plain("")
                } else {
                    self.parse_flow_node(depth)?
                }
            } else {
                if matches!(key.kind, NodeKind::Scalar(ref s, ScalarStyle::Plain) if s.is_empty()) {
                    return Err("Unexpected token in YAML flow mapping.".into());
                }
                Node::plain("")
            };
            pairs.push((key, val));
            self.skip_flow_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(Node { anchor: None, tag: None, kind: NodeKind::Mapping(pairs, true) });
                }
                _ => return Err("Expected ',' or '}' in YAML flow mapping.".into()),
            }
        }
    }

    fn read_flow_plain(&mut self, is_key: bool) -> String {
        let start = self.pos;
        let mut end = start;
        while let Some(b) = self.peek() {
            if matches!(b, b',' | b'[' | b']' | b'{' | b'}' | b'\n') {
                break;
            }
            if b == b'#' && self.pos > start && matches!(self.bytes[self.pos - 1], b' ' | b'\t') {
                break;
            }
            if b == b':' {
                let next = self.peek_at(1);
                if is_key
                    || matches!(next, None | Some(b' ' | b'\t' | b'\n' | b',' | b']' | b'}'))
                {
                    break;
                }
            }
            self.pos += 1;
            if !matches!(b, b' ' | b'\t') {
                end = self.pos;
            }
        }
        self.src[start..end].to_owned()
    }
}
