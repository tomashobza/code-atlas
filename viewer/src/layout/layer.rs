#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Layer {
    Source,
    Tests,
    Fixtures,
    Stories,
}

impl Layer {
    pub fn classify(path: &str) -> Self {
        let mut parts = path
            .split(['/', '\\'])
            .rev()
            .filter(|part| !part.is_empty() && *part != ".");
        let Some(name) = parts.next() else {
            return Self::Source;
        };
        let lower = name.to_ascii_lowercase();
        let contains = |patterns: &[&str]| patterns.iter().any(|pattern| lower.contains(pattern));
        if contains(&[".stories.", ".story."]) {
            return Self::Stories;
        }
        if lower.ends_with(".snap")
            || contains(&[
                ".fixture.",
                ".fixtures.",
                ".mock.",
                ".mocks.",
                ".stub.",
                ".stubs.",
                ".fake.",
                ".fakes.",
            ])
        {
            return Self::Fixtures;
        }
        let stem = name.rsplit_once('.').map_or(name, |(stem, _)| stem);
        if contains(&[
            ".test.", ".tests.", ".spec.", ".specs.", "_test.", "_tests.", "_spec.", "_specs.",
            "-test.", "-tests.", "-spec.", "-specs.",
        ]) || lower.starts_with("test_")
            || lower.starts_with("spec_")
            || lower == "conftest.py"
            || matches!(
                stem.to_ascii_lowercase().as_str(),
                "test" | "tests" | "spec" | "specs"
            )
            || ["Test", "Tests", "Spec", "Specs"]
                .iter()
                .any(|suffix| stem.ends_with(suffix))
        {
            return Self::Tests;
        }
        // Filename wins, then the innermost matching directory.
        for dir in parts {
            match dir.to_ascii_lowercase().as_str() {
                "stories" | "__stories__" | "storybook" | ".storybook" => return Self::Stories,
                "fixtures" | "fixture" | "__fixtures__" | "mocks" | "mock" | "__mocks__"
                | "testdata" | "test-data" | "test_data" | "snapshots" | "__snapshots__"
                | "stubs" | "__stubs__" | "fakes" => return Self::Fixtures,
                "tests" | "test" | "__tests__" | "spec" | "specs" | "__specs__" | "e2e"
                | "unit-tests" | "integration-tests" => return Self::Tests,
                _ if dir.ends_with("Tests") || dir.ends_with("Specs") => return Self::Tests,
                _ => {}
            }
        }
        Self::Source
    }
}
