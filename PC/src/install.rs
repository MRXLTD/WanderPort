//! Step 3: sign in to Apple (with the verification code, if Apple asks for one).
//! Step 4: download the newest WanderPort from GitHub, sign it with the Apple ID, install it,
//! then hand the app its pairing file (and the Apple ID with the verified sign-in, if wanted).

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

pub fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .user_agent("WanderPortPC")
        .build()
        .expect("http client")
}

/// The anisette identity this PC signs in with (the "computer" Apple remembers once a
/// verification code was entered), as isideload stores it.
pub fn anisette_state() -> Option<Vec<u8>> {
    std::fs::read(data_dir().join("anisette").join("ani_state")).ok()
}

/// Signs in to Apple, asking for the verification code in the window when Apple wants one.
/// The identity is kept in the data folder, so after one code, later sign-ins with it (here, or
/// in WanderPort on the iPhone once it has a copy) need none.
async fn login(hub: &Hub, apple_id: &str, password: &str) -> Result<AppleAccount, String> {
    let anisette = RemoteV3AnisetteProvider::default_provider()
        .map_err(|e| format!("Couldn't reach the sign-in helper: {e}"))?
        .set_storage(Box::new(FsStorage::new(data_dir().join("anisette"))));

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

    AppleAccount::builder(apple_id)
        .anisette_provider(anisette)
        .login(password, two_factor)
        .await
        .map_err(|e| format!("Apple ID sign-in failed: {e}"))
}

/// Step 3: signs in as soon as the Apple ID is entered, so the verification code is asked for
/// here rather than in the middle of installing, or later in the app.
pub async fn sign_in(hub: Hub, apple_id: String, password: String) {
    hub.with(|s| {
        s.signin_busy = true;
        s.signin_result = None;
        s.signed_in = None;
        s.stage = "Signing in to Apple…".into();
    });
    let result = async {
        let mut account = login(&hub, &apple_id, &password).await?;
        let _dev = DeveloperSession::from_account(&mut account)
            .await
            .map_err(|e| format!("Apple developer sign-in failed: {e}"))?;
        Ok::<(), String>(())
    }
    .await;
    hub.with(|s| {
        s.signin_busy = false;
        s.stage.clear();
        s.code_prompt = None;
        match result {
            Ok(()) => {
                s.signed_in = Some(apple_id.clone());
                s.signin_result = Some(Outcome::Ok("Signed in".into()));
            }
            Err(e) => s.signin_result = Some(Outcome::Err(e)),
        }
    });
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
        s.app_recheck = true;
        s.result = Some(match result {
            Ok(msg) => Outcome::Ok(msg),
            Err(e) => Outcome::Err(e),
        });
    });
}

async fn install(hub: &Hub, udid: &str, apple_id: &str, password: &str, send_account: bool) -> Result<String, String> {
    // 1. Newest build from GitHub.
    stage(hub, "Checking GitHub for the newest WanderPort…", None);
    let title = crate::update::release_title("latest").await.unwrap_or_else(|_| "WanderPort".into());
    hub.with(|s| s.latest = Some(title.clone()));
    let ipa = download(hub, &title).await?;

    // 2. Apple ID. Step 3 signed in with this identity already, so Apple doesn't ask for a code
    // again (if it does, the code box shows up here).
    stage(hub, "Signing in to Apple…", None);
    let store = data_dir();
    let mut account = login(hub, apple_id, password).await?;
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
        files.push((ACCOUNT_NAME, device::account_file(apple_id, password, anisette_state())));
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
    if bytes.len() < 1_000_000 || !bytes.starts_with(b"PK") {
        return Err(format!(
            "The download of {title} from GitHub is incomplete ({} bytes). A new build may be on its way: try again in a few minutes.",
            bytes.len()
        ));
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
                files.push((ACCOUNT_NAME, device::account_file(id, pw, anisette_state())));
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
