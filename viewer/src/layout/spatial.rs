use super::geometry::{Point, Rect};
use std::collections::{BTreeMap, BTreeSet};

type Cell = (i64, i64);

pub struct SpatialGrid {
    cell_size: f64,
    cells: BTreeMap<Cell, Vec<usize>>,
}

impl SpatialGrid {
    pub(super) fn new(cell_size: f64) -> Self {
        Self {
            cell_size,
            cells: BTreeMap::new(),
        }
    }

    fn cell(&self, value: f64) -> i64 {
        (value / self.cell_size).floor() as i64
    }

    pub(super) fn insert(&mut self, index: usize, rect: Rect) {
        for x in self.cell(rect.left)..=self.cell(rect.right()) {
            for y in self.cell(rect.bottom())..=self.cell(rect.top) {
                self.cells.entry((x, y)).or_default().push(index);
            }
        }
    }

    // Buckets return candidates. The caller checks exact rectangle containment.
    pub fn at(&self, point: Point) -> &[usize] {
        if !point.x.is_finite() || !point.y.is_finite() {
            return &[];
        }
        self.cells
            .get(&(self.cell(point.x), self.cell(point.y)))
            .map_or(&[], Vec::as_slice)
    }

    pub fn query(&self, rect: Rect) -> Vec<usize> {
        if rect.size.width <= 0.0
            || rect.size.height <= 0.0
            || [rect.left, rect.right(), rect.top, rect.bottom()]
                .iter()
                .any(|v| v.is_nan())
        {
            return Vec::new();
        }
        let first = (self.cell(rect.left), self.cell(rect.bottom()));
        let last = (self.cell(rect.right()), self.cell(rect.top));
        let mut indices = BTreeSet::new();
        for (&(_, y), bucket) in self.cells.range(first..=last) {
            if (first.1..=last.1).contains(&y) {
                indices.extend(bucket.iter().copied());
            }
        }
        indices.into_iter().collect()
    }
}
