import { create } from "zustand";
import { immer } from "zustand/middleware/immer";
import { invoke } from "@tauri-apps/api/core";
import { components } from "@/openapi";
import { isEqual } from "lodash";
import { emit, listen } from "@tauri-apps/api/event";
import { TCallTokensMessage } from "@/payloads";
import { getCurrentWindow } from "@tauri-apps/api/window";
import type { CoreParticipantState, CoreRoleEvent } from "@/core_payloads";
import { sounds } from "@/constants/sounds";

const windowName = getCurrentWindow().label;

export const SidebarTabs = ["user-list", "invite", "debug", "login", "report-issue", "rooms", "call"] as const;
export type Tab = (typeof SidebarTabs)[number];

/** Someone called and you didn't answer: the call timed out, they hung up, or you were busy. */
export type MissedCall = { callerId: string; at: number };

const MISSED_CALLS_KEY = "hopp.missedCalls";

/** Missed calls survive a restart (auto-update restarts Hopp while you're away). */
function loadMissedCalls(): MissedCall[] {
  try {
    const saved = JSON.parse(localStorage.getItem(MISSED_CALLS_KEY) ?? "[]");
    return Array.isArray(saved) ? saved : [];
  } catch {
    return [];
  }
}

function saveMissedCalls(missedCalls: MissedCall[]) {
  try {
    localStorage.setItem(MISSED_CALLS_KEY, JSON.stringify(missedCalls));
  } catch {
    // Only a convenience; they're still shown until Hopp quits.
  }
}

/** The tray icon's dot: green in a call, red with missed calls waiting. */
export function trayDot(state: Pick<State, "callTokens" | "missedCalls">): "call" | "missed" | null {
  if (state.callTokens !== null) return "call";
  return state.missedCalls.length > 0 ? "missed" : null;
}

export enum ParticipantRole {
  SHARER = "sharer",
  CONTROLLER = "controller",
  NONE = "none",
}

export type CallState = {
  timeStarted: Date;
  hasAudioEnabled: boolean;
  hasCameraEnabled: boolean;
  role: ParticipantRole;
  isRemoteControlEnabled: boolean;
  isRoomCall?: boolean;
  room?: components["schemas"]["Room"];
  isReconnecting?: boolean;
  isInitialisingCall?: boolean;
  /**
   * In a 1:1 call, the other person's user id until their connection is up.
   * The call counts as started only then: one sound, and the menu bar window closes.
   */
  connectingTo?: string;
  participants: CoreParticipantState[];
  micLevel: number;
} & TCallTokensMessage["payload"];

type State = {
  authToken: string | null;
  needsUpdate: boolean;
  updateInProgress: boolean;
  tab: Tab;
  socketConnected: boolean;
  /** Why the server can't be reached, while it can't; null when connected or offline on purpose (asleep). */
  socketProblem: string | null;
  user: components["schemas"]["PrivateUser"] | null;
  teammates: components["schemas"]["BaseUser"][] | null;
  // The targeted user id (callee)
  calling: string | null;
  // Caller id while incoming call banner is visible
  incomingCallCallerId: string | null;
  // The targeted invitee id (inviter side)
  inviting: string | null;
  // Inviter id while incoming invite banner is visible
  incomingInviteInviterId: string | null;
  // Call tokens for LiveKit
  callTokens: CallState | null;
  customServerUrl: string | null;
  livekitUrl: string | null;
  callsPresence: { [userId: string]: components["schemas"]["CallPresence"] } | null;
  missedCalls: MissedCall[];
};

type Actions = {
  setAuthToken: (token: string | null) => void;
  setNeedsUpdate: (needsUpdate: boolean) => void;
  setUpdateInProgress: (inProgress: boolean) => void;
  setTab: (tab: Tab) => void;
  setSocketConnected: (connected: boolean) => void;
  setSocketProblem: (problem: string | null) => void;
  setUser: (user: components["schemas"]["PrivateUser"] | null) => void;
  setTeammates: (teammates: components["schemas"]["BaseUser"][] | null) => void;
  getStoredToken: () => Promise<string | null>;
  reset: () => void;
  setCalling: (calling: string | null) => void;
  setIncomingCallCallerId: (callerId: string | null) => void;
  setInviting: (inviting: string | null) => void;
  setIncomingInviteInviterId: (inviterId: string | null) => void;
  setCallTokens: (tokens: CallState | null) => void;
  // TODO(@konsalex): Rename `xxCallToken` as its not
  // representative anymore or the actual state it holds.
  updateCallTokens: (tokens: Partial<CallState>) => void;
  setCustomServerUrl: (url: string | null) => void;
  setLivekitUrl: (url: string | null) => void;
  setCallsPresence: (presence: { [userId: string]: components["schemas"]["CallPresence"] } | null) => void;
  addMissedCall: (callerId: string) => void;
  /** Clears one caller's missed calls, or all of them. */
  clearMissedCalls: (callerId?: string) => void;
};

const initialState: State = {
  authToken: null,
  needsUpdate: false,
  updateInProgress: false,
  tab: "login",
  socketConnected: false,
  socketProblem: null,
  user: null,
  teammates: null,
  calling: null,
  incomingCallCallerId: null,
  inviting: null,
  incomingInviteInviterId: null,
  callTokens: null,
  customServerUrl: null,
  livekitUrl: null,
  callsPresence: null,
  missedCalls: loadMissedCalls(),
};

/**
 * NOTE TO FUTURE SELF:
 *
 * The values in the state, even if they are "Date",
 * as they are serialized as strings in the store for persistence
 * and sending across windows, they are not saved as native JS objects.
 */
const useStore = create<State & Actions>()(
  immer((set) => ({
    // State
    ...initialState,
    // Actions
    setAuthToken: (token) =>
      set((state) => {
        state.authToken = token;
      }),
    setUser: (user) =>
      set((state) => {
        state.user = user;
      }),
    setTeammates: (teammates) =>
      set((state) => {
        state.teammates = teammates;
      }),
    setNeedsUpdate: (needsUpdate) =>
      set((state) => {
        state.needsUpdate = needsUpdate;
      }),
    setUpdateInProgress: (inProgress) =>
      set((state) => {
        state.updateInProgress = inProgress;
      }),
    setCalling: (calling) =>
      set((state) => {
        state.calling = calling;
        // Calling someone back answers their missed calls.
        if (calling) state.missedCalls = state.missedCalls.filter((missed) => missed.callerId !== calling);
      }),
    setIncomingCallCallerId: (callerId) =>
      set((state) => {
        state.incomingCallCallerId = callerId;
      }),
    setInviting: (inviting) =>
      set((state) => {
        state.inviting = inviting;
      }),
    setIncomingInviteInviterId: (inviterId) =>
      set((state) => {
        state.incomingInviteInviterId = inviterId;
      }),
    setCallTokens: (tokens) =>
      set((state) => {
        state.callTokens = tokens ? { ...tokens, micLevel: tokens.micLevel ?? 0 } : null;
      }),
    updateCallTokens: (tokens) =>
      set((state) => {
        if (!state.callTokens) return;
        state.callTokens = { ...state.callTokens, ...tokens };
      }),
    getStoredToken: async () => {
      return await invoke<string | null>("get_stored_token");
    },
    setCustomServerUrl: (url) =>
      set((state) => {
        state.customServerUrl = url;
      }),
    setLivekitUrl: (url) =>
      set((state) => {
        state.livekitUrl = url;
      }),
    setCallsPresence: (presence) =>
      set((state) => {
        state.callsPresence = presence;
      }),
    addMissedCall: (callerId) =>
      set((state) => {
        state.missedCalls.push({ callerId, at: Date.now() });
      }),
    clearMissedCalls: (callerId) =>
      set((state) => {
        state.missedCalls = callerId ? state.missedCalls.filter((missed) => missed.callerId !== callerId) : [];
      }),
    setTab: (tab) =>
      set((state) => {
        state.tab = tab;
      }),
    setSocketConnected: (connected) =>
      set((state) => {
        state.socketConnected = connected;
      }),
    setSocketProblem: (problem) =>
      set((state) => {
        state.socketProblem = problem;
      }),
    reset: () =>
      set((state) => {
        // First clear the auth token to prevent re-fetching
        // Then reset all other state properties, but preserve customServerUrl
        const preservedCustomServerUrl = state.customServerUrl;
        Object.assign(state, {
          ...initialState,
          customServerUrl: preservedCustomServerUrl,
          missedCalls: [],
        });
      }),
  })),
);

/**
 * Below the logic is for the state sync between windows
 * This is a workaround for the fact that zustand is a singleton
 * and we need to sync the state between windows.
 *
 * This can take us so far, it does not incorporate for weird edge cases
 * and clients that may need to be updated at the same time.
 */
let isProcessingUpdate = false;

// Subscribe to all state changes and broadcast them
useStore.subscribe((state, prevState) => {
  // Don't emit if we're currently processing an update from another window
  if (isProcessingUpdate) return;
  if (windowName === "main" && !isEqual(state, prevState)) {
    emit("store-update", state);
  }

  // Update the tray dot, missed calls and sleep prevention (only from main window to avoid duplicates)
  if (windowName === "main") {
    const wasInCall = prevState.callTokens !== null;
    const isInCall = state.callTokens !== null;

    if (trayDot(state) !== trayDot(prevState)) {
      invoke("set_tray_dot", { dot: trayDot(state) }).catch((e) => {
        console.error("Failed to set the tray dot:", e);
      });
    }
    if (state.missedCalls !== prevState.missedCalls) {
      saveMissedCalls(state.missedCalls);
    }

    if (!wasInCall && isInCall) {
      invoke("toggle_call_sleep_prevention", { enabled: true }).catch((e) => {
        console.error("Failed to enable sleep prevention:", e);
      });
    } else if (wasInCall && !isInCall) {
      invoke("toggle_call_sleep_prevention", { enabled: false }).catch((e) => {
        console.error("Failed to disable sleep prevention:", e);
      });
    }
  }
});

// Set up listener for store updates from other windows
listen("store-update", (event) => {
  // Main is the source of truth; ignore cross-window writes into main.
  if (windowName === "main") return;

  const newState = event.payload as State;
  // Only update if the state is different
  if (!isEqual(useStore.getState(), newState)) {
    isProcessingUpdate = true;
    useStore.setState(newState);
    isProcessingUpdate = false;
  } else {
    console.debug("Store did not update, state is the same");
  }
});

// Request current state from other windows when initializing
let hasReceivedInitialState = false;
listen("get-store-response", async (event) => {
  // Main does not hydrate from peers.
  if (windowName === "main") return;

  // The below replicates the race-condition issue
  // alongside swapping `get-store` emit/listen order
  // await new Promise((resolve) => setTimeout(resolve, 200));
  // console.log(`Received state from ${event.payload.window}`);
  const newState = (event.payload as any).state as State;
  if (!hasReceivedInitialState) {
    hasReceivedInitialState = true;
    useStore.setState(newState);
  }
});

// Request initial state from other windows
emit("get-store");

// Listen for state requests from new windows
listen("get-store", () => {
  // Only main responds with canonical state.
  if (windowName !== "main") return;

  emit("get-store-response", {
    state: useStore.getState(),
    window: windowName,
  });
});

/** User ids of the remote participants. Identities look like `room:<room>:<userId>:audio`. */
export function remoteUserIds(participants: CoreParticipantState[]): Set<string> {
  return new Set(
    participants
      .filter((p) => !p.identity.includes("local"))
      .map((p) => {
        const parts = p.identity.split(":");
        return parts.length >= 4 ? (parts[2] ?? p.identity) : p.identity;
      }),
  );
}

// Listen for full participant snapshot from core and replace the participants array.
// Also derive local audio/camera state so the UI stays in sync when toggled from core
// (e.g. camera window mute button).
listen<CoreParticipantState[]>("core_participants_snapshot", (event) => {
  // Core snapshots should be processed by main window only.
  // Non-main windows can race and rebroadcast stale callTokens via store sync.
  if (windowName !== "main") return;

  const { callTokens, user } = useStore.getState();
  if (!callTokens) return;

  const updates: Partial<CallState> = { participants: event.payload, isInitialisingCall: false };

  const before = remoteUserIds(callTokens.participants);
  const after = remoteUserIds(event.payload);
  const someoneJoined = [...after].some((id) => !before.has(id));
  const someoneLeft = [...before].some((id) => !after.has(id));
  if (callTokens.connectingTo && after.has(callTokens.connectingTo)) {
    updates.connectingTo = undefined;
    updates.timeStarted = new Date();
    sounds.callAccepted.play();
    invoke("hide_main_window");
  } else if (someoneJoined && callTokens.participants.length > 0) {
    // Not on the first snapshot, which lists whoever was already in the room.
    sounds.callAccepted.play();
  } else if (someoneLeft) {
    sounds.participantLeft.play();
  }

  if (user) {
    const localParticipant = event.payload.find((p) => p.identity.includes("local"));
    if (localParticipant) {
      updates.hasCameraEnabled = localParticipant.has_camera;
      updates.hasAudioEnabled = !localParticipant.muted;

      if (localParticipant.is_screensharing) {
        updates.role = ParticipantRole.SHARER;
      } else {
        const someoneElseSharing = event.payload.some((p) => p.is_screensharing && !p.identity.includes(user.id));
        updates.role = someoneElseSharing ? ParticipantRole.CONTROLLER : ParticipantRole.NONE;
      }

      invoke("set_is_camera_on", { value: !!localParticipant.has_camera });
      invoke("set_is_screensharing", { value: !!localParticipant.is_screensharing });
    }
  }

  useStore.getState().updateCallTokens(updates);
});

listen<number>("core_mic_audio_level", (event) => {
  // Keep mic level updates single-writer to avoid cross-window state races
  // (aux windows can rebroadcast stale callTokens role via store-sync).
  if (windowName !== "main") return;

  const { callTokens } = useStore.getState();
  if (!callTokens) return;
  if (callTokens.micLevel === event.payload) return;

  useStore.getState().updateCallTokens({ micLevel: event.payload });
});

// Listen for core role change events
listen<CoreRoleEvent>("core_role_change", (event) => {
  // Keep role derivation single-writer in main window.
  if (windowName !== "main") return;

  const { callTokens } = useStore.getState();
  if (!callTokens) return;

  const roleMap: Record<string, ParticipantRole> = {
    Sharer: ParticipantRole.SHARER,
    Controller: ParticipantRole.CONTROLLER,
    None: ParticipantRole.NONE,
  };

  const newRole = roleMap[event.payload.role] ?? ParticipantRole.NONE;
  useStore.getState().updateCallTokens({ role: newRole });
});

export default useStore;
