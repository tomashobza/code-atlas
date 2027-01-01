use super::*;
use crate::layout::geometry::Rect;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum FinderTarget {
    File(usize),
    Symbol(usize, usize),
    Folder(Rect),
}
use crate::{layout::Layout, model::AtlasIndex};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum FinderScope {
    Files,
    Symbols,
}

pub struct Finder {
    pub scope: FinderScope,
    pub query: String,
    pub selected: usize,
    entries: Vec<Entry>,
    matches: Vec<usize>,
    changed: bool,
}

struct Entry {
    target: FinderTarget,
    name: String,
    breadcrumb: String,
    detail: String,
    name_key: String,
    detail_key: String,
    priority: i32,
    references: usize,
}

impl Finder {
    pub fn new(layout: &Layout, index: &AtlasIndex) -> Self {
        let mut entries = Vec::new();
        let mut references = std::collections::HashMap::new();
        if let Some(refs) = &index.refs {
            for reference in refs.iter().filter(|r| r.inferred != Some(true)) {
                *references.entry(reference.to.as_str()).or_insert(0) += 1;
            }
        } else {
            for call in &index.calls {
                *references.entry(call.to.as_str()).or_insert(0) += 1;
            }
        }
        let mut add = |target, name: &str, detail: String, priority, references| {
            entries.push(Entry {
                target,
                name: name.into(),
                breadcrumb: String::new(),
                name_key: name.to_lowercase(),
                detail_key: detail.to_lowercase(),
                detail,
                priority,
                references,
            });
        };
        for (i, placed) in layout.files.iter().enumerate() {
            let file = &index.files[placed.source];
            add(
                FinderTarget::File(i),
                file.path.rsplit('/').next().unwrap_or(&file.path),
                file.path.clone(),
                1,
                0,
            );
            for (j, symbol) in file.symbols.iter().enumerate() {
                add(
                    FinderTarget::Symbol(i, j),
                    &symbol.name,
                    format!(
                        "{}  {}:{}",
                        symbol.kind,
                        file.path,
                        line(file, symbol.start_line)
                    ),
                    symbol.navigation_priority.unwrap_or(2),
                    references.get(symbol.id.as_str()).copied().unwrap_or(0),
                );
            }
        }
        let mut folders = std::collections::BTreeMap::new();
        for directory in &layout.directories {
            let mut path = directory.name.as_str();
            while !path.is_empty() && path != "." {
                folders
                    .entry(path)
                    .and_modify(|bounds: &mut Rect| {
                        *bounds = bounds.union(directory.frame);
                    })
                    .or_insert(directory.frame);
                let Some((parent, _)) = path.rsplit_once('/') else {
                    break;
                };
                path = parent;
            }
        }
        for (path, bounds) in folders {
            add(
                FinderTarget::Folder(bounds),
                path.rsplit('/').next().unwrap_or(path),
                path.to_owned(),
                1,
                0,
            );
        }
        // Group files and symbols separately, independent of the current query.
        let mut groups = std::collections::HashMap::new();
        for (i, entry) in entries.iter().enumerate() {
            let key = (
                std::mem::discriminant(&entry.target),
                entry.name_key.as_str(),
            );
            groups.entry(key).or_insert_with(Vec::new).push(i);
        }
        let duplicates: Vec<_> = groups
            .into_values()
            .filter(|group| group.len() > 1)
            .collect();
        for group in duplicates {
            let paths: Vec<_> = group
                .iter()
                .map(|&i| {
                    let (file, symbol) = match entries[i].target {
                        FinderTarget::File(file) => (file, None),
                        FinderTarget::Symbol(file, symbol) => (file, Some(symbol)),
                        FinderTarget::Folder(_) => {
                            let parent = entries[i]
                                .detail
                                .rsplit_once('/')
                                .map_or(".", |(parent, _)| parent);
                            return (parent, None);
                        }
                    };
                    let source = &index.files[layout.files[file].source];
                    let path = if symbol.is_some() {
                        source.path.as_str()
                    } else {
                        source
                            .path
                            .rsplit_once('/')
                            .map_or(".", |(parent, _)| parent)
                    };
                    let number = symbol.map(|j| line(source, source.symbols[j].start_line));
                    (path, number)
                })
                .collect();
            for (i, breadcrumb) in group.into_iter().zip(breadcrumbs(&paths)) {
                entries[i].breadcrumb = breadcrumb;
            }
        }
        let mut finder = Self {
            scope: FinderScope::Files,
            query: String::new(),
            selected: 0,
            entries,
            matches: Vec::new(),
            changed: index.review.is_some(),
        };
        finder.refresh();
        finder
    }

    pub fn refresh(&mut self) {
        let query = self.query.trim().to_lowercase();
        let mut ranked: Vec<_> = self
            .entries
            .iter()
            .enumerate()
            .filter_map(|(i, entry)| {
                if !matches!(
                    (self.scope, entry.target),
                    (
                        FinderScope::Files,
                        FinderTarget::File(_) | FinderTarget::Folder(_)
                    ) | (FinderScope::Symbols, FinderTarget::Symbol(_, _))
                ) {
                    return None;
                }
                let score = if query.is_empty()
                    || entry.name_key == query
                    || (matches!(entry.target, FinderTarget::Folder(_))
                        && entry.detail_key == query.trim_end_matches('/'))
                {
                    0
                } else if entry.name_key.starts_with(&query) {
                    1
                } else if entry.name_key.contains(&query) {
                    2
                } else if entry.detail_key.contains(&query) {
                    3
                } else if subsequence(&entry.name_key, &query) {
                    4
                } else {
                    return None;
                };
                Some((score, i))
            })
            .collect();
        ranked.sort_unstable_by(|a, b| {
            let left = &self.entries[a.1];
            let right = &self.entries[b.1];
            a.0.cmp(&b.0)
                .then_with(|| left.priority.cmp(&right.priority))
                .then_with(|| right.references.cmp(&left.references))
                .then_with(|| {
                    (&left.name_key, &left.detail_key, a.1).cmp(&(
                        &right.name_key,
                        &right.detail_key,
                        b.1,
                    ))
                })
        });
        self.matches = ranked.into_iter().map(|(_, i)| i).collect();
        self.selected = 0;
    }

    pub fn move_selection(&mut self, delta: isize) {
        self.selected = self
            .selected
            .saturating_add_signed(delta)
            .min(self.matches.len().saturating_sub(1));
    }

    pub fn target(&self, row: usize) -> Option<FinderTarget> {
        self.matches.get(row).map(|&i| self.entries[i].target)
    }

    pub(super) fn draw(
        &self,
        v: &View,
        out: &mut Vec<Quad>,
        buttons: &mut Vec<([f64; 4], Action)>,
    ) {
        let w = (v.size.width - 24.).clamp(120., 600.);
        let x = (v.size.width - w) / 2.;
        let y = 16.;
        let rows = (((v.size.height - 105.) / 42.) as usize).clamp(1, 8);
        let offset = self.selected.saturating_sub(rows - 1);
        let count = self.matches.len().min(rows).max(1);
        let h = 70. + count as f64 * 42.;
        out.push(Quad::new(0., 0., v.size.width, v.size.height, 0x0b111a).alpha(0.65));
        out.push(Quad::new(x, y, w, h, 0x41536d));
        out.push(Quad::new(x + 1., y + 1., w - 2., h - 2., 0x101927));
        let capacity = ((w - 60.) / 8.) as usize;
        let prompt = if self.query.is_empty() {
            match self.scope {
                FinderScope::Files => "Find a file or folder",
                FinderScope::Symbols => "Find a symbol",
            }
        } else {
            &self.query
        };
        text(out, x + 14., y + 9., 1.1, &clip(prompt, capacity), WHITE);
        text(
            out,
            x + 14.,
            y + 31.,
            0.9,
            match (self.scope, self.changed) {
                (FinderScope::Files, false) => "Files and folders",
                (FinderScope::Symbols, false) => "Symbols",
                (FinderScope::Files, true) => "Files and folders in diff snapshot",
                (FinderScope::Symbols, true) => "Symbols in diff snapshot",
            },
            MUTED,
        );
        if self.matches.is_empty() {
            text(out, x + 14., y + 57., 1., "No matches", MUTED);
        }
        for (visible, &i) in self.matches.iter().skip(offset).take(rows).enumerate() {
            let row = offset + visible;
            let top = y + 50. + visible as f64 * 42.;
            let entry = &self.entries[i];
            let bounds = [x + 7., top, w - 14., 40.];
            buttons.push((bounds, Action::FinderRow(row)));
            if row == self.selected {
                out.push(Quad::new(bounds[0], top, bounds[2], bounds[3], 0x253d58));
            }
            let icon_x = x + 17.;
            let icon_y = top + 11.;
            if matches!(entry.target, FinderTarget::Folder(_)) {
                out.push(Quad::new(icon_x - 1., icon_y + 2., 7., 4., COLORS[2]));
                out.push(Quad::new(icon_x - 1., icon_y + 5., 16., 11., COLORS[2]));
            } else if matches!(entry.target, FinderTarget::File(_)) {
                out.push(Quad::new(icon_x, icon_y, 13., 17., BLUE));
                out.push(Quad::new(icon_x + 2., icon_y + 2., 9., 13., 0x24374b));
                out.push(Quad::new(icon_x + 4., icon_y + 6., 5., 1., BLUE));
                out.push(Quad::new(icon_x + 4., icon_y + 10., 5., 1., BLUE));
            } else {
                text(out, icon_x - 2., icon_y, 1.1, "{}", COLORS[1]);
            }
            let name_limit = if entry.breadcrumb.is_empty() {
                capacity
            } else {
                capacity.saturating_sub((capacity / 2).min(entry.breadcrumb.chars().count() + 3))
            };
            let name = clip(&entry.name, name_limit);
            text(out, x + 43., top + 3., 1., &name, WHITE);
            if !entry.breadcrumb.is_empty() {
                let used = name.chars().count() + 2;
                text(
                    out,
                    x + 43. + used as f64 * 7.2,
                    top + 4.,
                    0.94,
                    &clip(&entry.breadcrumb, capacity.saturating_sub(used)),
                    MUTED,
                );
            }
            text(
                out,
                x + 43.,
                top + 21.,
                0.9,
                &clip(&entry.detail, capacity),
                MUTED,
            );
        }
    }
}

fn breadcrumbs(paths: &[(&str, Option<usize>)]) -> Vec<String> {
    let mut counts = std::collections::HashMap::new();
    for &(path, _) in paths {
        for suffix in suffixes(path) {
            *counts.entry(suffix).or_insert(0) += 1;
        }
    }
    paths
        .iter()
        .map(|&(path, number)| {
            if let Some(unique) = suffixes(path).find(|suffix| counts[suffix] == 1) {
                return unique.to_string();
            }
            match number {
                Some(line) => format!("./{path}:{line}"),
                None => format!("./{path}"),
            }
        })
        .collect()
}

fn suffixes(path: &str) -> impl Iterator<Item = &str> {
    path.rmatch_indices('/')
        .map(|(i, _)| &path[i + 1..])
        .chain(std::iter::once(path))
}

fn subsequence(name: &str, query: &str) -> bool {
    let mut name = name.chars();
    query.chars().all(|wanted| name.any(|ch| ch == wanted))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn folders_fit_descendants_and_restore_history() {
        use crate::{camera::Camera, layout::geometry::Size, navigation::Navigation};
        let files: Vec<_> = ["src/ui/a.ts", "src/api/b.ts", "src2/ui/c.ts"]
            .iter()
            .map(|path| json!({"path":path,"lines":["x"],"symbols":[]}))
            .collect();
        let index: AtlasIndex = serde_json::from_value(json!({"files":files,"calls":[]})).unwrap();
        let layout = Layout::build(&index);
        let mut finder = Finder::new(&layout, &index);
        finder.query = "src".into();
        finder.refresh();
        let Some(FinderTarget::Folder(bounds)) = finder.target(0) else {
            panic!("missing parent")
        };
        let frame = |name| {
            layout
                .directories
                .iter()
                .find(|d| d.name == name)
                .unwrap()
                .frame
        };
        assert_eq!(bounds, frame("src/api").union(frame("src/ui")));
        finder.query = "src/ui/".into();
        finder.refresh();
        assert_eq!(
            finder.target(0),
            Some(FinderTarget::Folder(frame("src/ui")))
        );
        let size = Size {
            width: 900.,
            height: 600.,
        };
        let mut nav = Navigation::new(layout.bounds, size);
        let origin = nav.camera;
        nav.visit_folder(bounds);
        nav.tick(std::time::Instant::now() + std::time::Duration::from_secs(1));
        assert_eq!(nav.camera, Camera::fit(bounds, size));
        nav.history(false);
        nav.tick(std::time::Instant::now() + std::time::Duration::from_secs(1));
        assert_eq!(nav.camera, origin);
    }

    #[test]
    fn duplicate_names_use_shortest_distinguishing_path() {
        assert_eq!(
            breadcrumbs(&[
                ("src/api/shared", None),
                ("src/ui/shared", None),
                ("src/test", None)
            ]),
            ["api/shared", "ui/shared", "test"]
        );
        assert_eq!(
            breadcrumbs(&[("lib/a.ts", Some(3)), ("lib/a.ts", Some(8))]),
            ["./lib/a.ts:3", "./lib/a.ts:8"]
        );
    }

    #[test]
    fn ranks_file_and_symbol_matches_and_respects_the_filtered_index() {
        let index: AtlasIndex = serde_json::from_value(json!({
            "files": [
                {"path":"src/queue.ts","lines":["class Queue {}"],"symbols":[
                    {"id":"queue","name":"Queue","kind":"class","startLine":1,"endLine":1},
                    {"id":"enqueue","name":"Queue.enqueue","kind":"method","startLine":1,"endLine":1}
                ]},
                {"path":"src/queue.test.ts","lines":["test()"],"symbols":[]}
            ],
            "calls": [],
            "refs": [
                {"to":"queue","file":"src/queue.ts","line":1,"column":0,"endColumn":1,"inferred":true},
                {"to":"enqueue","file":"src/queue.ts","line":1,"column":1,"endColumn":2}
            ]
        })).unwrap();
        let layout = Layout::build(&index);
        let mut finder = Finder::new(&layout, &index);
        finder.scope = FinderScope::Symbols;
        finder.query = "QUEUE".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 0))));
        finder.scope = FinderScope::Files;
        finder.query = "queue.ts".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::File(_))));
        finder.scope = FinderScope::Symbols;
        finder.query = "q.enq".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 1))));
        assert_eq!(finder.target(1), None);

        finder.query.clear();
        finder.refresh();
        let size = crate::layout::geometry::Size {
            width: 640.,
            height: 480.,
        };
        let camera = crate::camera::Camera::fit(layout.files[0].frame, size);
        let view = View::new(&camera, size, &layout, &index);
        let mut quads = Vec::new();
        let mut buttons = Vec::new();
        finder.draw(&view, &mut quads, &mut buttons);
        assert_eq!(buttons.len(), 2);
        assert!(quads.iter().any(|quad| quad.glyph == u32::from('{')));
        finder.scope = FinderScope::Files;
        finder.refresh();
        quads.clear();
        finder.draw(&view, &mut quads, &mut buttons);
        assert!(
            quads
                .iter()
                .any(|quad| { quad.rect[2] == 13. && quad.rect[3] == 17. && quad.glyph == 0 })
        );

        finder.scope = FinderScope::Files;
        finder.query = "queue".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::File(_))));
        assert!(matches!(finder.target(1), Some(FinderTarget::File(_))));
        assert_eq!(finder.target(2), None);

        finder.scope = FinderScope::Symbols;
        finder.query = "q".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 1))));
        assert_eq!(finder.target(2), None);
        finder.query = "queue".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 0))));

        // A stronger tier beats more references, but never a better text match.
        let mut ranked = index.clone();
        let file = std::sync::Arc::make_mut(&mut ranked.files[0]);
        file.symbols[0].navigation_priority = Some(1);
        file.symbols[1].navigation_priority = Some(4);
        let mut finder = Finder::new(&layout, &ranked);
        finder.scope = FinderScope::Symbols;
        finder.query = "q".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 0))));
        finder.query = "queue.enqueue".into();
        finder.refresh();
        assert!(matches!(finder.target(0), Some(FinderTarget::Symbol(_, 1))));

        let filtered = index.filtered([false, true, false, false]);
        let layout = Layout::build(&filtered);
        let mut finder = Finder::new(&layout, &filtered);
        finder.query = "queue.test".into();
        finder.refresh();
        assert_eq!(finder.target(0), None);
    }
}
