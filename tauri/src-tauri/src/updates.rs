//! App updates from 360-geo/hopp's GitHub releases, on the channel picked in
//! Settings. Stable follows the latest full release. Beta follows the
//! `beta-channel` release, which the "Update channels" workflow keeps pointed
//! at the newest release, pre-releases included.

use crate::app_state::UpdateChannel;
use tauri::async_runtime::Mutex;
use tauri::Url;
use tauri_plugin_updater::{Update, UpdaterExt};

const STABLE_FEED: &str = "https://github.com/360-geo/hopp/releases/latest/download/latest.json";
const BETA_FEED: &str =
    "https://github.com/360-geo/hopp/releases/download/beta-channel/latest.json";

pub fn feed(channel: UpdateChannel) -> &'static str {
    match channel {
        UpdateChannel::Stable => STABLE_FEED,
        UpdateChannel::Beta => BETA_FEED,
    }
}

/// The newer version found by the last check, and its download once done.
#[derive(Default)]
pub struct PendingUpdate(Mutex<Option<Pending>>);

struct Pending {
    update: Update,
    bytes: Option<Vec<u8>>,
}

/// Looks for a newer version on `channel`. Returns its version, and keeps it
/// for `download`; a download of the same version is kept too.
pub async fn check(
    app: &tauri::AppHandle,
    pending: &PendingUpdate,
    channel: UpdateChannel,
) -> Result<Option<String>, String> {
    let url = Url::parse(feed(channel)).map_err(|e| e.to_string())?;
    let update = app
        .updater_builder()
        .endpoints(vec![url])
        .and_then(|builder| builder.build())
        .map_err(|e| e.to_string())?
        .check()
        .await
        .map_err(|e| e.to_string())?;

    let mut pending = pending.0.lock().await;
    let Some(update) = update else {
        *pending = None;
        return Ok(None);
    };
    let version = update.version.clone();
    if pending
        .as_ref()
        .is_none_or(|current| current.update.version != version)
    {
        log::info!("Update available on the {channel:?} channel: {version}");
        *pending = Some(Pending {
            update,
            bytes: None,
        });
    }
    Ok(Some(version))
}

/// Downloads the version found by the last check, unless that's done.
/// Returns the version ready to install.
pub async fn download(pending: &PendingUpdate) -> Result<Option<String>, String> {
    let update = {
        let pending = pending.0.lock().await;
        match pending.as_ref() {
            None => return Ok(None),
            Some(current) if current.bytes.is_some() => {
                return Ok(Some(current.update.version.clone()))
            }
            Some(current) => current.update.clone(),
        }
    };

    let bytes = update
        .download(|_, _| {}, || {})
        .await
        .map_err(|e| e.to_string())?;
    log::info!("Downloaded update {}", update.version);

    let mut pending = pending.0.lock().await;
    match pending.as_mut() {
        // A check in the meantime may have found a newer version.
        Some(current) if current.update.version == update.version => {
            current.bytes = Some(bytes);
            Ok(Some(update.version))
        }
        _ => Ok(None),
    }
}

/// Installs the downloaded version. The caller relaunches the app.
pub async fn install(pending: &PendingUpdate) -> Result<bool, String> {
    let mut pending = pending.0.lock().await;
    let Some(Pending {
        update,
        bytes: Some(bytes),
    }) = pending.take()
    else {
        return Ok(false);
    };
    update.install(bytes).map_err(|e| e.to_string())?;
    log::info!("Installed update {}", update.version);
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn channels_read_their_own_feed() {
        assert!(feed(UpdateChannel::Stable).contains("/releases/latest/download/"));
        assert!(feed(UpdateChannel::Beta).contains("/releases/download/beta-channel/"));
        assert!(Url::parse(feed(UpdateChannel::Stable)).is_ok());
        assert!(Url::parse(feed(UpdateChannel::Beta)).is_ok());
    }
}
