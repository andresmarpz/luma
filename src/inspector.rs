use rune::{Color, Drag, El, Phase, ScrollSpec, TextStyle, Tx, col, el, row, text};
use rune_kit::{
    Badge, BadgeVariant, Button, ButtonVariant, ControlSize, Divider, Kit, PaletteFocus, PaletteSeed,
    SegmentedControl, Spinner, Switch,
};
use serde_json::{Value, json};

const PANEL_W: f32 = 320.0;
const SLIDER_W: f32 = 260.0;
const KNOB: f32 = 14.0;
const TRACK_H: f32 = 4.0;
const SLIDER_H: f32 = 22.0;

const ISO_VALUES: [f64; 16] = [
    100.0, 125.0, 160.0, 200.0, 250.0, 320.0, 400.0, 500.0, 640.0, 800.0, 1000.0, 1250.0, 1600.0,
    2000.0, 2500.0, 3200.0,
];
const SHUTTER_VALUES: [f64; 9] = [30.0, 50.0, 60.0, 100.0, 125.0, 250.0, 500.0, 1000.0, 2000.0];

fn color(hex: &str) -> Color {
    rune::color::hex(hex).expect("valid hex color")
}

fn mint() -> Color {
    color("#93e3bf")
}

fn kit() -> Kit {
    let bg = color("#1c1d20");
    let mut k = Kit::from_palette_focus(
        PaletteSeed { bg, fg: color("#eef0f2"), accent: mint() },
        PaletteFocus::Accent,
    );
    k.c.page = bg;
    k.c.bg_base = bg;
    k.c.bg_deep = bg;
    k.c.layer_01 = color("#222428");
    k.c.layer_02 = color("#282a2f");
    k.c.layer_03 = color("#303239");
    k.c.layer_04 = color("#3a3d44");
    k.c.bg_button_neutral = color("#26282d");
    k.c.text_base = color("#eef0f2");
    k.c.text_muted = color("#a4a8ad");
    k.c.text_faint = color("#7f848a");
    k
}

fn title_style() -> TextStyle {
    TextStyle::new(19.0, 600.0).lh(24.0).tracking(-0.3)
}

fn subtitle_style() -> TextStyle {
    TextStyle::new(11.5, 450.0).lh(15.0)
}

fn section_style() -> TextStyle {
    TextStyle::new(12.5, 600.0).lh(16.0)
}

fn label_style() -> TextStyle {
    TextStyle::new(12.5, 400.0).lh(16.0)
}

fn small_style() -> TextStyle {
    TextStyle::new(11.5, 400.0).lh(16.0)
}

fn value_style() -> TextStyle {
    TextStyle::new(11.5, 500.0).lh(16.0).features("'tnum' 1")
}

fn value_num(v: &Value) -> Option<f64> {
    v.as_f64().or_else(|| v.as_i64().map(|n| n as f64)).or_else(|| v.as_u64().map(|n| n as f64))
}

fn flag_at(v: &Value, key: &str) -> bool {
    v.get(key).map_or(false, |x| x.as_bool().unwrap_or_else(|| value_num(x).map_or(false, |n| n.abs() > 0.5)))
}

fn text_at<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn hw_num(data: &Value, key: &str) -> Option<f64> {
    data.get("hardware").and_then(|h| h.get(key)).and_then(value_num)
}

fn hw_flag(data: &Value, key: &str) -> bool {
    data.get("hardware").and_then(|h| h.get(key)).map_or(false, |x| {
        x.as_bool().unwrap_or_else(|| value_num(x).map_or(false, |n| n.round() != 0.0))
    })
}

fn grade_default(key: &str) -> f64 {
    match key {
        "contrast" => 8.0,
        "highlights" => -12.0,
        "shadows" => 5.0,
        "blacks" => -3.0,
        "vibrance" => 18.0,
        "saturation" => 5.0,
        "detail" => 5.0,
        _ => 0.0,
    }
}

fn grade_num(data: &Value, key: &str) -> f64 {
    data.get("grade").and_then(|g| g.get(key)).and_then(value_num).unwrap_or_else(|| grade_default(key))
}

fn grade_flag(data: &Value, key: &str) -> bool {
    data.get("grade").and_then(|g| g.get(key)).map_or(true, |x| {
        x.as_bool().unwrap_or_else(|| value_num(x).map_or(true, |n| n.abs() > 0.5))
    })
}

#[derive(Clone, Copy)]
enum Target {
    Hw(&'static str),
    Grade(&'static str),
}

impl Target {
    fn section(self) -> &'static str {
        match self {
            Target::Hw(_) => "hardware",
            Target::Grade(_) => "grade",
        }
    }
    fn field(self) -> &'static str {
        match self {
            Target::Hw(k) | Target::Grade(k) => k,
        }
    }
    fn command(self) -> String {
        match self {
            Target::Hw(k) => format!("hw.{k}"),
            Target::Grade(k) => format!("grade.{k}"),
        }
    }
    fn value(self, data: &Value) -> Option<f64> {
        data.get(self.section())?.get(self.field()).and_then(value_num)
    }
}

fn set_target(s: &mut crate::State, target: Target, value: f64) {
    let value = (value * 10_000.0).round() / 10_000.0;
    let command = target.command();
    s.command(&command, value);
    if let Some(obj) = s.data.get_mut(target.section()).and_then(Value::as_object_mut) {
        let stored = match target {
            Target::Hw(_) => json!(value.round() as i64),
            Target::Grade(_) => json!(value),
        };
        obj.insert(target.field().to_owned(), stored);
    }
}

fn toggle_section(s: &mut crate::State, section: &str, field: &'static str, command: &'static str) {
    let current = s.data.get(section).map_or(false, |v| flag_at(v, field));
    let next = !current;
    s.command(command, if next { 1.0 } else { 0.0 });
    if let Some(obj) = s.data.get_mut(section).and_then(Value::as_object_mut) {
        let stored = if section == "hardware" { json!(if next { 1 } else { 0 }) } else { json!(next) };
        obj.insert(field.to_owned(), stored);
    }
}

fn toggle_publish(s: &mut crate::State) {
    let next = !flag_at(&s.data, "publish");
    s.command("publish", if next { 1.0 } else { 0.0 });
    if let Some(obj) = s.data.as_object_mut() {
        obj.insert("publish".to_owned(), json!(next));
    }
}

fn apply_preset(s: &mut crate::State, index: usize) {
    s.command("preset", index as f64);
    s.data=crate::snapshot();
}

#[derive(Clone, Copy)]
enum Fmt {
    Signed2,
    Signed0,
    Ev,
    Kelvin,
    Int,
    Shutter,
}

fn format_value(fmt: Fmt, v: f64) -> String {
    match fmt {
        Fmt::Signed2 => format!("{v:+.2}"),
        Fmt::Signed0 => format!("{v:+.0}"),
        Fmt::Ev => format!("{:+.1} EV", v / 100.0),
        Fmt::Kelvin => format!("{v:.0} K"),
        Fmt::Int => format!("{v:.0}"),
        Fmt::Shutter => format!("1/{v:.0} s"),
    }
}

#[derive(Clone, Copy)]
enum Scale {
    Range { min: f64, max: f64, step: f64, fmt: Fmt },
    Choices { values: &'static [f64], fmt: Fmt },
}

fn quantize(v: f64, min: f64, max: f64, step: f64) -> f64 {
    let steps = ((v - min) / step).round();
    (min + steps * step).clamp(min, max)
}

impl Scale {
    fn value_at(self, t: f64) -> f64 {
        let t = t.clamp(0.0, 1.0);
        match self {
            Scale::Range { min, max, step, .. } => quantize(min + t * (max - min), min, max, step),
            Scale::Choices { values, .. } => {
                if values.is_empty() {
                    return 0.0;
                }
                let last = values.len() - 1;
                values[((t * last as f64).round() as usize).min(last)]
            }
        }
    }
    fn normalized(self, value: f64) -> f64 {
        match self {
            Scale::Range { min, max, .. } => {
                if (max - min).abs() < f64::EPSILON { 0.0 } else { ((value - min) / (max - min)).clamp(0.0, 1.0) }
            }
            Scale::Choices { values, .. } => {
                if values.len() <= 1 {
                    return 0.0;
                }
                let mut best = 0usize;
                let mut best_delta = f64::MAX;
                for (i, candidate) in values.iter().enumerate() {
                    let delta = (candidate - value).abs();
                    if delta < best_delta {
                        best = i;
                        best_delta = delta;
                    }
                }
                best as f64 / (values.len() - 1) as f64
            }
        }
    }
    fn step_value(self, value: f64, steps: i32) -> f64 {
        match self {
            Scale::Range { min, max, step, .. } => quantize(value + steps as f64 * step, min, max, step),
            Scale::Choices { values, .. } => {
                if values.is_empty() {
                    return 0.0;
                }
                let last = values.len() - 1;
                let index = (self.normalized(value) * last as f64).round() as i32 + steps;
                let index = index.clamp(0, last as i32) as usize;
                values[index]
            }
        }
    }
    fn display(self, value: f64) -> String {
        match self {
            Scale::Range { fmt, .. } | Scale::Choices { fmt, .. } => format_value(fmt, value),
        }
    }
    fn bounds(self) -> (f64, f64, f64) {
        match self {
            Scale::Range { min, max, step, .. } => (min, max, step),
            Scale::Choices { values, .. } => {
                let min = values.first().copied().unwrap_or(0.0);
                let max = values.last().copied().unwrap_or(0.0);
                (min, max, 1.0)
            }
        }
    }
}

fn slider(k: &Kit, key: &'static str, label: &'static str, target: Target, current: f64, scale: Scale, disabled: bool) -> El {
    let t = scale.normalized(current);
    let travel = SLIDER_W - KNOB;
    let (min_val, max_val, step_val) = scale.bounds();
    let display = scale.display(current);

    let mut control = el()
        .key(format!("slider-{key}"))
        .role("slider")
        .label(label)
        .range_value(current, min_val, max_val)
        .range_step(step_val.max(0.0001))
        .a11y_value(display.clone())
        .focusable(!disabled)
        .focus_ring(2.0, 2.0, k.c.border_focus)
        .size(SLIDER_W, SLIDER_H)
        .motion(k.motion.control);

    if disabled {
        control = control.disabled(true).layer_opacity(0.4);
    } else {
        let to_t = move |x: f32| -> f64 { (((x - KNOB / 2.0) / travel) as f64).clamp(0.0, 1.0) };
        control = control
            .on_step(move |s: &mut crate::State, steps: i32, _tx: &mut Tx| {
                let current = target.value(&s.data).unwrap_or(current);
                let next = scale.step_value(current, steps);
                if (next - current).abs() > 1e-9 {
                    set_target(s, target, next);
                }
            })
            .on_drag(move |s: &mut crate::State, d: &mut Drag, tx: &mut Tx| match d.phase {
                Phase::Down => {
                    let cur = target.value(&s.data).unwrap_or(current);
                    let cur_t = scale.normalized(cur) as f32;
                    d.data = cur_t;
                    let knob_x = KNOB / 2.0 + cur_t * travel;
                    if (d.x - knob_x).abs() > KNOB / 2.0 + 4.0 {
                        let next = scale.value_at(to_t(d.x));
                        if (next - cur).abs() > 1e-9 {
                            set_target(s, target, next);
                        }
                    }
                }
                Phase::Move => {
                    let start_t = d.data;
                    let knob_x = KNOB / 2.0 + start_t * travel;
                    let grab = if (d.start_x - knob_x).abs() <= KNOB / 2.0 + 4.0 { d.start_x - knob_x } else { 0.0 };
                    let next = scale.value_at(to_t(d.x - grab));
                    let cur = target.value(&s.data).unwrap_or(next);
                    if (next - cur).abs() > 1e-9 {
                        set_target(s, target, next);
                    }
                    tx.instant();
                }
                Phase::Up => {
                    if d.cancelled() {
                        let next = scale.value_at(d.data as f64);
                        let cur = target.value(&s.data).unwrap_or(next);
                        if (next - cur).abs() > 1e-9 {
                            set_target(s, target, next);
                        }
                    }
                }
            });
    }

    let fill_w = KNOB / 2.0 + (t as f32) * travel;
    let knob_x = (t as f32) * travel;
    control
        .child(
            el()
                .key("track")
                .size(SLIDER_W, TRACK_H)
                .absolute(0.0, (SLIDER_H - TRACK_H) / 2.0)
                .radius(TRACK_H / 2.0)
                .fill(k.c.layer_04)
                .a11y_hidden(),
        )
        .child(
            el()
                .key("fill")
                .size(fill_w, TRACK_H)
                .absolute(0.0, (SLIDER_H - TRACK_H) / 2.0)
                .radius(TRACK_H / 2.0)
                .fill(if disabled { k.c.icon_faint } else { k.c.bg_accent })
                .a11y_hidden(),
        )
        .child(
            el()
                .key("knob")
                .size(KNOB, KNOB)
                .absolute(knob_x, (SLIDER_H - KNOB) / 2.0)
                .radius(KNOB / 2.0)
                .fill(k.c.text_base)
                .shadow(0.5, 2.0, Color::BLACK.alpha(0.45))
                .a11y_hidden(),
        )
}

fn slider_row(k: &Kit, key: &'static str, label: &'static str, target: Target, current: f64, scale: Scale, disabled: bool) -> El {
    let display = scale.display(current);
    col()
        .key(format!("row-{key}"))
        .w_full()
        .gap(4.0)
        .child(
            row()
                .w_full()
                .center_y()
                .justify_between()
                .child(text(label).key("label").font(label_style()).color(k.c.text_base))
                .child(text(display).key("value").font(value_style()).color(k.c.text_muted).a11y_hidden()),
        )
        .child(slider(k, key, label, target, current, scale, disabled))
}

fn toggle_row<F>(k: &Kit, key: &'static str, label: &'static str, on: bool, disabled: bool, toggle: F) -> El
where
    F: Fn(&mut crate::State) + 'static,
{
    let mut switch = Switch::new(on)
        .label(label)
        .hide_label()
        .control_size(ControlSize::Small)
        .on_toggle(toggle);
    if disabled {
        switch = switch.disabled(true);
    }
    row()
        .key(key)
        .w_full()
        .h(24.0)
        .center_y()
        .justify_between()
        .child(
            text(label)
                .key("label")
                .font(label_style())
                .color(if disabled { k.c.text_muted } else { k.c.text_base })
                .a11y_hidden(),
        )
        .child(switch.build(k).key("switch"))
}

fn card(k: &Kit, key: &'static str, title: &'static str, action: Option<El>, children: Vec<El>) -> El {
    let mut header = row()
        .key("header")
        .w_full()
        .center_y()
        .justify_between()
        .gap(8.0)
        .child(text(title).key("title").font(section_style()).color(k.c.text_base));
    if let Some(action) = action {
        header = header.child(action);
    }
    let mut body = col().key("body").w_full().gap(10.0);
    for child in children {
        body = body.child(child);
    }
    col()
        .key(key)
        .w_full()
        .padding(12.0)
        .gap(10.0)
        .radius(10.0)
        .fill(k.c.layer_01)
        .border(1.0, k.c.border_base)
        .child(header)
        .child(body)
}

fn note(k: &Kit, copy: &str) -> El {
    text(copy.to_owned()).font(small_style()).color(k.c.text_muted).wrap().w_full()
}

fn camera_tab(s: &crate::State, k: &Kit) -> Vec<El> {
    let data = &s.data;
    let mint = mint();
    let live = flag_at(data, "live");
    let ready = live && flag_at(data, "hasFrame");
    let adjusting = flag_at(data, "adjusting");
    let saved_exposure = flag_at(data, "savedExposure");
    let device = text_at(data, "deviceStatus");
    let device = if device.is_empty() { "Reading camera…" } else { device };
    let mut items = Vec::new();

    let status_copy = if adjusting { "Applying to Link 2C…" } else { device };
    let mut status_left = row().key("status-left").grow(1.0).gap(8.0).center_y();
    if adjusting {
        status_left = status_left.child(Spinner::new().size(14.0).color(mint).build(k));
    } else {
        status_left = status_left.child(
            el().key("status-dot").size(7.0, 7.0).radius(3.5).fill(if live { mint } else { k.c.text_muted }).a11y_hidden(),
        );
    }
    status_left = status_left.child(
        text(status_copy.to_owned())
            .key("status")
            .font(small_style())
            .color(if adjusting { mint } else { k.c.text_muted })
            .wrap()
            .grow(1.0),
    );
    let refresh = Button::new("Refresh")
        .variant(ButtonVariant::GhostMuted)
        .control_size(ControlSize::Small)
        .on_press(|s: &mut crate::State| s.command("refresh", 0.0))
        .build(k)
        .key("refresh");
    items.push(row().key("device-status").w_full().center_y().gap(8.0).child(status_left).child(refresh));

    let hw_empty = data
        .get("hardware")
        .and_then(Value::as_object)
        .map_or(true, |o| o.is_empty());

    if hw_empty {
        items.push(card(
            k,
            "camera-empty",
            "No camera",
            None,
            vec![note(k, "Connect the Insta360 Link 2C over USB to control exposure and optics.")],
        ));
    } else {
        if let Some(mode) = hw_num(data, "mode") {
            if (mode - 1.0).abs() < 0.5 || (mode - 2.0).abs() < 0.5 {
                let daylight = Button::new("Daylight · −0.6 EV")
                    .variant(ButtonVariant::Neutral)
                    .control_size(ControlSize::Small)
                    .disabled(!ready)
                    .on_press(|s: &mut crate::State| s.command("hw.daylight", 0.0))
                    .build(k)
                    .key("daylight");
                let mut children = Vec::new();
                if saved_exposure {
                    children.push(
                        Button::new("Restore previous exposure")
                            .variant(ButtonVariant::GhostMuted)
                            .control_size(ControlSize::Small)
                            .disabled(!ready)
                            .on_press(|s: &mut crate::State| s.command("hw.restore", 0.0))
                            .build(k)
                            .key("restore")
                            .w_full(),
                    );
                }
                let selected = if mode >= 1.5 { 0 } else { 1 };
                let mut mode_seg = SegmentedControl::new(&["Auto", "Manual"], Some(selected))
                    .label("Exposure mode")
                    .width(None)
                    .on_pick(|s: &mut crate::State, i, _| set_target(s, Target::Hw("mode"), if i == 0 { 2.0 } else { 1.0 }));
                if !ready {
                    mode_seg = mode_seg
                        .segment_state(0, rune_kit::State::Disabled)
                        .segment_state(1, rune_kit::State::Disabled);
                }
                children.push(mode_seg.build(k).key("mode"));
                if mode >= 1.5 {
                    let ev = hw_num(data, "ev").unwrap_or(0.0);
                    children.push(slider_row(
                        k,
                        "hw-ev",
                        "Exposure bias",
                        Target::Hw("ev"),
                        ev,
                        Scale::Range { min: -300.0, max: 300.0, step: 10.0, fmt: Fmt::Ev },
                        !ready,
                    ));
                } else {
                    let iso = hw_num(data, "iso").unwrap_or(ISO_VALUES[0]);
                    children.push(slider_row(
                        k,
                        "hw-iso",
                        "ISO",
                        Target::Hw("iso"),
                        iso,
                        Scale::Choices { values: &ISO_VALUES, fmt: Fmt::Int },
                        !ready,
                    ));
                    let raw = hw_num(data, "shutter").unwrap_or(SHUTTER_VALUES[2]);
                    let shutter = SHUTTER_VALUES.iter().copied().find(|n| (*n - raw).abs() <= 1.0).unwrap_or(raw);
                    children.push(slider_row(
                        k,
                        "hw-shutter",
                        "Shutter",
                        Target::Hw("shutter"),
                        shutter,
                        Scale::Choices { values: &SHUTTER_VALUES, fmt: Fmt::Shutter },
                        !ready,
                    ));
                }
                if hw_num(data, "hdr").is_some() {
                    children.push(toggle_row(
                        k,
                        "hw-hdr",
                        "HDR",
                        hw_flag(data, "hdr"),
                        !ready,
                        |s| toggle_section(s, "hardware", "hdr", "hw.hdr"),
                    ));
                }
                if !ready {
                    children.push(note(k, "Start camera to change exposure."));
                }
                items.push(card(k, "exposure", "Exposure", Some(daylight), children));
            }
        }

        let mut optics = Vec::new();
        if hw_num(data, "autoWhiteBalance").is_some() {
            optics.push(toggle_row(
                k,
                "hw-auto-wb",
                "Auto white balance",
                hw_flag(data, "autoWhiteBalance"),
                false,
                |s| toggle_section(s, "hardware", "autoWhiteBalance", "hw.autoWhiteBalance"),
            ));
        }
        if let Some(temp) = hw_num(data, "whiteBalance") {
            optics.push(slider_row(
                k,
                "hw-white-balance",
                "Temperature",
                Target::Hw("whiteBalance"),
                temp,
                Scale::Range { min: 2000.0, max: 10000.0, step: 25.0, fmt: Fmt::Kelvin },
                hw_flag(data, "autoWhiteBalance"),
            ));
        }
        if hw_num(data, "autoFocus").is_some() {
            optics.push(toggle_row(
                k,
                "hw-auto-focus",
                "Auto focus",
                hw_flag(data, "autoFocus"),
                false,
                |s| toggle_section(s, "hardware", "autoFocus", "hw.autoFocus"),
            ));
        }
        if let Some(focus) = hw_num(data, "focus") {
            optics.push(slider_row(
                k,
                "hw-focus",
                "Focus",
                Target::Hw("focus"),
                focus,
                Scale::Range { min: 0.0, max: 100.0, step: 1.0, fmt: Fmt::Int },
                hw_flag(data, "autoFocus"),
            ));
        }
        if hw_num(data, "antiFlicker").is_some() {
            let current = hw_num(data, "antiFlicker").unwrap_or(3.0).round().clamp(0.0, 3.0) as usize;
            let seg = SegmentedControl::new(&["Off", "50 Hz", "60 Hz", "Auto"], Some(current))
                .label("Anti-flicker")
                .width(None)
                .on_pick(|s: &mut crate::State, i, _| set_target(s, Target::Hw("antiFlicker"), i as f64))
                .build(k)
                .key("anti-flicker");
            optics.push(
                col()
                    .key("anti-flicker-row")
                    .w_full()
                    .gap(6.0)
                    .child(text("Anti-flicker").key("label").font(label_style()).color(k.c.text_base))
                    .child(seg),
            );
        }
        if !optics.is_empty() {
            items.push(card(k, "optics", "Optics", None, optics));
        }

        let mut image = Vec::new();
        for (field, label, key) in [
            ("brightness", "Brightness", "hw-brightness"),
            ("contrast", "Contrast", "hw-contrast"),
            ("saturation", "Saturation", "hw-saturation"),
            ("sharpness", "Sharpness", "hw-sharpness"),
        ] {
            if let Some(value) = hw_num(data, field) {
                image.push(slider_row(
                    k,
                    key,
                    label,
                    Target::Hw(field),
                    value,
                    Scale::Range { min: 0.0, max: 100.0, step: 1.0, fmt: Fmt::Int },
                    false,
                ));
            }
        }
        if let Some(hue) = hw_num(data, "hue") {
            image.push(slider_row(
                k,
                "hw-hue",
                "Hue",
                Target::Hw("hue"),
                hue,
                Scale::Range { min: -15.0, max: 15.0, step: 1.0, fmt: Fmt::Int },
                false,
            ));
        }
        if !image.is_empty() {
            items.push(card(k, "camera-image", "Camera image", None, image));
        }
    }

    items.push(card(
        k,
        "camera-guide",
        "ISO & shutter",
        None,
        vec![note(
            k,
            "Daylight enables camera auto exposure with a −0.6 EV bias. Use 1/50 s in 50 Hz light or 1/60 s in 60 Hz light. Check Source for cheek detail.",
        )],
    ));
    items
}

fn grade_tab(s: &crate::State, k: &Kit) -> Vec<El> {
    let data = &s.data;
    let active = data["preset"].as_u64().map(|i| i as usize);
    let mut items = Vec::new();

    let presets = SegmentedControl::new(&["Clean", "Rich", "Studio", "Night"], active)
        .label("Preset")
        .width(None)
        .on_pick(|s: &mut crate::State, i, _| apply_preset(s, i))
        .build(k)
        .key("presets");
    items.push(card(k, "grade-preset", "Preset", None, vec![presets]));

    items.push(card(
        k,
        "grade-automatic",
        "Automatic",
        None,
        vec![
            toggle_row(
                k,
                "grade-adaptive",
                "Adaptive exposure",
                grade_flag(data, "adaptive"),
                false,
                |s| toggle_section(s, "grade", "adaptive", "grade.adaptive"),
            ),
            toggle_row(
                k,
                "grade-even-light",
                "Balance window light",
                grade_flag(data, "evenLight"),
                false,
                |s| toggle_section(s, "grade", "evenLight", "grade.evenLight"),
            ),
        ],
    ));

    items.push(card(k, "portrait", "Portrait", None, vec![
        slider_row(k, "grade-portrait", "Background blur", Target::Grade("portrait"),
            grade_num(data, "portrait"), Scale::Range { min: 0., max: 100., step: 1., fmt: Fmt::Int }, false),
        slider_row(k, "grade-skin", "Natural skin", Target::Grade("skin"),
            grade_num(data, "skin"), Scale::Range { min: 0., max: 100., step: 1., fmt: Fmt::Int }, false),
    ]));
    let mut sliders = Vec::new();
    for (field, label, key, min, max, step, fmt) in [
        ("exposure", "Exposure", "grade-exposure", -2.0, 2.0, 0.05, Fmt::Signed2),
        ("warmth", "Warmth", "grade-warmth", -50.0, 50.0, 1.0, Fmt::Signed0),
        ("tint", "Tint", "grade-tint", -50.0, 50.0, 1.0, Fmt::Signed0),
        ("contrast", "Contrast", "grade-contrast", -50.0, 50.0, 1.0, Fmt::Signed0),
        ("highlights", "Highlights", "grade-highlights", -100.0, 50.0, 1.0, Fmt::Signed0),
        ("shadows", "Shadows", "grade-shadows", -50.0, 50.0, 1.0, Fmt::Signed0),
        ("blacks", "Blacks", "grade-blacks", -20.0, 20.0, 1.0, Fmt::Signed0),
        ("vibrance", "Vibrance", "grade-vibrance", -50.0, 100.0, 1.0, Fmt::Signed0),
        ("saturation", "Saturation", "grade-saturation", -100.0, 60.0, 1.0, Fmt::Signed0),
        ("detail", "Detail", "grade-detail", 0.0, 50.0, 1.0, Fmt::Signed0),
    ] {
        sliders.push(slider_row(
            k,
            key,
            label,
            Target::Grade(field),
            grade_num(data, field),
            Scale::Range { min, max, step, fmt },
            false,
        ));
    }
    items.push(card(k, "grade-color", "Color", None, sliders));
    items
}

fn output_tab(s: &crate::State, k: &Kit) -> Vec<El> {
    let data = &s.data;
    let mint = mint();
    let bundled = flag_at(data, "bundled");
    let live = flag_at(data, "live");
    let ready = live && flag_at(data, "hasFrame");
    let publish = flag_at(data, "publish");
    let stream = text_at(data, "streamStatus");
    let activation = text_at(data, "activation");
    let mut items = Vec::new();

    items.push(card(
        k,
        "output-clean",
        "Clean output",
        None,
        vec![
            note(
                k,
                "Capture the Luma Output window in OBS. It always shows the grade, even while you compare the source. Close with ⌘W.",
            ),
            Button::new("Open output window")
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Regular)
                .on_press(|s: &mut crate::State| s.command("clean", 1.0))
                .build(k)
                .key("open-output")
                .w_full(),
        ],
    ));

    let mut camera = Vec::new();
    if bundled {
        camera.push(
            Button::new("Install Luma Virtual Camera")
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Regular)
                .on_press(|s: &mut crate::State| s.command("install", 1.0))
                .build(k)
                .key("install")
                .w_full(),
        );
        if !activation.is_empty() {
            camera.push(note(k, activation));
        }
    } else {
        camera.push(note(
            k,
            "Open OBS and click Start Virtual Camera. Allow OBS in System Settings → General → Login Items & Extensions → Camera Extensions. Stop the virtual camera in OBS and quit OBS.",
        ));
        camera.push(note(
            k,
            "Click Send video, then choose OBS Virtual Camera in Zoom.",
        ));
    }
    let send_label = if bundled { "Send to Luma Virtual Camera" } else { "Send to OBS Virtual Camera" };
    camera.push(toggle_row(k, "output-publish", send_label, publish, !ready, |s| toggle_publish(s)));
    if publish {
        let status = if stream.is_empty() { "Sending to virtual camera" } else { stream };
        camera.push(
            row()
                .key("stream-status")
                .w_full()
                .gap(8.0)
                .center_y()
                .child(el().key("dot").size(7.0, 7.0).radius(3.5).fill(mint).a11y_hidden())
                .child(text(status.to_owned()).key("text").font(small_style()).color(mint).wrap().grow(1.0)),
        );
    } else if !ready {
        camera.push(note(k, "Start the camera to send output."));
    }
    items.insert(0, card(k, "output-camera", "Virtual camera", None, camera));

    items.push(Divider::horizontal().build(k).key("output-divider"));
    items.push(
        row()
            .key("output-format")
            .w_full()
            .center_y()
            .child(text("1920 × 1080   ·   SDR").font(small_style()).color(k.c.text_muted)),
    );
    items
}

pub fn inspector(s: &crate::State, cx: &mut rune::Cx<crate::State>) -> El {
    let mint = mint();
    cx.foreground(color("#eef0f2"));
    cx.focus_ring(2.0, 2.0, mint);
    let k = kit();
    let live = flag_at(&s.data, "live");
    let publish = flag_at(&s.data, "publish");

    let mark = el()
        .key("mark")
        .size(30.0, 30.0)
        .radius(9.0)
        .fill(mint.alpha(0.14))
        .border(1.0, mint.alpha(0.28))
        .center()
        .child(el().key("dot").size(8.0, 8.0).radius(4.0).fill(mint).a11y_hidden())
        .a11y_hidden();
    let titles = col()
        .key("titles")
        .grow(1.0)
        .gap(1.0)
        .child(text(format!("Luma {}", text_at(&s.data, "version"))).key("title").font(title_style()).color(k.c.text_base))
        .child(
            text(if publish { "Camera output" } else { "Camera studio" })
                .key("subtitle")
                .font(subtitle_style())
                .color(if publish { mint } else { k.c.text_muted }),
        );
    let badge = Badge::new(if live { "LIVE" } else { "OFF" })
        .variant(if live { BadgeVariant::Accent } else { BadgeVariant::Neutral })
        .build(&k)
        .key("live-badge");
    let header = row()
        .key("inspector-header")
        .w_full()
        .center_y()
        .gap(10.0)
        .child(mark)
        .child(titles)
        .child(badge);

    let tabs = SegmentedControl::new(&["Camera", "Grade", "Output"], Some(s.tab.min(2)))
        .label("Controls")
        .width(None)
        .on_pick(|s: &mut crate::State, i, _| {
            s.tab = i;
        })
        .build(&k)
        .key("tabs");

    let items = match s.tab {
        1 => grade_tab(s, &k),
        2 => output_tab(s, &k),
        _ => camera_tab(s, &k),
    };
    let mut content = col().key("inspector-content").w_full().gap(12.0).pb(20.0);
    for item in items {
        content = content.child(item);
    }
    let viewport = col()
        .key("inspector-scroll")
        .w_full()
        .grow(1.0)
        .min_h(0.0)
        .scroll(ScrollSpec { stick_bottom: false })
        .scroll_edge_fade(14.0)
        .child(content);

    col()
        .key("inspector")
        .w(PANEL_W)
        .h_full()
        .min_h(0.0)
        .fill(k.c.page)
        .padding(18.0)
        .gap(14.0)
        .child(header)
        .child(tabs)
        .child(viewport)
}
