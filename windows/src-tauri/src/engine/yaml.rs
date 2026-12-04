use std::collections::{HashMap, HashSet};

#[path = "yaml_parse.rs"]
mod parse;

pub const MAX_YAML_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_DEPTH: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScalarStyle {
    Plain,
    Single,
    Double,
    Literal,
    Folded,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub anchor: Option<String>,
    pub tag: Option<String>,
    pub kind: NodeKind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NodeKind {
    Scalar(String, ScalarStyle),
    Sequence(Vec<Node>, bool),
    Mapping(Vec<(Node, Node)>, bool),
    Alias(String),
}

impl Node {
    pub fn plain(s: impl Into<String>) -> Self {
        Self { anchor: None, tag: None, kind: NodeKind::Scalar(s.into(), ScalarStyle::Plain) }
    }

    pub fn single(s: impl Into<String>) -> Self {
        Self { anchor: None, tag: None, kind: NodeKind::Scalar(s.into(), ScalarStyle::Single) }
    }

    pub fn bool_node(v: bool) -> Self {
        Self::plain(if v { "true" } else { "false" })
    }

    pub fn int_node(v: i64) -> Self {
        Self::plain(v.to_string())
    }

    pub fn mapping(pairs: Vec<(Node, Node)>) -> Self {
        Self { anchor: None, tag: None, kind: NodeKind::Mapping(pairs, false) }
    }

    pub fn sequence(items: Vec<Node>) -> Self {
        Self { anchor: None, tag: None, kind: NodeKind::Sequence(items, false) }
    }

    pub fn as_str(&self) -> Option<&str> {
        match &self.kind {
            NodeKind::Scalar(s, _) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn is_null(&self) -> bool {
        match &self.kind {
            NodeKind::Scalar(s, ScalarStyle::Plain) => {
                if self.tag.as_deref() == Some("!!str") {
                    return false;
                }
                s.is_empty() || matches!(s.as_str(), "~" | "null" | "Null" | "NULL")
            }
            _ => false,
        }
    }

    #[cfg(test)]
    pub fn as_bool(&self) -> Option<bool> {
        match &self.kind {
            NodeKind::Scalar(s, ScalarStyle::Plain) => match s.as_str() {
                "true" | "True" | "TRUE" => Some(true),
                "false" | "False" | "FALSE" => Some(false),
                _ => None,
            },
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match &self.kind {
            NodeKind::Scalar(s, ScalarStyle::Plain) => s.parse::<i64>().ok(),
            _ => None,
        }
    }

    pub fn as_mapping(&self) -> Option<&[(Node, Node)]> {
        match &self.kind {
            NodeKind::Mapping(pairs, _) => Some(pairs),
            _ => None,
        }
    }

    pub fn as_mapping_mut(&mut self) -> Option<&mut Vec<(Node, Node)>> {
        match &mut self.kind {
            NodeKind::Mapping(pairs, _) => Some(pairs),
            _ => None,
        }
    }

    pub fn as_sequence(&self) -> Option<&[Node]> {
        match &self.kind {
            NodeKind::Sequence(items, _) => Some(items),
            _ => None,
        }
    }

    pub fn is_merge_key(&self) -> bool {
        match &self.kind {
            NodeKind::Scalar(s, ScalarStyle::Plain) => {
                s == "<<" && self.tag.as_deref() != Some("!!str")
            }
            _ => self.tag.as_deref() == Some("!!merge"),
        }
    }
}

pub fn parse_yaml(input: &str) -> Result<Node, String> {
    if input.len() > MAX_YAML_BYTES {
        return Err("YAML document exceeds maximum size.".into());
    }
    parse::parse_document(input)
}

pub fn collect_anchors<'a>(node: &'a Node, out: &mut HashMap<String, &'a Node>) {
    if let Some(ref name) = node.anchor {
        out.insert(name.clone(), node);
    }
    match &node.kind {
        NodeKind::Sequence(items, _) => {
            for item in items {
                collect_anchors(item, out);
            }
        }
        NodeKind::Mapping(pairs, _) => {
            for (k, v) in pairs {
                collect_anchors(k, out);
                collect_anchors(v, out);
            }
        }
        _ => {}
    }
}

pub fn resolve_alias<'a>(
    mut node: &'a Node,
    anchors: &'a HashMap<String, &'a Node>,
    depth: usize,
) -> Option<&'a Node> {
    let mut hops = depth;
    while let NodeKind::Alias(name) = &node.kind {
        if hops >= MAX_DEPTH {
            return None;
        }
        node = anchors.get(name.as_str()).copied()?;
        hops += 1;
    }
    Some(node)
}

pub fn map_get<'a>(
    node: &'a Node,
    key: &str,
    anchors: &'a HashMap<String, &'a Node>,
) -> Option<&'a Node> {
    map_get_depth(node, key, anchors, 0)
}

fn map_get_depth<'a>(
    node: &'a Node,
    key: &str,
    anchors: &'a HashMap<String, &'a Node>,
    depth: usize,
) -> Option<&'a Node> {
    if depth >= MAX_DEPTH {
        return None;
    }
    let resolved = resolve_alias(node, anchors, depth)?;
    let pairs = resolved.as_mapping()?;
    for (k, v) in pairs.iter().rev() {
        if !k.is_merge_key() && k.as_str() == Some(key) {
            return resolve_alias(v, anchors, depth + 1);
        }
    }
    for (k, v) in pairs.iter().rev() {
        if !k.is_merge_key() {
            continue;
        }
        let target = resolve_alias(v, anchors, depth + 1)?;
        if target.as_mapping().is_some() {
            if let Some(found) = map_get_depth(target, key, anchors, depth + 1) {
                return Some(found);
            }
        } else if let Some(seq) = target.as_sequence() {
            for src in seq {
                if let Some(found) = map_get_depth(src, key, anchors, depth + 1) {
                    return Some(found);
                }
            }
        }
    }
    None
}

pub fn map_set(node: &mut Node, key: &str, value: Node) -> Result<(), String> {
    let pairs = node
        .as_mapping_mut()
        .ok_or_else(|| "Expected YAML mapping.".to_owned())?;
    for (k, v) in pairs.iter_mut() {
        if !k.is_merge_key() && k.as_str() == Some(key) {
            *v = value;
            return Ok(());
        }
    }
    pairs.push((Node::plain(key), value));
    Ok(())
}

pub fn map_remove(node: &mut Node, key: &str) {
    if let Some(pairs) = node.as_mapping_mut() {
        pairs.retain(|(k, _)| k.is_merge_key() || k.as_str() != Some(key));
    }
}

pub fn expand_all(root: &Node, max_budget: usize) -> Result<Node, String> {
    let mut anchors = HashMap::new();
    collect_anchors(root, &mut anchors);
    let mut budget = max_budget as isize;
    let mut active = HashSet::new();
    expand_node(root, &anchors, 0, &mut budget, &mut active)
}

fn expand_node(
    node: &Node,
    anchors: &HashMap<String, &Node>,
    depth: usize,
    budget: &mut isize,
    active: &mut HashSet<String>,
) -> Result<Node, String> {
    *budget -= 1;
    if depth >= MAX_DEPTH || *budget < 0 {
        return Err("YAML profile is too large or deeply nested.".into());
    }
    match &node.kind {
        NodeKind::Alias(name) => {
            if !active.insert(name.clone()) {
                return Err("Cyclic YAML alias detected.".into());
            }
            let target = anchors
                .get(name.as_str())
                .copied()
                .ok_or_else(|| format!("Unresolved YAML alias '*{name}'."))?;
            let res = expand_node(target, anchors, depth + 1, budget, active);
            active.remove(name);
            res
        }
        NodeKind::Scalar(s, style) => {
            *budget -= s.len() as isize;
            if *budget < 0 {
                return Err("Expanded YAML profile exceeds size limit.".into());
            }
            Ok(Node {
                anchor: None,
                tag: node.tag.clone(),
                kind: NodeKind::Scalar(s.clone(), *style),
            })
        }
        NodeKind::Sequence(items, _) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                out.push(expand_node(item, anchors, depth + 1, budget, active)?);
            }
            Ok(Node { anchor: None, tag: node.tag.clone(), kind: NodeKind::Sequence(out, false) })
        }
        NodeKind::Mapping(pairs, _) => {
            let mut inherited = Vec::new();
            let mut explicit = Vec::new();
            for (k, v) in pairs {
                let ek = expand_node(k, anchors, depth + 1, budget, active)?;
                let ev = expand_node(v, anchors, depth + 1, budget, active)?;
                if k.is_merge_key() {
                    match ev.kind {
                        NodeKind::Mapping(mp, _) => inherited.extend(mp),
                        NodeKind::Sequence(seq, _) => {
                            for src in seq.into_iter().rev() {
                                match src.kind {
                                    NodeKind::Mapping(mp, _) => inherited.extend(mp),
                                    _ => return Err("Invalid YAML merge source.".into()),
                                }
                            }
                        }
                        _ => return Err("Invalid YAML merge target.".into()),
                    }
                } else {
                    if ek.as_str().is_none() {
                        return Err("YAML mapping key must be a scalar.".into());
                    }
                    explicit.push((ek, ev));
                }
            }
            let mut combined = inherited;
            combined.extend(explicit);
            let mut seen = HashSet::new();
            let mut dedup_rev = Vec::with_capacity(combined.len());
            for (k, v) in combined.into_iter().rev() {
                if let Some(name) = k.as_str() {
                    if seen.insert(name.to_owned()) {
                        dedup_rev.push((k, v));
                    }
                }
            }
            dedup_rev.reverse();
            Ok(Node {
                anchor: None,
                tag: node.tag.clone(),
                kind: NodeKind::Mapping(dedup_rev, false),
            })
        }
    }
}

pub fn emit_yaml(node: &Node) -> String {
    let mut out = String::new();
    emit_node(node, 0, &mut out);
    if !out.ends_with('\n') {
        out.push('\n');
    }
    out
}

fn emit_prefix(node: &Node, out: &mut String) {
    if let Some(ref anchor) = node.anchor {
        out.push('&');
        out.push_str(anchor);
        out.push(' ');
    }
    if let Some(ref tag) = node.tag {
        out.push_str(tag);
        out.push(' ');
    }
}

fn push_indent(indent: usize, out: &mut String) {
    for _ in 0..indent {
        out.push(' ');
    }
}

fn emit_node(node: &Node, indent: usize, out: &mut String) {
    match &node.kind {
        NodeKind::Alias(name) => {
            out.push('*');
            out.push_str(name);
        }
        NodeKind::Scalar(val, style) => {
            emit_prefix(node, out);
            emit_scalar(val, *style, indent, out);
        }
        NodeKind::Sequence(items, _) => {
            if items.is_empty() {
                emit_prefix(node, out);
                out.push_str("[]");
                return;
            }
            let has_meta = node.anchor.is_some() || node.tag.is_some();
            if has_meta {
                emit_prefix(node, out);
                out.push('\n');
            }
            for (idx, item) in items.iter().enumerate() {
                if idx > 0 || has_meta {
                    push_indent(indent, out);
                }
                emit_seq_item(item, indent, out);
                if idx + 1 < items.len() {
                    out.push('\n');
                }
            }
        }
        NodeKind::Mapping(pairs, _) => {
            if pairs.is_empty() {
                emit_prefix(node, out);
                out.push_str("{}");
                return;
            }
            let has_meta = node.anchor.is_some() || node.tag.is_some();
            if has_meta {
                emit_prefix(node, out);
                out.push('\n');
            }
            for (idx, (k, v)) in pairs.iter().enumerate() {
                if idx > 0 || has_meta {
                    push_indent(indent, out);
                }
                emit_pair(k, v, indent, out);
                if idx + 1 < pairs.len() {
                    out.push('\n');
                }
            }
        }
    }
}

fn emit_seq_item(item: &Node, indent: usize, out: &mut String) {
    match &item.kind {
        NodeKind::Mapping(pairs, _) if !pairs.is_empty() => {
            out.push_str("- ");
            if item.anchor.is_some() || item.tag.is_some() {
                emit_prefix(item, out);
                out.push('\n');
                push_indent(indent + 2, out);
            }
            for (idx, (k, v)) in pairs.iter().enumerate() {
                if idx > 0 {
                    out.push('\n');
                    push_indent(indent + 2, out);
                }
                emit_pair(k, v, indent + 2, out);
            }
        }
        NodeKind::Sequence(sub, _) if !sub.is_empty() => {
            out.push_str("-\n");
            push_indent(indent + 2, out);
            emit_node(item, indent + 2, out);
        }
        _ => {
            out.push_str("- ");
            emit_node(item, indent + 2, out);
        }
    }
}

fn emit_pair(k: &Node, v: &Node, indent: usize, out: &mut String) {
    emit_key(k, out);
    out.push(':');
    match &v.kind {
        NodeKind::Mapping(p, _) if !p.is_empty() => {
            if v.anchor.is_some() || v.tag.is_some() {
                out.push(' ');
                emit_prefix(v, out);
            }
            out.push('\n');
            for (idx, (ck, cv)) in p.iter().enumerate() {
                push_indent(indent + 2, out);
                emit_pair(ck, cv, indent + 2, out);
                if idx + 1 < p.len() {
                    out.push('\n');
                }
            }
        }
        NodeKind::Sequence(items, _) if !items.is_empty() => {
            if v.anchor.is_some() || v.tag.is_some() {
                out.push(' ');
                emit_prefix(v, out);
            }
            out.push('\n');
            for (idx, item) in items.iter().enumerate() {
                push_indent(indent + 2, out);
                emit_seq_item(item, indent + 2, out);
                if idx + 1 < items.len() {
                    out.push('\n');
                }
            }
        }
        _ => {
            out.push(' ');
            emit_node(v, indent + 2, out);
        }
    }
}

fn emit_key(k: &Node, out: &mut String) {
    match &k.kind {
        NodeKind::Scalar(s, style) => {
            emit_prefix(k, out);
            match style {
                ScalarStyle::Plain if is_safe_plain_key(s) => out.push_str(s),
                ScalarStyle::Single => emit_single(s, out),
                ScalarStyle::Double => emit_double(s, out),
                _ => emit_single(s, out),
            }
        }
        _ => emit_node(k, 0, out),
    }
}

fn emit_scalar(val: &str, style: ScalarStyle, indent: usize, out: &mut String) {
    if val.contains('\n') {
        if matches!(style, ScalarStyle::Literal | ScalarStyle::Folded)
            && !val.chars().any(|c| c.is_control() && c != '\n' && c != '\t')
        {
            let chomp = if val.ends_with('\n') {
                if val.ends_with("\n\n") { "|+" } else { "|" }
            } else {
                "|-"
            };
            out.push_str(chomp);
            let trimmed = if chomp == "|" {
                val.strip_suffix('\n').unwrap_or(val)
            } else {
                val
            };
            for line in trimmed.split('\n') {
                out.push('\n');
                if !line.is_empty() {
                    push_indent(indent + 2, out);
                    out.push_str(line);
                }
            }
            return;
        }
        emit_double(val, out);
        return;
    }
    match style {
        ScalarStyle::Plain if is_safe_plain_val(val) => out.push_str(val),
        ScalarStyle::Single if !val.chars().any(char::is_control) => emit_single(val, out),
        ScalarStyle::Double => emit_double(val, out),
        _ if !val.chars().any(char::is_control) => emit_single(val, out),
        _ => emit_double(val, out),
    }
}

fn emit_single(s: &str, out: &mut String) {
    out.push('\'');
    for ch in s.chars() {
        if ch == '\'' {
            out.push_str("''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
}

fn emit_double(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn is_safe_plain_key(s: &str) -> bool {
    if s.is_empty() || s.trim() != s {
        return false;
    }
    if s == "<<" {
        return true;
    }
    let first = s.chars().next().unwrap();
    if matches!(
        first,
        '-' | '?' | ':' | ',' | '[' | ']' | '{' | '}' | '#' | '&' | '*' | '!' | '|' | '>' | '\'' | '"' | '%' | '@' | '`'
    ) {
        return false;
    }
    !s.contains(": ")
        && !s.contains(" #")
        && !s.ends_with(':')
        && !s.chars().any(|c| c.is_control() || matches!(c, ',' | '[' | ']' | '{' | '}'))
}

fn is_safe_plain_val(s: &str) -> bool {
    if s.is_empty() {
        return true;
    }
    if s.trim() != s {
        return false;
    }
    let first = s.chars().next().unwrap();
    if matches!(
        first,
        '?' | ',' | '[' | ']' | '{' | '}' | '#' | '&' | '*' | '!' | '|' | '>' | '\'' | '"' | '%' | '@' | '`'
    ) {
        return false;
    }
    if (first == '-' || first == ':')
        && s.chars().nth(1).is_none_or(|c| c == ' ')
    {
        return false;
    }
    !s.contains(": ") && !s.contains(" #") && !s.ends_with(':') && !s.chars().any(char::is_control)
}
