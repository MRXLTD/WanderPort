//! WanderPort PC: installs WanderPort on an iPhone and sets it up, one step per screen.
//!
//! 1. Connect the iPhone over USB.
//! 2. Pair (the "Trust This Computer" record WanderPort uses to reach the phone over its VPN).
//! 3. Apple ID: signs in right away, so Apple's verification code is entered here, once.
//! 4. Install the newest WanderPort from GitHub, then hand it the pairing file, the Apple ID and
//!    the verified sign-in, so the app renews its signing without asking for a code.
//!
//! On start it also checks GitHub for a newer WanderPort PC and for a newer WanderPort than the
//! one on the connected iPhone.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod device;
mod install;
mod ui;
mod update;

use std::sync::{Arc, Mutex, mpsc};

use eframe::egui;

pub const REPO: &str = "MRXLTD/WanderPort";
pub const LABEL: &str = "WanderPortPC";

#[derive(Clone)]
pub struct Device {
    pub udid: String,
    pub name: String,
    pub ios: String,
}

#[derive(Clone, PartialEq)]
pub enum Service {
    Checking,
    Missing,
    Ready,
}

#[derive(Clone)]
pub enum Outcome {
    Ok(String),
    Err(String),
}

pub struct CodePrompt {
    pub sms: bool,
    pub error: Option<String>,
    pub code: String,
    pub reply: mpsc::Sender<Option<String>>,
}

pub struct CertPrompt {
    /// (serial number, description, revoke?)
    pub certs: Vec<(String, String, bool)>,
    pub reply: mpsc::Sender<Option<Vec<String>>>,
}

pub struct Shared {
    pub service: Service,
    pub devices: Vec<Device>,
    pub selected: Option<String>,

    pub pairing: Option<(String, Vec<u8>)>, // (udid, file)
    pub pair_busy: bool,
    pub pair_result: Option<Outcome>,

    pub latest: Option<String>,
    /// The update check has finished.
    pub checked: bool,
    /// A newer WanderPort PC (its build number).
    pub pc_update: Option<u32>,
    pub pc_updating: bool,
    pub pc_update_error: Option<String>,
    /// WanderPort on an iPhone: (udid, the installed app or None if it isn't installed).
    pub app: Option<(String, Option<device::AppInfo>)>,
    /// Look at the installed app again (after pairing or installing).
    pub app_recheck: bool,

    /// Step 3: signing in to Apple.
    pub signin_busy: bool,
    pub signin_result: Option<Outcome>,
    /// The Apple ID that signed in (with its code, if Apple asked for one).
    pub signed_in: Option<String>,

    pub busy: bool,
    pub stage: String,
    pub progress: Option<f32>,
    pub result: Option<Outcome>,
    pub code_prompt: Option<CodePrompt>,
    pub cert_prompt: Option<CertPrompt>,
}

impl Shared {
    fn new() -> Self {
        Shared {
            service: Service::Checking,
            devices: vec![],
            selected: None,
            pairing: None,
            pair_busy: false,
            pair_result: None,
            latest: None,
            checked: false,
            pc_update: None,
            pc_updating: false,
            pc_update_error: None,
            app: None,
            app_recheck: false,
            signin_busy: false,
            signin_result: None,
            signed_in: None,
            busy: false,
            stage: String::new(),
            progress: None,
            result: None,
            code_prompt: None,
            cert_prompt: None,
        }
    }

    pub fn device(&self) -> Option<&Device> {
        let sel = self.selected.as_ref()?;
        self.devices.iter().find(|d| &d.udid == sel)
    }

    pub fn paired(&self) -> bool {
        matches!((&self.pairing, &self.selected), (Some((u, _)), Some(s)) if u == s)
    }
}

/// State shared by the window and the background work.
#[derive(Clone)]
pub struct Hub {
    pub shared: Arc<Mutex<Shared>>,
    pub ctx: egui::Context,
    pub rt: tokio::runtime::Handle,
}

impl Hub {
    pub fn with<R>(&self, f: impl FnOnce(&mut Shared) -> R) -> R {
        let r = f(&mut self.shared.lock().unwrap());
        self.ctx.request_repaint();
        r
    }
}

fn main() -> eframe::Result {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let _ = isideload::init();

    let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("tokio runtime");
    let handle = rt.handle().clone();

    let icon = eframe::icon_data::from_png_bytes(include_bytes!("../icon.png")).expect("icon");
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("WanderPort PC")
            .with_inner_size([640.0, 760.0])
            .with_min_inner_size([560.0, 680.0])
            .with_icon(Arc::new(icon)),
        ..Default::default()
    };

    eframe::run_native(
        "WanderPort PC",
        options,
        Box::new(move |cc| {
            ui::setup(&cc.egui_ctx);
            let hub = Hub {
                shared: Arc::new(Mutex::new(Shared::new())),
                ctx: cc.egui_ctx.clone(),
                rt: handle.clone(),
            };
            handle.spawn(device::watch(hub.clone()));
            handle.spawn(update::check(hub.clone()));
            handle.spawn(update::clean_up());
            Ok(Box::new(ui::App::new(hub, &cc.egui_ctx, rt)))
        }),
    )
}
