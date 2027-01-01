use crate::{
    camera::Camera,
    layout::{
        Layout, TokenKind,
        geometry::{Point, Rect, Size},
        metrics::{LINE_HEIGHT, line_top},
    },
    model::AtlasIndex,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    Directory(usize),
    File(usize),
    Symbol(usize, usize),
}

impl Target {
    pub fn frame(self, layout: &Layout) -> Rect {
        match self {
            Self::Directory(i) => layout.directories[i].frame,
            Self::File(i) => layout.files[i].frame,
            Self::Symbol(i, j) => layout.files[i].symbols[j].frame,
        }
    }
    pub fn destination(self, layout: &Layout) -> Option<Point> {
        match self {
            Self::Directory(_) => None,
            Self::File(i) => {
                let r = layout.files[i].frame;
                Some(Point {
                    x: r.center().x,
                    y: r.top - (r.size.height * 0.5).min(16.0 * LINE_HEIGHT),
                })
            }
            Self::Symbol(i, j) => Some(layout.files[i].symbols[j].jump),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Hit {
    pub role: &'static str,
    pub target: Target,
    pub frame: Rect,
}

pub struct LabelHit {
    pub bounds: [f64; 4],
    pub target: Target,
    pub sticky: bool,
}

fn contains(r: Rect, p: Point) -> bool {
    p.x >= r.left && p.x < r.right() && p.y <= r.top && p.y > r.bottom()
}

pub fn resolve(
    layout: &Layout,
    index: &AtlasIndex,
    camera: Camera,
    size: Size,
    labels: &[LabelHit],
    pointer: Point,
) -> Option<Hit> {
    let p = camera.world(pointer, size);
    let label = labels.iter().find(|label| {
        let [x, y, right, bottom] = label.bounds;
        (x..right).contains(&pointer.x) && (y..bottom).contains(&pointer.y)
    });
    let target_hit = |target: Target| Hit {
        role: "",
        target,
        frame: target.frame(layout),
    };
    if let Some(label) = label.filter(|l| l.sticky) {
        return Some(target_hit(label.target));
    }
    let file = layout
        .file_grid
        .at(p)
        .iter()
        .copied()
        .find(|&i| contains(layout.files[i].frame, p));
    let semantic = index.refs.is_some();
    if let Some(i) = file.filter(|_| camera.scale >= 0.2) {
        let file = &layout.files[i];
        let offset = line_top(file.frame, 1) - p.y;
        let line = (offset / LINE_HEIGHT).floor() as usize + 1;
        if let Some(tokens) = file.tokens.get(&line).filter(|_| offset >= 0.0) {
            let best = tokens
                .iter()
                .filter_map(|t| {
                    let rank = match t.kind {
                        TokenKind::Declaration if semantic => 0,
                        TokenKind::Reference { .. } if semantic => 1,
                        TokenKind::Call => 2,
                        _ => return None,
                    };
                    let r = t.frame;
                    if p.x < r.left - 2.0 || p.x > r.right() + 2.0 {
                        return None;
                    }
                    let &(i, j) = layout.symbol_by_id.get(&t.target)?;
                    Some((
                        (!contains(r, p), rank),
                        Hit {
                            role: match t.kind {
                                TokenKind::Declaration => "",
                                TokenKind::Reference { is_call: false } => "ref",
                                _ => "call",
                            },
                            target: Target::Symbol(i, j),
                            frame: r,
                        },
                    ))
                })
                .min_by_key(|(key, _)| *key);
            if let Some((_, hit)) = best {
                return Some(hit);
            }
        }
    }
    if let Some(label) = label {
        return Some(target_hit(label.target));
    }
    if let Some(i) = file {
        if camera.scale >= 0.14 && (!semantic || camera.scale < 0.2) {
            if let Some((j, _)) = layout.files[i]
                .symbols
                .iter()
                .enumerate()
                .filter(|(_, s)| contains(s.frame, p))
                .min_by(|a, b| a.1.frame.size.height.total_cmp(&b.1.frame.size.height))
            {
                return Some(target_hit(Target::Symbol(i, j)));
            }
        }
        return Some(target_hit(Target::File(i)));
    }
    layout
        .directory_grid
        .at(p)
        .iter()
        .copied()
        .find(|&i| contains(layout.directories[i].frame, p))
        .map(|i| target_hit(Target::Directory(i)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sticky_labels_win_over_tokens_and_tokens_win_over_file_labels() {
        let index: AtlasIndex = serde_json::from_value(json!({
            "files":[{"path":"app.ts","lines":["\tf()"],"symbols":[]},
                {"path":"lib.ts","lines":["function f() {}"],"symbols":[
                    {"id":"f","kind":"function","name":"f","startLine":1,"endLine":1}
                ]}],
            "calls":[],"refs":[{"file":"app.ts","line":1,"column":1,"endColumn":2,"to":"f"}]
        }))
        .unwrap();
        let layout = Layout::build(&index);
        let size = Size {
            width: 800.0,
            height: 600.0,
        };
        let camera = Camera::fit(layout.bounds, size);
        let r = layout.files[0].tokens[&1][0].frame;
        let p = camera.screen(r.center(), size);
        let mut label = LabelHit {
            bounds: [p.x - 10.0, p.y - 10.0, p.x + 10.0, p.y + 10.0],
            target: Target::File(0),
            sticky: false,
        };
        let lookup = |label: &LabelHit| {
            resolve(
                &layout,
                &index,
                camera,
                size,
                std::slice::from_ref(label),
                p,
            )
            .unwrap()
        };
        assert_eq!(
            lookup(&label),
            Hit {
                target: Target::Symbol(1, 0),
                role: "ref",
                frame: r
            }
        );
        label.sticky = true;
        assert_eq!(lookup(&label).target, Target::File(0));
        label.bounds = [0.0, 0.0, 10.0, 10.0];
        label.sticky = false;
        assert_eq!(
            resolve(&layout, &index, camera, size, &[label], Point::default())
                .unwrap()
                .target,
            Target::File(0)
        );
    }
}
