use crate::layout::geometry::{Point, Rect, Size};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Camera {
    pub center: Point,
    pub scale: f64,
}

impl Camera {
    pub fn fit(bounds: Rect, viewport: Size) -> Self {
        let size = bounds.size;
        if size.width <= 0.0
            || size.height <= 0.0
            || viewport.width <= 0.0
            || viewport.height <= 0.0
        {
            return Self {
                center: Point::default(),
                scale: 1.0,
            };
        }
        let horizontal = viewport.width * 0.88 / size.width.max(1.0);
        let vertical = viewport.height * 0.88 / size.height.max(1.0);
        Self {
            center: bounds.center(),
            scale: horizontal.min(vertical).clamp(0.0001, 1.4),
        }
    }
}

impl Camera {
    pub fn world(&self, point: Point, size: Size) -> Point {
        Point {
            x: self.center.x + (point.x - size.width / 2.0) / self.scale,
            y: self.center.y - (point.y - size.height / 2.0) / self.scale,
        }
    }

    pub fn screen(&self, point: Point, size: Size) -> Point {
        Point {
            x: size.width / 2.0 + (point.x - self.center.x) * self.scale,
            y: size.height / 2.0 - (point.y - self.center.y) * self.scale,
        }
    }
}
