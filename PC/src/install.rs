//! Step 4: download the newest WanderPort from GitHub, sign it with the Apple ID, install it,
//! then hand the app its pairing file (and the Apple ID, if wanted).

use std::{path::PathBuf, sync::mpsc};

use isideload::{
    anisette::remote_v3::RemoteV3AnisetteProvider,
    auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::{certificates::DevelopmentCertificate, developer_session::DeveloperSession},
    sideload::{
        SideloaderBuilder, TeamSelection,
        builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior},
    },
    util::{
        callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox},
        fs_storage::FsStorage,
    },
};

use crate::{CertPrompt, CodePrompt, Hub, Outcome, REPO, device};

pub const PAIRING_NAME: &str = "WanderPort.mobiledevicepairing";
pub const ACCOUNT_NAME: &str = "WanderPort.wpaccount";

fn data_dir() -> PathBuf {
    let base = std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
    base.join("WanderPortPC")
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .user_agent("WanderPortPC")
        .build()
        .expect("http client")
}

/// Name of the newest build ("WanderPort 1.1 (build 27)"), shown before installing.
pub async fn check_latest(hub: Hub) {
    if let Ok(title) = latest_title().await {
        hub.with(|s| s.latest = Some(title));
    }
}

async fn latest_title() -> Result<String, String> {
    let url = format!("https://api.github.com/repos/{REPO}/releases/tags/latest");
    let text = http().get(url).send().await.map_err(|e| e.to_string())?.text().await.map_err(|e| e.to_string())?;
    let v: serde_json::Value = serde_json::from_str(&text).map_err(|e| e.to_string())?;
    v["name"].as_str().map(str::to_string).ok_or_else(|| "no release".into())
}

fn stage(hub: &Hub, text: &str, progress: Option<f32>) {
    let text = text.to_string();
    hub.with(|s| {
        s.stage = text;
        s.progress = progress;
    });
}

/// The whole install, start to finish.
pub async fn run(hub: Hub, udid: String, apple_id: String, password: String, send_account: bool) {
    hub.with(|s| {
        s.busy = true;
        s.result = None;
    });
    let result = install(&hub, &udid, &apple_id, &password, send_account).await;
    hub.with(|s| {
        s.busy = false;
        s.stage.clear();
        s.progress = None;
        s.code_prompt = None;
        s.cert_prompt = None;
        s.result = Some(match result {
            Ok(msg) => Outcome::Ok(msg),
            Err(e) => Outcome::Err(e),
        });
    });
}

async fn install(hub: &Hub, udid: &str, apple_id: &str, password: &str, send_account: bool) -> Result<String, String> {
    // 1. Newest build from GitHub.
    stage(hub, "Checking GitHub for the newest WanderPort…", None);
    let title = latest_title().await.unwrap_or_else(|_| "WanderPort".into());
    hub.with(|s| s.latest = Some(title.clone()));
    let ipa = download(hub, &title).await?;

    // 2. Apple ID.
    stage(hub, "Signing in to Apple…", None);
    let store = data_dir();
    let anisette = RemoteV3AnisetteProvider::default_provider()
        .map_err(|e| format!("Couldn't reach the sign-in helper: {e}"))?
        .set_storage(Box::new(FsStorage::new(store.join("anisette"))));

    let h = hub.clone();
    let two_factor = move |p: TwoFactorCallbackParams| {
        let hub = h.clone();
        async move {
            let (tx, rx) = mpsc::channel();
            hub.with(|s| {
                s.stage = "Waiting for the verification code…".into();
                s.code_prompt = Some(CodePrompt { sms: p.sms, error: p.last_error.clone(), code: String::new(), reply: tx });
            });
            let code = tokio::task::spawn_blocking(move || rx.recv().ok().flatten()).await.ok().flatten();
            hub.with(|s| {
                s.code_prompt = None;
                s.stage = "Signing in to Apple…".into();
            });
            Ok::<_, rootcause::Report>(match code {
                Some(c) => TwoFactorCallbackResponse::SubmitCode(c),
                None => TwoFactorCallbackResponse::Abort,
            })
        }
    };

    let mut account = AppleAccount::builder(apple_id)
        .anisette_provider(anisette)
        .login(password, two_factor)
        .await
        .map_err(|e| format!("Apple ID sign-in failed: {e}"))?;
    let dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| format!("Apple developer sign-in failed: {e}"))?;

    // 3. Sign and install.
    let h = hub.clone();
    let max_certs: MaxCertsCallbackBox = Box::new(move |certs: Vec<DevelopmentCertificate>| {
        let hub = h.clone();
        Box::pin(async move { Ok(ask_certs(&hub, certs).await) })
    });
    let mut sideloader = SideloaderBuilder::<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>::new(dev, apple_id.to_string())
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Prompt(max_certs))
        .extensions_behavior(ExtensionsBehaviorSelection::Fixed(ExtensionsBehavior::ReuseMain))
        .storage(Box::new(FsStorage::new(store.join("signing"))))
        .machine_name("WanderPort PC".to_string())
        .build();

    stage(hub, "Signing and installing WanderPort…", Some(0.0));
    let provider = device::provider(udid).await?;
    let h = hub.clone();
    sideloader
        .install_app(
            &provider,
            ipa,
            false,
            Some(move |p: f32| {
                let p = if p > 1.0 { p / 100.0 } else { p };
                h.with(|s| s.progress = Some(p.clamp(0.0, 1.0)));
                std::future::ready(())
            }),
            None,
        )
        .await
        .map_err(|e| format!("Installing failed: {e}"))?;

    // 4. Hand WanderPort what it needs.
    stage(hub, "Setting up WanderPort…", None);
    let mut files: Vec<(&str, Vec<u8>)> = Vec::new();
    if let Some((u, bytes)) = hub.with(|s| s.pairing.clone()) {
        if u == udid {
            files.push((PAIRING_NAME, bytes));
        }
    }
    if send_account {
        files.push((ACCOUNT_NAME, device::account_file(apple_id, password)));
    }
    if !files.is_empty() {
        // The freshly installed app may take a moment to register its container.
        let mut last = String::new();
        for _ in 0..5 {
            match device::send_to_app(udid, &files).await {
                Ok(()) => {
                    last.clear();
                    break;
                }
                Err(e) => last = e,
            }
            tokio::time::sleep(std::time::Duration::from_secs(2)).await;
        }
        if !last.is_empty() {
            return Err(format!("{title} is installed, but setting it up failed: {last}"));
        }
    }
    Ok(format!("{title} is installed. Open it on your iPhone to finish."))
}

async fn download(hub: &Hub, title: &str) -> Result<PathBuf, String> {
    let url = format!("https://github.com/{REPO}/releases/download/latest/WanderPort.ipa");
    let mut resp = http()
        .get(url)
        .send()
        .await
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("Downloading WanderPort failed: {e}"))?;
    let total = resp.content_length().unwrap_or(0) as f32;
    let mut bytes = Vec::new();
    let label = format!("Downloading {title}…");
    while let Some(chunk) = resp.chunk().await.map_err(|e| format!("Downloading WanderPort failed: {e}"))? {
        bytes.extend_from_slice(&chunk);
        if total > 0.0 {
            stage(hub, &label, Some(bytes.len() as f32 / total));
        }
    }
    let dir = std::env::temp_dir().join("WanderPortPC");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let path = dir.join("WanderPort.ipa");
    std::fs::write(&path, bytes).map_err(|e| e.to_string())?;
    Ok(path)
}

/// A free Apple ID has room for 2 signing certificates. When both are taken, ask which to revoke.
async fn ask_certs(hub: &Hub, certs: Vec<DevelopmentCertificate>) -> Option<Vec<String>> {
    let (tx, rx) = mpsc::channel();
    let list = certs
        .iter()
        .map(|c| {
            let who = c.machine_name.clone().unwrap_or_else(|| "Unknown computer".into());
            let name = c.name.clone().unwrap_or_default();
            (c.serial_number.clone().unwrap_or_default(), format!("{who}  ·  {name}"), false)
        })
        .collect();
    hub.with(|s| {
        s.stage = "Your Apple ID has no free signing slot.".into();
        s.cert_prompt = Some(CertPrompt { certs: list, reply: tx });
    });
    let answer = tokio::task::spawn_blocking(move || rx.recv().ok().flatten()).await.ok().flatten();
    hub.with(|s| {
        s.cert_prompt = None;
        s.stage = "Signing and installing WanderPort…".into();
    });
    answer
}

/// "Already installed?": sends the pairing file (and the Apple ID, if given) to the installed app.
pub async fn send_files_only(hub: Hub, udid: String, account: Option<(String, String)>) {
    hub.with(|s| {
        s.busy = true;
        s.result = None;
        s.stage = "Sending to WanderPort…".into();
    });
    let pairing = hub.with(|s| s.pairing.clone());
    let result = match pairing {
        Some((u, bytes)) if u == udid => {
            let mut files: Vec<(&str, Vec<u8>)> = vec![(PAIRING_NAME, bytes)];
            if let Some((id, pw)) = &account {
                files.push((ACCOUNT_NAME, device::account_file(id, pw)));
            }
            device::send_to_app(&udid, &files).await
        }
        _ => Err("Pair the iPhone first.".into()),
    };
    hub.with(|s| {
        s.busy = false;
        s.stage.clear();
        s.result = Some(match result {
            Ok(()) => Outcome::Ok("Sent to WanderPort.".into()),
            Err(e) => Outcome::Err(e),
        });
    });
}
