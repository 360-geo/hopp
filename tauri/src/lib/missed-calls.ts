import { useEffect } from "react";
import { isPermissionGranted, requestPermission, sendNotification } from "@tauri-apps/plugin-notification";
import useStore, { trayDot } from "@/store/store";
import { typedInvoke } from "@/core_payloads";

/**
 * Someone called and you didn't answer: the call rang out, they hung up while
 * it rang, or you were in another call. Shows in the teammate list and as a
 * red dot on the tray icon until you call back or clear it.
 */
export function recordMissedCall(callerId: string) {
  const { addMissedCall, teammates } = useStore.getState();
  addMissedCall(callerId);
  const caller = teammates?.find((teammate) => teammate.id === callerId);
  void notifyMissedCall(caller ? `${caller.first_name} ${caller.last_name}`.trim() : "A teammate");
}

async function notifyMissedCall(callerName: string) {
  try {
    let granted = await isPermissionGranted();
    if (!granted) granted = (await requestPermission()) === "granted";
    if (!granted) return;
    sendNotification({ title: "Missed call", body: `${callerName} tried to call you.` });
  } catch (error) {
    console.error("Failed to send the missed call notification", error);
  }
}

/** Missed calls saved before a restart still get their red dot. */
export function useMissedCallsTrayDot() {
  useEffect(() => {
    const dot = trayDot(useStore.getState());
    if (dot) void typedInvoke("set_tray_dot", { dot }).catch(() => {});
  }, []);
}
