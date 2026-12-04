import useStore from "../store/store";
import { WebSocket } from "partysocket";
import { tauriUtils } from "@/windows/window-utils";
import { Constants } from "@/constants";

const PING_INTERVAL_MS = 10_000;
/**
 * The server answers every ping, so this long without a word means the
 * connection is dead even if the OS hasn't noticed (a server gone away, a
 * network switch). One lost pong is tolerated.
 */
const SILENCE_LIMIT_MS = 25_000;

/** Why the socket closed, for people. The browser hides the details of a failed connect (TLS, refused, 401). */
function describeClose(event: CloseEvent): string {
  if (event.code === 1006) return "can't reach the server";
  return `the server closed the connection (${event.code}${event.reason ? `: ${event.reason}` : ""})`;
}

class SocketService {
  private socket: WebSocket | null = null;
  private pingTimeout: NodeJS.Timeout | null = null;
  private messageHandlers = new Map<string, (data: any) => void>();
  private currentToken: string | null = null;
  /** While the Mac sleeps the socket stays closed, so a dark wake doesn't bring us online. */
  private suspended = false;
  /** Away from the computer; the server forgets it on disconnect, so it's sent on every connect. */
  private idle = false;
  /** When the server last said anything, for noticing a dead connection. */
  private lastHeardAt = 0;

  constructor() {
    useStore.subscribe((state) => {
      const token = state.authToken;
      if (token && token !== this.currentToken) {
        console.log("Token changed, updating socket connection:", token);
        this.currentToken = token;
        this.connect(token);
      } else if (!token && this.currentToken) {
        console.log("Token removed, closing socket connection.");
        this.currentToken = null;
        this.closeConnection();
      }
    });
  }

  async init() {
    const token = await tauriUtils.getStoredToken();
    if (token && token !== this.currentToken) {
      console.log("Initializing socket with stored token:", token);
      this.currentToken = token;
      this.connect(token);
    }
  }

  private connect(token: string) {
    this.closeConnection();
    if (this.suspended) return;

    console.log("Connecting 📶:", token);

    try {
      this.socket = new WebSocket(`${Constants.websocketUrl}?token=${token}`, [], {
        minReconnectionDelay: 200,
        maxReconnectionDelay: 1000,
      });
      this.setupEventListeners();
    } catch (error) {
      console.error("Failed to create WebSocket:", error);
      useStore.getState().setSocketConnected(false);
    }
  }

  private closeConnection() {
    if (this.socket) {
      console.log("Closing existing socket connection.");
      this.socket.close(1000, "Closing connection");
      this.socket = null;
      this.stopHeartbeat();
      useStore.getState().setSocketConnected(false);
      // Closed on purpose (signed out, asleep): not a problem to show.
      useStore.getState().setSocketProblem(null);
    }
  }

  /** The connection is down: calls can't go through until it's back. Keeps the first reason until then. */
  private lost(reason: string) {
    const { setSocketConnected, setSocketProblem, socketProblem } = useStore.getState();
    setSocketConnected(false);
    if (!socketProblem) setSocketProblem(reason);
  }

  private setupEventListeners() {
    const socket = this.socket;
    if (!socket) return;
    // Events of a socket we already replaced or closed say nothing about now.
    const current = () => socket === this.socket;

    socket.addEventListener("open", () => {
      if (!current()) return;
      console.log("Socket connected");
      this.lastHeardAt = Date.now();
      useStore.getState().setSocketConnected(true);
      useStore.getState().setSocketProblem(null);
      this.startHeartbeat();
      if (this.idle) this.sendIdleStatus();
    });

    socket.addEventListener("close", (event: CloseEvent) => {
      if (!current()) return;
      console.log("Socket disconnected:", event.code, event.reason);
      this.stopHeartbeat();
      this.lost(describeClose(event));
    });

    socket.addEventListener("error", (event: Event) => {
      if (!current()) return;
      console.error("Socket connection error:", JSON.stringify(event));
      useStore.getState().setSocketConnected(false);
    });

    socket.addEventListener("message", (event: MessageEvent) => {
      if (!current()) return;
      this.lastHeardAt = Date.now();
      try {
        const parsedData = JSON.parse(event.data);
        this.emit(parsedData);
      } catch (error) {
        console.error("Error parsing message:", error);
      }
    });
  }

  private startHeartbeat() {
    // Clear any existing heartbeat
    this.stopHeartbeat();

    this.pingTimeout = setInterval(() => {
      if (this.socket?.readyState !== WebSocket.OPEN) return;
      if (Date.now() - this.lastHeardAt > SILENCE_LIMIT_MS) {
        console.warn("Socket: no answer from the server, reconnecting");
        this.stopHeartbeat();
        this.lost(`no answer from the server for ${SILENCE_LIMIT_MS / 1000} s`);
        this.socket.reconnect();
        return;
      }
      this.send({
        type: "ping",
        payload: {
          message: "ping",
        },
      });
    }, PING_INTERVAL_MS);
  }

  private stopHeartbeat() {
    if (this.pingTimeout) {
      clearInterval(this.pingTimeout);
      this.pingTimeout = null;
    }
  }

  /** The Mac is going to sleep: go offline until it's back. */
  public suspend() {
    this.suspended = true;
    this.closeConnection();
  }

  /** The Mac is awake again (a screen came on): reconnect. */
  public resume() {
    if (!this.suspended) return;
    this.suspended = false;
    if (this.currentToken) this.connect(this.currentToken);
  }

  /** No mouse or keyboard input for a while: teammates see us as idle, still callable. */
  public setIdle(idle: boolean) {
    if (idle === this.idle) return;
    this.idle = idle;
    this.sendIdleStatus();
  }

  private sendIdleStatus() {
    if (this.socket?.readyState !== WebSocket.OPEN) return;
    this.send({ type: "idle_status", payload: { idle: this.idle } });
  }

  /**
   * Sends `data` if connected; returns whether it went out. Nothing is kept
   * for later: a call request that arrives minutes late would ring someone
   * who isn't being called any more.
   */
  public send(data: any): boolean {
    if (!this.socket || this.socket.readyState !== WebSocket.OPEN || !useStore.getState().socketConnected) {
      console.warn("Socket not connected, cannot send message");
      return false;
    }
    this.socket.send(JSON.stringify(data));
    return true;
  }

  private emit(data: any) {
    this.messageHandlers.forEach((handler) => handler(data));
  }

  // Method to add custom message listeners
  // Also removes any existing listener with the same id
  public on(id: string, callback: (data: any) => void) {
    // Remove any existing listener with the same id
    this.messageHandlers.delete(id);
    this.messageHandlers.set(id, callback);
  }

  // Method to remove message listener
  public removeHandler(id: string) {
    this.messageHandlers.delete(id);
  }
}

// Create a singleton instance
export const socketService = new SocketService();
