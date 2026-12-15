use rune::tok::space;
use rune::{El, col, text};
use rune_kit::{
    Button, ButtonVariant, ControlSize, Dialog, DialogMetrics, Divider, Kit, ListRow,
    SegmentedControl, Switch,
};
use serde_json::json;

use crate::{State, group, section};

const DIALOG_WIDTH: f32 = 520.0;

fn switch_row(
    k: &Kit,
    key: &'static str,
    title: &'static str,
    description: impl Into<String>,
    active: bool,
    on_toggle: impl Fn(&mut State) + 'static,
) -> El {
    ListRow::new(title)
        .key(key)
        .description(description)
        .control_size(ControlSize::Regular)
        .trailing(
            Switch::new(active)
                .label(title)
                .hide_label()
                .on_toggle(on_toggle)
                .build(k),
        )
        .build(k)
}

fn about_card(s: &State, k: &Kit) -> El {
    let version = s.data["version"].as_str().unwrap_or("");
    group(k).key("about-card").child(
        col()
            .w_full()
            .gap(space::S1)
            .px(space::S3)
            .py(space::S3)
            .child(text("Luma").font(k.ty.body_medium).color(k.c.text_base))
            .child(
                text(format!("Version {version}"))
                    .key("version")
                    .font(k.ty.caption())
                    .color(k.c.text_muted),
            )
            .child(
                text("Light color grading for your Insta360 Link 2C, sent to the virtual camera.")
                    .font(k.ty.ui)
                    .color(k.c.text_muted)
                    .wrap(),
            ),
    )
}

fn general_card(s: &State, k: &Kit) -> El {
    let divider = || Divider::horizontal().build(k).ml(space::S2).mr(space::S2);
    let start_camera = s.data["startCamera"].as_bool().unwrap_or(true);
    let login = s.data["loginItem"] == true;
    let login_message = s.data["loginItemMessage"].as_str().unwrap_or("");
    let login_description = if login_message.is_empty() {
        "Launch Luma automatically when you sign in.".to_owned()
    } else {
        format!("Launch Luma automatically when you sign in. {login_message}")
    };
    let hz = s.data["mainsHz"].as_i64().unwrap_or(50);
    let flicker = SegmentedControl::new(&["50 Hz", "60 Hz"], Some(if hz == 60 { 1 } else { 0 }))
        .label("Anti-flicker")
        .fit()
        .on_pick(|s: &mut State, i, _| {
            let hz: i64 = if i == 0 { 50 } else { 60 };
            s.command("mainsHz", hz as f64);
            if let Some(obj) = s.data.as_object_mut() {
                obj.insert("mainsHz".into(), json!(hz));
            }
        })
        .build(k);
    let flicker_row = ListRow::new("Anti-flicker")
        .key("anti-flicker-row")
        .description("Match your room lighting frequency.")
        .control_size(ControlSize::Regular)
        .trailing(flicker)
        .build(k);

    let camera_name = s.data["virtualCamera"].as_str().unwrap_or("OBS Virtual Camera");
    let camera_installed = s.data["virtualCameraInstalled"] == true;
    let bundled = s.data["bundled"] == true;
    let activation = s.data["activation"].as_str().unwrap_or("");
    let mut camera_description = if camera_installed {
        format!("{camera_name} · Installed")
    } else if bundled {
        format!("{camera_name} · Not installed")
    } else {
        format!("{camera_name} · Not installed. Start Virtual Camera in OBS once to set it up.")
    };
    if !activation.is_empty() {
        camera_description = format!("{camera_description} · {activation}");
    }
    let mut camera_row = ListRow::new("Virtual camera")
        .key("virtual-camera-row")
        .description(camera_description)
        .control_size(ControlSize::Regular);
    if !camera_installed {
        let label = if bundled { "Set Up" } else { "Open OBS" };
        camera_row = camera_row.trailing(
            Button::new(label)
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Small)
                .on_press(|s: &mut State| s.command("install", 1.0))
                .build(k),
        );
    }
    let camera_row = camera_row.build(k);

    let reveal_row = ListRow::new("Settings file")
        .key("reveal-row")
        .description("Edit the live tuning file in Finder.")
        .control_size(ControlSize::Regular)
        .trailing(
            Button::new("Reveal")
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Small)
                .on_press(|s: &mut State| s.command("reveal", 1.0))
                .build(k),
        )
        .build(k);
    let photo_row = ListRow::new("Preview photo")
        .key("photo-row")
        .description("Preview a still image without using the camera.")
        .control_size(ControlSize::Regular)
        .trailing(
            Button::new("Load…")
                .variant(ButtonVariant::Neutral)
                .control_size(ControlSize::Small)
                .on_press(|s: &mut State| s.command("photo", 1.0))
                .build(k),
        )
        .build(k);

    group(k).key("general-card").child(
        col()
            .key("general-rows")
            .w_full()
            .padding(space::S1)
            .child(switch_row(
                k,
                "start-camera-row",
                "Start camera when Luma opens",
                "Turn the camera on and send to the virtual camera on launch.",
                start_camera,
                |s: &mut State| {
                    let next = !s.data["startCamera"].as_bool().unwrap_or(true);
                    s.set_flag("startCamera", next);
                },
            ))
            .child(divider())
            .child(switch_row(
                k,
                "login-item-row",
                "Open at login",
                login_description,
                login,
                |s: &mut State| {
                    let next = s.data["loginItem"] != true;
                    s.set_flag("loginItem", next);
                },
            ))
            .child(divider())
            .child(flicker_row)
            .child(divider())
            .child(camera_row)
            .child(divider())
            .child(reveal_row)
            .child(divider())
            .child(photo_row),
    )
}

pub fn modal(s: &State, k: &Kit, window_height: f32, layer: &mut Vec<El>) {
    let metrics = k.metrics.dialog.unwrap_or_else(|| DialogMetrics::kit(k));
    let height = (window_height - 32.0).clamp(300.0, 540.0);
    let content = col()
        .key("settings-content")
        .w_full()
        .gap(space::S3)
        .px(metrics.padding)
        .pb(metrics.padding)
        .child(section(k, "about", "About", about_card(s, k)))
        .child(section(k, "general", "General", general_card(s, k)));
    Dialog::new("settings", "Settings")
        .open(s.settings_open)
        .width(DIALOG_WIDTH)
        .height(height)
        .body_padded(false)
        .body_scrollable(true)
        .close_label("Close settings")
        .on_close(|s: &mut State| s.settings_open = false)
        .child(content)
        .build(k, layer);
}
