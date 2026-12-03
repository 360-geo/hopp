import { relaunch } from "@tauri-apps/plugin-process";
import { typedInvoke } from "@/core_payloads";

/** The version downloaded and ready to install, if any. */
let downloadedVersion: string | null = null;

/** The newer version on the update channel picked in Settings, or null. */
export async function checkForUpdates() {
  const version = await typedInvoke("check_for_update");
  if (version !== downloadedVersion) downloadedVersion = null;
  if (version) console.debug(`found update ${version}`);
  return version;
}

export function hasPendingUpdate() {
  return downloadedVersion !== null;
}

/** Downloads what the last check found. */
export async function downloadUpdateInBackground() {
  downloadedVersion = await typedInvoke("download_update");
  if (downloadedVersion) console.debug(`downloaded update ${downloadedVersion} in background`);
  return downloadedVersion;
}

export async function installAndRelaunch() {
  if (!downloadedVersion) return false;
  if (!(await typedInvoke("install_update"))) return false;
  downloadedVersion = null;
  console.debug("update installed");
  await relaunch();
  return true;
}

export async function downloadAndRelaunch() {
  if (!(await checkForUpdates())) return;
  await downloadUpdateInBackground();
  await installAndRelaunch();
}
