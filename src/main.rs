mod image;
mod settings;

use rune::native_surface::{ByteFrame, Format};
use rune::tok::space;
use rune::{App, AppSpec, Color, Cx, El, NativeSurface, SurfaceFit, Tx, Waker, col, el, row, text};
use rune_kit::shell::{INSPECTOR, PaneState, SplitView, TOOLBAR_HEIGHT, Toolbar};
use rune_kit::{IconButton, IconButtonVariant, Kit, SegmentedControl, Switch};
use rune_theme_opencode::icons;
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

const PANE_WIDTH: f32 = 296.0;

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

pub(crate) fn snapshot() -> Value {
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

pub(crate) struct State {
    pub(crate) data: Value,
    pub(crate) monitor: usize,
    pub(crate) settings_open: bool,
    pub(crate) camera_open: bool,
    pub(crate) inspector: PaneState,
    pane_known: bool,
    last: Instant,
}

impl State {
    fn new() -> Self {
        SURFACES.get_or_init(|| [NativeSurface::new(), NativeSurface::new()]);
        unsafe { luma_setup(receive) }
        let data = snapshot();
        let pane_open = data["paneOpen"].as_bool().unwrap_or(true);
        let mut inspector = PaneState::new(PANE_WIDTH).range(272.0, 380.0);
        inspector.set_open(pane_open);
        Self {
            data,
            monitor: 2,
            settings_open: false,
            camera_open: false,
            inspector,
            pane_known: pane_open,
            last: Instant::now(),
        }
    }

    pub(crate) fn command(&self, key: &str, value: f64) {
        if let Ok(name) = CString::new(key) {
            unsafe { luma_command(name.as_ptr(), value) }
        }
    }

    pub(crate) fn set_grade(&mut self, field: &'static str, value: f64) {
        let value = (value * 10_000.0).round() / 10_000.0;
        self.command(&format!("grade.{field}"), value);
        if let Some(grade) = self.data.get_mut("grade").and_then(Value::as_object_mut) {
            grade.insert(field.to_owned(), serde_json::json!(value));
        }
        if let Some(obj) = self.data.as_object_mut() {
            obj.insert("edited".into(), Value::Bool(true));
        }
    }

    pub(crate) fn set_grade_flag(&mut self, field: &'static str, value: bool) {
        self.command(&format!("grade.{field}"), if value { 1.0 } else { 0.0 });
        if let Some(grade) = self.data.get_mut("grade").and_then(Value::as_object_mut) {
            grade.insert(field.to_owned(), serde_json::json!(value));
        }
    }

    pub(crate) fn set_flag(&mut self, key: &'static str, value: bool) {
        self.command(key, if value { 1.0 } else { 0.0 });
        if let Some(obj) = self.data.as_object_mut() {
            obj.insert(key.into(), Value::Bool(value));
        }
    }

    fn toggle_pane(&mut self) {
        let open = !self.inspector.is_open();
        self.inspector.set_open(open);
        self.pane_known = open;
        self.command("paneOpen", if open { 1.0 } else { 0.0 });
        if let Some(obj) = self.data.as_object_mut() {
            obj.insert("paneOpen".into(), Value::Bool(open));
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
        let mut data = snapshot();
        let open = s.inspector.is_open();
        let snapshot_open = data["paneOpen"].as_bool().unwrap_or(true);
        if open != s.pane_known {
            s.pane_known = open;
            s.command("paneOpen", if open { 1.0 } else { 0.0 });
        } else if snapshot_open != open {
            s.inspector.set_open(snapshot_open);
            s.pane_known = snapshot_open;
        }
        if let Some(obj) = data.as_object_mut() {
            obj.insert("paneOpen".into(), Value::Bool(s.inspector.is_open()));
        }
        changed = s.data != data;
        s.data = data;
        s.last = Instant::now();
    }
    tx.wake_after(interval.saturating_sub(s.last.elapsed()));
    changed
}

fn is_error_status(text: &str) -> bool {
    [
        "not connected",
        "disconnected",
        "capture error",
        "permission denied",
        "Restricted",
        "unavailable",
        "Failed",
        "failed",
        "no 16:9",
        "Render:",
    ]
    .iter()
    .any(|needle| text.contains(needle))
}

fn status_line(s: &State, k: &Kit) -> (Color, String, Color) {
    let d = &s.data;
    let live = d["live"] == true;
    let frame = d["hasFrame"] == true;
    let publish = d["publish"] == true;
    let status = d["status"].as_str().unwrap_or("");
    let stream = d["streamStatus"].as_str().unwrap_or("");
    let activation = d["activation"].as_str().unwrap_or("");
    let hardware_error = d["hardwareError"].as_str().unwrap_or("");
    if !activation.is_empty() {
        let error = d["activationError"] == true;
        let color = if error { k.c.danger.fg } else { k.c.text_muted };
        let dot = if error { k.c.danger.icon } else { k.c.warning.icon };
        return (color, activation.to_owned(), dot);
    }
    if !stream.is_empty() && stream != "Sending 1080p video" {
        let warning = stream.starts_with("Output stalled");
        let color = if warning { k.c.warning.fg } else { k.c.danger.fg };
        let dot = if warning { k.c.warning.icon } else { k.c.danger.icon };
        return (color, stream.to_owned(), dot);
    }
    if is_error_status(status) {
        return (k.c.danger.fg, status.to_owned(), k.c.danger.icon);
    }
    if live && !hardware_error.is_empty() {
        return (k.c.warning.fg, format!("Camera settings: {hardware_error}"), k.c.warning.icon);
    }
    if live && frame && publish {
        let fps = d["fps"].as_f64().unwrap_or(0.0);
        let camera = d["virtualCamera"].as_str().unwrap_or("OBS Virtual Camera");
        let label = if fps >= 1.0 {
            format!("Live in {camera} · {:.0} fps", fps.round())
        } else {
            format!("Live in {camera}")
        };
        return (k.c.text_muted, label, k.c.success.icon);
    }
    if live {
        let label = if status.is_empty() || status == "Connecting…" || status.starts_with("Insta360 Link 2C ready:") {
            "Connecting…".to_owned()
        } else {
            status.to_owned()
        };
        return (k.c.text_muted, label, k.c.text_faint);
    }
    if frame && status == "Still preview" {
        return (k.c.text_muted, "Still preview".to_owned(), k.c.text_faint);
    }
    if status.is_empty() || status == "Camera off" {
        return (k.c.text_muted, "Off".to_owned(), k.c.text_faint);
    }
    (k.c.text_muted, status.to_owned(), k.c.text_faint)
}

pub(crate) fn section(k: &Kit, key: &'static str, title: &str, body: El) -> El {
    col()
        .key(key)
        .w_full()
        .gap(space::S2)
        .child(text(title.to_owned()).font(k.ty.text_xsmall_medium).color(k.c.text_muted).ml(space::S1))
        .child(body)
}

pub(crate) fn group(k: &Kit) -> El {
    col().w_full().fill(k.c.bg_base).radius(k.radius.lg).border(1.0, k.c.border_base)
}

fn view(s: &State, cx: &mut Cx<State>) -> El {
    let k = Kit::neutral(true);
    let d = &s.data;
    let live = d["live"] == true;
    let frame = d["hasFrame"] == true;
    let pane_open = s.inspector.is_open();

    let toolbar = Toolbar::new().title("Luma").trailing(
        row()
            .center_y()
            .gap(space::S2)
            .child(
                Switch::new(live)
                    .label("Camera and OBS output")
                    .hide_label()
                    .on_toggle(|s: &mut State| {
                        let next = s.data["live"] != true;
                        s.command("live", if next { 1.0 } else { 0.0 });
                        s.data = snapshot();
                    })
                    .build(&k)
                    .key("power"),
            )
            .child(
                IconButton::new(&INSPECTOR)
                    .variant(IconButtonVariant::GhostMuted)
                    .expanded(pane_open)
                    .label(if pane_open { "Hide image pane" } else { "Show image pane" })
                    .help(if pane_open { "Hide image pane" } else { "Show image pane" })
                    .on_press(|s: &mut State| s.toggle_pane())
                    .build(&k)
                    .key("image-toggle"),
            )
            .child(
                IconButton::new(&icons::SETTINGS_GEAR)
                    .variant(IconButtonVariant::GhostMuted)
                    .label("Settings")
                    .help("Settings")
                    .on_press(|s: &mut State| {
                        s.command("system.refresh", 1.0);
                        s.settings_open = true;
                    })
                    .build(&k)
                    .key("settings-button"),
            ),
    );

    let image = |i: usize| {
        el().key(format!("camera-{i}"))
            .grow(1.0)
            .w(0.0)
            .h_full()
            .native_surface(&SURFACES.get().unwrap()[i], SurfaceFit::Fit)
    };
    let compare_panel = |i: usize, name: &'static str| {
        let panel = col()
            .key(format!("compare-frame-{i}"))
            .aspect_fit(16.0 / 9.0)
            .clip_rounded(k.radius.sm)
            .fill(Color::BLACK)
            .child(
                row()
                    .w_full()
                    .h_full()
                    .min_h(0.0)
                    .child(
                        el()
                            .key(format!("camera-{i}"))
                            .w_full()
                            .h_full()
                            .native_surface(&SURFACES.get().unwrap()[i], SurfaceFit::Fill),
                    ),
            )
            .child(
                el()
                    .key("caption")
                    .absolute(space::S2, space::S2)
                    .px(space::S2)
                    .py(space::S1)
                    .radius(k.radius.sm)
                    .fill(k.c.scrim)
                    .child(text(name).font(k.ty.small_medium).color(k.c.text_base).a11y_hidden())
                    .a11y_hidden(),
            );
        col()
            .key(format!("compare-{i}"))
            .grow(1.0)
            .w(0.0)
            .h_full()
            .min_h(0.0)
            .center()
            .child(panel)
    };
    let screen = if frame {
        match s.monitor {
            0 => row().w_full().h_full().min_h(0.0).child(image(0)),
            1 => row()
                .w_full()
                .h_full()
                .min_h(0.0)
                .gap(space::S1)
                .fill(k.c.border_strong)
                .child(compare_panel(0, "Original"))
                .child(compare_panel(1, "Luma")),
            _ => row().w_full().h_full().min_h(0.0).child(image(1)),
        }
    } else {
        col()
            .w_full()
            .h_full()
            .min_h(0.0)
            .center()
            .gap(space::S2)
            .child(text("Insta360 Link 2C").font(k.ty.ui_medium).color(k.c.text_base))
            .child(
                text(if live { "Waiting for video" } else { "Camera is off" })
                    .font(k.ty.ui)
                    .color(k.c.text_muted),
            )
    };
    let stage = col()
        .key("preview")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .clip_rounded(k.radius.lg)
        .child(screen);

    let view_mode = SegmentedControl::icons_only(
        &[
            ("Original", &icons::LAYOUT_LEFT_FULL),
            ("Compare", &icons::SPLIT),
            ("Luma", &icons::LAYOUT_RIGHT_FULL),
        ],
        Some(s.monitor.min(2)),
    )
    .label("View")
    .icon_size(16.0)
    .help(0, "Original")
    .help(1, "Compare")
    .help(2, "Luma")
    .on_pick(|s: &mut State, i, _| s.monitor = i)
    .build(&k)
    .key("view-mode");

    let (status_color, status_text, dot_color) = status_line(s, &k);
    let status = row()
        .key("status")
        .w_full()
        .center_y()
        .justify_center()
        .gap(space::S2)
        .child(el().key("status-dot").size(6.0, 6.0).radius(3.0).fill(dot_color).a11y_hidden())
        .child(
            text(status_text)
                .key("status-text")
                .font(k.ty.caption())
                .color(status_color)
                .wrap()
                .shrink()
                .min_w(0.0),
        );

    let footer = col()
        .key("footer")
        .w_full()
        .items_center()
        .gap(space::S2)
        .child(view_mode)
        .child(status);

    let main = col()
        .key("stage")
        .w_full()
        .h_full()
        .min_h(0.0)
        .gap(space::S2)
        .padding(space::S3)
        .child(stage)
        .child(footer);

    let shell = SplitView::new(main)
        .inspector(&s.inspector, |s: &mut State| &mut s.inspector, image::pane(s, &k))
        .toolbar(toolbar)
        .titlebar_inset(cx.titlebar_inset())
        .frame_inset(8.0)
        .main_min_width(400.0)
        .grip_labels("", "Resize image pane")
        .reduced_motion(cx.is_reduced_motion())
        .build(&k);

    let mut layer = Vec::new();
    if s.settings_open {
        settings::modal(s, &k, cx.window_height(), &mut layer);
    }
    rune_kit::root(shell, layer)
}

fn main() {
    rune::set_app_id("com.andresmarpz.Luma");
    let spec = AppSpec {
        setup: Some(setup),
        poll: Some(poll),
        min_size: Some((720., 500.)),
        ..AppSpec::new("Luma", (1210., 770.), State::new, view)
    };
    let app = App::new(spec)
        .keep_running()
        .on_ready(|_| {
            if !rune::is_headless() {
                unsafe { luma_menu(menu) }
            }
        })
        .titlebar(rune::Titlebar::new(TOOLBAR_HEIGHT))
        .on_quit(|s, _| s.command("live", 0.));
    let _ = HANDLE.set(app.handle());
    app.run()
}
