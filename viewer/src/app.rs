use crate::{
    gpu::Gpu,
    graph::{Graph, Mode, flow::Flow},
    hit,
    layout::{
        Layout,
        geometry::{Point, Rect, Size},
        metrics::{LINE_HEIGHT, line_top},
    },
    model::AtlasIndex,
    navigation::{ArrivalTarget, Navigation},
    pinch::Pinch,
    renderer::{
        Renderer,
        hud::{Action, Finder, FinderScope, FinderTarget},
    },
};
use anyhow::{Context, Result};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use winit::{
    application::ApplicationHandler,
    dpi::LogicalSize,
    event::{ElementState, MouseButton, MouseScrollDelta, WindowEvent},
    event_loop::{ActiveEventLoop, ControlFlow, EventLoop, EventLoopProxy},
    keyboard::{KeyCode, ModifiersState, PhysicalKey},
    window::{CursorIcon, Window, WindowId},
};

pub fn run(index: AtlasIndex) -> Result<()> {
    let index = Arc::new(index);
    let event_loop = EventLoop::<Rebuilt>::with_user_event()
        .build()
        .context("Cannot connect to Wayland or X11")?;
    let mut app = App {
        proxy: event_loop.create_proxy(),
        original: index.clone(),
        pressed: None,
        last_click: None,
        applied: [false; 4],
        layout: Layout::build(&index),
        nav: None,
        pinch: None,
        pointer: None,
        drag: None,
        modifiers: ModifiersState::empty(),
        index,
        gpu: None,
        result: Ok(()),
    };
    event_loop.run_app(&mut app)?;
    app.result
}

struct Rebuilt {
    hidden: [bool; 4],
    scene: Result<(Arc<AtlasIndex>, Layout, Renderer)>,
}

struct App {
    original: Arc<AtlasIndex>,
    proxy: EventLoopProxy<Rebuilt>,
    applied: [bool; 4],
    pressed: Option<Action>,
    last_click: Option<(Instant, Point, usize, usize)>,
    layout: Layout,
    nav: Option<Navigation>,
    pinch: Option<Pinch>,
    pointer: Option<Point>,
    drag: Option<Drag>,
    modifiers: ModifiersState,
    index: Arc<AtlasIndex>,
    gpu: Option<Gpu>,
    result: Result<()>,
}

impl App {
    fn viewport(window: &Window) -> Size {
        let size = window.inner_size().to_logical::<f64>(window.scale_factor());
        Size {
            width: size.width,
            height: size.height,
        }
    }

    fn open(&self, event_loop: &ActiveEventLoop) -> Result<Gpu> {
        let files = self.index.files.len();
        let calls = self.index.calls.len();
        let diff = self.index.files.iter().any(|file| file.diff.is_some());
        let mode = if diff { " · diff" } else { "" };
        let attributes = Window::default_attributes()
            .with_title(format!(
                "Code Atlas{mode} · Files {files} · Call sites {calls}"
            ))
            .with_inner_size(LogicalSize::new(1180, 780))
            .with_min_inner_size(LogicalSize::new(580, 360));
        let window = Arc::new(
            event_loop
                .create_window(attributes)
                .context("Cannot create window")?,
        );
        pollster::block_on(Gpu::new(window, &self.layout, &self.index))
    }
}

impl App {
    fn rebuild(&mut self) {
        let Some(gpu) = &mut self.gpu else { return };
        let hud = &mut gpu.renderer.hud;
        if hud.busy || hud.hidden == self.applied {
            return;
        }
        hud.busy = true;
        let hidden = hud.hidden;
        let original = self.original.clone();
        let proxy = self.proxy.clone();
        let build = gpu.builder();
        std::thread::spawn(move || {
            let index = if hidden.contains(&true) {
                Arc::new(original.filtered(hidden))
            } else {
                original
            };
            let layout = Layout::build(&index);
            let scene = build(&layout, &index).map(|r| (index, layout, r));
            let _ = proxy.send_event(Rebuilt { hidden, scene });
        });
    }
}
impl ApplicationHandler<Rebuilt> for App {
    fn user_event(&mut self, event_loop: &ActiveEventLoop, event: Rebuilt) {
        let (Some(gpu), Some(nav)) = (&mut self.gpu, &mut self.nav) else {
            return;
        };
        gpu.renderer.hud.busy = false;
        gpu.window.request_redraw();
        if event.hidden != gpu.renderer.hud.hidden {
            self.rebuild();
            return;
        }
        let (index, layout, mut renderer) = match event.scene {
            Ok(x) => x,
            Err(e) => {
                self.result = Err(e);
                event_loop.exit();
                return;
            }
        };
        let focus = nav
            .graph
            .as_ref()
            .filter(|g| g.mode == Mode::Symbol)
            .and_then(|g| layout.symbol_by_id.get(&g.focus_id))
            .copied();
        let mode = nav.mode();
        let reading = nav
            .graph
            .as_ref()
            .filter(|_| nav.is_reading())
            .and_then(|g| {
                index
                    .review
                    .iter()
                    .flatten()
                    .position(|s| s.id == g.focus_id)
            });
        *nav = Navigation::new(layout.bounds, nav.size);
        if let Some(Mode::Flow(m)) = mode {
            nav.flow(&layout, &index, m)
        }
        if mode == Some(Mode::Map) {
            nav.toggle_map(&layout, &index)
        }
        if let Some(i) = reading {
            nav.open_step(&layout, &index, i, true)
        }
        nav.transition = None;
        self.last_click = None;
        if let Some((i, j)) = focus {
            nav.focus(Graph::build(&layout, &index, i, j));
            nav.transition = None;
        }
        renderer.hud = std::mem::take(&mut gpu.renderer.hud);
        if let Some(previous) = renderer.hud.finder.take() {
            let mut finder = Finder::new(&layout, &index);
            finder.scope = previous.scope;
            finder.query = previous.query;
            finder.refresh();
            renderer.hud.finder = Some(finder);
        }
        self.applied = event.hidden;
        self.layout = layout;
        self.index = index;
        self.drag = None;
        self.pressed = None;
        gpu.renderer = renderer;
        gpu.window.set_title(&format!(
            "Code Atlas{} · Files {} · Call sites {}",
            if self.original.files.iter().any(|f| f.diff.is_some()) {
                " · diff"
            } else {
                ""
            },
            self.index.files.len(),
            self.index.calls.len()
        ));
    }

    fn exiting(&mut self, _: &ActiveEventLoop) {
        // Release the graphics surface while the display connection is still alive.
        self.pinch = None;
        self.gpu = None;
    }

    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.gpu.is_none() {
            match self.open(event_loop) {
                Ok(mut gpu) => {
                    for f in &self.original.files {
                        gpu.renderer.hud.counts
                            [crate::layout::layer::Layer::classify(&f.path) as usize] += 1;
                    }
                    self.nav = Some(Navigation::new(
                        self.layout.bounds,
                        Self::viewport(&gpu.window),
                    ));
                    if !self.index.files.iter().any(|f| f.diff.is_some()) {
                        self.nav
                            .as_mut()
                            .unwrap()
                            .flow(&self.layout, &self.index, Flow::Lanes)
                    } else if let Ok(title) = std::env::var("ATLAS_READ") {
                        if let Some(i) = self.index.review.iter().flatten().position(|s| {
                            s.title == title && s.reading.as_ref().is_some_and(|r| !r.is_empty())
                        }) {
                            self.nav.as_mut().unwrap().open_step(
                                &self.layout,
                                &self.index,
                                i,
                                true,
                            );
                        }
                    }
                    self.pinch = Pinch::new(&gpu.window);
                    self.gpu = Some(gpu);
                }
                Err(error) => {
                    self.result = Err(error);
                    event_loop.exit();
                }
            }
        }
    }

    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        let Some(pinch) = &mut self.pinch else { return };
        let factor = pinch.update();
        let (Some(nav), Some(gpu), Some(point)) = (&mut self.nav, &mut self.gpu, self.pointer)
        else {
            event_loop.set_control_flow(ControlFlow::Wait);
            return;
        };
        // The extra Wayland queue shares winit's socket but doesn't wake winit
        // on its own. Drain it while the pointer is over the map.
        let delay = if pinch.active() { 8 } else { 40 };
        event_loop.set_control_flow(ControlFlow::WaitUntil(
            Instant::now() + Duration::from_millis(delay),
        ));
        if factor != 1.0 {
            nav.zoom(point, factor);
            gpu.renderer.hovered_block = None;
            gpu.renderer.hover = None;
            gpu.renderer.hits.clear();
            gpu.window.request_redraw();
        }
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, _: WindowId, event: WindowEvent) {
        let (Some(gpu), Some(nav)) = (&mut self.gpu, &mut self.nav) else {
            return;
        };
        let dpi = gpu.window.scale_factor();
        if let Some(finder) = &mut gpu.renderer.hud.finder {
            let mut close = false;
            let mut target = None;
            match &event {
                WindowEvent::KeyboardInput { event, .. } if event.state.is_pressed() => {
                    let ctrl = self.modifiers.control_key();
                    match event.physical_key {
                        PhysicalKey::Code(KeyCode::Escape) => close = true,
                        PhysicalKey::Code(KeyCode::KeyF) if ctrl && !event.repeat => {
                            finder.scope = if self.modifiers.shift_key() {
                                FinderScope::Symbols
                            } else {
                                FinderScope::Files
                            };
                            finder.refresh();
                        }
                        PhysicalKey::Code(KeyCode::ArrowUp) => finder.move_selection(-1),
                        PhysicalKey::Code(KeyCode::ArrowDown) => finder.move_selection(1),
                        PhysicalKey::Code(KeyCode::Enter | KeyCode::NumpadEnter) => {
                            target = finder.target(finder.selected);
                        }
                        PhysicalKey::Code(KeyCode::Backspace) => {
                            finder.query.pop();
                            finder.refresh();
                        }
                        _ if !ctrl && !self.modifiers.super_key() => {
                            if let Some(input) = &event.text {
                                finder
                                    .query
                                    .extend(input.chars().filter(|ch| !ch.is_control()));
                                finder.refresh();
                            }
                        }
                        _ => {}
                    }
                }
                WindowEvent::MouseInput {
                    button: MouseButton::Left,
                    state,
                    ..
                } => {
                    let action = self.pointer.and_then(|point| gpu.renderer.hud.hit(point));
                    if state.is_pressed() {
                        self.pressed = action;
                        return;
                    }
                    if let Some(Action::FinderRow(row)) =
                        self.pressed.take().filter(|a| Some(*a) == action)
                    {
                        target = gpu
                            .renderer
                            .hud
                            .finder
                            .as_ref()
                            .and_then(|finder| finder.target(row));
                    }
                }
                WindowEvent::MouseWheel { delta, .. } => {
                    let y = match delta {
                        MouseScrollDelta::LineDelta(_, y) => f64::from(*y),
                        MouseScrollDelta::PixelDelta(delta) => delta.y,
                    };
                    if y != 0. {
                        finder.move_selection(if y > 0. { -1 } else { 1 });
                        gpu.window.request_redraw();
                    }
                    return;
                }
                WindowEvent::PinchGesture { .. } => return,
                WindowEvent::KeyboardInput { .. } => return,
                _ => {}
            }
            if matches!(
                event,
                WindowEvent::KeyboardInput { .. } | WindowEvent::MouseInput { .. }
            ) {
                if close || target.is_some() {
                    gpu.renderer.hud.finder = None;
                }
                if let Some(target) = target {
                    gpu.renderer.hover = None;
                    gpu.renderer.hovered_block = None;
                    gpu.renderer.hits.clear();
                    gpu.renderer.selected = None;
                    match target {
                        FinderTarget::Symbol(i, j) => {
                            nav.focus(Graph::build(&self.layout, &self.index, i, j))
                        }
                        FinderTarget::File(i) => {
                            let target = hit::Target::File(i);
                            if let Some(center) = target.destination(&self.layout) {
                                if nav.graph.is_some() {
                                    nav.visit(center);
                                } else {
                                    nav.jump(center);
                                }
                                gpu.renderer.selected = Some(target);
                            }
                        }
                        FinderTarget::Folder(bounds) => nav.visit_folder(bounds),
                    }
                }
                gpu.window.request_redraw();
                return;
            }
        }
        let hit = |point| {
            hit::resolve(
                &self.layout,
                &self.index,
                nav.camera,
                nav.size,
                &gpu.renderer.hits,
                point,
            )
        };
        match event {
            WindowEvent::CloseRequested => {
                event_loop.exit();
                return;
            }
            WindowEvent::Resized(_) | WindowEvent::ScaleFactorChanged { .. } => {
                let size = Self::viewport(&gpu.window);
                gpu.resize(gpu.window.inner_size());
                if size.width > 0.0 && size.height > 0.0 {
                    nav.resize(size);
                }
            }
            WindowEvent::ModifiersChanged(modifiers) => {
                self.modifiers = modifiers.state();
                return;
            }
            WindowEvent::Focused(false) | WindowEvent::CursorLeft { .. } => {
                if matches!(event, WindowEvent::Focused(false)) {
                    self.modifiers = ModifiersState::empty();
                }
                self.pointer = None;
                gpu.renderer.hud.pointer = None;
                self.pressed = None;
                self.drag = None;
            }
            WindowEvent::CursorMoved { position, .. } => {
                let pos = position.to_logical::<f64>(dpi);
                let point = Point { x: pos.x, y: pos.y };
                self.pointer = Some(point);
                gpu.renderer.hud.pointer = Some(point);
                if let Some(drag) = &mut self.drag {
                    let Some(delta) = drag.update(point) else {
                        return;
                    };
                    nav.pan(delta.x, delta.y);
                    gpu.window.set_cursor(CursorIcon::Grabbing);
                } else {
                    let control = gpu.renderer.hud.hit(point);
                    let inspect = gpu.renderer.hud.finder.is_none()
                        && control.is_none()
                        && self.pressed.is_none()
                        && !nav.moving();
                    let hover = if inspect && nav.graph.is_none() {
                        hit(point)
                    } else {
                        None
                    };
                    let block = nav
                        .graph
                        .as_ref()
                        .filter(|_| inspect)
                        .and_then(|g| g.at(nav.camera.world(point, nav.size)));
                    let clickable = control.is_some_and(|a| a != Action::Panel)
                        || block.is_some()
                        || hover.is_some_and(|h| h.target.destination(&self.layout).is_some());
                    gpu.renderer.hover = hover;
                    gpu.renderer.hovered_block = block;
                    gpu.window.set_cursor(if clickable {
                        CursorIcon::Pointer
                    } else {
                        CursorIcon::Default
                    });
                    gpu.window.request_redraw();
                    return;
                }
            }
            WindowEvent::MouseInput {
                button: MouseButton::Left,
                state,
                ..
            } => {
                let Some(point) = self.pointer else {
                    return;
                };
                let control = gpu.renderer.hud.hit(point);
                if state.is_pressed() && control.is_some() {
                    self.pressed = control;
                    return;
                }
                if let Some(action) = self.pressed.take() {
                    if control != Some(action) {
                        return;
                    }
                    let hud = &mut gpu.renderer.hud;
                    match action {
                        Action::Panel | Action::FinderRow(_) => return,
                        Action::Find => hud.finder = Some(Finder::new(&self.layout, &self.index)),
                        Action::Toggle => hud.expanded = !hud.expanded,
                        Action::Back => nav.review_history(&self.layout, &self.index, false),
                        Action::Exit => nav.exit(),
                        Action::Prev | Action::Next => {
                            nav.step(&self.layout, &self.index, action == Action::Next)
                        }
                        Action::Forward => nav.review_history(&self.layout, &self.index, true),
                        Action::In => nav.zoom_step(1.4),
                        Action::Out => nav.zoom_step(1. / 1.4),
                        Action::Fit => nav.fit(),
                        Action::Layer(i) => hud.hidden[i] = !hud.hidden[i],
                        Action::All => hud.hidden = [false; 4],
                    }
                    gpu.renderer.selected = None;
                    gpu.renderer.hits.clear();
                    gpu.window.request_redraw();
                    self.rebuild();
                    return;
                }
                if state.is_pressed() {
                    self.drag = Some(Drag::new(point));
                    return;
                }
                let Some(drag) = self.drag.take() else { return };
                gpu.window.set_cursor(CursorIcon::Default);
                if drag.moved {
                    return;
                }
                if let Some(graph) = &nav.graph {
                    // The first click starts a zoom. Resolve a second click against the original block.
                    let previous = self.last_click.take().filter(|(t, q, n, _)| {
                        graph.mode == Mode::Reading(*n)
                            && t.elapsed() < Duration::from_millis(500)
                            && (q.x - point.x).hypot(q.y - point.y) < 6.
                    });
                    let p = nav.camera.world(point, nav.size);
                    if let Some((_, _, _, i)) = previous {
                        nav.drill(&self.layout, &self.index, i)
                    } else if let Some(i) = graph.at(p) {
                        let block = &graph.blocks[i];
                        if graph.mode == Mode::Map {
                            nav.open_step(&self.layout, &self.index, i, false)
                        } else if block.hidden() > 0
                            && p.x >= block.frame.right() - block.tag_width()
                            && p.y >= block.frame.top - 28.
                        {
                            nav.fold(&self.layout, &self.index, Some(i));
                        } else if matches!(graph.mode, Mode::Flow(_)) {
                            nav.zoom_block(i)
                        } else if let Mode::Reading(step) = graph.mode {
                            self.last_click = Some((Instant::now(), point, step, i));
                            nav.zoom_block(i)
                        } else {
                            let line = block.destination_line(&self.layout);
                            nav.visit(line.center());
                            nav.mark_arrival(ArrivalTarget::Source(line));
                        }
                    }
                } else {
                    let clicked = hit(point);
                    gpu.renderer.selected = None;
                    if let Some(hit) = clicked {
                        match hit.target {
                            hit::Target::Symbol(i, j)
                                if self.index.refs.is_some()
                                    || hit.frame == hit.target.frame(&self.layout) =>
                            {
                                nav.focus(Graph::build(&self.layout, &self.index, i, j));
                                nav.mark_arrival(ArrivalTarget::Declaration);
                            }
                            hit::Target::Symbol(i, j) => {
                                let file = &self.layout.files[i];
                                let source = &self.index.files[file.source];
                                let symbol = &source.symbols[j];
                                let number = symbol
                                    .name_line
                                    .unwrap_or(symbol.start_line)
                                    .clamp(1, source.lines.len().max(1));
                                let line = Rect {
                                    top: line_top(file.frame, number),
                                    size: Size {
                                        height: LINE_HEIGHT,
                                        ..file.frame.size
                                    },
                                    ..file.frame
                                };
                                nav.jump(line.center());
                                nav.mark_arrival(ArrivalTarget::Source(line));
                            }
                            target => {
                                gpu.renderer.selected = Some(target);
                                if let Some(center) = target.destination(&self.layout) {
                                    nav.jump(center);
                                }
                            }
                        }
                    }
                }
            }
            WindowEvent::MouseWheel { delta, .. } => {
                let vertical = self.modifiers.shift_key();
                let vertical_speed = 1.5;
                let point = self.pointer.unwrap_or(Point {
                    x: nav.size.width / 2.0,
                    y: nav.size.height / 2.0,
                });
                match delta {
                    MouseScrollDelta::LineDelta(x, y) if vertical => {
                        // Some platforms deliver Shift-scroll on the horizontal axis.
                        nav.pan(
                            0.0,
                            f64::from(if y == 0.0 { x } else { y }) * 14.0 * vertical_speed,
                        );
                    }
                    MouseScrollDelta::LineDelta(x, 0.0) => nav.pan(x as f64 * 14.0, 0.0),
                    MouseScrollDelta::LineDelta(_, y) => nav.zoom(point, (y as f64 * 0.1).exp()),
                    MouseScrollDelta::PixelDelta(delta) => {
                        let delta = delta.to_logical::<f64>(dpi);
                        if vertical {
                            nav.pan(
                                0.0,
                                (if delta.y == 0.0 { delta.x } else { delta.y }) * vertical_speed,
                            );
                        } else if self.modifiers.control_key() || self.modifiers.alt_key() {
                            nav.zoom(point, (delta.y * 0.01).exp());
                        } else {
                            nav.pan(delta.x, delta.y);
                        }
                    }
                }
            }
            WindowEvent::KeyboardInput { event, .. } if event.state == ElementState::Pressed => {
                let PhysicalKey::Code(key) = event.physical_key else {
                    return;
                };
                let ctrl = self.modifiers.control_key();
                if self.modifiers.alt_key() || self.modifiers.super_key() {
                    return;
                }
                if !ctrl && event.logical_key.to_text() == Some("?") {
                    if !event.repeat {
                        gpu.renderer.hud.expanded = !gpu.renderer.hud.expanded;
                        gpu.renderer.hover = None;
                        gpu.renderer.hovered_block = None;
                        gpu.window.request_redraw();
                    }
                    return;
                }
                match (ctrl, key) {
                    (true, KeyCode::KeyF) if !event.repeat => {
                        self.drag = None;
                        self.pressed = None;
                        let mut finder = Finder::new(&self.layout, &self.index);
                        finder.scope = if self.modifiers.shift_key() {
                            FinderScope::Symbols
                        } else {
                            FinderScope::Files
                        };
                        finder.refresh();
                        gpu.renderer.hud.finder = Some(finder);
                        gpu.window.request_redraw();
                        return;
                    }
                    (false, KeyCode::KeyF) if !event.repeat && self.index.review.is_none() => {
                        if matches!(nav.mode(), Some(Mode::Flow(_))) {
                            nav.exit()
                        } else {
                            nav.flow(&self.layout, &self.index, Flow::Lanes)
                        }
                    }
                    (false, KeyCode::Digit1 | KeyCode::Digit2 | KeyCode::Digit3)
                        if matches!(nav.mode(), Some(Mode::Flow(_)))
                            && !self.modifiers.shift_key() =>
                    {
                        let mode = match key {
                            KeyCode::Digit1 => Flow::Row,
                            KeyCode::Digit2 => Flow::Snake,
                            _ => Flow::Lanes,
                        };
                        nav.flow(&self.layout, &self.index, mode)
                    }
                    (false, KeyCode::KeyN | KeyCode::KeyP) => nav.step(
                        &self.layout,
                        &self.index,
                        key == KeyCode::KeyN && !self.modifiers.shift_key(),
                    ),
                    (false, KeyCode::KeyM) if !event.repeat => {
                        nav.toggle_map(&self.layout, &self.index)
                    }
                    (false, KeyCode::KeyR) if !event.repeat => {
                        nav.toggle_read(&self.layout, &self.index)
                    }
                    (false, KeyCode::KeyG) if nav.is_reading() && !event.repeat => {
                        if let Some(i) = gpu.renderer.hovered_block {
                            nav.drill(&self.layout, &self.index, i)
                        }
                    }
                    (true, KeyCode::KeyO | KeyCode::BracketLeft) => {
                        nav.review_history(&self.layout, &self.index, false)
                    }
                    (true, KeyCode::KeyI | KeyCode::BracketRight) => {
                        nav.review_history(&self.layout, &self.index, true)
                    }
                    (_, KeyCode::Digit0 | KeyCode::Numpad0) => nav.fit(),
                    (_, KeyCode::Digit1 | KeyCode::Numpad1) => nav.reading(),
                    (_, KeyCode::Equal | KeyCode::NumpadAdd) => nav.zoom_step(1.4),
                    (_, KeyCode::Minus | KeyCode::NumpadSubtract) => nav.zoom_step(1.0 / 1.4),
                    (false, KeyCode::Escape) if nav.graph.is_some() => nav.exit(),
                    (false, KeyCode::KeyE) if nav.graph.is_some() && !event.repeat => {
                        let one = if self.modifiers.shift_key() {
                            None
                        } else {
                            let Some(i) = self.pointer.and_then(|p| {
                                nav.graph.as_ref()?.at(nav.camera.world(p, nav.size))
                            }) else {
                                return;
                            };
                            Some(i)
                        };
                        nav.fold(&self.layout, &self.index, one);
                    }
                    (false, KeyCode::Escape) => gpu.renderer.selected = None,
                    _ => return,
                }
                if ctrl || key == KeyCode::Digit0 {
                    gpu.renderer.selected = None;
                }
            }
            WindowEvent::RedrawRequested => {
                nav.tick(Instant::now());
                if let Err(error) = gpu.draw(nav, &self.layout, &self.index) {
                    self.result = Err(error);
                    event_loop.exit();
                } else if nav.needs_redraw() {
                    gpu.window.request_redraw();
                }
                return;
            }
            _ => return,
        }
        gpu.renderer.hovered_block = None;
        gpu.renderer.hover = None;
        gpu.renderer.hits.clear();
        if self.drag.is_none() {
            gpu.window.set_cursor(CursorIcon::Default);
        }
        gpu.window.request_redraw();
    }
}

struct Drag {
    start: Point,
    last: Point,
    moved: bool,
}

impl Drag {
    fn new(start: Point) -> Self {
        Self {
            start,
            last: start,
            moved: false,
        }
    }
    fn update(&mut self, point: Point) -> Option<Point> {
        self.moved |= (point.x - self.start.x).hypot(point.y - self.start.y) >= 4.0;
        let delta = Point {
            x: point.x - self.last.x,
            y: point.y - self.last.y,
        };
        self.last = point;
        self.moved.then_some(delta)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn once_dragging_returning_to_origin_is_still_a_drag() {
        let mut drag = Drag::new(Point::default());
        assert!(drag.update(Point { x: 2.0, y: 2.0 }).is_none());
        assert!(drag.update(Point { x: 4.0, y: 0.0 }).is_some());
        assert!(drag.update(Point::default()).is_some());
    }
}
