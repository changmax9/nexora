use super::{Node, NodeKind, ScalarStyle, MAX_DEPTH};

#[path = "yaml_scalar.rs"]
mod scalar;

use scalar::Parser;

pub fn parse_document(raw: &str) -> Result<Node, String> {
    let stripped = raw.strip_prefix('\u{FEFF}').unwrap_or(raw);
    let normalized = if stripped.contains('\r') {
        stripped.replace("\r\n", "\n").replace('\r', "\n")
    } else {
        stripped.to_owned()
    };
    let mut p = Parser::new(&normalized);
    p.skip_blank_and_comments();
    while p.peek() == Some(b'%') {
        while let Some(b) = p.peek() {
            p.pos += 1;
            if b == b'\n' {
                break;
            }
        }
        p.skip_blank_and_comments();
    }
    if !p.eof() && p.is_doc_marker_at(p.pos) && p.rest().starts_with("---") {
        p.pos += 3;
        p.skip_spaces();
        if matches!(p.peek(), None | Some(b'\n' | b'#')) {
            p.skip_line_rest();
            p.skip_blank_and_comments();
        }
    }
    if p.eof() || (p.column() == 0 && p.is_doc_marker_at(p.pos) && p.rest().starts_with("...")) {
        return Err("Empty YAML document.".into());
    }
    let indent = p.peek_indent_of_current_line().unwrap_or(0);
    p.pos += indent;
    let node = parse_block_node(&mut p, indent, 0)?;
    p.skip_blank_and_comments();
    if !p.eof() && p.column() == 0 && p.rest().starts_with("...") {
        p.pos += 3;
        p.skip_line_rest();
        p.skip_blank_and_comments();
    }
    if !p.eof() {
        return Err("Unexpected trailing content in YAML document.".into());
    }
    Ok(node)
}

fn is_seq_indicator(p: &Parser<'_>) -> bool {
    p.peek() == Some(b'-')
        && matches!(p.peek_at(1), None | Some(b' ' | b'\t' | b'\n'))
}

fn parse_block_node(p: &mut Parser<'_>, indent: usize, depth: usize) -> Result<Node, String> {
    if depth >= MAX_DEPTH {
        return Err("YAML nesting depth exceeded.".into());
    }
    if is_seq_indicator(p) {
        return parse_block_seq(p, indent, depth + 1);
    }
    if matches!(p.peek(), Some(b'[' | b'{')) {
        let node = p.parse_flow_node(depth + 1)?;
        finish_inline_rest(p)?;
        return Ok(node);
    }
    if lookahead_is_mapping_key(p) {
        return parse_block_map(p, indent, depth + 1);
    }
    parse_inline_or_nested(p, indent as isize, false, depth + 1)
}

fn finish_inline_rest(p: &mut Parser<'_>) -> Result<(), String> {
    p.skip_spaces();
    match p.peek() {
        None => Ok(()),
        Some(b'\n') => { p.pos += 1; Ok(()) }
        Some(b'#') => {
            p.skip_comment_to_eol();
            if p.peek() == Some(b'\n') { p.pos += 1; }
            Ok(())
        }
        _ => Err("Unexpected trailing tokens on YAML line.".into()),
    }
}

fn lookahead_is_mapping_key(p: &Parser<'_>) -> bool {
    let mut i = p.pos;
    let b = p.bytes;
    // Skip optional anchor/tag before key
    while i < b.len() && matches!(b[i], b'&' | b'!') {
        while i < b.len() && !matches!(b[i], b' ' | b'\t' | b'\n') {
            i += 1;
        }
        while i < b.len() && matches!(b[i], b' ' | b'\t') {
            i += 1;
        }
    }
    if i >= b.len() || b[i] == b'\n' || b[i] == b'#' {
        return false;
    }
    match b[i] {
        b'\'' => {
            i += 1;
            while i < b.len() {
                if b[i] == b'\'' {
                    if i + 1 < b.len() && b[i + 1] == b'\'' {
                        i += 2;
                    } else {
                        i += 1;
                        break;
                    }
                } else if b[i] == b'\n' {
                    return false;
                } else {
                    i += 1;
                }
            }
            while i < b.len() && matches!(b[i], b' ' | b'\t') { i += 1; }
            i < b.len() && b[i] == b':'
        }
        b'"' => {
            i += 1;
            while i < b.len() {
                if b[i] == b'\\' {
                    i += 2;
                } else if b[i] == b'"' {
                    i += 1;
                    break;
                } else if b[i] == b'\n' {
                    return false;
                } else {
                    i += 1;
                }
            }
            while i < b.len() && matches!(b[i], b' ' | b'\t') { i += 1; }
            i < b.len() && b[i] == b':'
        }
        b'[' | b'{' | b'|' | b'>' | b'*' => false,
        _ => {
            let start = i;
            while i < b.len() && b[i] != b'\n' {
                if b[i] == b'#' && i > start && matches!(b[i - 1], b' ' | b'\t') {
                    return false;
                }
                if b[i] == b':' {
                    let next = b.get(i + 1).copied();
                    if matches!(next, None | Some(b' ' | b'\t' | b'\n')) {
                        return i > start;
                    }
                }
                i += 1;
            }
            false
        }
    }
}

fn parse_block_map(p: &mut Parser<'_>, indent: usize, depth: usize) -> Result<Node, String> {
    let mut pairs = Vec::new();
    let mut first = true;
    loop {
        if !first {
            p.skip_blank_and_comments();
            if p.eof() {
                break;
            }
            if p.is_doc_marker_at(p.pos) {
                break;
            }
            let Some(next_indent) = p.peek_indent_of_current_line() else {
                break;
            };
            if next_indent < indent {
                break;
            }
            if next_indent > indent {
                return Err("Invalid indentation in YAML mapping.".into());
            }
            let saved = p.pos;
            p.pos += next_indent;
            if is_seq_indicator(p) {
                p.pos = saved;
                break;
            }
        }
        first = false;
        let key = parse_map_key(p)?;
        p.skip_spaces();
        if p.peek() != Some(b':') {
            return Err("Expected ':' after YAML mapping key.".into());
        }
        p.pos += 1;
        let val = parse_inline_or_nested(p, indent as isize, true, depth + 1)?;
        pairs.push((key, val));
    }
    Ok(Node { anchor: None, tag: None, kind: NodeKind::Mapping(pairs, false) })
}

fn parse_map_key(p: &mut Parser<'_>) -> Result<Node, String> {
    let (anchor, tag) = p.parse_props()?;
    p.skip_spaces();
    match p.peek() {
        Some(b'\'') => Ok(Node {
            anchor, tag,
            kind: NodeKind::Scalar(p.parse_single_quoted()?, ScalarStyle::Single),
        }),
        Some(b'"') => Ok(Node {
            anchor, tag,
            kind: NodeKind::Scalar(p.parse_double_quoted()?, ScalarStyle::Double),
        }),
        _ => {
            let start = p.pos;
            let mut end = start;
            while let Some(b) = p.peek() {
                if b == b'\n' {
                    break;
                }
                if b == b':' && matches!(p.peek_at(1), None | Some(b' ' | b'\t' | b'\n')) {
                    break;
                }
                p.pos += 1;
                if !matches!(b, b' ' | b'\t') {
                    end = p.pos;
                }
            }
            if end == start {
                return Err("Empty YAML mapping key.".into());
            }
            Ok(Node {
                anchor, tag,
                kind: NodeKind::Scalar(p.src[start..end].to_owned(), ScalarStyle::Plain),
            })
        }
    }
}

fn parse_block_seq(p: &mut Parser<'_>, indent: usize, depth: usize) -> Result<Node, String> {
    let mut items = Vec::new();
    let mut first = true;
    loop {
        if !first {
            p.skip_blank_and_comments();
            if p.eof() || p.is_doc_marker_at(p.pos) {
                break;
            }
            let Some(next_indent) = p.peek_indent_of_current_line() else {
                break;
            };
            if next_indent < indent {
                break;
            }
            if next_indent > indent {
                return Err("Invalid indentation in YAML sequence.".into());
            }
            let saved = p.pos;
            p.pos += next_indent;
            if !is_seq_indicator(p) {
                p.pos = saved;
                break;
            }
        }
        first = false;
        p.pos += 1; // consume '-'
        p.skip_spaces();
        let item = match p.peek() {
            None | Some(b'\n' | b'#') => {
                p.skip_line_rest();
                parse_nested_after_newline(p, indent as isize, false, None, None, depth + 1)?
            }
            _ => {
                let item_col = p.column();
                if is_seq_indicator(p) {
                    parse_block_seq(p, item_col, depth + 1)?
                } else if lookahead_is_mapping_key(p) {
                    parse_block_map(p, item_col, depth + 1)?
                } else {
                    parse_inline_or_nested(p, indent as isize, false, depth + 1)?
                }
            }
        };
        items.push(item);
    }
    Ok(Node { anchor: None, tag: None, kind: NodeKind::Sequence(items, false) })
}

fn parse_inline_or_nested(
    p: &mut Parser<'_>,
    parent_indent: isize,
    allow_zero_seq: bool,
    depth: usize,
) -> Result<Node, String> {
    if depth >= MAX_DEPTH {
        return Err("YAML nesting depth exceeded.".into());
    }
    p.skip_spaces();
    let (anchor, tag) = p.parse_props()?;
    p.skip_spaces();
    match p.peek() {
        None | Some(b'\n' | b'#') => {
            p.skip_line_rest();
            parse_nested_after_newline(p, parent_indent, allow_zero_seq, anchor, tag, depth)
        }
        Some(b'|' | b'>') => {
            let (s, style) = p.parse_block_scalar(parent_indent)?;
            Ok(Node { anchor, tag, kind: NodeKind::Scalar(s, style) })
        }
        Some(b'[' | b'{') => {
            let mut node = p.parse_flow_node(depth + 1)?;
            if anchor.is_some() { node.anchor = anchor; }
            if tag.is_some() { node.tag = tag; }
            finish_inline_rest(p)?;
            Ok(node)
        }
        Some(b'*') => {
            p.pos += 1;
            let name = p.read_word();
            if name.is_empty() {
                return Err("Empty YAML alias name.".into());
            }
            finish_inline_rest(p)?;
            Ok(Node { anchor, tag, kind: NodeKind::Alias(name) })
        }
        Some(b'\'') => {
            let s = p.parse_single_quoted()?;
            finish_inline_rest(p)?;
            Ok(Node { anchor, tag, kind: NodeKind::Scalar(s, ScalarStyle::Single) })
        }
        Some(b'"') => {
            let s = p.parse_double_quoted()?;
            finish_inline_rest(p)?;
            Ok(Node { anchor, tag, kind: NodeKind::Scalar(s, ScalarStyle::Double) })
        }
        _ => {
            let s = read_block_plain(p, parent_indent);
            Ok(Node { anchor, tag, kind: NodeKind::Scalar(s, ScalarStyle::Plain) })
        }
    }
}

fn parse_nested_after_newline(
    p: &mut Parser<'_>,
    parent_indent: isize,
    allow_zero_seq: bool,
    anchor: Option<String>,
    tag: Option<String>,
    depth: usize,
) -> Result<Node, String> {
    p.skip_blank_and_comments();
    if p.eof() || p.is_doc_marker_at(p.pos) {
        return Ok(Node { anchor, tag, kind: NodeKind::Scalar(String::new(), ScalarStyle::Plain) });
    }
    let Some(next_indent) = p.peek_indent_of_current_line() else {
        return Ok(Node { anchor, tag, kind: NodeKind::Scalar(String::new(), ScalarStyle::Plain) });
    };
    let saved = p.pos;
    if (next_indent as isize) > parent_indent {
        p.pos += next_indent;
        let mut node = parse_block_node(p, next_indent, depth + 1)?;
        if anchor.is_some() && node.anchor.is_none() { node.anchor = anchor; }
        if tag.is_some() && node.tag.is_none() { node.tag = tag; }
        return Ok(node);
    }
    if allow_zero_seq && (next_indent as isize) == parent_indent {
        p.pos += next_indent;
        if is_seq_indicator(p) {
            let mut node = parse_block_seq(p, next_indent, depth + 1)?;
            if anchor.is_some() { node.anchor = anchor; }
            if tag.is_some() { node.tag = tag; }
            return Ok(node);
        }
        p.pos = saved;
    }
    Ok(Node { anchor, tag, kind: NodeKind::Scalar(String::new(), ScalarStyle::Plain) })
}

fn read_block_plain(p: &mut Parser<'_>, parent_indent: isize) -> String {
    let start = p.pos;
    let mut end = start;
    while let Some(b) = p.peek() {
        if b == b'\n' {
            p.pos += 1;
            break;
        }
        if b == b'#' && p.pos > start && matches!(p.bytes[p.pos - 1], b' ' | b'\t') {
            p.skip_comment_to_eol();
            if p.peek() == Some(b'\n') { p.pos += 1; }
            break;
        }
        p.pos += 1;
        if !matches!(b, b' ' | b'\t') {
            end = p.pos;
        }
    }
    let mut out = p.src[start..end].to_owned();
    // Multiline plain scalar continuation lines strictly deeper than parent_indent
    loop {
        let saved = p.pos;
        let mut blank_lines = 0usize;
        while !p.eof() {
            let ls = p.pos;
            p.skip_spaces();
            if p.peek() == Some(b'\n') {
                blank_lines += 1;
                p.pos += 1;
            } else {
                p.pos = ls;
                break;
            }
        }
        if p.eof() || p.is_doc_marker_at(p.pos) {
            p.pos = saved;
            break;
        }
        let Some(ind) = p.peek_indent_of_current_line() else {
            p.pos = saved;
            break;
        };
        if (ind as isize) <= parent_indent {
            p.pos = saved;
            break;
        }
        let line_start = p.pos;
        p.pos += ind;
        if is_seq_indicator(p) || lookahead_is_mapping_key(p) || p.peek() == Some(b'#') {
            p.pos = saved;
            break;
        }
        let s2 = p.pos;
        let mut e2 = s2;
        while let Some(b) = p.peek() {
            if b == b'\n' { p.pos += 1; break; }
            if b == b'#' && p.pos > s2 && matches!(p.bytes[p.pos - 1], b' ' | b'\t') {
                p.skip_comment_to_eol();
                if p.peek() == Some(b'\n') { p.pos += 1; }
                break;
            }
            p.pos += 1;
            if !matches!(b, b' ' | b'\t') { e2 = p.pos; }
        }
        if e2 == s2 {
            p.pos = line_start;
            break;
        }
        if blank_lines > 0 {
            for _ in 0..blank_lines { out.push('\n'); }
        } else {
            out.push(' ');
        }
        out.push_str(&p.src[s2..e2]);
    }
    out
}
