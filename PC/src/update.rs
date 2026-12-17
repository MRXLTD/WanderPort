//! Update checks when WanderPort PC opens: is there a newer WanderPort PC (it can replace itself
//! and restart), and what is the newest WanderPort for the iPhone (the window compares it with the
//! one installed, once the iPhone is connected).

use std::{path::PathBuf, time::Duration};

use crate::{Hub, REPO, install::http};

/// This program's build number, set by CI (WP_BUILD). Local builds have none and skip the check.
pub fn pc_build() -> Option<u32> {
    option_env!("WP_BUILD").and_then(|b| b.trim().parse().ok())
}

/// "WanderPort 1.1 (build 46)" → 46.
pub fn build_number(title: &str) -> Option<u32> {
    let after = title.split("(build ").nth(1)?;
    let digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

/// The title of a release on GitHub ("latest" is the iPhone app, "pc" is WanderPort PC).
pub async fn release_title(tag: &str) -> Result<String, String> {
    let url = format!("https://api.github.com/repos/{REPO}/releases/tags/{tag}");
    let text = http().get(url).send().await.map_err(|e| e.to_string())?.text().await.map_err(|e| e.to_string())?;
    let v: serde_json::Value = serde_json::from_str(&text).map_err(|e| e.to_string())?;
    v["name"].as_str().map(str::to_string).ok_or_else(|| "no release".into())
}

/// Runs once at start.
pub async fn check(hub: Hub) {
    if let Ok(title) = release_title("latest").await {
        hub.with(|s| s.latest = Some(title));
    }
    if let Some(mine) = pc_build() {
        let newest = release_title("pc").await.ok().and_then(|t| build_number(&t));
        if let Some(n) = newest.filter(|&n| n > mine) {
            hub.with(|s| s.pc_update = Some(n));
        }
    }
    hub.with(|s| s.checked = true);
}

/// Downloads the new WanderPortPC.exe, puts it in place of this one and starts it.
pub async fn update_pc(hub: Hub) {
    hub.with(|s| {
        s.pc_updating = true;
        s.pc_update_error = None;
    });
    match replace_self().await {
        Ok(exe) => match std::process::Command::new(&exe).spawn() {
            Ok(_) => std::process::exit(0),
            Err(e) => hub.with(|s| {
                s.pc_updating = false;
                s.pc_update_error = Some(format!("Updated. Open WanderPort PC again to use the new version ({e})."));
            }),
        },
        Err(e) => hub.with(|s| {
            s.pc_updating = false;
            s.pc_update_error = Some(e);
        }),
    }
}

/// Windows can't overwrite a program that is running, but it can rename it: the running file
/// becomes WanderPortPC.old.exe (removed on the next start) and the new one takes its name.
async fn replace_self() -> Result<PathBuf, String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let dir = exe.parent().ok_or("WanderPort PC's folder wasn't found.")?.to_path_buf();
    let url = format!("https://github.com/{REPO}/releases/download/pc/WanderPortPC.exe");
    let bytes = http()
        .get(url)
        .send()
        .await
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("Downloading the update failed: {e}"))?
        .bytes()
        .await
        .map_err(|e| format!("Downloading the update failed: {e}"))?;
    if bytes.len() < 1_000_000 || !bytes.starts_with(b"MZ") {
        return Err("The download isn't a Windows program. Try again later.".into());
    }
    let new = dir.join("WanderPortPC.update.exe");
    let old = dir.join("WanderPortPC.old.exe");
    std::fs::write(&new, &bytes).map_err(|e| format!("Couldn't save the update: {e}"))?;
    let _ = std::fs::remove_file(&old);
    std::fs::rename(&exe, &old).map_err(|e| format!("Couldn't replace WanderPort PC: {e}"))?;
    if let Err(e) = std::fs::rename(&new, &exe) {
        let _ = std::fs::rename(&old, &exe);
        return Err(format!("Couldn't replace WanderPort PC: {e}"));
    }
    Ok(exe)
}

/// Removes the previous version an update left behind (once it has finished closing).
pub async fn clean_up() {
    let Ok(exe) = std::env::current_exe() else { return };
    let Some(dir) = exe.parent() else { return };
    let old = dir.join("WanderPortPC.old.exe");
    for _ in 0..15 {
        if !old.exists() || std::fs::remove_file(&old).is_ok() {
            return;
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}
