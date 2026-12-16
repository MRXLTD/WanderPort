//! WanderPort signing refresh.
//!
//! A free Apple ID signs apps with a development certificate that lasts a year, but the
//! provisioning profile that lets the app run on the phone lasts only 7 days. Refreshing means
//! signing in, downloading a fresh team provisioning profile for WanderPort's app ID and
//! installing it on the phone (done in Swift through misagent). Nothing is re-signed or reinstalled.

use std::ffi::{c_char, c_void, CStr, CString};
use std::path::PathBuf;
use std::sync::Once;
use std::time::{SystemTime, UNIX_EPOCH};

// Re-export the idevice C API so it is part of this one static library.
pub use idevice_ffi;

use isideload::anisette::remote_v3::RemoteV3AnisetteProvider;
use isideload::auth::apple_account::{AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse};
use isideload::dev::app_groups::AppGroupsApi;
use isideload::dev::app_ids::AppIdsApi;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::TeamsApi;
use isideload::util::fs_storage::FsStorage;

/// Asks the user for a 2-factor code. Write the code (NUL-terminated) into `buf` and return true,
/// or return false to cancel. Called on a background thread; it may block until the user answers.
pub type WpCodeCallback = extern "C" fn(
    ctx: *mut c_void,
    sms: bool,
    last_error: *const c_char,
    buf: *mut c_char,
    buf_len: usize,
) -> bool;

#[derive(Clone, Copy)]
struct Asker {
    cb: WpCodeCallback,
    ctx: usize,
}

impl Asker {
    fn ask(self, sms: bool, last_error: Option<String>) -> Option<String> {
        let err = last_error.and_then(|e| CString::new(e).ok());
        let mut buf = vec![0 as c_char; 64];
        let ok = (self.cb)(
            self.ctx as *mut c_void,
            sms,
            err.as_ref().map_or(std::ptr::null(), |e| e.as_ptr()),
            buf.as_mut_ptr(),
            buf.len(),
        );
        if !ok {
            return None;
        }
        let code = unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().trim().to_string();
        if code.is_empty() { None } else { Some(code) }
    }
}

static INIT: Once = Once::new();

fn init() {
    INIT.call_once(|| {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let _ = isideload::init();
    });
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("missing argument".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

struct Fetched {
    profile: Vec<u8>,
    expires: f64,
    team_id: String,
}

async fn fetch(
    apple_id: String,
    password: String,
    bundle_id: String,
    app_name: String,
    storage: PathBuf,
    asker: Asker,
) -> Result<Fetched, String> {
    // The anisette identity (a "Mac" Apple recognises) is kept in `storage`, so after the first
    // 2-factor code Apple treats later sign-ins as coming from a known device.
    let anisette = RemoteV3AnisetteProvider::default_provider()
        .map_err(|e| format!("Anisette setup failed: {e}"))?
        .set_storage(Box::new(FsStorage::new(storage.join("anisette"))));

    let two_factor = move |p: TwoFactorCallbackParams| async move {
        let sms = p.sms;
        let last = p.last_error.clone();
        let code = tokio::task::spawn_blocking(move || asker.ask(sms, last))
            .await
            .ok()
            .flatten();
        Ok::<_, rootcause::Report>(match code {
            Some(c) => TwoFactorCallbackResponse::SubmitCode(c),
            None => TwoFactorCallbackResponse::Abort,
        })
    };

    let mut account = AppleAccount::builder(&apple_id)
        .anisette_provider(anisette)
        .login(&password, two_factor)
        .await
        .map_err(|e| format!("Apple ID sign-in failed: {e}"))?;

    let mut dev = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| format!("Developer services sign-in failed: {e}"))?;

    let teams = dev.list_teams().await.map_err(|e| format!("Listing teams failed: {e}"))?;
    let team = teams
        .iter()
        .find(|t| bundle_id.ends_with(&format!(".{}", t.team_id)))
        .or_else(|| teams.first())
        .cloned()
        .ok_or("This Apple ID has no developer team")?;

    let ids = dev
        .list_app_ids(&team, None)
        .await
        .map_err(|e| format!("Listing app IDs failed: {e}"))?
        .app_ids;

    let app_id = match ids.into_iter().find(|a| a.identifier == bundle_id) {
        Some(a) => a,
        None => {
            // Free accounts' app IDs can lapse. Register it again, with the app group the
            // installed app's signature asks for, so the new profile matches it.
            let mut a = dev
                .add_app_id(&team, &app_name, &bundle_id, None)
                .await
                .map_err(|e| format!("Registering the app ID failed: {e}"))?;
            a.ensure_group_feature(&mut dev, &team)
                .await
                .map_err(|e| format!("Enabling app groups failed: {e}"))?;
            let group = dev
                .ensure_app_group(&team, &app_name, &format!("group.{bundle_id}"), None)
                .await
                .map_err(|e| format!("Creating the app group failed: {e}"))?;
            dev.assign_app_group(&team, &group, &a, None)
                .await
                .map_err(|e| format!("Assigning the app group failed: {e}"))?;
            a
        }
    };

    let profile = dev
        .download_team_provisioning_profile(&team, &app_id, None)
        .await
        .map_err(|e| format!("Downloading the profile failed: {e}"))?;

    let expires = SystemTime::from(profile.date_expire)
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    let bytes: &[u8] = profile.encoded_profile.as_ref();
    Ok(Fetched { profile: bytes.to_vec(), expires, team_id: team.team_id })
}

fn set_error(out: *mut *mut c_char, msg: String) {
    if !out.is_null() {
        let c = CString::new(msg.replace('\0', " ")).unwrap_or_default();
        unsafe { *out = c.into_raw() };
    }
}

/// Signs in and downloads a fresh provisioning profile for `bundle_id`.
/// Blocking; call it off the main thread. Returns 0 on success.
/// On success `*out_profile`/`*out_len` hold the profile (free with `wp_free_bytes`) and
/// `*out_expires` its expiry (Unix seconds). On failure `*out_error` holds a message
/// (free with `wp_free_string`).
#[no_mangle]
pub unsafe extern "C" fn wp_fetch_profile(
    apple_id: *const c_char,
    password: *const c_char,
    bundle_id: *const c_char,
    app_name: *const c_char,
    storage_dir: *const c_char,
    code_cb: WpCodeCallback,
    ctx: *mut c_void,
    out_profile: *mut *mut u8,
    out_len: *mut usize,
    out_expires: *mut f64,
    out_error: *mut *mut c_char,
) -> i32 {
    init();
    let args = (|| -> Result<_, String> {
        Ok((cstr(apple_id)?, cstr(password)?, cstr(bundle_id)?, cstr(app_name)?, cstr(storage_dir)?))
    })();
    let (id, pw, bundle, name, dir) = match args {
        Ok(a) => a,
        Err(e) => { set_error(out_error, e); return 1; }
    };
    let rt = match tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() {
        Ok(rt) => rt,
        Err(e) => { set_error(out_error, format!("Runtime failed: {e}")); return 1; }
    };
    let asker = Asker { cb: code_cb, ctx: ctx as usize };
    match rt.block_on(fetch(id, pw, bundle, name, PathBuf::from(dir), asker)) {
        Ok(f) => {
            let _ = f.team_id;
            let mut boxed = f.profile.into_boxed_slice();
            *out_len = boxed.len();
            *out_profile = boxed.as_mut_ptr();
            std::mem::forget(boxed);
            *out_expires = f.expires;
            0
        }
        Err(e) => { set_error(out_error, e); 1 }
    }
}

#[no_mangle]
pub unsafe extern "C" fn wp_free_bytes(p: *mut u8, len: usize) {
    if !p.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(p, len)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn wp_free_string(p: *mut c_char) {
    if !p.is_null() {
        drop(CString::from_raw(p));
    }
}
