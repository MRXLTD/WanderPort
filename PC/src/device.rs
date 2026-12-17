//! The iPhone over USB: discovery, pairing, and writing files into WanderPort.

use std::time::Duration;

use idevice::{
    IdeviceError, IdeviceService,
    afc::opcode::AfcFopenMode,
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::UsbmuxdProvider,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};

use crate::{Device, Hub, LABEL, Outcome, Service};

/// The WanderPort installed on the iPhone.
#[derive(Clone)]
pub struct AppInfo {
    pub version: String,
    pub build: Option<u32>,
}

impl AppInfo {
    /// "1.1 (build 44)"
    pub fn label(&self) -> String {
        match self.build {
            Some(b) => format!("{} (build {b})", self.version),
            None => self.version.clone(),
        }
    }
}

/// Keeps the device list current (the Apple Mobile Device Service tells us what is plugged in),
/// and which WanderPort the selected iPhone has.
pub async fn watch(hub: Hub) {
    let mut last_app_check: Option<(String, std::time::Instant)> = None;
    loop {
        match list().await {
            Err(_) => hub.with(|s| {
                s.service = Service::Missing;
                s.devices.clear();
                s.selected = None;
            }),
            Ok(found) => {
                let known: Vec<Device> = hub.with(|s| s.devices.clone());
                let mut devices = Vec::new();
                for (udid, provider) in found {
                    match known.iter().find(|d| d.udid == udid) {
                        Some(d) => devices.push(d.clone()),
                        None => devices.push(describe(udid, &provider).await),
                    }
                }
                hub.with(|s| {
                    s.service = Service::Ready;
                    s.devices = devices;
                    let still = s.selected.as_ref().is_some_and(|u| s.devices.iter().any(|d| &d.udid == u));
                    if !still {
                        s.selected = s.devices.first().map(|d| d.udid.clone());
                    }
                });
            }
        }

        // Which WanderPort the selected iPhone has, for the update notice. Needs the iPhone to
        // trust this PC; until then it fails quietly and is tried again.
        let (selected, recheck) = hub.with(|s| {
            if s.busy { (None, false) } else { (s.selected.clone(), std::mem::take(&mut s.app_recheck)) }
        });
        if let Some(udid) = selected {
            let due = recheck
                || match &last_app_check {
                    Some((u, t)) => u != &udid || t.elapsed() > Duration::from_secs(30),
                    None => true,
                };
            if due {
                last_app_check = Some((udid.clone(), std::time::Instant::now()));
                if let Ok(p) = provider(&udid).await {
                    if let Ok(Ok(info)) = tokio::time::timeout(Duration::from_secs(8), installed_app(&p)).await {
                        hub.with(|s| s.app = Some((udid.clone(), info)));
                    }
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(1500)).await;
    }
}

async fn list() -> Result<Vec<(String, UsbmuxdProvider)>, IdeviceError> {
    let mut mux = UsbmuxdConnection::default().await?;
    Ok(mux
        .get_devices()
        .await?
        .into_iter()
        .filter(|d| d.connection_type == Connection::Usb)
        .map(|d| (d.udid.clone(), d.to_provider(UsbmuxdAddr::default(), LABEL)))
        .collect())
}

async fn describe(udid: String, provider: &UsbmuxdProvider) -> Device {
    let mut name = "iPhone".to_string();
    let mut ios = String::new();
    if let Ok(Ok(mut l)) = tokio::time::timeout(Duration::from_secs(4), LockdownClient::connect(provider)).await {
        if let Ok(v) = l.get_value(Some("DeviceName"), None).await {
            if let Some(s) = v.as_string() {
                name = s.to_string();
            }
        }
        if let Ok(v) = l.get_value(Some("ProductVersion"), None).await {
            if let Some(s) = v.as_string() {
                ios = s.to_string();
            }
        }
    }
    Device { udid, name, ios }
}

pub async fn provider(udid: &str) -> Result<UsbmuxdProvider, String> {
    let mut mux = UsbmuxdConnection::default().await.map_err(|_| no_service())?;
    let dev = mux.get_device(udid).await.map_err(|_| "The iPhone was unplugged.".to_string())?;
    Ok(dev.to_provider(UsbmuxdAddr::default(), LABEL))
}

fn no_service() -> String {
    "Apple's device service isn't running. Install Apple Devices (Microsoft Store) or iTunes.".into()
}

pub fn friendly(e: &IdeviceError) -> String {
    match e {
        IdeviceError::PasswordProtected => "Unlock your iPhone, then try again.".into(),
        IdeviceError::UserDeniedPairing => {
            "The iPhone answered \"Don't Trust\". Unplug it, plug it back in, and try again.".into()
        }
        other => other.to_string(),
    }
}

/// Step 2: the pairing file. Reuses the trust this PC already has; otherwise asks the iPhone
/// ("Trust This Computer?") and stores the new record with Apple's service, like iTunes does.
pub async fn pair(hub: Hub, udid: String) {
    hub.with(|s| {
        s.pair_busy = true;
        s.pair_result = None;
    });
    let result = pair_inner(&udid).await;
    hub.with(|s| {
        s.pair_busy = false;
        match result {
            Ok(bytes) => {
                s.pairing = Some((udid, bytes));
                s.app_recheck = true;
                s.pair_result = Some(Outcome::Ok("Paired".into()));
            }
            Err(e) => s.pair_result = Some(Outcome::Err(e)),
        }
    });
}

async fn pair_inner(udid: &str) -> Result<Vec<u8>, String> {
    let provider = provider(udid).await?;

    // Already trusted?
    if let Ok(mut file) = UsbmuxdConnection::default().await.map_err(|_| no_service())?.get_pair_record(udid).await {
        let mut l = LockdownClient::connect(&provider).await.map_err(|e| friendly(&e))?;
        if l.start_session(&file).await.is_ok() {
            file.udid = Some(udid.to_string());
            return file.serialize().map_err(|e| e.to_string());
        }
    }

    let buid = UsbmuxdConnection::default().await.map_err(|_| no_service())?.get_buid().await.map_err(|e| e.to_string())?;
    let mut l = LockdownClient::connect(&provider).await.map_err(|e| friendly(&e))?;
    let host_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let mut file = l.pair(host_id, buid, Some("WanderPort PC")).await.map_err(|e| friendly(&e))?;
    file.udid = Some(udid.to_string());
    let bytes = file.clone().serialize().map_err(|e| e.to_string())?;

    UsbmuxdConnection::default()
        .await
        .map_err(|_| no_service())?
        .save_pair_record(udid, bytes.clone())
        .await
        .map_err(|e| format!("Couldn't store the pairing with Apple's service: {e}"))?;

    let mut l = LockdownClient::connect(&provider).await.map_err(|e| friendly(&e))?;
    l.start_session(&file).await.map_err(|e| format!("The new pairing didn't work: {}", friendly(&e)))?;
    Ok(bytes)
}

/// The installed WanderPort's bundle ID (com.local.wanderport.TEAMID), if any.
pub async fn find_wanderport(provider: &UsbmuxdProvider) -> Result<Option<String>, String> {
    let mut ip = InstallationProxyClient::connect(provider).await.map_err(|e| friendly(&e))?;
    let apps = ip.get_apps(Some("User"), None).await.map_err(|e| friendly(&e))?;
    Ok(apps.into_iter().map(|(id, _)| id).find(|id| id.starts_with("com.local.wanderport")))
}

/// The installed WanderPort's version and build, if it is installed.
pub async fn installed_app(provider: &UsbmuxdProvider) -> Result<Option<AppInfo>, String> {
    let mut ip = InstallationProxyClient::connect(provider).await.map_err(|e| friendly(&e))?;
    let apps = ip.get_apps(Some("User"), None).await.map_err(|e| friendly(&e))?;
    Ok(apps.into_iter().find(|(id, _)| id.starts_with("com.local.wanderport")).map(|(_, info)| {
        let text = |key: &str| -> String {
            info.as_dictionary()
                .and_then(|d| d.get(key))
                .and_then(|v| v.as_string())
                .unwrap_or_default()
                .to_string()
        };
        AppInfo { version: text("CFBundleShortVersionString"), build: text("CFBundleVersion").trim().parse().ok() }
    }))
}

/// Writes files into WanderPort's Documents folder; the app picks them up when it opens.
pub async fn send_to_app(udid: &str, files: &[(&str, Vec<u8>)]) -> Result<(), String> {
    let provider = provider(udid).await?;
    let bundle = find_wanderport(&provider)
        .await?
        .ok_or("WanderPort isn't installed on this iPhone yet.")?;
    let ha = HouseArrestClient::connect(&provider).await.map_err(|e| friendly(&e))?;
    let mut afc = ha.vend_documents(bundle).await.map_err(|e| friendly(&e))?;
    for (name, bytes) in files {
        let mut f = afc
            .open(format!("/Documents/{name}"), AfcFopenMode::Wr)
            .await
            .map_err(|e| friendly(&e))?;
        f.write_entire(bytes).await.map_err(|e| friendly(&e))?;
        f.close().await.map_err(|e| friendly(&e))?;
    }
    Ok(())
}

/// The Apple ID hand-off file WanderPort reads once and moves into its keychain. With it goes the
/// anisette identity this PC signed in with: Apple verified it with a code, so the app's own
/// sign-ins (renewing its signing) need none.
pub fn account_file(apple_id: &str, password: &str, anisette: Option<Vec<u8>>) -> Vec<u8> {
    let mut d = plist::Dictionary::new();
    d.insert("appleID".into(), apple_id.into());
    d.insert("password".into(), password.into());
    if let Some(state) = anisette {
        d.insert("anisetteState".into(), plist::Value::Data(state));
    }
    let mut out = Vec::new();
    let _ = plist::to_writer_xml(&mut out, &plist::Value::Dictionary(d));
    out
}
