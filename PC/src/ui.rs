//! The window: a header and four step cards.

use std::sync::Arc;

use eframe::egui::{
    self, Align, Color32, CornerRadius, FontFamily, FontId, Frame, Layout, Margin, RichText, Sense, Stroke, TextEdit,
    TextureHandle, Vec2,
};

use crate::{Hub, Outcome, Service, device, install};

const BLUE: Color32 = Color32::from_rgb(0x53, 0x95, 0xFE);
const INDIGO: Color32 = Color32::from_rgb(0x32, 0x13, 0x88);
const BG: Color32 = Color32::from_rgb(0xF3, 0xF4, 0xFA);
const CARD: Color32 = Color32::WHITE;
const LINE: Color32 = Color32::from_rgb(0xE3, 0xE5, 0xF0);
const TEXT: Color32 = Color32::from_rgb(0x1C, 0x1B, 0x2E);
const MUTED: Color32 = Color32::from_rgb(0x6E, 0x70, 0x86);
const GREEN: Color32 = Color32::from_rgb(0x2E, 0xB8, 0x72);
const RED: Color32 = Color32::from_rgb(0xD9, 0x3F, 0x4C);

fn bold() -> FontFamily {
    FontFamily::Name("bold".into())
}

pub fn setup(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let mut add = |key: &str, file: &str| -> bool {
        match std::fs::read(format!("C:\\Windows\\Fonts\\{file}")) {
            Ok(bytes) => {
                fonts.font_data.insert(key.to_string(), Arc::new(egui::FontData::from_owned(bytes)));
                true
            }
            Err(_) => false,
        }
    };
    let regular = add("segoe", "segoeui.ttf");
    let semibold = add("segoe-semibold", "seguisb.ttf");
    let mut proportional = fonts.families.get(&FontFamily::Proportional).cloned().unwrap_or_default();
    if regular {
        proportional.insert(0, "segoe".into());
    }
    let mut heavy = proportional.clone();
    if semibold {
        heavy.insert(0, "segoe-semibold".into());
    }
    fonts.families.insert(FontFamily::Proportional, proportional);
    fonts.families.insert(bold(), heavy);
    ctx.set_fonts(fonts);

    ctx.set_theme(egui::Theme::Light);
    ctx.all_styles_mut(|style| {
        style.spacing.item_spacing = Vec2::new(8.0, 8.0);
        style.spacing.button_padding = Vec2::new(14.0, 8.0);
        style.visuals.override_text_color = Some(TEXT);
        style.visuals.panel_fill = BG;
        style.visuals.selection.bg_fill = BLUE;
        style.visuals.widgets.inactive.corner_radius = CornerRadius::same(8);
        style.visuals.widgets.hovered.corner_radius = CornerRadius::same(8);
        style.visuals.widgets.active.corner_radius = CornerRadius::same(8);
    });
}

#[derive(PartialEq, Clone, Copy)]
enum Step {
    Done,
    Active,
    Locked,
}

pub struct App {
    hub: Hub,
    logo: TextureHandle,
    apple_id: String,
    password: String,
    send_account: bool,
    _rt: tokio::runtime::Runtime,
}

impl App {
    pub fn new(hub: Hub, ctx: &egui::Context, rt: tokio::runtime::Runtime) -> Self {
        let icon = eframe::icon_data::from_png_bytes(include_bytes!("../icon.png")).expect("icon");
        let image = egui::ColorImage::from_rgba_unmultiplied([icon.width as usize, icon.height as usize], &icon.rgba);
        let logo = ctx.load_texture("logo", image, egui::TextureOptions::LINEAR);
        App { hub, logo, apple_id: String::new(), password: String::new(), send_account: true, _rt: rt }
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        egui::CentralPanel::default().frame(Frame::new().fill(BG)).show(ui, |ui| {
            self.header(ui);
            egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                Frame::new().inner_margin(Margin::symmetric(20, 16)).show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    self.steps(ui);
                });
            });
        });
        // Keep spinners and the device list moving.
        ui.ctx().request_repaint_after(std::time::Duration::from_millis(500));
    }
}

impl App {
    fn header(&self, ui: &mut egui::Ui) {
        Frame::new().fill(INDIGO).inner_margin(Margin::symmetric(22, 18)).show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(|ui| {
                ui.add(egui::Image::new(&self.logo).fit_to_exact_size(Vec2::splat(52.0)).corner_radius(12));
                ui.add_space(6.0);
                ui.vertical(|ui| {
                    ui.add_space(2.0);
                    ui.label(RichText::new("WanderPort PC").font(FontId::new(24.0, bold())).color(Color32::WHITE));
                    ui.label(
                        RichText::new("Install WanderPort and set it up in four steps")
                            .size(14.0)
                            .color(Color32::from_rgb(0xC9, 0xC4, 0xF0)),
                    );
                });
            });
        });
    }

    fn steps(&mut self, ui: &mut egui::Ui) {
        let hub = self.hub.clone();
        let (service, device, multiple, paired, pair_busy, pair_result, busy) = hub.with(|s| {
            (
                s.service.clone(),
                s.device().cloned(),
                s.devices.len() > 1,
                s.paired(),
                s.pair_busy,
                s.pair_result.clone(),
                s.busy,
            )
        });
        let account_ready = self.apple_id.contains('@') && !self.password.is_empty();

        // 1. Connect
        let s1 = if device.is_some() { Step::Done } else { Step::Active };
        card(ui, 1, "Connect your iPhone", s1, |ui| match (&service, &device) {
            (Service::Missing, _) => {
                bad(ui, "Apple's device service isn't installed or isn't running.");
                muted(ui, "Install \"Apple Devices\" from the Microsoft Store (or iTunes), then plug the iPhone in again.");
            }
            (_, None) => {
                ui.horizontal(|ui| {
                    ui.add(egui::Spinner::new().color(BLUE));
                    muted(ui, "Plug your iPhone into this PC with a USB cable and unlock it.");
                });
            }
            (_, Some(d)) => {
                good(ui, &format!("{}  ·  iOS {}", d.name, d.ios));
                if multiple {
                    let all = hub.with(|s| s.devices.clone());
                    let mut sel = d.udid.clone();
                    egui::ComboBox::from_id_salt("device")
                        .selected_text(d.name.clone())
                        .show_ui(ui, |ui| {
                            for x in &all {
                                ui.selectable_value(&mut sel, x.udid.clone(), format!("{}  ·  iOS {}", x.name, x.ios));
                            }
                        });
                    if sel != d.udid {
                        hub.with(|s| s.selected = Some(sel));
                    }
                }
            }
        });

        // 2. Pair
        let s2 = if paired { Step::Done } else if device.is_some() { Step::Active } else { Step::Locked };
        card(ui, 2, "Pair", s2, |ui| {
            muted(ui, "Lets WanderPort reach your iPhone over its VPN. Done once; it stays valid until the iPhone is reset.");
            if paired {
                ui.horizontal(|ui| {
                    good(ui, "Paired");
                    if link(ui, "Save a copy…") {
                        if let Some((_, bytes)) = hub.with(|s| s.pairing.clone()) {
                            if let Some(path) = rfd::FileDialog::new()
                                .set_file_name(install::PAIRING_NAME)
                                .save_file()
                            {
                                let _ = std::fs::write(path, bytes);
                            }
                        }
                    }
                });
            } else if pair_busy {
                ui.horizontal(|ui| {
                    ui.add(egui::Spinner::new().color(BLUE));
                    ui.label(RichText::new("On your iPhone, tap Trust and enter your passcode if asked.").strong());
                });
            } else {
                if primary(ui, "Pair iPhone", s2 == Step::Active) {
                    if let Some(d) = &device {
                        hub.rt.spawn(device::pair(hub.clone(), d.udid.clone()));
                    }
                }
                if let Some(Outcome::Err(e)) = &pair_result {
                    bad(ui, e);
                }
            }
        });

        // 3. Apple ID
        let s3 = if account_ready && paired { Step::Done } else if paired { Step::Active } else { Step::Locked };
        card(ui, 3, "Apple ID", s3, |ui| {
            muted(ui, "Signs WanderPort, the same way iLoader does. The password isn't saved on this PC.");
            ui.add_enabled_ui(!busy, |ui| {
                field(ui, &mut self.apple_id, "Apple ID (email)", false);
                field(ui, &mut self.password, "Password", true);
                ui.checkbox(
                    &mut self.send_account,
                    "Also give it to WanderPort, so the app can renew its signing by itself",
                );
            });
        });

        // 4. Install
        let ready = paired && account_ready;
        let s4 = if ready { Step::Active } else { Step::Locked };
        let (latest, stage, progress, result) =
            hub.with(|s| (s.latest.clone(), s.stage.clone(), s.progress, s.result.clone()));
        card(ui, 4, "Install WanderPort", s4, |ui| {
            muted(
                ui,
                &format!(
                    "Downloads the newest version from GitHub{}, signs it and installs it, then gives WanderPort its pairing file.",
                    latest.as_ref().map(|l| format!(" ({l})")).unwrap_or_default()
                ),
            );
            if busy {
                ui.horizontal(|ui| {
                    ui.add(egui::Spinner::new().color(BLUE));
                    ui.label(RichText::new(&stage).strong());
                });
                if let Some(p) = progress {
                    ui.add(egui::ProgressBar::new(p).fill(BLUE).desired_height(8.0).corner_radius(4));
                }
                self.code_prompt(ui);
                self.cert_prompt(ui);
            } else {
                if primary(ui, "Install WanderPort", ready) {
                    if let Some(d) = &device {
                        let password = self.password.clone();
                        hub.rt.spawn(install::run(
                            hub.clone(),
                            d.udid.clone(),
                            self.apple_id.trim().to_string(),
                            password,
                            self.send_account,
                        ));
                    }
                }
                ui.add_enabled_ui(paired, |ui| {
                    if link(ui, "Already installed? Only send the pairing file") {
                        if let Some(d) = &device {
                            hub.rt.spawn(install::send_pairing_only(hub.clone(), d.udid.clone()));
                        }
                    }
                });
                match &result {
                    Some(Outcome::Ok(m)) => good(ui, m),
                    Some(Outcome::Err(e)) => bad(ui, e),
                    None => {}
                }
            }
        });
    }

    fn code_prompt(&self, ui: &mut egui::Ui) {
        let mut send: Option<Option<String>> = None;
        self.hub.with(|s| {
            if let Some(p) = s.code_prompt.as_mut() {
                ui.add_space(4.0);
                ui.label(RichText::new(if p.sms {
                    "Enter the code Apple sent you by text message"
                } else {
                    "Enter the code shown on your Apple devices"
                }).strong());
                if let Some(e) = &p.error {
                    bad(ui, e);
                }
                ui.horizontal(|ui| {
                    let r = ui.add(
                        TextEdit::singleline(&mut p.code)
                            .hint_text("6-digit code")
                            .font(FontId::new(20.0, bold()))
                            .desired_width(150.0)
                            .margin(Margin::symmetric(10, 6)),
                    );
                    let enter = r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                    if primary(ui, "Continue", p.code.trim().len() >= 6) || (enter && p.code.trim().len() >= 6) {
                        send = Some(Some(p.code.trim().to_string()));
                    }
                    if link(ui, "Cancel") {
                        send = Some(None);
                    }
                });
                if let Some(answer) = send.clone() {
                    let _ = p.reply.send(answer);
                    s.code_prompt = None;
                }
            }
        });
    }

    fn cert_prompt(&self, ui: &mut egui::Ui) {
        self.hub.with(|s| {
            let mut done: Option<Option<Vec<String>>> = None;
            if let Some(p) = s.cert_prompt.as_mut() {
                ui.add_space(4.0);
                ui.label(RichText::new("Free Apple IDs can have 2 signing certificates. Pick one to replace:").strong());
                muted(ui, "Apps signed with it on other devices stop opening until they're reinstalled.");
                for (_, label, on) in p.certs.iter_mut() {
                    ui.checkbox(on, label.as_str());
                }
                let picked: Vec<String> = p.certs.iter().filter(|c| c.2).map(|c| c.0.clone()).collect();
                ui.horizontal(|ui| {
                    if primary(ui, "Replace and continue", !picked.is_empty()) {
                        done = Some(Some(picked.clone()));
                    }
                    if link(ui, "Cancel") {
                        done = Some(None);
                    }
                });
                if let Some(answer) = done {
                    let _ = p.reply.send(answer);
                    s.cert_prompt = None;
                }
            }
        });
    }
}

// ---- Building blocks ----

fn card(ui: &mut egui::Ui, n: u32, title: &str, step: Step, body: impl FnOnce(&mut egui::Ui)) {
    let stroke = if step == Step::Active { Stroke::new(1.5, BLUE) } else { Stroke::new(1.0, LINE) };
    Frame::new()
        .fill(CARD)
        .stroke(stroke)
        .corner_radius(CornerRadius::same(14))
        .inner_margin(Margin::same(16))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            if step == Step::Locked {
                ui.set_opacity(0.45);
            }
            ui.horizontal(|ui| {
                badge(ui, n, step);
                ui.add_space(4.0);
                ui.label(RichText::new(title).font(FontId::new(18.0, bold())));
            });
            ui.add_space(2.0);
            ui.add_enabled_ui(step != Step::Locked, |ui| {
                ui.indent(("step", n), |ui| body(ui));
            });
        });
    ui.add_space(12.0);
}

fn badge(ui: &mut egui::Ui, n: u32, step: Step) {
    let (rect, _) = ui.allocate_exact_size(Vec2::splat(30.0), Sense::hover());
    let (fill, text) = match step {
        Step::Done => (GREEN, "✓".to_string()),
        Step::Active => (BLUE, n.to_string()),
        Step::Locked => (Color32::from_rgb(0xC4, 0xC6, 0xD4), n.to_string()),
    };
    ui.painter().circle_filled(rect.center(), 15.0, fill);
    ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, text, FontId::new(15.0, bold()), Color32::WHITE);
}

fn primary(ui: &mut egui::Ui, text: &str, enabled: bool) -> bool {
    let button = egui::Button::new(RichText::new(text).font(FontId::new(15.0, bold())).color(Color32::WHITE))
        .fill(if enabled { BLUE } else { Color32::from_rgb(0xB9, 0xCF, 0xF7) })
        .stroke(Stroke::NONE)
        .corner_radius(CornerRadius::same(10))
        .min_size(Vec2::new(180.0, 40.0));
    ui.add_enabled(enabled, button).clicked()
}

fn link(ui: &mut egui::Ui, text: &str) -> bool {
    ui.add(egui::Button::new(RichText::new(text).color(BLUE)).frame(false)).clicked()
}

fn field(ui: &mut egui::Ui, value: &mut String, hint: &str, secret: bool) {
    ui.with_layout(Layout::top_down(Align::Min), |ui| {
        ui.add(
            TextEdit::singleline(value)
                .hint_text(hint)
                .password(secret)
                .desired_width(f32::INFINITY)
                .font(FontId::new(15.0, FontFamily::Proportional))
                .margin(Margin::symmetric(10, 8)),
        );
    });
}

fn muted(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).size(13.5).color(MUTED));
}

fn good(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(format!("✓  {text}")).color(GREEN).font(FontId::new(15.0, bold())));
}

fn bad(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).color(RED));
}
