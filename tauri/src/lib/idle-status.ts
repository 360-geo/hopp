import { useEffect } from "react";
import { isTauri } from "@tauri-apps/api/core";
import { typedInvoke } from "@/core_payloads";
import { socketService } from "@/services/socket";

/** Without mouse or keyboard input for this long, teammates see you as idle. */
const IDLE_AFTER_S = 5 * 60;
const CHECK_EVERY_MS = 15_000;

/**
 * Tells teammates when you're probably away from your computer: online and
 * callable, but idle. Hopp reads the time since the last input from macOS.
 */
export function useIdleStatus() {
  useEffect(() => {
    if (!isTauri()) return;
    const check = async () => {
      try {
        const seconds = await typedInvoke("seconds_since_input");
        socketService.setIdle(seconds >= IDLE_AFTER_S);
      } catch (error) {
        console.error("Failed to read the time since the last input", error);
      }
    };
    void check();
    const interval = setInterval(() => void check(), CHECK_EVERY_MS);
    return () => clearInterval(interval);
  }, []);
}
