use rune::tok::space;
use rune::{El, ScrollSpec, Tx, col, row, text};
use rune_kit::{
    Button, ButtonVariant, Collapsible, ControlSize, Divider, Kit, ListRow, ScrollBar,
    ScrollBarStyle, SegmentedControl, Slider, Switch,
};
use serde_json::{Value, json};

use crate::{State, group, section, snapshot};

const PROFILE_NAMES: [&str; 3] = ["Daylight", "Overcast", "Evening"];
const PROFILE_HINTS: [&str; 3] = [
    "Balanced for daylight.",
    "Brighter for dull, overcast days.",
    "Brighter and cooler for evening light.",
];

struct SliderSpec {
    field: &'static str,
    label: &'static str,
    min: f64,
    max: f64,
    step: f64,
    decimals: u8,
}

const IMAGE_SLIDERS: [SliderSpec; 8] = [
    SliderSpec { field: "exposure", label: "Brightness", min: -2.0, max: 2.0, step: 0.05, decimals: 2 },
    SliderSpec { field: "contrast", label: "Contrast", min: -50.0, max: 50.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "shadows", label: "Shadows", min: -50.0, max: 50.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "highlights", label: "Highlights", min: -100.0, max: 50.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "warmth", label: "Warmth", min: -50.0, max: 50.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "vibrance", label: "Vibrance", min: -50.0, max: 100.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "skin", label: "Natural skin", min: 0.0, max: 100.0, step: 1.0, decimals: 0 },
    SliderSpec { field: "portrait", label: "Background blur", min: 0.0, max: 100.0, step: 1.0, decimals: 0 },
];

fn grade_default(key: &str) -> f64 {
    match key {
        "warmth" => 3.0,
        "contrast" => 4.0,
        "highlights" => 4.0,
        "shadows" => 8.0,
        "blacks" => -2.0,
        "vibrance" => 2.0,
        "detail" => 4.0,
        "portrait" => 18.0,
        "skin" => 12.0,
        _ => 0.0,
    }
}

fn grade_num(data: &Value, key: &str) -> f64 {
    data.get("grade").and_then(|g| g.get(key)).and_then(Value::as_f64).unwrap_or_else(|| grade_default(key))
}

fn grade_flag(data: &Value, key: &str) -> bool {
    data.get("grade").and_then(|g| g.get(key)).map_or(true, |v| {
        v.as_bool().unwrap_or_else(|| v.as_f64().map_or(true, |n| n.abs() > 0.5))
    })
}

fn hw_num(data: &Value, key: &str) -> Option<f64> {
    data.get("hardware").and_then(|h| h.get(key)).and_then(Value::as_f64)
}

fn hw_on(data: &Value, key: &str, default: bool) -> bool {
    hw_num(data, key).map_or(default, |v| v.abs() > 0.5)
}

fn quantize(value: f32, min: f64, max: f64, step: f64) -> f64 {
    let v = (value as f64).clamp(min, max);
    let n = ((v - min) / step).round();
    (min + n * step).clamp(min, max)
}

fn format_value(value: f64, decimals: u8) -> String {
    if decimals == 0 {
        let n = value.round() as i64;
        return if n > 0 { format!("+{n}") } else { n.to_string() };
    }
    let rounded = (value * 100.0).round() / 100.0;
    if rounded.abs() < 0.005 {
        return "0".into();
    }
    let mut out = format!("{rounded:+.2}");
    while out.ends_with('0') {
        out.pop();
    }
    if out.ends_with('.') {
        out.pop();
    }
    out
}

fn card(k: &Kit, body: El) -> El {
    group(k).child(col().w_full().padding(space::S1).child(body))
}

fn profile_section(s: &State, k: &Kit) -> El {
    let index = s.data["profile"].as_f64().unwrap_or(0.0).round().clamp(0.0, 2.0) as usize;
    let edited = s.data["edited"] == true;
    let detail = if edited {
        format!("{} · edited", PROFILE_NAMES[index])
    } else {
        PROFILE_HINTS[index].to_owned()
    };
    let mut status = row().key("profile-status").w_full().px(space::S2).center_y().gap(space::S2);
    status = status.child(
        text(detail)
            .key("profile-detail")
            .font(k.ty.caption())
            .color(k.c.text_muted)
            .grow(1.0)
            .shrink()
            .min_w(0.0),
    );
    if edited {
        status = status.child(
            Button::new("Reset")
                .variant(ButtonVariant::GhostMuted)
                .control_size(ControlSize::Small)
                .on_press(move |s: &mut State| {
                    s.command("profile", index as f64);
                    s.data = snapshot();
                })
                .build(k)
                .key("profile-reset"),
        );
    }
    let segments = SegmentedControl::new(&PROFILE_NAMES, Some(index))
        .label("Profile")
        .width(None)
        .on_pick(|s: &mut State, i, _| {
            s.command("profile", i as f64);
            s.data = snapshot();
        })
        .build(k)
        .key("profile-segments");
    section(
        k,
        "profile",
        "Profile",
        card(k, col().w_full().gap(space::S2).child(segments).child(status)),
    )
}

fn slider_cell(spec: &SliderSpec, value: f64, k: &Kit) -> El {
    let display = format_value(value, spec.decimals);
    let (min, max, step) = (spec.min, spec.max, spec.step);
    let field = spec.field;
    let label = spec.label;
    col()
        .key(format!("cell-{field}"))
        .w_full()
        .px(space::S2)
        .py(space::S1)
        .gap(space::S1)
        .child(
            row()
                .w_full()
                .center_y()
                .justify_between()
                .gap(space::S2)
                .child(text(label).key("label").font(k.ty.ui_compact).color(k.c.text_base).a11y_hidden())
                .child(
                    text(display.clone())
                        .key("value")
                        .font(k.ty.ui_compact.features("'tnum' 1"))
                        .color(k.c.text_muted)
                        .a11y_hidden(),
                ),
        )
        .child(
            Slider::new(format!("grade-{field}"), value as f32)
                .range(min as f32..=max as f32)
                .step(step as f32)
                .control_size(ControlSize::Small)
                .label(label)
                .hide_label()
                .fill()
                .value_text(display)
                .on_change(move |s: &mut State, v: f32, _| {
                    let next = quantize(v, min, max, step);
                    s.set_grade(field, next);
                })
                .build(k),
        )
}

fn sliders_section(s: &State, k: &Kit) -> El {
    let mut rows = col().key("image-sliders").w_full().gap(space::S1);
    for spec in &IMAGE_SLIDERS {
        rows = rows.child(slider_cell(spec, grade_num(&s.data, spec.field), k));
    }
    section(k, "adjust", "Adjust", card(k, rows))
}

fn automatic_row(
    k: &Kit,
    key: &'static str,
    title: &'static str,
    description: &'static str,
    field: &'static str,
    active: bool,
) -> El {
    ListRow::new(title)
        .key(key)
        .description(description)
        .control_size(ControlSize::Regular)
        .trailing(
            Switch::new(active)
                .label(title)
                .hide_label()
                .on_toggle(move |s: &mut State| s.set_grade_flag(field, !grade_flag(&s.data, field)))
                .build(k),
        )
        .build(k)
}

fn automatic_section(s: &State, k: &Kit) -> El {
    let mut rows = col().key("automatic-rows").w_full();
    rows = rows.child(automatic_row(
        k,
        "auto-exposure-row",
        "Auto exposure",
        "Keeps your face evenly lit.",
        "adaptive",
        grade_flag(&s.data, "adaptive"),
    ));
    rows = rows.child(Divider::horizontal().build(k).ml(space::S2).mr(space::S2));
    rows = rows.child(automatic_row(
        k,
        "even-light-row",
        "Even window light",
        "Balances bright window shadows.",
        "evenLight",
        grade_flag(&s.data, "evenLight"),
    ));
    section(k, "automatic", "Automatic", card(k, rows))
}

fn camera_section(s: &State, k: &Kit) -> El {
    let live = s.data["live"] == true;
    let hw_error = s.data["hardwareError"].as_str().unwrap_or("");
    let mut body = col().key("camera-body").w_full();
    if let Some(temp) = hw_num(&s.data, "whiteBalance") {
        let auto_wb = hw_on(&s.data, "autoWhiteBalance", true);
        let locked = auto_wb || !live;
        let wb_description = "Let the camera adjust it automatically.";
        body = body.child(
            ListRow::new("Auto white balance")
                .key("hw-auto-wb-row")
                .description(wb_description)
                .control_size(ControlSize::Regular)
                .trailing(
                    Switch::new(auto_wb)
                        .label("Auto white balance")
                        .hide_label()
                        .disabled(!live)
                        .on_toggle(|s: &mut State| {
                            if s.data["live"] != true {
                                return;
                            }
                            let next = !hw_on(&s.data, "autoWhiteBalance", true);
                            s.command("hw.autoWhiteBalance", if next { 1.0 } else { 0.0 });
                            if let Some(h) = s.data.get_mut("hardware").and_then(Value::as_object_mut) {
                                h.insert("autoWhiteBalance".into(), json!(if next { 1 } else { 0 }));
                            }
                        })
                        .build(k),
                )
                .build(k),
        );
        let display = format!("{temp:.0} K");
        body = body.child(
            col()
                .key("wb-temperature")
                .w_full()
                .px(space::S3)
                .pt(space::S2)
                .pb(space::S1)
                .gap(space::S1)
                .child(
                    row()
                        .w_full()
                        .center_y()
                        .justify_between()
                        .gap(space::S2)
                        .child(
                            text("Temperature")
                                .font(k.ty.ui_medium)
                                .color(if locked { k.c.text_muted } else { k.c.text_base }),
                        )
                        .child(
                            text(display.clone())
                                .font(k.ty.caption().features("'tnum' 1"))
                                .color(k.c.text_muted),
                        ),
                )
                .child(
                    Slider::new("hw-white-balance", temp as f32)
                        .range(2000.0..=10000.0)
                        .step(100.0)
                        .control_size(ControlSize::Small)
                        .label("White balance temperature")
                        .hide_label()
                        .fill()
                        .disabled(locked)
                        .value_text(display)
                        .on_change(|s: &mut State, v: f32, _| {
                            let next = ((v as f64) / 100.0).round() * 100.0;
                            s.command("hw.whiteBalance", next);
                            if let Some(h) = s.data.get_mut("hardware").and_then(Value::as_object_mut) {
                                h.insert("whiteBalance".into(), json!(next as i64));
                            }
                        })
                        .build(k),
                ),
        );
    }
    if !hw_error.is_empty() {
        body = body.child(
            col().w_full().px(space::S3).py(space::S2).child(
                text(hw_error.to_owned())
                    .key("hw-error")
                    .font(k.ty.caption())
                    .color(k.c.danger.fg)
                    .wrap(),
            ),
        );
    }
    let footnote = if live {
        "Luma sets exposure and shutter automatically."
    } else {
        "Turn the camera on to adjust white balance."
    };
    body = body.child(
        col().w_full().px(space::S3).pt(space::S2).pb(space::S2).child(
            text(footnote).font(k.ty.caption()).color(k.c.text_muted).wrap(),
        ),
    );
    let disclosure = Collapsible::new("Camera", s.camera_open)
        .arrow_start()
        .arrow_always()
        .grow_header()
        .on_toggle_tx(|s: &mut State, tx: &mut Tx| {
            s.camera_open = !s.camera_open;
            if s.camera_open {
                tx.scroll_to_bottom_instant("image-pane-scroll");
            }
        })
        .child(body)
        .build(k)
        .key("camera-disclosure");
    group(k).key("camera-card").padding(space::S1).child(disclosure)
}

pub fn pane(s: &State, k: &Kit) -> El {
    let header = row()
        .key("pane-header")
        .w_full()
        .px(space::S3)
        .pt(space::S3)
        .pb(space::S1)
        .child(text("Image").font(k.ty.ui_medium).color(k.c.text_base));
    let content = col()
        .key("image-pane-content")
        .w_full()
        .gap(space::S2)
        .px(space::S3)
        .pt(space::S1)
        .pb(space::S2)
        .child(profile_section(s, k))
        .child(sliders_section(s, k))
        .child(automatic_section(s, k))
        .child(camera_section(s, k));
    let scroll = col()
        .key("image-pane-scroll")
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .scroll(ScrollSpec { stick_bottom: false })
        .child(content)
        .scroll_bar_styled(
            ScrollBarStyle::from_kit(k)
                .always_visible()
                .thumb(k.c.text_faint)
                .thumb_hover(k.c.text_muted),
        );
    col()
        .key("image-pane")
        .w_full()
        .h_full()
        .min_h(0.0)
        .child(header)
        .child(scroll)
}
