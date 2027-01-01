use super::*;
use crate::camera::Camera;
use serde_json::json;

fn build(files: serde_json::Value) -> Layout {
    let index = serde_json::from_value(json!({"files":files, "calls":[]})).unwrap();
    Layout::build(&index)
}

#[test]
fn single_directory_uses_wide_layout_and_shortest_column() {
    let files: Vec<_> = ["d", "a", "c", "b"]
        .map(|name| {
            json!({
                "path":name, "lines":if name == "a" {vec!["x";10]} else {vec!["x"]}, "symbols":[]
            })
        })
        .into();
    let map = build(json!(files));
    assert_eq!(map.directories[0].name, ".");
    assert_eq!(map.files[0].source, 1);
    let b = map.files[1].frame;
    assert_eq!(
        b,
        Rect {
            left: 269.0,
            top: -80.0,
            size: Size {
                width: 197.0,
                height: 64.0
            }
        }
    );
    assert_eq!(map.files[3].frame.left, b.left);
    assert_eq!(map.files[3].frame.top, b.bottom() - 42.0);
    assert_eq!(
        map.bounds.size,
        Size {
            width: 735.0,
            height: 317.0
        }
    );
}

#[test]
fn directories_pack_into_gaps_without_overlap_and_ignore_input_order() {
    let mut files: Vec<_> = (0..35)
        .map(|i| {
            json!({
                "path": format!("src/{i}/a.ts"), "lines":vec!["ab";i*3], "symbols":[]
            })
        })
        .collect();
    let map = build(json!(files));
    files.reverse();
    let reversed = build(json!(files));
    assert_eq!(map.bounds, reversed.bounds);
    assert!(map.directories.iter().any(|d| d.frame.top < 0.0));
    for (i, d) in map.directories.iter().enumerate() {
        let a = d.frame;
        assert_eq!(a, reversed.directories[i].frame);
        assert!(map.directory_grid.at(a.center()).contains(&i));
        assert!(map.file_grid.at(map.files[i].frame.center()).contains(&i));
        for other in &map.directories[..i] {
            let b = other.frame;
            assert!(
                a.right() + 96.0 <= b.left
                    || b.right() + 96.0 <= a.left
                    || a.bottom() - 96.0 >= b.top
                    || b.bottom() - 96.0 >= a.top
            );
        }
    }
    assert_eq!(map.file_grid.query(map.bounds), (0..35).collect::<Vec<_>>());
}

#[test]
fn diff_spans_use_display_lines_utf16_and_tabs() {
    let index = serde_json::from_value(json!({
        "files":[{"path":"tests/a.ts","lines":["removed","\t😀foo()"],"realLines":[0,1],"diff":"-+",
            "symbols":[{"id":"f","kind":"function","name":"foo","startLine":2,"endLine":10,
                "nameLine":2,"nameColumn":3,"nameEndColumn":6}]}],
        "calls":[{"file":"tests/a.ts","from":"a","to":"f","line":2,"column":3,"endColumn":6}],
        "refs":[{"file":"tests/a.ts","to":"f","line":2,"column":3,"endColumn":6},
                {"file":"tests/a.ts","to":"other","line":2,"column":3,"endColumn":6}]
    }))
    .unwrap();
    let map = Layout::build(&index);
    let file = &map.files[map.file_by_path["tests/a.ts"]];
    assert_eq!(file.layer, Layer::Tests);
    assert_eq!(map.symbol_by_id["f"], (0, 0));
    assert_eq!(file.symbols[0].frame.size.height, LINE_HEIGHT);
    assert_eq!(file.symbols[0].jump, file.symbols[0].frame.center());
    let row = &file.tokens[&2];
    assert_eq!(row[0].kind, TokenKind::Declaration);
    assert_eq!(row[1].kind, TokenKind::Call);
    assert_eq!(row[2].kind, TokenKind::Reference { is_call: true });
    assert_eq!(row[3].kind, TokenKind::Reference { is_call: false });
    for token in row {
        assert_eq!(token.frame.left, 34.0 + 14.0 + 4.0 * 7.2);
        assert_eq!(token.frame.top, -80.0 - 38.0 - 15.5);
        assert_eq!(token.frame.size.width, 3.0 * 7.2);
    }
}

#[test]
fn layer_priority_and_metrics() {
    for (path, layer) in [
        ("tests/fixtures/a.ts", Layer::Fixtures),
        ("tests/a.stories.tsx", Layer::Stories),
        ("src/ExampleTests.ts", Layer::Tests),
        ("fixtures/a.spec.ts", Layer::Tests),
        ("src/latest.ts", Layer::Source),
        ("src\\__mocks__\\index.ts", Layer::Fixtures),
    ] {
        assert_eq!(Layer::classify(path), layer);
    }
    assert_eq!(file_size(&["x".repeat(200)]).width, 710.0);
    assert_eq!(file_size(&["\t".repeat(15)]).width, 240.0);
}

#[test]
fn viewport_and_camera_handle_empty_and_extreme_bounds() {
    let empty = build(json!([]));
    assert_eq!(Camera::fit(empty.bounds, Size::default()).scale, 1.0);
    let map = build(json!([{"path":"a.ts","lines":[],"symbols":[]}]));
    let camera = Camera::fit(map.bounds, map.bounds.size);
    assert_eq!(camera.center, map.bounds.center());
    assert!((camera.scale - 0.88).abs() < 1e-10);
    assert_eq!(
        Camera::fit(
            map.bounds,
            Size {
                width: 4000.0,
                height: 4000.0
            }
        )
        .scale,
        1.4
    );
    let huge = Rect {
        left: -1e30,
        top: 1e30,
        size: Size {
            width: 2e30,
            height: 2e30,
        },
    };
    assert_eq!(map.file_grid.query(huge), vec![0]);
    assert!(
        map.file_grid
            .at(Point {
                x: f64::INFINITY,
                y: 0.0
            })
            .is_empty()
    );
}
