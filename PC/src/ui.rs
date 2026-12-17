//! The window: a wizard with one step per screen, on the WanderPort gradient.
//! Welcome › Connect › Pair › Apple ID › Install › Done.
//!
//! The header, the white card and the footer buttons are placed at fixed positions in the
//! window, so nothing can be pushed off the bottom edge.

use std::sync::Arc;

use eframe::egui::{
    self, Align, Align2, Color32, CornerRadius, FontFamily, FontId, Frame, Layout, Margin, Pos2, Rect, RichText, Sense,
    Shape, Stroke, TextEdit, TextureHandle, Vec2, epaint::Mesh, pos2, vec2,
};

use crate::{Device, Hub, Outcome, Service, Shared, device, device::AppInfo, install, update};

const BLUE: Color32 = Color32::from_rgb(0x21, 0x96, 0xF3);
const INDIGO: Color32 = Color32::from_rgb(0x3C, 0x0F, 0x8C);
const BLUE_SOFT: Color32 = Color32::from_rgb(0xE8, 0xF3, 0xFE);
const DISABLED: Color32 = Color32::from_rgb(0xB8, 0xD9, 0xFA);
const BG: Color32 = Color32::from_rgb(0xF4, 0xF5, 0xFB);
const CARD: Color32 = Color32::WHITE;
const TEXT: Color32 = Color32::from_rgb(0x1B, 0x1A, 0x2E);
const MUTED: Color32 = Color32::from_rgb(0x6B, 0x6E, 0x86);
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

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Welcome,
    Connect,
    Pair,
    Account,
    Install,
    Done,
}

impl Page {
    /// Position in the header's step bar (Connect is 1, Install is 4).
    fn number(self) -> usize {
        match self {
            Page::Welcome => 0,
            Page::Connect => 1,
            Page::Pair => 2,
            Page::Account => 3,
            Page::Install => 4,
            Page::Done => 5,
        }
    }
    fn next(self) -> Page {
        match self {
            Page::Welcome => Page::Connect,
            Page::Connect => Page::Pair,
            Page::Pair => Page::Account,
            Page::Account => Page::Install,
            Page::Install | Page::Done => Page::Done,
        }
    }
    fn back(self) -> Page {
        match self {
            Page::Welcome | Page::Connect => Page::Welcome,
            Page::Pair => Page::Connect,
            Page::Account => Page::Pair,
            Page::Install => Page::Account,
            Page::Done => Page::Install,
        }
    }
}

/// What the window shows this frame, copied out of the shared state.
struct Snapshot {
    service: Service,
    device: Option<Device>,
    devices: Vec<Device>,
    paired: bool,
    pair_busy: bool,
    pair_result: Option<Outcome>,
    latest: Option<String>,
    checked: bool,
    pc_update: Option<u32>,
    pc_updating: bool,
    pc_update_error: Option<String>,
    /// WanderPort on the selected iPhone: None while unknown, Some(None) if it isn't installed.
    app: Option<Option<AppInfo>>,
    signin_busy: bool,
    signin_result: Option<Outcome>,
    signed_in: Option<String>,
    busy: bool,
    stage: String,
    progress: Option<f32>,
    result: Option<Outcome>,
}

impl Snapshot {
    /// The newest WanderPort build on GitHub, if the iPhone has an older one.
    fn app_update(&self) -> Option<u32> {
        let newest = self.latest.as_deref().and_then(update::build_number)?;
        let installed = self.app.as_ref()?.as_ref()?.build?;
        (newest > installed).then_some(newest)
    }
}

pub struct App {
    hub: Hub,
    logo: TextureHandle,
    page: Page,
    apple_id: String,
    password: String,
    send_account: bool,
    /// Updating the WanderPort already on the iPhone: no pairing step needed.
    updating: bool,
    done_message: String,
    _rt: tokio::runtime::Runtime,
}

impl App {
    pub fn new(hub: Hub, ctx: &egui::Context, rt: tokio::runtime::Runtime) -> Self {
        // The logo mark alone, in white, for the gradient header.
        let mark = eframe::icon_data::from_png_bytes(include_bytes!("../logo-mark.png")).expect("logo");
        let image = egui::ColorImage::from_rgba_unmultiplied([mark.width as usize, mark.height as usize], &mark.rgba);
        let logo = ctx.load_texture("logo", image, egui::TextureOptions::LINEAR);
        App {
            hub,
            logo,
            page: Page::Welcome,
            apple_id: String::new(),
            password: String::new(),
            send_account: true,
            updating: false,
            done_message: String::new(),
            _rt: rt,
        }
    }

    /// Reads or changes the shared state without asking for another frame.
    fn state<R>(&self, f: impl FnOnce(&mut Shared) -> R) -> R {
        f(&mut self.hub.shared.lock().unwrap())
    }

    fn snapshot(&self) -> Snapshot {
        self.state(|s| Snapshot {
            service: s.service.clone(),
            device: s.device().cloned(),
            devices: s.devices.clone(),
            paired: s.paired(),
            pair_busy: s.pair_busy,
            pair_result: s.pair_result.clone(),
            latest: s.latest.clone(),
            checked: s.checked,
            pc_update: s.pc_update,
            pc_updating: s.pc_updating,
            pc_update_error: s.pc_update_error.clone(),
            app: s
                .app
                .as_ref()
                .filter(|(udid, _)| s.selected.as_ref() == Some(udid))
                .map(|(_, info)| info.clone()),
            signin_busy: s.signin_busy,
            signin_result: s.signin_result.clone(),
            signed_in: s.signed_in.clone(),
            busy: s.busy,
            stage: s.stage.clone(),
            progress: s.progress,
            result: s.result.clone(),
        })
    }

    fn go(&mut self, page: Page) {
        self.state(|s| {
            if !s.busy {
                s.result = None;
            }
        });
        if matches!(page, Page::Welcome | Page::Connect) {
            self.updating = false;
        }
        self.page = page;
    }

    fn account_ready(&self) -> bool {
        self.apple_id.trim().contains('@') && !self.password.is_empty()
    }

    /// Signed in with exactly the Apple ID in the field.
    fn signed_in(&self, snap: &Snapshot) -> bool {
        snap.signed_in.as_deref() == Some(self.apple_id.trim())
    }

    /// Continue on the Apple ID step: sign in first (Apple may ask for a code), then move on.
    fn account_continue(&mut self, snap: &Snapshot) {
        if self.signed_in(snap) {
            self.go(Page::Install);
        } else if !snap.signin_busy {
            self.hub.rt.spawn(install::sign_in(self.hub.clone(), self.apple_id.trim().to_string(), self.password.clone()));
        }
    }

    /// "Update WanderPort": straight to the Apple ID, then Install. The app already has its pairing.
    fn start_update(&mut self) {
        self.go(Page::Account);
        self.updating = true;
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        // Installed (or the files were sent): move on to the last page.
        if matches!(self.page, Page::Pair | Page::Install) {
            let finished = self.state(|s| match s.result.take() {
                Some(Outcome::Ok(m)) if !s.busy => Some(m),
                other => {
                    s.result = other;
                    None
                }
            });
            if let Some(m) = finished {
                self.done_message = m;
                self.page = Page::Done;
            }
        }

        // Signed in on the Apple ID step: on to Install.
        if self.page == Page::Account {
            let ok = self.state(|s| {
                if !s.signin_busy && matches!(s.signin_result, Some(Outcome::Ok(_))) {
                    s.signin_result = None;
                    true
                } else {
                    false
                }
            });
            if ok {
                self.go(Page::Install);
            }
        }

        let snap = self.snapshot();
        egui::CentralPanel::default().frame(Frame::new()).show(ui, |ui| {
            let full = ui.max_rect();
            gradient_rect(ui.painter(), full, 0.0, BLUE, INDIGO);

            let header = Rect::from_min_max(full.min, pos2(full.right(), full.top() + HEADER_HEIGHT));
            let footer = Rect::from_min_max(pos2(full.left(), full.bottom() - FOOTER_HEIGHT), full.max);
            self.header(ui, header);
            self.footer(ui, footer, &snap);

            // The white card, between the step bar and the footer; scrolls if a page is long.
            let content = Rect::from_min_max(pos2(full.left(), header.bottom()), pos2(full.right(), footer.top()));
            ui.scope_builder(egui::UiBuilder::new().max_rect(content), |ui| {
                egui::ScrollArea::vertical().auto_shrink([false, false]).show(ui, |ui| {
                    Frame::new().inner_margin(Margin::symmetric(SIDE as i8, 4)).show(ui, |ui| {
                        ui.set_width(ui.available_width());
                        Frame::new()
                            .fill(CARD)
                            .corner_radius(CornerRadius::same(18))
                            .inner_margin(Margin::same(28))
                            .show(ui, |ui| {
                                ui.set_width(ui.available_width());
                                self.page_body(ui, &snap);
                            });
                    });
                });
            });
        });
        // Keep the device list moving.
        ui.ctx().request_repaint_after(std::time::Duration::from_millis(500));
    }
}

const HEADER_HEIGHT: f32 = 196.0;
const FOOTER_HEIGHT: f32 = 100.0;
const SIDE: f32 = 32.0;

impl App {
    // ---- Header: logo mark, title and the step bar, straight on the gradient ----

    fn header(&self, ui: &mut egui::Ui, rect: Rect) {
        let p = ui.painter().clone();
        let size = self.logo.size_vec2();
        let h = 64.0;
        let logo = Rect::from_min_size(rect.min + vec2(SIDE + 4.0, 36.0), vec2(h * size.x / size.y.max(1.0), h));
        egui::Image::new(&self.logo).paint_at(ui, logo);
        let text_x = logo.right() + 20.0;
        p.text(pos2(text_x, logo.top() + 2.0), Align2::LEFT_TOP, "WanderPort PC", FontId::new(31.0, bold()), Color32::WHITE);
        p.text(
            pos2(text_x, logo.top() + 42.0),
            Align2::LEFT_TOP,
            "Set up and install WanderPort on your iPhone",
            FontId::new(15.5, FontFamily::Proportional),
            Color32::from_rgba_unmultiplied(255, 255, 255, 210),
        );

        // Step bar: Connect · Pair · Apple ID · Install
        let labels = ["Connect", "Pair", "Apple ID", "Install"];
        let current = self.page.number();
        let left = rect.left() + SIDE + 4.0;
        let width = rect.width() - 2.0 * (SIDE + 4.0);
        let gap = 12.0;
        let seg = (width - gap * 3.0) / 4.0;
        let y = rect.bottom() - 60.0;
        for (i, label) in labels.iter().enumerate() {
            let n = i + 1;
            let x = left + i as f32 * (seg + gap);
            let (bar, text, family) = if n < current {
                (Color32::WHITE, Color32::WHITE, FontFamily::Proportional)
            } else if n == current {
                (Color32::WHITE, Color32::WHITE, bold())
            } else {
                (
                    Color32::from_rgba_unmultiplied(255, 255, 255, 90),
                    Color32::from_rgba_unmultiplied(255, 255, 255, 150),
                    FontFamily::Proportional,
                )
            };
            p.rect_filled(Rect::from_min_size(pos2(x, y), vec2(seg, 4.0)), CornerRadius::same(2), bar);
            let mut tx = x;
            if n < current {
                tick(&p, pos2(x + 7.0, y + 21.0), 7.0, Color32::WHITE);
                tx += 19.0;
            }
            p.text(pos2(tx, y + 12.0), Align2::LEFT_TOP, *label, FontId::new(14.0, family), text);
        }
    }

    // ---- Footer: Back on the left, the next step on the right ----

    fn footer(&mut self, ui: &mut egui::Ui, rect: Rect, snap: &Snapshot) {
        let busy = snap.busy || snap.pair_busy || snap.signin_busy || snap.pc_updating;
        let can_continue = match self.page {
            Page::Welcome => true,
            Page::Connect => snap.device.is_some(),
            Page::Pair => snap.paired && snap.device.is_some(),
            Page::Account => self.account_ready(),
            Page::Install | Page::Done => false,
        };
        let y = rect.center().y - 4.0;

        let left = match self.page {
            Page::Welcome => None,
            Page::Done => Some(("Set up another iPhone", true)),
            _ => Some(("Back", !busy)),
        };
        if let Some((text, enabled)) = left {
            if footer_button(ui, "footer-back", text, pos2(rect.left() + SIDE, y), Align2::LEFT_CENTER, false, enabled) {
                if self.page == Page::Done {
                    self.password.clear();
                    self.go(Page::Connect);
                } else if self.updating && self.page == Page::Account {
                    self.go(Page::Connect);
                } else {
                    let back = self.page.back();
                    self.go(back);
                }
            }
        }

        let right = match self.page {
            Page::Welcome => Some("Get started"),
            Page::Done => Some("Close"),
            Page::Install => None,
            _ => Some("Continue"),
        };
        if let Some(text) = right {
            let enabled = matches!(self.page, Page::Welcome | Page::Done) || (can_continue && !busy);
            if footer_button(ui, "footer-next", text, pos2(rect.right() - SIDE, y), Align2::RIGHT_CENTER, true, enabled) {
                match self.page {
                    Page::Done => ui.ctx().send_viewport_cmd(egui::ViewportCommand::Close),
                    Page::Account => self.account_continue(snap),
                    _ => {
                        let next = self.page.next();
                        self.go(next);
                    }
                }
            }
        }
    }

    // ---- Pages ----

    fn page_body(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        match self.page {
            Page::Welcome => self.welcome(ui, snap),
            Page::Connect => self.connect(ui, snap),
            Page::Pair => self.pair(ui, snap),
            Page::Account => self.account(ui, snap),
            Page::Install => self.install(ui, snap),
            Page::Done => self.done(ui),
        }
    }

    fn welcome(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        title(ui, None, "Welcome");
        body(ui, "This puts WanderPort on your iPhone and sets it up, so you can move your location from the iPhone itself. It takes a couple of minutes.");
        ui.add_space(6.0);
        ui.label(RichText::new("You'll need").font(FontId::new(15.0, bold())));
        numbered(ui, 1, "Your iPhone and a USB cable");
        numbered(ui, 2, "Your Apple ID (a free one works)");
        numbered(ui, 3, "Apple Devices from the Microsoft Store, or iTunes");
        ui.add_space(8.0);
        match snap.service {
            Service::Missing => bad(ui, "Apple's device service isn't running. Install Apple Devices (or iTunes) first."),
            Service::Ready => good(ui, "Apple's device service is running"),
            Service::Checking => {}
        }
        ui.add_space(10.0);
        ui.label(RichText::new("Updates").font(FontId::new(15.0, bold())));
        self.pc_status(ui, snap);
        ui.add_space(2.0);
        self.app_status(ui, snap);
    }

    /// WanderPort PC itself: up to date, or a newer build to switch to.
    fn pc_status(&self, ui: &mut egui::Ui, snap: &Snapshot) {
        match (snap.pc_update, update::pc_build()) {
            (Some(n), _) => {
                if snap.pc_updating {
                    working(ui, "Downloading the new WanderPort PC…");
                } else {
                    ui.label(RichText::new(format!("WanderPort PC build {n} is available")).font(FontId::new(14.5, bold())));
                    if primary(ui, "Update and restart", true) {
                        self.hub.rt.spawn(update::update_pc(self.hub.clone()));
                    }
                }
                if let Some(e) = &snap.pc_update_error {
                    bad(ui, e);
                }
            }
            (None, Some(mine)) if snap.checked => good(ui, &format!("WanderPort PC is up to date (build {mine})")),
            (None, None) if snap.checked => {}
            _ => muted(ui, "Checking for a newer WanderPort PC…"),
        }
    }

    /// WanderPort on the connected iPhone compared with the newest build on GitHub.
    fn app_status(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        let newest = snap.latest.as_deref().and_then(update::build_number);
        match (&snap.device, &snap.app) {
            (Some(d), Some(Some(app))) => {
                if let Some(n) = snap.app_update() {
                    ui.label(
                        RichText::new(format!("WanderPort on {} is {}; build {n} is available", d.name, app.label()))
                            .font(FontId::new(14.5, bold())),
                    );
                    if primary(ui, "Update WanderPort", true) {
                        self.start_update();
                    }
                } else if newest.is_some() {
                    good(ui, &format!("WanderPort on {} is up to date ({})", d.name, app.label()));
                } else {
                    muted(ui, &format!("WanderPort on {}: {}", d.name, app.label()));
                }
            }
            (Some(d), Some(None)) => muted(
                ui,
                &format!(
                    "WanderPort isn't on {} yet. Newest: {}",
                    d.name,
                    snap.latest.clone().unwrap_or_else(|| "checking…".into())
                ),
            ),
            _ => muted(
                ui,
                &match &snap.latest {
                    Some(l) => format!("Newest WanderPort for iPhone: {l}. Connect your iPhone to compare."),
                    None => "Checking GitHub for the newest WanderPort…".into(),
                },
            ),
        }
    }

    fn connect(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        title(ui, Some(1), "Connect your iPhone");
        body(ui, "Plug your iPhone into this PC with a USB cable and unlock it. If it asks whether to trust this computer, tap Trust.");
        ui.add_space(8.0);
        match (&snap.service, &snap.device) {
            (Service::Missing, _) => {
                bad(ui, "Apple's device service isn't installed or isn't running.");
                muted(ui, "Install Apple Devices from the Microsoft Store (or iTunes), then plug the iPhone in again.");
            }
            (_, None) => {
                tile(ui, |ui| {
                    ui.add(egui::Spinner::new().color(BLUE).size(22.0));
                    ui.add_space(4.0);
                    ui.label(RichText::new("Looking for your iPhone…").size(15.0).color(MUTED));
                });
            }
            (_, Some(d)) => {
                device_tile(ui, d);
                if snap.app.is_some() {
                    ui.add_space(4.0);
                    self.app_status(ui, snap);
                }
                if snap.devices.len() > 1 {
                    ui.add_space(4.0);
                    let mut sel = d.udid.clone();
                    ui.horizontal(|ui| {
                        muted(ui, "Not this one?");
                        egui::ComboBox::from_id_salt("device").selected_text(d.name.clone()).show_ui(ui, |ui| {
                            for x in &snap.devices {
                                ui.selectable_value(&mut sel, x.udid.clone(), format!("{}  ·  iOS {}", x.name, x.ios));
                            }
                        });
                    });
                    if sel != d.udid {
                        self.state(|s| s.selected = Some(sel));
                    }
                }
            }
        }
    }

    fn pair(&self, ui: &mut egui::Ui, snap: &Snapshot) {
        title(ui, Some(2), "Pair with this PC");
        body(ui, "WanderPort uses this pairing to talk to your iPhone through LocalDevVPN, without the cable. You only do it once: it stays valid until the iPhone is reset.");
        ui.add_space(8.0);
        let Some(d) = &snap.device else {
            unplugged(ui);
            return;
        };
        if snap.paired {
            tile(ui, |ui| {
                check_badge(ui, 26.0);
                ui.add_space(2.0);
                ui.label(RichText::new(format!("{} is paired", d.name)).font(FontId::new(16.0, bold())));
            });
            ui.add_space(4.0);
            if link(ui, "Save a copy of the pairing file…") {
                if let Some((_, bytes)) = self.state(|s| s.pairing.clone()) {
                    if let Some(path) = rfd::FileDialog::new().set_file_name(install::PAIRING_NAME).save_file() {
                        let _ = std::fs::write(path, bytes);
                    }
                }
            }
            ui.add_space(6.0);
            if snap.busy {
                working(ui, &snap.stage);
            } else {
                if link(ui, "WanderPort is already installed? Just send it the pairing file") {
                    self.hub.rt.spawn(install::send_files_only(self.hub.clone(), d.udid.clone(), None));
                }
                if let Some(Outcome::Err(e)) = &snap.result {
                    bad(ui, e);
                }
            }
        } else if snap.pair_busy {
            tile(ui, |ui| {
                ui.add(egui::Spinner::new().color(BLUE).size(22.0));
                ui.add_space(4.0);
                ui.vertical(|ui| {
                    ui.label(RichText::new("Check your iPhone").font(FontId::new(16.0, bold())));
                    muted(ui, "Tap Trust, then enter your passcode if asked.");
                });
            });
        } else {
            if primary(ui, "Pair iPhone", true) {
                self.hub.rt.spawn(device::pair(self.hub.clone(), d.udid.clone()));
            }
            if let Some(Outcome::Err(e)) = &snap.pair_result {
                ui.add_space(4.0);
                bad(ui, e);
            }
        }
    }

    fn account(&mut self, ui: &mut egui::Ui, snap: &Snapshot) {
        title(ui, Some(3), "Sign in with your Apple ID");
        body(
            ui,
            "WanderPort is signed with your Apple ID, the same way iLoader does it. When you continue, Apple may send a verification code to your devices: you enter it here, once. Your password isn't saved on this PC.",
        );
        ui.add_space(8.0);
        let locked = snap.signin_busy;
        label_small(ui, "Apple ID");
        let a = ui.add_enabled_ui(!locked, |ui| field(ui, &mut self.apple_id, "name@example.com", false)).inner;
        ui.add_space(2.0);
        label_small(ui, "Password");
        let p = ui.add_enabled_ui(!locked, |ui| field(ui, &mut self.password, "Password", true)).inner;
        if a.changed() || p.changed() {
            self.state(|s| {
                s.signed_in = None;
                s.signin_result = None;
            });
        }
        if p.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) && self.account_ready() && !locked {
            self.account_continue(snap);
        }
        ui.add_space(6.0);
        if snap.signin_busy {
            working(ui, &snap.stage);
            self.code_prompt(ui);
        } else if let Some(Outcome::Err(e)) = &snap.signin_result {
            bad(ui, e);
        } else if self.signed_in(snap) {
            good(ui, "Signed in");
        }
        ui.add_space(6.0);
        ui.add_enabled_ui(!locked, |ui| {
            ui.checkbox(&mut self.send_account, "Also give it to WanderPort, so the app can renew its signing by itself");
        });
        muted(
            ui,
            "With a free Apple ID, apps stay signed for 7 days. With this on, WanderPort gets your Apple ID and this verified sign-in, so it renews itself without asking for a code.",
        );
    }

    fn install(&self, ui: &mut egui::Ui, snap: &Snapshot) {
        title(ui, Some(4), if self.updating { "Update WanderPort" } else { "Install WanderPort" });
        let version = snap.latest.clone().unwrap_or_else(|| "the newest WanderPort".into());
        let text = if self.updating {
            format!(
                "Downloads {version} from GitHub, signs it with your Apple ID and installs it over the one on your iPhone. Your settings and favourites stay.{}",
                if self.send_account { " WanderPort also gets your Apple ID and the verified sign-in." } else { "" }
            )
        } else {
            format!(
                "Downloads {version} from GitHub, signs it with your Apple ID and installs it. Then WanderPort gets its pairing file{}.",
                if self.send_account { ", your Apple ID and the verified sign-in" } else { "" }
            )
        };
        body(ui, &text);
        ui.add_space(8.0);
        let Some(d) = &snap.device else {
            unplugged(ui);
            return;
        };
        if snap.busy {
            working(ui, &snap.stage);
            if let Some(p) = snap.progress {
                ui.add(egui::ProgressBar::new(p).fill(BLUE).desired_height(8.0).corner_radius(4));
            }
            self.code_prompt(ui);
            self.cert_prompt(ui);
            return;
        }
        let label = if self.updating { "Update WanderPort" } else { "Install WanderPort" };
        if primary(ui, label, (snap.paired || self.updating) && self.account_ready()) {
            self.hub.rt.spawn(install::run(
                self.hub.clone(),
                d.udid.clone(),
                self.apple_id.trim().to_string(),
                self.password.clone(),
                self.send_account,
            ));
        }
        if let Some(Outcome::Err(e)) = &snap.result {
            ui.add_space(4.0);
            bad(ui, e);
        }
        ui.add_space(8.0);
        if !self.updating && link(ui, "Already installed? Only send the pairing file and Apple ID") {
            let account = self
                .send_account
                .then(|| (self.apple_id.trim().to_string(), self.password.clone()))
                .filter(|_| self.account_ready());
            self.hub.rt.spawn(install::send_files_only(self.hub.clone(), d.udid.clone(), account));
        }
    }

    fn done(&self, ui: &mut egui::Ui) {
        ui.vertical_centered(|ui| {
            ui.add_space(4.0);
            check_badge(ui, 64.0);
            ui.add_space(6.0);
            ui.label(
                RichText::new(if self.updating { "WanderPort is updated" } else { "WanderPort is ready" })
                    .font(FontId::new(24.0, bold())),
            );
            muted(ui, &self.done_message);
        });
        ui.add_space(12.0);
        if self.updating {
            ui.label(RichText::new("Now, on your iPhone").font(FontId::new(15.0, bold())));
            numbered(ui, 1, "Turn on LocalDevVPN and open WanderPort.");
            return;
        }
        ui.label(RichText::new("Now, on your iPhone").font(FontId::new(15.0, bold())));
        numbered(ui, 1, "Turn on Developer Mode: Settings › Privacy & Security › Developer Mode, then restart when asked.");
        numbered(ui, 2, "Trust your Apple ID: Settings › General › VPN & Device Management › your Apple ID › Trust.");
        numbered(ui, 3, "Get LocalDevVPN from the App Store and tap Connect.");
        numbered(ui, 4, "Open WanderPort. It picks up the pairing file and Apple ID by itself.");
    }

    // ---- Apple sign-in questions, shown while installing ----

    fn code_prompt(&self, ui: &mut egui::Ui) {
        let mut shared = self.hub.shared.lock().unwrap();
        let mut send: Option<Option<String>> = None;
        if let Some(p) = shared.code_prompt.as_mut() {
            ui.add_space(6.0);
            ui.label(
                RichText::new(if p.sms {
                    "Enter the code Apple sent you by text message"
                } else {
                    "Enter the code shown on your Apple devices"
                })
                .font(FontId::new(15.0, bold())),
            );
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
                let ready = p.code.trim().len() >= 6;
                let enter = r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
                if primary(ui, "Continue", ready) || (enter && ready) {
                    send = Some(Some(p.code.trim().to_string()));
                }
                if link(ui, "Cancel") {
                    send = Some(None);
                }
            });
            if let Some(answer) = send {
                let _ = p.reply.send(answer);
                shared.code_prompt = None;
            }
        }
    }

    fn cert_prompt(&self, ui: &mut egui::Ui) {
        let mut shared = self.hub.shared.lock().unwrap();
        let mut done: Option<Option<Vec<String>>> = None;
        if let Some(p) = shared.cert_prompt.as_mut() {
            ui.add_space(6.0);
            ui.label(
                RichText::new("Free Apple IDs can have 2 signing certificates. Pick one to replace:")
                    .font(FontId::new(15.0, bold())),
            );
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
                shared.cert_prompt = None;
            }
        }
    }
}

// ---- Building blocks ----

fn title(ui: &mut egui::Ui, step: Option<u32>, text: &str) {
    if let Some(n) = step {
        ui.label(RichText::new(format!("STEP {n} OF 4")).font(FontId::new(12.5, bold())).color(BLUE));
    }
    ui.label(RichText::new(text).font(FontId::new(23.0, bold())));
}

fn body(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).size(15.0).color(MUTED));
}

fn muted(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).size(13.5).color(MUTED));
}

fn label_small(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).font(FontId::new(13.0, bold())).color(MUTED));
}

fn good(ui: &mut egui::Ui, text: &str) {
    ui.horizontal(|ui| {
        check_badge(ui, 18.0);
        ui.label(RichText::new(text).color(GREEN).font(FontId::new(14.5, bold())));
    });
}

fn bad(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).color(RED).size(14.0));
}

fn unplugged(ui: &mut egui::Ui) {
    tile(ui, |ui| {
        ui.add(egui::Spinner::new().color(BLUE).size(22.0));
        ui.add_space(4.0);
        ui.label(RichText::new("Your iPhone was disconnected. Plug it in again to continue.").size(15.0));
    });
}

fn working(ui: &mut egui::Ui, stage: &str) {
    ui.horizontal(|ui| {
        ui.add(egui::Spinner::new().color(BLUE).size(20.0));
        ui.label(RichText::new(if stage.is_empty() { "Working…" } else { stage }).font(FontId::new(15.0, bold())));
    });
}

/// A soft blue panel holding one row (status of the iPhone, pairing…).
fn tile(ui: &mut egui::Ui, content: impl FnOnce(&mut egui::Ui)) {
    Frame::new()
        .fill(BLUE_SOFT)
        .corner_radius(CornerRadius::same(12))
        .inner_margin(Margin::symmetric(16, 14))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(content);
        });
}

fn device_tile(ui: &mut egui::Ui, d: &Device) {
    tile(ui, |ui| {
        // A little phone outline.
        let (rect, _) = ui.allocate_exact_size(vec2(26.0, 40.0), Sense::hover());
        let phone = Rect::from_center_size(rect.center(), vec2(22.0, 38.0));
        let p = ui.painter();
        p.rect_filled(phone, CornerRadius::same(5), INDIGO);
        p.rect_filled(phone.shrink(2.5), CornerRadius::same(3), BLUE);
        p.circle_filled(pos2(phone.center().x, phone.bottom() - 5.0), 1.6, Color32::WHITE);
        ui.add_space(6.0);
        ui.vertical(|ui| {
            ui.label(RichText::new(&d.name).font(FontId::new(17.0, bold())));
            muted(ui, &format!("iOS {}", d.ios));
        });
        ui.with_layout(Layout::right_to_left(Align::Center), |ui| {
            check_badge(ui, 26.0);
        });
    });
}

fn numbered(ui: &mut egui::Ui, n: u32, text: &str) {
    ui.horizontal(|ui| {
        let (rect, _) = ui.allocate_exact_size(Vec2::splat(22.0), Sense::hover());
        ui.painter().circle_filled(rect.center(), 11.0, BLUE_SOFT);
        ui.painter().text(rect.center(), Align2::CENTER_CENTER, n.to_string(), FontId::new(12.5, bold()), BLUE);
        ui.vertical(|ui| {
            ui.add_space(1.0);
            ui.label(RichText::new(text).size(14.5));
        });
    });
}

/// A green circle with a white tick.
fn check_badge(ui: &mut egui::Ui, size: f32) {
    let (rect, _) = ui.allocate_exact_size(Vec2::splat(size), Sense::hover());
    let c = rect.center();
    let r = size / 2.0;
    let p = ui.painter();
    p.circle_filled(c, r, GREEN);
    tick(p, c, r * 0.9, Color32::WHITE);
}

/// A tick mark centred on `c`, about `r` from the centre to its ends. Drawn rather than typed:
/// the Windows UI font has no ✓ character.
fn tick(p: &egui::Painter, c: Pos2, r: f32, color: Color32) {
    let stroke = Stroke::new((r / 4.5).max(1.6), color);
    let a = c + vec2(-0.47 * r, 0.02 * r);
    let b = c + vec2(-0.13 * r, 0.36 * r);
    let e = c + vec2(0.50 * r, -0.33 * r);
    p.line_segment([a, b], stroke);
    p.line_segment([b, e], stroke);
}

/// The big buttons at the bottom of the window, on the gradient: white for the next step,
/// see-through with a white outline for Back.
fn footer_button(ui: &mut egui::Ui, id: &str, text: &str, anchor: Pos2, align: Align2, main: bool, enabled: bool) -> bool {
    let color = match (main, enabled) {
        (true, true) => TEXT,
        (true, false) => Color32::from_rgba_unmultiplied(0x1B, 0x1A, 0x2E, 110),
        (false, true) => Color32::WHITE,
        (false, false) => Color32::from_white_alpha(120),
    };
    let galley = ui.painter().layout_no_wrap(text.to_string(), FontId::new(17.0, bold()), color);
    let size = vec2((galley.size().x + 64.0).max(if main { 190.0 } else { 120.0 }), 56.0);
    let rect = align.anchor_size(anchor, size);
    let resp = ui.interact(rect, ui.id().with(id), if enabled { Sense::click() } else { Sense::hover() });
    let p = ui.painter();
    let hovered = enabled && resp.hovered();
    let pressed = enabled && resp.is_pointer_button_down_on();
    let alpha = if enabled { 255 } else { 110 };
    if main {
        let fill = if pressed {
            Color32::from_rgb(0xE6, 0xE9, 0xF5)
        } else if hovered {
            Color32::from_rgb(0xF4, 0xF6, 0xFE)
        } else {
            Color32::WHITE
        };
        p.rect_filled(rect, CornerRadius::same(14), fill.gamma_multiply(alpha as f32 / 255.0));
    } else {
        let fill = Color32::from_white_alpha(if pressed { 70 } else if hovered { 50 } else { 28 });
        p.rect_filled(rect, CornerRadius::same(14), fill);
        p.rect_stroke(
            rect,
            CornerRadius::same(14),
            Stroke::new(1.2, Color32::from_white_alpha(if enabled { 170 } else { 80 })),
            egui::epaint::StrokeKind::Inside,
        );
    }
    p.galley(rect.center() - galley.size() / 2.0, galley, color);
    if enabled {
        resp.on_hover_cursor(egui::CursorIcon::PointingHand).clicked()
    } else {
        false
    }
}

/// The main button: the WanderPort gradient, white text.
fn primary(ui: &mut egui::Ui, text: &str, enabled: bool) -> bool {
    let galley = ui.painter().layout_no_wrap(text.to_string(), FontId::new(15.5, bold()), Color32::WHITE);
    let size = vec2((galley.size().x + 48.0).max(150.0), 44.0);
    let (rect, resp) = ui.allocate_exact_size(size, if enabled { Sense::click() } else { Sense::hover() });
    if ui.is_rect_visible(rect) {
        let (a, b) = if !enabled {
            (DISABLED, DISABLED)
        } else if resp.is_pointer_button_down_on() {
            (mix(BLUE, Color32::BLACK, 0.12), mix(INDIGO, Color32::BLACK, 0.12))
        } else if resp.hovered() {
            (mix(BLUE, Color32::WHITE, 0.12), mix(INDIGO, Color32::WHITE, 0.12))
        } else {
            (BLUE, INDIGO)
        };
        gradient_rect(ui.painter(), rect, 11.0, a, b);
        ui.painter().galley(rect.center() - galley.size() / 2.0, galley, Color32::WHITE);
    }
    if enabled {
        resp.on_hover_cursor(egui::CursorIcon::PointingHand).clicked()
    } else {
        false
    }
}

fn link(ui: &mut egui::Ui, text: &str) -> bool {
    ui.add(egui::Button::new(RichText::new(text).color(BLUE).size(14.0)).frame(false))
        .on_hover_cursor(egui::CursorIcon::PointingHand)
        .clicked()
}

fn field(ui: &mut egui::Ui, value: &mut String, hint: &str, secret: bool) -> egui::Response {
    ui.add(
        TextEdit::singleline(value)
            .hint_text(hint)
            .password(secret)
            .desired_width(f32::INFINITY)
            .font(FontId::new(15.5, FontFamily::Proportional))
            .margin(Margin::symmetric(12, 10)),
    )
}

fn mix(a: Color32, b: Color32, t: f32) -> Color32 {
    let t = t.clamp(0.0, 1.0);
    let m = |x: u8, y: u8| (x as f32 + (y as f32 - x as f32) * t).round() as u8;
    Color32::from_rgb(m(a.r(), b.r()), m(a.g(), b.g()), m(a.b(), b.b()))
}

/// A rounded rectangle filled with a diagonal gradient (`from` at the top left, `to` at the
/// bottom right), with a soft one-pixel edge.
fn gradient_rect(painter: &egui::Painter, rect: Rect, radius: f32, from: Color32, to: Color32) {
    use std::f32::consts::{FRAC_PI_2, PI};
    let feather = 1.0 / painter.ctx().pixels_per_point();
    let r = radius.min(rect.width() / 2.0).min(rect.height() / 2.0);
    let corners = [
        (pos2(rect.left() + r, rect.top() + r), PI),
        (pos2(rect.right() - r, rect.top() + r), 1.5 * PI),
        (pos2(rect.right() - r, rect.bottom() - r), 0.0),
        (pos2(rect.left() + r, rect.bottom() - r), FRAC_PI_2),
    ];
    let mut outline: Vec<(Pos2, Vec2)> = Vec::new();
    for (c, start) in corners {
        for k in 0..=8 {
            let a = start + k as f32 / 8.0 * FRAC_PI_2;
            let n = vec2(a.cos(), a.sin());
            outline.push((c + n * r, n));
        }
    }
    let color_at = |p: Pos2| {
        let t = (p.x - rect.left()) / rect.width().max(1.0) * 0.75 + (p.y - rect.top()) / rect.height().max(1.0) * 0.25;
        mix(from, to, t)
    };
    let mut mesh = Mesh::default();
    mesh.colored_vertex(rect.center(), color_at(rect.center()));
    for (p, _) in &outline {
        mesh.colored_vertex(*p, color_at(*p));
    }
    for (p, n) in &outline {
        mesh.colored_vertex(*p + *n * feather, Color32::TRANSPARENT);
    }
    let count = outline.len() as u32;
    for i in 0..count {
        let j = (i + 1) % count;
        mesh.add_triangle(0, 1 + i, 1 + j);
        mesh.add_triangle(1 + i, 1 + j, 1 + count + j);
        mesh.add_triangle(1 + i, 1 + count + j, 1 + count + i);
    }
    painter.add(Shape::mesh(mesh));
}
