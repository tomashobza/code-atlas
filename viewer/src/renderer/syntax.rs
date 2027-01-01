use crate::layout::metrics::MAX_COLUMNS;

const CODE: u32 = 0xccd9e8;
const KEYWORD: u32 = 0xff736f;
const STRING: u32 = 0x85dba3;
const COMMENT: u32 = 0x738299;
const TYPE: u32 = 0xfcbf66;
const NUMBER: u32 = 0x73c2ff;

fn token(text: &str) -> (usize, u32) {
    let first = text.as_bytes()[0];
    if text.starts_with("//") || first == b'#' {
        return (text.len(), COMMENT);
    }
    if let Some(rest) = text.strip_prefix("/*") {
        return (rest.find("*/").map_or(text.len(), |i| i + 4), COMMENT);
    }
    if matches!(first, b'"' | b'\'' | b'`') {
        let mut escape = false;
        for (i, b) in text.bytes().enumerate().skip(1) {
            if !escape && b == first {
                return (i + 1, STRING);
            }
            escape = !escape && b == b'\\';
        }
        return (text.len(), STRING);
    }
    if first.is_ascii_digit() {
        let len = text
            .bytes()
            .take_while(|b| b.is_ascii_hexdigit() || b"._xX".contains(b))
            .count();
        return (len, NUMBER);
    }
    if first.is_ascii_alphabetic() || b"_$".contains(&first) {
        let len = text
            .bytes()
            .take_while(|b| b.is_ascii_alphanumeric() || b"_$".contains(b))
            .count();
        let color = match &text[..len] {
            "if" | "in" | "fn" | "as" | "of" | "do" | "let" | "var" | "for" | "new" | "try"
            | "pub" | "def" | "nil" | "func" | "else" | "case" | "type" | "enum" | "from"
            | "true" | "null" | "void" | "this" | "self" | "Self" | "init" | "const" | "async"
            | "await" | "class" | "false" | "while" | "break" | "catch" | "throw" | "guard"
            | "final" | "yield" | "defer" | "return" | "export" | "import" | "switch"
            | "struct" | "static" | "public" | "typeof" | "throws" | "default" | "private"
            | "extends" | "finally" | "function" | "continue" | "readonly" | "internal"
            | "protocol" | "mutating" | "interface" | "extension" | "protected" | "undefined"
            | "implements" => KEYWORD,
            _ if first.is_ascii_uppercase() => TYPE,
            _ => CODE,
        };
        return (len, color);
    }
    (text.chars().next().unwrap().len_utf8(), CODE)
}

pub fn glyphs(text: &str, emit: impl FnMut(usize, char, u32)) {
    glyphs_limit(text, MAX_COLUMNS, emit)
}

pub fn glyphs_limit(mut text: &str, limit: usize, mut emit: impl FnMut(usize, char, u32)) {
    let mut col = 0;
    while !text.is_empty() && col < limit {
        let (len, color) = token(text);
        for ch in text[..len].chars() {
            if col >= limit || matches!(ch, '\r' | '\n') {
                return;
            }
            if ch > ' ' {
                emit(col, ch, color);
            }
            col += if ch == '\t' { 2 } else { 1 };
        }
        text = &text[len..];
    }
}

pub fn strips(text: &str, emit: impl FnMut(usize, usize, u32)) {
    strips_limit(text, MAX_COLUMNS, emit)
}

pub fn strips_limit(text: &str, limit: usize, mut emit: impl FnMut(usize, usize, u32)) {
    let mut span = None;
    let mut count = 0;
    glyphs_limit(text, limit, |col, _, color| {
        if let Some((start, end, previous)) = span {
            if count >= 8 || (color == previous && col <= end + 1) {
                span = Some((start, col + 1, previous));
                return;
            }
            emit(start, end, previous);
        }
        count += 1;
        span = Some((col, col + 1, color));
    });
    if let Some((start, end, color)) = span {
        emit(start, end, color);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn colors_and_columns() {
        let mut result = Vec::new();
        strips("\tconst Foo = 'a' /* b */ 42", |a, b, c| {
            result.push((a, b, c))
        });
        assert_eq!(
            result,
            [
                (2, 7, KEYWORD),
                (8, 11, TYPE),
                (12, 13, CODE),
                (14, 17, STRING),
                (18, 25, COMMENT),
                (26, 28, NUMBER)
            ]
        );
        let mut ends = Vec::new();
        strips(&"x+1 ".repeat(30), |_, end, _| ends.push(end));
        assert_eq!(ends.len(), 8);
        assert_eq!(ends[7], 95);
    }
}
