use crate::model::{AtlasFile, AtlasSymbol};

pub fn window(start: usize, end: usize, line: usize, limit: usize) -> (usize, usize) {
    let first = line
        .saturating_sub((limit - 1) / 2)
        .max(start)
        .min(end.saturating_sub(limit - 1).max(start));
    (first, end.min(first + limit - 1))
}

pub fn import(text: &str) -> bool {
    let text = text.trim_start();
    ["import ", "import{", "import*"]
        .iter()
        .any(|prefix| text.starts_with(prefix))
}

pub fn contains(s: &AtlasSymbol, line: usize) -> bool {
    (s.start_line..=s.end_line).contains(&line)
}

// Ignore braces inside quoted strings and line comments when finding a test or object body.
fn braces(text: &str) -> (i32, i32) {
    let mut chars = text.chars().peekable();
    let mut quote = None;
    let (mut depth, mut low) = (0, 0);
    while let Some(c) = chars.next() {
        if let Some(q) = quote {
            if c == '\\' {
                chars.next();
            } else if c == q {
                quote = None;
            }
        } else {
            match c {
                '/' if chars.peek() == Some(&'/') => break,
                '"' | '\'' | '`' => quote = Some(c),
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    low = low.min(depth);
                }
                _ => {}
            }
        }
    }
    (depth, low)
}

pub fn context(file: &AtlasFile, line: usize) -> (usize, usize) {
    let lines = &file.lines;
    let mut balance = 0;
    for start in (line.saturating_sub(120).max(1)..=line).rev() {
        let (net, low) = braces(&lines[start - 1]);
        if net - low > balance {
            let mut depth = net - low;
            let mut end = lines.len().min(line.max(start + 15));
            for n in start + 1..=lines.len().min(start + 120) {
                let (net, low) = braces(&lines[n - 1]);
                if depth + low <= 0 {
                    end = n;
                    break;
                }
                depth += net;
            }
            if end >= line {
                return (start, end);
            }
            break;
        }
        if start != line {
            balance -= net;
        }
    }
    if let Some(s) = file
        .symbols
        .iter()
        .filter(|s| contains(s, line))
        .min_by_key(|s| s.end_line - s.start_line)
    {
        return window(s.start_line.max(1), s.end_line.min(lines.len()), line, 400);
    }
    let imports = import(&lines[line - 1]);
    let related = |n: usize| {
        let text = &lines[n - 1];
        if imports {
            return import(text);
        }
        !text.trim().is_empty()
            && !import(text)
            && braces(text) == (0, 0)
            && !file.symbols.iter().any(|s| contains(s, n))
    };
    let (mut start, mut end) = (line, line);
    while start > 1 && line - start < 2 && related(start - 1) {
        start -= 1;
    }
    while end < lines.len() && end - line < 2 && related(end + 1) {
        end += 1;
    }
    (start, end)
}
