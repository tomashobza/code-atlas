// winit 0.30 doesn't expose Linux touchpad pinch events. Subscribe to the
// compositor's pointer gestures on the same display as our window.
use wayland_client::{
    Connection, Dispatch, EventQueue, QueueHandle,
    backend::Backend,
    delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{
        wl_pointer::WlPointer,
        wl_registry,
        wl_seat::{self, WlSeat},
    },
};
use wayland_protocols::wp::pointer_gestures::zv1::client::{
    zwp_pointer_gesture_pinch_v1::{self as pinch, ZwpPointerGesturePinchV1},
    zwp_pointer_gestures_v1::ZwpPointerGesturesV1,
};
use winit::{
    raw_window_handle::{HasDisplayHandle, RawDisplayHandle},
    window::Window,
};

pub struct Pinch {
    queue: EventQueue<State>,
    state: State,
}

struct State {
    gestures: ZwpPointerGesturesV1,
    pointer: Option<(WlPointer, ZwpPointerGesturePinchV1)>,
    previous: Option<f64>,
    factor: f64,
}

impl Pinch {
    pub fn new(window: &Window) -> Option<Self> {
        let RawDisplayHandle::Wayland(display) = window.display_handle().ok()?.as_raw() else {
            return None;
        };
        // SAFETY: winit owns the display. App drops this queue before the window
        // and event loop, and dispatches it exclusively on the event loop thread.
        let backend = unsafe { Backend::from_foreign_display(display.display.as_ptr().cast()) };
        let connection = Connection::from_backend(backend);
        let (globals, queue) = registry_queue_init::<State>(&connection).ok()?;
        let handle = queue.handle();
        let gestures = globals.bind(&handle, 1..=3, ()).ok()?;
        let _: WlSeat = globals.bind(&handle, 5..=7, ()).ok()?;
        Some(Self {
            queue,
            state: State {
                gestures,
                pointer: None,
                previous: None,
                factor: 1.0,
            },
        })
    }

    pub fn update(&mut self) -> f64 {
        let _ = self.queue.dispatch_pending(&mut self.state);
        std::mem::replace(&mut self.state.factor, 1.0)
    }
    pub fn active(&self) -> bool {
        self.state.previous.is_some()
    }
}

delegate_noop!(State: ignore WlPointer);
delegate_noop!(State: ZwpPointerGesturesV1);

impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wl_registry::WlRegistry,
        _: wl_registry::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<WlSeat, ()> for State {
    fn event(
        state: &mut Self,
        seat: &WlSeat,
        event: wl_seat::Event,
        _: &(),
        _: &Connection,
        handle: &QueueHandle<Self>,
    ) {
        let wl_seat::Event::Capabilities { capabilities } = event else {
            return;
        };
        let Ok(caps) = capabilities.into_result() else {
            return;
        };
        if caps.contains(wl_seat::Capability::Pointer) {
            state.pointer.get_or_insert_with(|| {
                let pointer = seat.get_pointer(handle, ());
                let pinch = state.gestures.get_pinch_gesture(&pointer, handle, ());
                (pointer, pinch)
            });
        } else if let Some((pointer, pinch)) = state.pointer.take() {
            pinch.destroy();
            pointer.release();
            state.previous = None;
        }
    }
}

impl Dispatch<ZwpPointerGesturePinchV1, ()> for State {
    fn event(
        state: &mut Self,
        _: &ZwpPointerGesturePinchV1,
        event: pinch::Event,
        _: &(),
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
        match event {
            pinch::Event::Begin { .. } => state.previous = Some(1.0),
            pinch::Event::Update { scale, .. } if scale > 0.0 => {
                if let Some(last) = state.previous.replace(scale) {
                    state.factor *= scale / last;
                }
            }
            pinch::Event::End { .. } => state.previous = None,
            _ => {}
        }
    }
}
