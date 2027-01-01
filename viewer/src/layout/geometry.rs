#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

// World Y increases upward. Store the top edge since source lines run downward.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub left: f64,
    pub top: f64,
    pub size: Size,
}

impl Rect {
    pub fn union(self, other: Self) -> Self {
        let left = self.left.min(other.left);
        let top = self.top.max(other.top);
        Self {
            left,
            top,
            size: Size {
                width: self.right().max(other.right()) - left,
                height: top - self.bottom().min(other.bottom()),
            },
        }
    }

    pub fn right(self) -> f64 {
        self.left + self.size.width
    }
    pub fn bottom(self) -> f64 {
        self.top - self.size.height
    }
    pub fn center(self) -> Point {
        Point {
            x: self.left + self.size.width / 2.0,
            y: self.top - self.size.height / 2.0,
        }
    }
}
