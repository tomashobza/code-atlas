use serde::Deserialize;

#[derive(Deserialize, Clone)]
pub struct AtlasIndex {
    pub files: Vec<std::sync::Arc<AtlasFile>>,
    pub calls: Vec<AtlasCall>,
    pub refs: Option<Vec<AtlasReference>>,
    pub review: Option<Vec<AtlasReviewStep>>,
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasFile {
    pub path: String,
    pub lines: Vec<String>,
    pub symbols: Vec<AtlasSymbol>,
    pub diff: Option<String>,
    pub context: Option<bool>,
    // Display lines map to one-based source lines. Removed lines use zero.
    pub real_lines: Option<Vec<usize>>,
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasSymbol {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub start_line: usize,
    pub end_line: usize,
    pub name_line: Option<usize>,
    pub name_column: Option<usize>,
    pub name_end_column: Option<usize>,
    pub navigation_priority: Option<i32>,
}

// The indexer reports one-based lines and zero-based, end-exclusive UTF-16 columns.
#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasCall {
    pub from: String,
    pub to: String,
    pub file: String,
    pub line: usize,
    pub column: usize,
    pub end_column: usize,
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasReference {
    pub from: Option<String>,
    pub to: String,
    pub file: String,
    pub line: usize,
    pub column: usize,
    pub end_column: usize,
    pub inferred: Option<bool>,
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasReviewStep {
    pub id: String,
    pub file: String,
    pub start_line: usize,
    pub end_line: usize,
    pub title: String,
    pub symbol: Option<String>,
    pub added: usize,
    pub removed: usize,
    pub callers: usize,
    pub calls: Option<Vec<String>>,
    pub reading: Option<Vec<AtlasReadingBlock>>,
    pub omitted_evidence: Option<usize>,
}

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AtlasReadingBlock {
    pub role: String,
    pub title: String,
    pub file: String,
    pub diff: String,
    pub lines: Vec<String>,
    pub first_line: usize,
    pub highlight_line: usize,
    pub anchor_line: usize,
    pub real_line: Option<usize>,
    pub state_label: Option<String>,
}

impl AtlasIndex {
    pub fn filtered(&self, hidden: [bool; 4]) -> Self {
        use crate::layout::layer::Layer;
        use std::collections::HashSet;
        let mut paths = [HashSet::new(), HashSet::new()];
        let mut ids = [HashSet::new(), HashSet::new()];
        let mut files = vec![];
        for file in &self.files {
            let off = hidden[Layer::classify(&file.path) as usize] as usize;
            paths[off].insert(file.path.as_str());
            ids[off].extend(file.symbols.iter().map(|s| s.id.as_str()));
            if off == 0 {
                files.push(file.clone());
            }
        }
        let visible = |id: &str| {
            ids[0].contains(id)
                || !(ids[1].contains(id)
                    || paths[1].contains(id)
                    || id
                        .split_once('#')
                        .or_else(|| id.split_once("::"))
                        .is_some_and(|(path, _)| paths[1].contains(path)))
        };
        let calls = self
            .calls
            .iter()
            .filter(|c| paths[0].contains(c.file.as_str()) && visible(&c.from) && visible(&c.to))
            .cloned()
            .collect();
        let refs = self.refs.as_ref().map(|refs| {
            refs.iter()
                .filter(|r| {
                    paths[0].contains(r.file.as_str())
                        && r.from.as_deref().is_none_or(visible)
                        && visible(&r.to)
                })
                .cloned()
                .collect()
        });
        let review = self.review.as_ref().map(|steps| {
            steps
                .iter()
                .filter(|s| paths[0].contains(s.file.as_str()))
                .cloned()
                .collect()
        });
        Self {
            files,
            calls,
            refs,
            review,
        }
    }
}

#[test]
fn filters_hidden_files_and_both_ends_of_references() {
    let index:AtlasIndex=serde_json::from_value(serde_json::json!({
        "files":[{"path":"app.ts","lines":[],"symbols":[]},
            {"path":"app.test.ts","lines":[],"symbols":[{"id":"test","name":"test","kind":"function","startLine":1,"endLine":1}]}],
        "calls":[{"file":"app.ts","from":"main","to":"test","line":1,"column":0,"endColumn":1}],
        "refs":[
            {"file":"app.test.ts","to":"main","line":1,"column":0,"endColumn":1},
            {"file":"app.ts","to":"app.test.ts#hidden","line":1,"column":0,"endColumn":1},
            {"file":"app.ts","from":"app.test.ts::hidden","to":"main","line":1,"column":0,"endColumn":1},
            {"file":"app.ts","to":"external","line":1,"column":0,"endColumn":1}]
    })).unwrap();
    let visible = index.filtered([false, true, false, false]);
    assert_eq!(visible.files.len(), 1);
    assert!(visible.calls.is_empty());
    let refs = visible.refs.unwrap();
    assert_eq!(refs.len(), 1);
    assert_eq!(refs[0].to, "external");
    assert!(index.filtered([true; 4]).files.is_empty());
    assert_eq!(index.filtered([false; 4]).refs.unwrap().len(), 4);
}
