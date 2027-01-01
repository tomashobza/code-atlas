use super::*;
use serde_json::json;

fn fixture() -> AtlasIndex {
    serde_json::from_value(json!({
        "files":[{"path":"a.ts","lines":["function f() {}"],"symbols":[
            {"id":"f","name":"f","kind":"function","startLine":1,"endLine":1}
        ]},{"path":"b.ts","lines":vec!["f();";31],"symbols":[
            {"id":"g","name":"g","kind":"function","startLine":1,"endLine":31}
        ]}],
        "refs":[
            {"file":"b.ts","line":2,"column":0,"endColumn":1,"from":"g","to":"f"},
            {"file":"b.ts","line":2,"column":0,"endColumn":1,"from":"g","to":"f"},
            {"file":"b.ts","line":30,"column":0,"endColumn":1,"from":"g","to":"f"}
        ],
        "calls":[{"file":"b.ts","line":2,"column":0,"endColumn":1,"from":"g","to":"f"}]
    }))
    .unwrap()
}

#[test]
fn groups_repeated_uses_and_preserves_fold_anchor() {
    let index = fixture();
    let layout = Layout::build(&index);
    let mut graph = Graph::build(&layout, &index, 0, 0);
    assert_eq!(graph.edges, [(1, 0)]);
    assert_eq!(graph.blocks[0].badge, "focus  2 refs");
    assert_eq!(graph.blocks[1].highlights, [2, 30]);
    assert_eq!(graph.blocks[1].visible, (1, 11));
    let before = graph.blocks[1].frame;
    let delta = graph.toggle(&layout, &index, Some(1));
    let after = graph.blocks[1].frame;
    assert_eq!(after.left - delta.x, before.left);
    assert_eq!(after.top - delta.y, before.top);
    assert_eq!(graph.blocks[1].visible, (1, 31));
    graph.toggle(&layout, &index, None);
    assert_eq!(graph.blocks[1].frame, before);
}

#[test]
fn legacy_calls_work_in_both_directions() {
    let mut index = fixture();
    index.refs = None;
    let layout = Layout::build(&index);
    let f = Graph::build(&layout, &index, 0, 0);
    let g = Graph::build(&layout, &index, 1, 0);
    assert_eq!(f.edges, [(1, 0)]);
    assert_eq!(g.edges, [(0, 1)]);
    assert!(g.blocks[1].frame.left > g.blocks[0].frame.right());
}

#[test]
fn cap_and_rank_exact_before_inferred_across_files() {
    let mut index = fixture();
    for n in 0..14 {
        let file = format!("c{n}.ts");
        index.files.push(
            serde_json::from_value(json!({"path":file,"lines":["f()"],"symbols":[]})).unwrap(),
        );
        index.refs.as_mut().unwrap().push(
            serde_json::from_value(json!({
                "file":file,"line":1,"column":0,"endColumn":1,"to":"f","inferred":n==0
            }))
            .unwrap(),
        );
    }
    let layout = Layout::build(&index);
    let graph = Graph::build(&layout, &index, 0, 0);
    assert_eq!(graph.blocks.len(), 13);
    assert_eq!(graph.blocks[0].badge, "focus  13 of 16 refs");
    assert_eq!(graph.blocks[1].name, "g");
    assert!(!graph.blocks.iter().any(|b| b.badge == "name match"));
}

#[test]
fn top_level_scope_ignores_quoted_braces() {
    let mut index = fixture();
    let file = std::sync::Arc::make_mut(&mut index.files[1]);
    file.lines = [
        "import {f} from './a';",
        "test('case', () => {",
        " f('}');",
        "});",
        "",
    ]
    .map(String::from)
    .into();
    file.symbols.clear();
    assert_eq!(source::context(file, 3), (2, 4));
    assert_eq!(source::context(file, 1), (1, 1));
}

#[test]
fn folds_only_when_more_than_three_lines_would_be_hidden() {
    for limit in [11, 14, 18, 22] {
        let short = Block::new(0, "", "", (5, 5 + limit + 2), 6, limit);
        assert_eq!(short.hidden(), 0);
        let long = Block::new(0, "", "", (5, 5 + limit + 3), 6, limit);
        assert_eq!(long.hidden(), 4);
    }
}
