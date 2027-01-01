mod app;
pub mod camera;
mod gpu;
mod graph;
mod hit;
pub mod layout;
pub mod model;
mod navigation;
mod pinch;
mod renderer;

use anyhow::{Context, Result, ensure};
use model::AtlasIndex;
use std::{env, fs, path::PathBuf};

fn main() -> Result<()> {
    let mut args = env::args_os().skip(1);
    ensure!(
        args.len() == 1,
        "Usage: atlas-viewer <index.json> (or ./atlas <repository>)"
    );
    let path = PathBuf::from(args.next().unwrap());
    let data = fs::read(&path).with_context(|| format!("Cannot read {}", path.display()))?;
    let index: AtlasIndex = serde_json::from_slice(&data)
        .with_context(|| format!("Invalid Atlas index in {}", path.display()))?;
    drop(data);
    ensure!(!index.files.is_empty(), "No parseable source files found.");
    app::run(index)
}
