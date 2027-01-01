mod review;
use crate::graph::Mode;
use crate::{
    camera::Camera,
    layout::geometry::{Point, Rect, Size},
};
use crate::{graph::Graph, layout::Layout, model::AtlasIndex};
use std::{
    rc::Rc,
    time::{Duration, Instant},
};

#[derive(Clone)]
struct State {
    camera: Camera,
    graph: Option<Rc<Graph>>,
}

pub struct Transition {
    pub map: Camera,
    pub graph: Rc<Graph>,
    pub camera: Camera,
    pub amount: f64,
    pub reduced: bool,
    opening: bool,
    start: Instant,
}

static REDUCED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
fn reduced_motion() -> bool {
    std::process::Command::new("gsettings")
        .args(["get", "org.gnome.desktop.interface", "enable-animations"])
        .output()
        .is_ok_and(|o| o.status.success() && o.stdout.trim_ascii() == b"false")
}

struct Animation {
    start: Instant,
    from: Camera,
    to: Camera,
    duration: f64,
}

#[derive(Clone, Copy)]
pub enum ArrivalTarget {
    Declaration,
    Source(Rect),
}

struct Arrival {
    target: ArrivalTarget,
    started: Option<Instant>,
    opacity: f64,
}

const ARRIVAL_DURATION: Duration = Duration::from_millis(1200);

pub struct Navigation {
    pub current: Option<usize>,
    pub visited: std::collections::HashSet<usize>,
    pub highlight: Option<Rect>,
    pub reason: String,
    pub camera: Camera,
    pub size: Size,
    bounds: Rect,
    min_scale: f64,
    animation: Option<Animation>,
    arrival: Option<Arrival>,
    back: Vec<State>,
    pub graph: Option<Rc<Graph>>,
    pub transition: Option<Transition>,
    forward: Vec<State>,
}

impl Navigation {
    pub fn flow(&mut self, layout: &Layout, index: &AtlasIndex, mode: crate::graph::flow::Flow) {
        if index.review.is_some() || self.mode() == Some(Mode::Flow(mode)) {
            return;
        }
        if let Some(path) = crate::graph::flow::path() {
            match Graph::flow(layout, index, mode, &path) {
                Ok(graph) => self.focus(graph),
                Err(err) => eprintln!("Cannot open ATLAS_FLOW route: {err:#}"),
            }
        }
    }

    pub fn can_back(&self) -> bool {
        !self.back.is_empty()
    }
    pub fn can_forward(&self) -> bool {
        !self.forward.is_empty()
    }
    pub fn new(bounds: Rect, size: Size) -> Self {
        let camera = Camera::fit(bounds, size);
        Self {
            current: None,
            visited: Default::default(),
            highlight: None,
            reason: String::new(),
            camera,
            size,
            bounds,
            min_scale: 0.005_f64.min(camera.scale * 0.5),
            animation: None,
            arrival: None,
            graph: None,
            transition: None,
            back: vec![],
            forward: vec![],
        }
    }

    pub fn resize(&mut self, size: Size) {
        self.size = size;
        self.min_scale = self
            .min_scale
            .min(Camera::fit(self.bounds, size).scale * 0.5);
    }

    pub fn pan(&mut self, dx: f64, dy: f64) {
        self.transition = None;
        self.animation = None;
        self.camera.center.x -= dx / self.camera.scale;
        self.camera.center.y += dy / self.camera.scale;
    }

    pub fn zoom(&mut self, pointer: Point, factor: f64) {
        if !factor.is_finite() || factor <= 0.0 {
            return;
        }
        self.animation = None;
        self.transition = None;
        let anchor = self.camera.world(pointer, self.size);
        self.camera.scale = (self.camera.scale * factor).clamp(self.min_scale, 8.0);
        let after = self.camera.world(pointer, self.size);
        self.camera.center.x += anchor.x - after.x;
        self.camera.center.y += anchor.y - after.y;
    }

    fn animate(&mut self, to: Camera, duration: f64) {
        self.transition = None;
        self.animation = Some(Animation {
            from: self.camera,
            to,
            start: Instant::now(),
            duration,
        });
    }

    pub fn fit(&mut self) {
        self.animate(
            Camera::fit(
                self.graph.as_ref().map_or(self.bounds, |g| g.bounds),
                self.size,
            ),
            0.30,
        );
    }

    pub fn reading(&mut self) {
        self.animate(
            Camera {
                scale: 1.0,
                ..self.camera
            },
            0.25,
        );
    }

    pub fn zoom_step(&mut self, factor: f64) {
        let mut target = self.animation.as_ref().map_or(self.camera, |a| a.to);
        target.scale = (target.scale * factor).clamp(self.min_scale, 8.0);
        self.animate(target, 0.2);
    }

    fn state(&self) -> State {
        State {
            camera: self.camera,
            graph: self.graph.clone(),
        }
    }

    fn remember(&mut self) {
        if !self
            .back
            .last()
            .is_some_and(|s| s.camera == self.camera && s.graph.is_none() && self.graph.is_none())
        {
            self.back.push(self.state());
            if self.back.len() > 100 {
                self.back.remove(0);
            }
        }
        self.forward.clear();
    }

    fn restore(&mut self, state: State) {
        self.arrival = None;
        if self.graph.is_none() && state.graph.is_none() {
            self.animate(state.camera, 0.35);
            return;
        }
        if self.graph.is_some() && state.graph.is_some() {
            self.transition = None;
            self.animation = None;
            self.graph = state.graph;
            self.camera = state.camera;
            return;
        }
        let opening = state.graph.is_some();
        let graph = state
            .graph
            .as_ref()
            .or(self.graph.as_ref())
            .unwrap()
            .clone();
        let reduced = *REDUCED.get_or_init(reduced_motion);
        self.transition = Some(Transition {
            map: if opening { self.camera } else { state.camera },
            camera: if opening { state.camera } else { self.camera },
            graph,
            amount: if opening { 0.0 } else { 1.0 },
            opening,
            reduced,
            start: Instant::now(),
        });
        self.animation = None;
        self.graph = state.graph;
        self.camera = state.camera;
    }

    pub fn focus(&mut self, graph: Graph) {
        self.remember();
        let camera = Camera::fit(graph.bounds, self.size);
        self.min_scale = self.min_scale.min(camera.scale * 0.5);
        self.restore(State {
            camera,
            graph: Some(Rc::new(graph)),
        });
    }

    pub fn visit_folder(&mut self, bounds: Rect) {
        self.remember();
        self.restore(State {
            camera: Camera::fit(bounds, self.size),
            graph: None,
        });
    }

    pub fn visit(&mut self, center: Point) {
        self.remember();
        self.restore(State {
            camera: Camera { center, scale: 1.0 },
            graph: None,
        });
    }

    pub fn fold(&mut self, layout: &Layout, index: &AtlasIndex, one: Option<usize>) {
        let Some(graph) = &mut self.graph else { return };
        self.transition = None;
        self.animation = None;
        let delta = Rc::make_mut(graph).toggle(layout, index, one);
        self.camera.center.x += delta.x;
        self.camera.center.y += delta.y;
    }

    pub fn jump(&mut self, center: Point) {
        self.arrival = None;
        self.remember();
        self.animate(
            Camera {
                center,
                scale: self.camera.scale.max(1.0),
            },
            0.35,
        );
    }

    pub fn history(&mut self, forward: bool) {
        let current = self.state();
        let (source, dest) = if forward {
            (&mut self.forward, &mut self.back)
        } else {
            (&mut self.back, &mut self.forward)
        };
        if let Some(target) = source.pop() {
            dest.push(current);
            self.restore(target);
        }
    }

    pub fn mark_arrival(&mut self, target: ArrivalTarget) {
        self.arrival = Some(Arrival {
            target,
            started: None,
            opacity: 0.0,
        });
    }

    pub fn arrival(&self) -> Option<(ArrivalTarget, f64)> {
        let arrival = self.arrival.as_ref()?;
        arrival.started?;
        Some((arrival.target, arrival.opacity))
    }

    pub fn needs_redraw(&self) -> bool {
        self.moving() || self.arrival.is_some()
    }

    pub fn moving(&self) -> bool {
        self.animation.is_some() || self.transition.is_some()
    }

    pub fn tick(&mut self, now: Instant) {
        self.tick_camera(now);
        let settled = !self.moving();
        if let Some(arrival) = &mut self.arrival {
            if settled {
                arrival.started.get_or_insert(now);
            }
            if let Some(started) = arrival.started {
                let elapsed = now.duration_since(started);
                if elapsed >= ARRIVAL_DURATION {
                    self.arrival = None;
                } else {
                    let fade = (elapsed.as_secs_f64() - 0.45) / 0.75;
                    arrival.opacity = 1.0 - fade.clamp(0.0, 1.0);
                }
            }
        }
    }

    fn tick_camera(&mut self, now: Instant) {
        if let Some(t) = &mut self.transition {
            let progress =
                now.duration_since(t.start).as_secs_f64() / if t.reduced { 0.16 } else { 0.45 };
            if progress >= 1.0 {
                self.transition = None;
            } else {
                let eased = progress * progress * (3.0 - 2.0 * progress);
                t.amount = if t.opening { eased } else { 1.0 - eased };
            }
        }
        let Some(a) = &self.animation else {
            return;
        };
        let t = now.duration_since(a.start).as_secs_f64() / a.duration;
        if t >= 1.0 {
            self.camera = a.to;
            self.animation = None;
            return;
        }
        // Match the Swift viewer's cubic easing and logarithmic zoom.
        let eased = if t < 0.5 {
            4.0 * t.powi(3)
        } else {
            1.0 - 4.0 * (1.0 - t).powi(3)
        };
        let lerp = |x: f64, y: f64| x + (y - x) * eased;
        self.camera = Camera {
            center: Point {
                x: lerp(a.from.center.x, a.to.center.x),
                y: lerp(a.from.center.y, a.to.center.y),
            },
            scale: lerp(a.from.scale.ln(), a.to.scale.ln()).exp(),
        };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn map() -> Navigation {
        let bounds = Rect {
            left: 100.0,
            top: -10.0,
            size: Size {
                width: 2000.0,
                height: 800.0,
            },
        };
        Navigation::new(
            bounds,
            Size {
                width: 800.0,
                height: 600.0,
            },
        )
    }

    fn finish(nav: &mut Navigation) {
        nav.tick(Instant::now() + Duration::from_secs(1));
    }

    #[test]
    fn zoom_preserves_anchor_even_at_limits() {
        let mut nav = map();
        let pointer = Point { x: 212.0, y: 479.0 };
        let anchor = nav.camera.world(pointer, nav.size);
        for factor in [1.25, 1000.0, 0.00001] {
            nav.zoom(pointer, factor);
            let projected = nav.camera.screen(anchor, nav.size);
            assert!((pointer.x - projected.x).abs() < 1e-8);
            assert!((pointer.y - projected.y).abs() < 1e-8);
        }
        assert_eq!(nav.camera.scale, 0.005);
    }

    #[test]
    fn jumps_restore_exact_view_and_clear_forward_branch() {
        let mut nav = map();
        nav.pan(20.0, -15.0);
        let origin = nav.camera;
        nav.jump(Point { x: 20.0, y: 17.0 });
        finish(&mut nav);
        nav.pan(40.0, 30.0);
        let destination = nav.camera;
        nav.history(false);
        finish(&mut nav);
        assert_eq!(nav.camera, origin);
        assert!(nav.back.is_empty());
        nav.history(true);
        finish(&mut nav);
        assert_eq!(nav.camera, destination);
        nav.history(false);
        finish(&mut nav);
        nav.jump(Point::default());
        assert!(nav.forward.is_empty());
    }

    #[test]
    fn arrival_starts_after_navigation_and_redraws_until_it_fades() {
        let mut nav = map();
        nav.jump(Point::default());
        nav.mark_arrival(ArrivalTarget::Source(Rect::default()));
        let start = nav.animation.as_ref().unwrap().start;
        nav.tick(start + Duration::from_millis(100));
        assert!(nav.arrival().is_none());

        let landed = start + Duration::from_millis(350);
        nav.tick(landed);
        assert!(matches!(
            nav.arrival(),
            Some((ArrivalTarget::Source(_), 1.0))
        ));
        assert!(!nav.moving());
        assert!(nav.needs_redraw());

        nav.tick(landed + Duration::from_millis(825));
        assert!((nav.arrival().unwrap().1 - 0.5).abs() < 1e-8);
        nav.tick(landed + ARRIVAL_DURATION);
        assert!(nav.arrival().is_none());
        assert!(!nav.needs_redraw());
    }

    #[test]
    fn drag_interrupts_animation_and_resize_preserves_camera() {
        let mut nav = map();
        nav.reading();
        let start = nav.animation.as_ref().unwrap().start;
        nav.tick(start + Duration::from_millis(125));
        assert!((nav.camera.scale - map().camera.scale.sqrt()).abs() < 1e-8);
        nav.pan(15.0, 20.0);
        let moved = nav.camera;
        nav.resize(Size {
            width: 900.0,
            height: 700.0,
        });
        finish(&mut nav);
        assert_eq!(nav.camera, moved);
        assert!(!nav.moving());
    }
}
