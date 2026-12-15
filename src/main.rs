mod inspector;

use rune::native_surface::{ByteFrame, Format};
use rune::{App, AppSpec, Color, Cx, El, NativeSurface, SurfaceFit, Tx, Waker, col, el, row, text};
use rune_kit::{Button, ButtonVariant, Kit, SegmentedControl, WindowTitlebar};
use serde_json::Value;
use std::ffi::{CStr, CString, c_char};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn luma_menu(receive: extern "C" fn(i32));
    fn luma_setup(receive: extern "C" fn(usize, *const u8, usize, u64));
    fn luma_command(key: *const c_char, value: f64);
    fn luma_state() -> *mut c_char;
    fn luma_free(raw: *mut c_char);
}
static HANDLE: OnceLock<rune::AppHandle<State>> = OnceLock::new();
static SURFACES: OnceLock<[NativeSurface; 2]> = OnceLock::new();

extern "C" fn menu(action: i32) {
    if let Some(handle) = HANDLE.get() {
        if action == 0 {
            handle.open()
        } else {
            handle.quit()
        }
    }
}

extern "C" fn receive(index: usize, ptr: *const u8, stride: usize, id: u64) {
    let Some(surface) = SURFACES.get().and_then(|s| s.get(index)) else {
        return;
    };
    if ptr.is_null() {
        surface.clear();
        return;
    }
    // Rune may hold a hidden window's frames indefinitely. Give it owned preview bytes.
    const ROW: usize = 1920 * 4;
    if stride < ROW {
        return;
    }
    let mut pixels = Vec::with_capacity(ROW * 1080);
    for y in 0..1080 {
        // Swift locks the 1080p BGRA buffer for this call, including any row padding.
        pixels.extend_from_slice(unsafe { std::slice::from_raw_parts(ptr.add(y * stride), ROW) });
    }
    let _ = surface.push_bytes(
        ByteFrame {
            width: 1920,
            height: 1080,
            format: Format::Bgra,
            color: Default::default(),
            planes: [pixels, Vec::new()],
        },
        id,
    );
}

fn snapshot() -> Value {
    unsafe {
        let raw = luma_state();
        if raw.is_null() {
            return Value::Null;
        }
        let data = serde_json::from_slice(CStr::from_ptr(raw).to_bytes()).unwrap_or(Value::Null);
        luma_free(raw);
        data
    }
}

struct State {
    data: Value,
    tab: usize,
    expanded: bool,
    monitor: usize,
    last: Instant,
}

impl State {
    fn new() -> Self {
        SURFACES.get_or_init(|| [NativeSurface::new(), NativeSurface::new()]);
        unsafe { luma_setup(receive) }
        Self {
            data: snapshot(),
            tab: 0,
            expanded: false,
            monitor: 2,
            last: Instant::now(),
        }
    }
    fn command(&self, key: &str, value: f64) {
        if let Ok(name) = CString::new(key) {
            unsafe { luma_command(name.as_ptr(), value) }
        }
    }
}

fn setup(_: &mut State, wake: Waker) {
    for surface in SURFACES.get().unwrap() {
        surface.set_waker(wake.clone());
    }
}

fn poll(s: &mut State, _: f64, tx: &mut Tx) -> bool {
    let interval = Duration::from_millis(if s.data["live"] == true { 90 } else { 150 });
    let mut changed = false;
    if s.last.elapsed() >= interval {
        let data = snapshot();
        changed = s.data != data;
        s.data = data;
        s.last = Instant::now();
    }
    tx.wake_after(interval.saturating_sub(s.last.elapsed()));

    changed
}

fn view(s: &State, cx: &mut Cx<State>) -> El {
    let k = Kit::neutral(true);
    let d = &s.data;
    let live = d["live"] == true;
    let auto = d["automatic"] == true;
    let frame = d["hasFrame"] == true;
    let mint = Color {
        r: 0.29,
        g: 0.77,
        b: 0.52,
        a: 1.,
    };
    let muted = k.c.text_muted;
    let bar = WindowTitlebar::from_insets(cx.chrome_insets())
        .height(52.)
        .leading(text("Luma").font(k.ty.body_medium).color(k.c.text_strong))
        .trailing(
            row()
                .center_y()
                .gap(10.)
                .child(
                    text(if d["publish"] == true {
                        if d["streamStatus"] == "Sending 1080p video" {
                            "Sending video"
                        } else {
                            "Check output"
                        }
                    } else if live {
                        "Camera on"
                    } else {
                        ""
                    })
                    .color(mint)
                    .font(k.ty.ui),
                )
                .child(
                    Button::new(if s.expanded {
                        "Hide controls"
                    } else {
                        "Controls"
                    })
                    .on_press(|s: &mut State| s.expanded = !s.expanded)
                    .build(&k)
                    .key("controls"),
                )
                .child(
                    Button::new("Output")
                        .on_press(|s: &mut State| {
                            s.tab = 2;
                            s.expanded = true;
                        })
                        .build(&k)
                        .key("output"),
                )
                .child(
                    Button::new("Preview photo")
                        .on_press(|s: &mut State| s.command("photo", 1.))
                        .build(&k),
                )
                .child(
                    Button::new(if !live {
                        "Start & send"
                    } else if d["publish"] == true {
                        "Stop sending"
                    } else {
                        "Send video"
                    })
                    .on_press(|s: &mut State| {
                        if s.data["publish"] != true {
                            s.tab = 2;
                            s.expanded = true;
                        }
                        if s.data["live"] == true {
                            s.command("publish", if s.data["publish"] == true { 0. } else { 1. })
                        } else {
                            s.command("live", 2.)
                        }
                    })
                    .build(&k)
                    .key("send"),
                )
                .child(
                    Button::new(if live { "Stop camera" } else { "Start camera" })
                        .variant(ButtonVariant::Contrast)
                        .on_press(|s: &mut State| {
                            s.command("live", if s.data["live"] == true { 0. } else { 1. })
                        })
                        .build(&k),
                ),
        )
        .trailing_padding(18.)
        .build(&k);
    let header = row()
        .center_y()
        .justify_between()
        .w_full()
        .child(
            SegmentedControl::new(&["Automatic", "Manual"], Some(if auto { 0 } else { 1 }))
                .width(Some(192.))
                .on_pick(|s: &mut State, i, _| s.command("automatic", if i == 0 { 1. } else { 0. }))
                .build(&k),
        )
        .child(
            SegmentedControl::new(&["Source", "Compare", "Grade"], Some(s.monitor))
                .width(Some(300.))
                .on_pick(|s: &mut State, i, _| s.monitor = i)
                .build(&k),
        );
    let image = |i: usize| {
        el().key(format!("camera-{i}"))
            .grow(1.)
            .w(0.)
            .h_full()
            .native_surface(&SURFACES.get().unwrap()[i], SurfaceFit::Fit)
    };
    let compared = |i: usize, name: &'static str| {
        col()
            .grow(1.)
            .w(0.)
            .h_full()
            .padding(10.)
            .gap(6.)
            .child(text(name).font(k.ty.ui_medium).color(muted))
            .child(row().w_full().grow(1.).min_h(0.).child(image(i)))
    };
    let screen = if frame {
        match s.monitor {
            0 => row().child(image(0)),
            1 => row()
                .child(compared(0, "Source"))
                .child(compared(1, "Luma")),
            _ => row().child(image(1)),
        }
    } else {
        col()
            .center()
            .gap(12.)
            .child(
                text("Insta360 Link 2C")
                    .font(rune::tok::type_::TITLE)
                    .color(k.c.text_strong),
            )
            .child(
                text(if live {
                    "Waiting for video"
                } else if auto {
                    "Automatic exposure and color are ready."
                } else {
                    "Manual exposure is selected."
                })
                .font(k.ty.body)
                .color(muted),
            )
    }
    .w_full()
    .grow(1.)
    .min_h(0.)
    .fill(Color::BLACK)
    .radius(12.);
    let metric = |label: &str, value: String| {
        col()
            .gap(5.)
            .child(text(label.to_owned()).font(k.ty.ui).color(muted))
            .child(
                text(if frame { value } else { "—".into() })
                    .font(k.ty.body_medium)
                    .color(k.c.text_strong),
            )
    };
    let v = |key: &str| d[key].as_f64().unwrap_or(0.);
    let stats = row()
        .w_full()
        .justify_between()
        .center_y()
        .child(metric(
            if d["face"] == true {
                "Face level"
            } else {
                "Center level"
            },
            format!("{:.0}%", v("luma") * 100.),
        ))
        .child(metric("Near clip", format!("{:.1}%", v("clipping") * 100.)))
        .child(metric("Auto EV", format!("{:+.2}", v("ev"))))
        .child(metric(
            "1080p render",
            if live {
                format!("{:.1} fps", v("fps"))
            } else {
                "Still".to_string()
            },
        ))
        .child(
            row().w(144.).h(40.).items_end().children(
                d["bins"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .enumerate()
                    .map(|(i, a)| {
                        el().grow(1.)
                            .h(a.as_f64().unwrap_or(0.) as f32 * 40.)
                            .fill(if i >= 93 { mint } else { muted })
                    }),
            ),
        );
    let monitor = col()
        .grow(1.)
        .min_w(0.)
        .h_full()
        .gap(18.)
        .padding(22.)
        .fill(k.c.bg_deep)
        .child(header)
        .child(screen)
        .child(stats)
        .child(
            text(
                if live && frame && d["status"].as_str().unwrap_or("").contains("ready:") {
                    d["capture"].as_str().unwrap_or("").to_owned()
                } else {
                    d["status"].as_str().unwrap_or("").to_owned()
                },
            )
            .font(k.ty.ui)
            .color(muted),
        );
    let mut main = row().w_full().grow(1.).min_h(0.).child(monitor);
    if s.expanded {
        main = main.child(inspector::inspector(s, cx));
    }
    rune_kit::root(
        col()
            .w_full()
            .h_full()
            .fill(k.c.bg_base)
            .child(bar)
            .child(main),
        vec![],
    )
}

fn main() {
    rune::set_app_id("com.andresmarpz.Luma");
    let spec = AppSpec {
        setup: Some(setup),
        poll: Some(poll),
        min_size: Some((970., 640.)),
        ..AppSpec::new("Luma", (1210., 770.), State::new, view)
    };
    let app = App::new(spec)
        .keep_running()
        .on_ready(|_| {
            if !rune::is_headless() {
                unsafe { luma_menu(menu) }
            }
        })
        .titlebar(rune::Titlebar::new(52.))
        .on_quit(|s, _| s.command("live", 0.));
    let _ = HANDLE.set(app.handle());
    app.run()
}
