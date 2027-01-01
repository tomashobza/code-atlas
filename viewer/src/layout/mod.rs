pub mod geometry;
pub mod layer;
pub mod metrics;
mod packing;
pub mod spatial;

use crate::model::{AtlasFile, AtlasIndex};
use geometry::{Point, Rect, Size};
use layer::Layer;
use metrics::{LINE_HEIGHT, file_size, line_top, token_rect};
use packing::{DIR_HEADER, Skyline, masonry};
use spatial::SpatialGrid;
use std::collections::{BTreeMap, HashMap};

pub struct Layout {
    pub bounds: Rect,
    pub directories: Vec<Directory>,
    pub files: Vec<FileLayout>,
    pub file_grid: SpatialGrid,
    pub directory_grid: SpatialGrid,
    pub file_by_path: HashMap<String, usize>,
    pub symbol_by_id: HashMap<String, (usize, usize)>,
}

pub struct Directory {
    pub name: String,
    pub frame: Rect,
    pub header: Rect,
    pub file_count: usize,
    pub symbol_count: usize,
    pub total_lines: usize,
}

pub struct FileLayout {
    // Indices refer to the original snapshot, whose order can differ from packing order.
    pub source: usize,
    pub directory: usize,
    pub frame: Rect,
    pub layer: Layer,
    pub symbols: Vec<SymbolLayout>,
    pub tokens: BTreeMap<usize, Vec<Token>>,
}

pub struct SymbolLayout {
    pub frame: Rect,
    pub jump: Point,
}

#[derive(Debug, PartialEq)]
pub enum TokenKind {
    Declaration,
    Call,
    Reference { is_call: bool },
}

pub struct Token {
    pub target: String,
    pub kind: TokenKind,
    pub frame: Rect,
    pub start: usize,
    pub end: usize,
}

impl FileLayout {
    fn new(source: usize, directory: usize, frame: Rect, file: &AtlasFile) -> Self {
        let mut layout = Self {
            source,
            directory,
            frame,
            layer: Layer::classify(&file.path),
            symbols: Vec::with_capacity(file.symbols.len()),
            tokens: BTreeMap::new(),
        };
        let count = file.lines.len().max(1);
        for symbol in &file.symbols {
            let start = symbol.start_line.clamp(1, count);
            let end = symbol.end_line.clamp(start, count);
            let top = line_top(frame, start);
            let height = (end - start + 1) as f64 * LINE_HEIGHT;
            layout.symbols.push(SymbolLayout {
                frame: Rect {
                    left: frame.left + 6.0,
                    top,
                    size: Size {
                        width: frame.size.width - 12.0,
                        height,
                    },
                },
                jump: Point {
                    x: frame.center().x,
                    y: top - (height / 2.0).min(14.0 * LINE_HEIGHT),
                },
            });
            if let (Some(line), Some(start), Some(end)) =
                (symbol.name_line, symbol.name_column, symbol.name_end_column)
            {
                layout.add_token(file, line, start, end, &symbol.id, TokenKind::Declaration);
            }
        }
        layout
    }

    fn add_token(
        &mut self,
        file: &AtlasFile,
        line: usize,
        start: usize,
        end: usize,
        target: &str,
        mut kind: TokenKind,
    ) {
        if line == 0 || line > file.lines.len() {
            return;
        }
        let text = &file.lines[line - 1];
        let length = text.encode_utf16().count();
        let start = start.min(length);
        let end = end.min(length).max(start + 1);
        let tokens = self.tokens.entry(line).or_default();
        if let TokenKind::Reference { is_call } = &mut kind {
            *is_call = tokens.iter().any(|token| {
                token.kind == TokenKind::Call
                    && token.target == target
                    && token.start < end
                    && start < token.end
            });
        }
        tokens.push(Token {
            target: target.to_owned(),
            kind,
            start,
            end,
            frame: token_rect(self.frame, text, line, start, end),
        });
    }
}

impl Layout {
    pub fn build(index: &AtlasIndex) -> Self {
        let mut groups = BTreeMap::<&str, Vec<usize>>::new();
        for (i, file) in index.files.iter().enumerate() {
            let parent = file.path.rsplit_once('/').map_or(".", |(dir, _)| dir);
            groups.entry(parent).or_default().push(i);
        }
        let single = groups.len() == 1;
        let mut packed = Vec::with_capacity(groups.len());
        for (name, mut sources) in groups {
            sources.sort_by_key(|&i| &index.files[i].path);
            let sizes: Vec<_> = sources
                .iter()
                .map(|&i| file_size(&index.files[i].lines))
                .collect();
            let (size, frames) = masonry(&sizes, single);
            packed.push((name, size, sources, frames));
        }

        let mut layout = Self {
            bounds: Rect::default(),
            directories: Vec::with_capacity(packed.len()),
            files: Vec::with_capacity(index.files.len()),
            file_grid: SpatialGrid::new(900.0),
            directory_grid: SpatialGrid::new(1400.0),
            file_by_path: HashMap::new(),
            symbol_by_id: HashMap::new(),
        };
        let mut skyline = Skyline::new(packed.iter().map(|entry| entry.1));
        for (name, size, sources, frames) in packed {
            let origin = skyline.place(size);
            let frame = Rect {
                left: origin.x,
                top: origin.y,
                size,
            };
            let directory = layout.directories.len();
            layout.directories.push(Directory {
                name: name.to_owned(),
                frame,
                header: Rect {
                    size: Size {
                        width: size.width.min(760.0),
                        height: DIR_HEADER,
                    },
                    ..frame
                },
                file_count: sources.len(),
                symbol_count: sources.iter().map(|&i| index.files[i].symbols.len()).sum(),
                total_lines: sources.iter().map(|&i| index.files[i].lines.len()).sum(),
            });
            layout.directory_grid.insert(directory, frame);
            // The skyline starts at (0, 0) and grows rightward and downward.
            layout.bounds.size.width = layout.bounds.size.width.max(frame.right());
            layout.bounds.size.height = layout.bounds.size.height.max(-frame.bottom());
            for (source, mut card) in sources.into_iter().zip(frames) {
                card.left += origin.x;
                card.top += origin.y;
                let file = &index.files[source];
                let i = layout.files.len();
                layout
                    .files
                    .push(FileLayout::new(source, directory, card, file));
                layout.file_grid.insert(i, card);
                layout.file_by_path.insert(file.path.clone(), i);
                for (j, symbol) in file.symbols.iter().enumerate() {
                    layout
                        .symbol_by_id
                        .entry(symbol.id.clone())
                        .or_insert((i, j));
                }
            }
        }
        // Calls must precede references so overlapping call sites can be identified.
        for call in &index.calls {
            if let Some(&i) = layout.file_by_path.get(&call.file) {
                let file = &mut layout.files[i];
                file.add_token(
                    &index.files[file.source],
                    call.line,
                    call.column,
                    call.end_column,
                    &call.to,
                    TokenKind::Call,
                );
            }
        }
        for reference in index.refs.iter().flatten() {
            if let Some(&i) = layout.file_by_path.get(&reference.file) {
                let file = &mut layout.files[i];
                file.add_token(
                    &index.files[file.source],
                    reference.line,
                    reference.column,
                    reference.end_column,
                    &reference.to,
                    TokenKind::Reference { is_call: false },
                );
            }
        }
        layout
    }
}

#[cfg(test)]
mod tests;
