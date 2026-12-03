#[cfg(target_os = "macos")]
pub mod app_activation;
pub mod app_state;
pub mod application_catalog;
pub mod permissions;
#[cfg(target_os = "macos")]
pub mod sleep_prevention;
pub mod sounds;
#[cfg(target_os = "macos")]
pub mod system_sleep;
pub mod transcription;
pub mod tray;
pub mod updates;
pub mod user_idle;

use log::LevelFilter;
use rand::{distributions::Alphanumeric, Rng};
use sounds::SoundEntry;
use std::env;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
#[cfg(target_os = "macos")]
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
#[cfg(target_os = "macos")]
use std::time::Duration;
use tauri::async_runtime::Receiver;
#[cfg(target_os = "macos")]
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{App, AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder, Wry};
#[cfg(target_os = "macos")]
use tauri::{Rect, TitleBarStyle, WebviewWindow};
use tauri_plugin_autostart::AutoLaunchManager;
use tauri_plugin_shell::{process::CommandChild, process::CommandEvent, ShellExt};

use socket_lib::{EventSocket, Message, SocketSender};
#[cfg(target_os = "macos")]
use tauri::{LogicalPosition, PhysicalPosition, PhysicalSize};

#[cfg(all(target_os = "macos", not(debug_assertions)))]
use smappservice_rs::*;

const PING_SLEEP_SECS: u64 = 30;
const PING_CORE_PROCESS_INTERVAL_SECS: u64 = 15;
pub const CORNER_RADIUS: f64 = 12.0;

/// The exit code of a Rust program that panicked.
const PANIC_EXIT_CODE: i32 = 101;

/// A core that dies again this soon after a restart isn't restarted, so one
/// that crashes on startup can't loop.
const MIN_CORE_RESTART_INTERVAL: std::time::Duration = std::time::Duration::from_secs(60);

/// When the core was last restarted after dying.
static LAST_CORE_RESTART: Mutex<Option<std::time::Instant>> = Mutex::new(None);

/// Forwards a core process's events to the frontend. The binary sets it, so a
/// restarted core's events reach the frontend too.
static CORE_EVENTS_FORWARDER: std::sync::OnceLock<
    fn(std::sync::mpsc::Receiver<Message>, AppHandle),
> = std::sync::OnceLock::new();

/// Sets how core events reach the frontend, for cores started after a crash.
pub fn set_core_events_forwarder(forwarder: fn(std::sync::mpsc::Receiver<Message>, AppHandle)) {
    let _ = CORE_EVENTS_FORWARDER.set(forwarder);
}

/// Sends the core the user's settings, which it doesn't keep itself: on
/// startup, and again for a core restarted after a crash.
pub fn send_core_settings(
    sender: &SocketSender,
    app_state: &app_state::AppState,
    app_data_dir: &std::path::Path,
) {
    let settings = app_state.user_settings();
    let transcription = transcription::core_settings(app_data_dir, &settings);
    let app_veil_bundle_ids = settings
        .app_veil_applications
        .into_iter()
        .filter(|application| application.enabled)
        .map(|application| application.bundle_id)
        .collect();
    let mut messages = vec![
        Message::SetNoiseSuppression(settings.noise_cancellation_enabled),
        Message::SetTranscription(transcription),
        Message::SetShareSystemAudio(settings.share_system_audio),
        Message::SetWebcamPreview(settings.webcam_preview),
        Message::SetAutoMicVolume(settings.auto_mic_volume),
        Message::SetAudioOutput(settings.audio_output),
        Message::SetScreenShareResolution(settings.screen_share_resolution),
        Message::SetScreenSharePickerMode(settings.screen_share_picker_mode),
        Message::SetAppVeilBundleIds(app_veil_bundle_ids),
        Message::ControllerDrawPersistChanged(app_state.controller_draw_persist()),
    ];
    if let Some(mode) = app_state.last_mode() {
        messages.push(Message::LastModeChanged(mode));
    }
    messages.push(Message::SetTelemetryEnabled(settings.telemetry_enabled));
    for message in messages {
        if let Err(e) = sender.send(message) {
            log::error!("send_core_settings: failed to send a setting: {e:?}");
        }
    }
}

/// Starts a new core in place of one that died, with the user's settings and
/// its events forwarded, so calls work again without restarting Hopp.
/// Returns false when the core can't or shouldn't be restarted.
fn restart_core_process(app_handle: &AppHandle) -> bool {
    {
        let mut last_restart = LAST_CORE_RESTART.lock().unwrap();
        if last_restart.is_some_and(|at| at.elapsed() < MIN_CORE_RESTART_INTERVAL) {
            log::error!(
                "restart_core_process: the core died again right after a restart, giving up"
            );
            return false;
        }
        *last_restart = Some(std::time::Instant::now());
    }

    let (_core_process, sender, mut event_socket) = match create_core_process(app_handle) {
        Ok(core) => core,
        Err(e) => {
            log::error!("restart_core_process: failed to create the core process: {e:?}");
            return false;
        }
    };
    let app_data_dir = app_handle.path().app_data_dir().unwrap_or_default();

    let data = app_handle.state::<Mutex<AppData>>();
    let mut data = data.lock().unwrap();
    if let Err(e) = sender.send(Message::LivekitServerUrl(data.livekit_server_url.clone())) {
        log::error!("restart_core_process: failed to send the LiveKit server url: {e:?}");
    }
    send_core_settings(&sender, &data.app_state, &app_data_dir);
    if let Some(forward_events) = CORE_EVENTS_FORWARDER.get().copied() {
        let events = event_socket.take_events();
        let app_handle = app_handle.clone();
        std::thread::spawn(move || forward_events(events, app_handle));
    }
    data.sender = sender;
    data.event_socket = event_socket;
    log::info!("restart_core_process: core restarted");
    true
}

#[derive(Debug, thiserror::Error)]
pub enum CoreProcessCreationError {
    #[error("Failed to create socket")]
    SocketCreationFailed,
    #[error("Failed to send message to core process")]
    SendMessageFailed,
}

/// Wrapper for the core process child handle.
pub struct CoreProcess {
    pub process: CommandChild,
}

/// Central application data structure that holds all the runtime state and resources
/// needed by the Tauri application.
pub struct AppData {
    /// Send half of the socket connection to the core process.
    pub sender: SocketSender,

    /// Receive half that routes messages into `events` and `responses` channels.
    pub event_socket: EventSocket,

    /// Active sound entries currently being played by the application.
    /// Each entry contains the sound name and a channel transmitter to control playback.
    /// Used to prevent duplicate sounds and manage sound lifecycle.
    pub sound_entries: Vec<SoundEntry>,

    /// Flag to control whether the main window should hide when it loses focus.
    /// This is set to true when the user is writing feedback.
    pub deactivate_hiding: Arc<Mutex<bool>>,

    /// Persistent application state that survives across app restarts.
    /// Manages settings like first run status, tray notifications, and user preferences.
    pub app_state: app_state::AppState,

    /// Livekit server URL.
    pub livekit_server_url: String,

    /// Tray icon state. On macOS, contains the actual tray state.
    pub tray_state: Option<tray::TrayState>,

    /// Suppresses main window hide when activation policy is switched to Accessory after a call ends.
    pub suppress_hide_on_call_end: Arc<AtomicBool>,

    /// Whether drawing mode is currently enabled (runtime state).
    pub drawing_enabled: bool,

    /// Whether a call is currently active.
    pub call_active: bool,

    /// Whether the local camera is currently on (pushed from frontend snapshots).
    pub is_camera_on: bool,

    /// Whether the local participant is currently screensharing (pushed from frontend snapshots).
    pub is_screensharing: bool,

    /// macOS app activation observer — keeps the NSNotificationCenter observer alive.
    #[cfg(target_os = "macos")]
    pub activation_observer: Option<app_activation::AppActivationObserver>,

    /// Takes Hopp offline while the Mac sleeps; kept so its observers stay registered.
    #[cfg(target_os = "macos")]
    pub system_sleep_observer: Option<system_sleep::SystemSleepObserver>,

    /// Tracks whether the activation policy is currently Regular (true) or Accessory (false).
    #[cfg(target_os = "macos")]
    pub activation_policy_regular: bool,

    /// Whether a teammate's shared screen is on view in the screenshare window.
    #[cfg(target_os = "macos")]
    pub screen_share_window_shown: bool,

    /// Whether the Settings window is open.
    #[cfg(target_os = "macos")]
    pub settings_window_open: bool,

    /// macOS sleep prevention state — holds an activity assertion while a call is active.
    #[cfg(target_os = "macos")]
    pub sleep_prevention: sleep_prevention::SleepPrevention,
}

impl AppData {
    pub fn new(
        sender: SocketSender,
        event_socket: EventSocket,
        deactivate_hiding: Arc<Mutex<bool>>,
        app_state: app_state::AppState,
        suppress_hide_on_call_end: Arc<AtomicBool>,
    ) -> Self {
        AppData {
            sender,
            event_socket,
            sound_entries: Vec::new(),
            deactivate_hiding,
            app_state,
            livekit_server_url: "".to_string(),
            tray_state: None,
            #[cfg(target_os = "macos")]
            activation_observer: None,
            #[cfg(target_os = "macos")]
            system_sleep_observer: None,
            #[cfg(target_os = "macos")]
            activation_policy_regular: false,
            #[cfg(target_os = "macos")]
            screen_share_window_shown: false,
            #[cfg(target_os = "macos")]
            settings_window_open: false,
            suppress_hide_on_call_end,
            drawing_enabled: false,
            call_active: false,
            is_camera_on: false,
            is_screensharing: false,
            #[cfg(target_os = "macos")]
            sleep_prevention: sleep_prevention::SleepPrevention::new(),
        }
    }
}

/// Receive a response from core, retrying if a stale response from a
/// previous timed-out request arrives first. The `extract` closure returns
/// `Ok(T)` for the expected variant or `Err(Message)` for unexpected ones.
pub fn recv_expected_response<T>(
    event_socket: &EventSocket,
    extract: impl Fn(Message) -> Result<T, Message>,
) -> Result<T, std::sync::mpsc::RecvTimeoutError> {
    // TODO: 10 seconds is too much. We should make our calls to be as fast as possible
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    loop {
        let remaining = deadline.saturating_duration_since(std::time::Instant::now());
        if remaining.is_zero() {
            return Err(std::sync::mpsc::RecvTimeoutError::Timeout);
        }
        match event_socket.responses.recv_timeout(remaining) {
            Ok(msg) => match extract(msg) {
                Ok(val) => return Ok(val),
                Err(other) => {
                    let t = std::any::type_name::<T>();
                    log::error!(
                        "recv_expected_response<{t}>: unexpected response (stale?): {other:?}"
                    );
                    sentry_utils::upload_logs_event(format!(
                        "recv_expected_response<{t}>: unexpected response: {other:?}"
                    ));
                }
            },
            Err(e) => return Err(e),
        }
    }
}

/// Monitors core process output and emits crash events.
async fn show_stdout(mut receiver: Receiver<CommandEvent>, app_handle: AppHandle) {
    let mut crash_msg = String::new();
    while let Some(event) = receiver.recv().await {
        match event {
            CommandEvent::Stdout(line) => {
                log::info!("{}", String::from_utf8(line).unwrap_or_default());
            }
            CommandEvent::Stderr(line) => {
                /* For some reason the sidecar process logs to stderr. */
                log::info!("{}", String::from_utf8(line).unwrap_or_default());
            }
            CommandEvent::Terminated(payload) => {
                log::error!("show_stdout: Terminated {payload:?}");
                match payload.code {
                    Some(code) => {
                        if code == 1 {
                            crash_msg = "Core process terminated because it failed to receive messages from tauri, please restart the app".to_string();
                        } else if code == 2 {
                            // When hopp_core is terminated because capturing failed from the OS
                            // and couldn't be recovered, we restart it and say to the user to select
                            // a screen again.
                            crash_msg = if restart_core_process(&app_handle) {
                                "Core process restarted because capturing failed from the OS and couldn't be recovered, please select screen again"
                            } else {
                                "Core process terminated because capturing failed from the OS and couldn't be recovered, please restart the app"
                            }
                            .to_string();
                        } else if code == PANIC_EXIT_CODE {
                            // A panic. Without a restart the app looks fine but
                            // every call fails, so start a new core.
                            sentry_utils::upload_logs_event("Core panicked".to_string());
                            if restart_core_process(&app_handle) {
                                crash_msg = "Hopp hit an error and restarted its call engine. If you were in a call, call again.".to_string();
                                // A call's connection died with the old core: end it in the UI too.
                                if let Err(e) = app_handle.emit("core_call_ended", ()) {
                                    log::error!(
                                        "show_stdout: Failed to emit core_call_ended: {e:?}"
                                    );
                                }
                            } else {
                                crash_msg =
                                    "Hopp hit an error in its call engine, please restart the app"
                                        .to_string();
                            }
                        } else if code == 3 {
                            crash_msg = "Core process terminated because the event loop stopped responding, please restart the app".to_string();
                            sentry_utils::upload_logs_event(
                                "Hang protection triggered".to_string(),
                            );
                        }
                    }
                    None => {
                        crash_msg = "Core process terminated because of an unknown error. Please restart the app, please submit a bug report".to_string();
                        sentry_utils::upload_logs_event("?Unknown crash".to_string());
                    }
                }
                break;
            }
            CommandEvent::Error(e) => {
                log::error!("show_stdout: Error: {e:?}");
                break;
            }
            _ => {}
        }
    }
    log::info!("show_stdout: Finished");

    // Communicate to the frontend that the core process has crashed.
    let res = app_handle.emit("core_process_crashed", crash_msg);
    if let Err(e) = res {
        log::error!("Failed to emit core_process_crashed: {e:?}");
    }
}

/// Spawns the core process sidecar with required arguments.
fn start_sidecar(
    app: &tauri::AppHandle,
    socket_path: &str,
) -> (Receiver<CommandEvent>, CommandChild) {
    log::info!("start_sidecar:");

    /* First we check if the process is already running and kill it. */
    if !cfg!(debug_assertions) {
        let system = sysinfo::System::new_all();
        for process in system.processes().values() {
            if let Some(name) = process.name().to_str() {
                if name.contains("hopp_core") {
                    log::info!("start_sidecar: Found running core process, killing it");
                    let _ = process.kill();
                }
            }
        }
    }

    let mut args = vec!["--socket-path", socket_path];

    let sentry_dsn = get_sentry_dsn();
    if !cfg!(debug_assertions) {
        args.push("--sentry-dsn");
        args.push(&sentry_dsn);
    }

    let mut hopp_core_name = "hopp_core".to_string();
    if cfg!(debug_assertions) {
        hopp_core_name = format!("hopp_core{}", env::var("HOPP_SUFFIX").unwrap_or_default());
    }
    let command = app.shell().sidecar(hopp_core_name).unwrap().args(args);
    let (rx, child) = command.spawn().expect("Failed to spawn sidecar");
    (rx, child)
}

/// Creates a socket connection to communicate with the core process.
fn create_core_process_socket(
    socket_path: &str,
) -> Result<(SocketSender, EventSocket), CoreProcessCreationError> {
    let max_tries = 20;
    let mut tries = 0;
    loop {
        match socket_lib::connect(socket_path) {
            Ok(pair) => return Ok(pair),
            Err(_) => {
                log::debug!("create_core_process_socket: Failed to connect, retrying in 1 second");
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        }
        tries += 1;
        if tries >= max_tries {
            log::error!(
                "create_core_process_socket: Failed to create socket after {max_tries} tries"
            );
            break;
        }
    }
    Err(CoreProcessCreationError::SocketCreationFailed)
}

/// We send this in order to stop the core process from timing out.
/// This is used for killing the core process in case the tauri app
/// has crashed.
async fn send_ping(sender: SocketSender) {
    loop {
        let res = sender.send(Message::Ping);
        if let Err(e) = res {
            log::error!("Failed to send ping: {e:?}");
            break;
        }
        std::thread::sleep(std::time::Duration::from_secs(
            PING_CORE_PROCESS_INTERVAL_SECS,
        ));
    }
    log::info!("send_ping: Finished");
}

/// Creates and initializes the core process with socket communication.
pub fn create_core_process(
    app: &tauri::AppHandle,
) -> Result<(CoreProcess, SocketSender, EventSocket), CoreProcessCreationError> {
    log::info!("create_core_process: Creating core process");
    let tmp_dir = std::env::temp_dir();
    let socket_name = format!("core-socket-{}", create_random_suffix());
    let socket_path = format!("{}/{socket_name}", tmp_dir.display());

    let (rx, core_process) = start_sidecar(app, &socket_path);
    tauri::async_runtime::spawn(show_stdout(rx, app.clone()));
    let (sender, event_socket) = create_core_process_socket(&socket_path)?;
    let ping_sender = sender.clone();
    tauri::async_runtime::spawn(send_ping(ping_sender));
    Ok((
        CoreProcess {
            process: core_process,
        },
        sender,
        event_socket,
    ))
}

/// This is a workaround which we use in order to wake up the
/// webview window and process incoming ws messages, e.g. incoming
/// call request.
pub fn ping_frontend(app: AppHandle) {
    loop {
        let res = app.emit("ping", ());
        if let Err(e) = res {
            log::error!("Failed to emit ping: {e:?}");
            sentry_utils::upload_logs_event("Failed to emit ping".to_string());
        }
        std::thread::sleep(std::time::Duration::from_secs(PING_SLEEP_SECS));
    }
}

/// Returns the platform-specific log file path.
pub fn get_log_path() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        dirs::home_dir().map(|mut path| {
            path.push("Library/Logs/nl.360geo.hopp/hopp.log");
            path
        })
    }
    #[cfg(target_os = "windows")]
    {
        dirs::data_local_dir().map(|mut path| {
            path.push("nl.360geo.hopp/logs/hopp.log");
            path
        })
    }

    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        log::warn!("get_log_path: Unsupported target OS, returning None for log path.");
        None
    }
}

/// Determines the log level from environment variables.
pub fn get_log_level() -> LevelFilter {
    let level = match env::var("RUST_LOG")
        .unwrap_or_else(|_| "info".to_string())
        .as_str()
    {
        "debug" => LevelFilter::Debug,
        "info" => LevelFilter::Info,
        "warn" => LevelFilter::Warn,
        "error" => LevelFilter::Error,
        _ => LevelFilter::Info,
    };
    let level_value = env::var("LOG_LEVEL").unwrap_or_else(|_| level.to_string());
    env::set_var(
        "RUST_LOG",
        format!("hopp_core={level_value},sentry_utils={level_value},socket_lib={level_value}"),
    );
    level
}

/// Centers the window relative to the tray icon position with multi-monitor support.
#[cfg(target_os = "macos")]
/// When the menu bar window last hid itself on losing focus. Clicking the menu
/// bar icon takes focus from the window before the click itself arrives, so
/// without this the click that should close the window reopened it.
static MAIN_WINDOW_HIDDEN_ON_BLUR: Mutex<Option<std::time::Instant>> = Mutex::new(None);

/// Longer than a click: the window hides on mouse down, the click comes on mouse up.
const CLICK_AFTER_BLUR_HIDE: Duration = Duration::from_millis(500);

pub fn note_main_window_hidden_on_blur() {
    if let Ok(mut hidden_at) = MAIN_WINDOW_HIDDEN_ON_BLUR.lock() {
        *hidden_at = Some(std::time::Instant::now());
    }
}

fn main_window_just_hidden_on_blur() -> bool {
    MAIN_WINDOW_HIDDEN_ON_BLUR
        .lock()
        .ok()
        .and_then(|mut hidden_at| hidden_at.take())
        .is_some_and(|hidden_at| hidden_at.elapsed() < CLICK_AFTER_BLUR_HIDE)
}

pub fn center_window_on_tray(window: &WebviewWindow, tray_rect: Rect, show_window: bool) {
    log::info!("center_window_on_tray: tray_rect: {tray_rect:?}, show_window: {show_window:?}");

    /*
     * Because centering the window using the move_window function is
     * broken we have to calculate the position of the window manually.
     * See https://github.com/tauri-apps/tauri/issues/7139.
     * First we find in which monitor the tray icon is located and then we store
     * the scale. Then we calculate the size of the window by checking the
     * scale and comparing the width with the expected hardcoded value defined
     * in the tauri.conf.json file. This is needed because when we the tray icon
     * is clicked from a different monitor the window size keeps the scale from the
     * previous one and this can cause wrong calculations.
     * We are setting logical position because the physical position is not
     * working as expected, probably for the same reason as the window size.
     */
    let mut scale = 1.0;
    /* The tray rect position is in physical units. Its top edge can sit just
     * outside the monitor (for example y == -2 on an external display), so
     * use the icon center for monitor detection. */
    let tray_pos: PhysicalPosition<i32> = tray_rect.position.to_physical(1.0);
    let tray_size_at_1x: PhysicalSize<f64> = tray_rect.size.to_physical(1.0);
    let tray_center = PhysicalPosition::new(
        tray_pos.x + (tray_size_at_1x.width / 2.0) as i32,
        tray_pos.y + (tray_size_at_1x.height / 2.0) as i32,
    );
    let mut found_monitor = false;
    let monitors = window.available_monitors();
    if let Ok(monitors) = monitors {
        for monitor in monitors {
            let monitor_pos = monitor.position();
            let monitor_size = monitor.size();
            let x_offset = tray_center.x - monitor_pos.x;
            let y_offset = tray_center.y - monitor_pos.y;
            if (x_offset >= 0)
                && (x_offset <= (monitor_size.width as i32))
                && (y_offset >= 0)
                && (y_offset <= (monitor_size.height as i32))
            {
                log::info!("center_window_on_tray: Found monitor: {monitor:?}");
                scale = monitor.scale_factor();
                found_monitor = true;
                break;
            }
        }
    } else {
        log::warn!("center_window_on_tray: Available monitors errored scale to 1.0");
    }

    if !found_monitor {
        log::warn!(
            "center_window_on_tray: Tray center {tray_center:?} is outside all monitors, skipping"
        );
        return;
    }

    let tray_size: PhysicalSize<f64> = tray_rect.size.to_physical(scale);
    let mut window_size = match window.outer_size() {
        Ok(size) => size,
        Err(e) => {
            log::error!("center_window_on_tray: Failed to get window outer size: {e:?}");
            return;
        }
    };
    if scale > 1.0 && window_size.width < 800 {
        window_size = PhysicalSize::new(
            ((window_size.width as f64) * scale) as u32,
            ((window_size.height as f64) * scale) as u32,
        );
    } else if scale == 1.0 && window_size.width >= 800 {
        // TODO: Here we hardcode the size if the size changes
        // we should change this as well.
        window_size = PhysicalSize::new(400, 500);
    }
    let x =
        ((tray_pos.x as f64) + tray_size.width / 2.0 - (window_size.width as f64) / 2.0) / scale;
    let y = (tray_pos.y as f64) / scale;

    let new_position = LogicalPosition::new(x, y);
    let _ = window.set_position(new_position);
    if show_window {
        // Showing makes the panel key without activating Hopp (see
        // `make_main_window_a_panel`); focusing would activate Hopp.
        let _ = window.show();
    }
}

/// Add a tray icon to the app on macos, on windows we don't use it.
#[allow(unused_variables)]
pub fn setup_tray_icon(
    app: &mut App<Wry>,
    menu: &tauri::menu::Menu<Wry>,
    location_set: Arc<Mutex<bool>>,
    tray_clicked: Arc<AtomicBool>,
) -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(target_os = "macos")]
    {
        let location_set_clone = location_set.clone();
        let app_handle = app.handle().clone();

        if let Some(window) = app_handle.get_webview_window("main") {
            make_main_window_a_panel(&window);
            show_window_over_fullscreen_apps(&window);
        }

        // Use dark icon as template - macOS will automatically invert for dark menu bars
        let mut builder = TrayIconBuilder::new()
            .menu(menu)
            .show_menu_on_left_click(false)
            .icon_as_template(true);

        if let Some(icon) = tray::load_tray_icon(&app_handle, "tray-dark-default.png") {
            log::info!("setup_tray_icon: Using template icon tray-dark-default.png");
            builder = builder.icon(icon);
        } else if let Some(icon) = app.default_window_icon() {
            log::warn!("setup_tray_icon: Failed to load tray icon, using default window icon");
            builder = builder.icon(icon.clone());
        }

        let tray = builder
            .on_tray_icon_event(move |tray, event| {
                tauri_plugin_positioner::on_tray_event(tray.app_handle(), &event);
                if let TrayIconEvent::Click {
                    button: MouseButton::Left,
                    button_state: MouseButtonState::Up,
                    ..
                } = event
                {
                    tray_clicked.store(true, Ordering::Relaxed);
                    let tray_clicked_reset = tray_clicked.clone();
                    tauri::async_runtime::spawn(async move {
                        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                        tray_clicked_reset.store(false, Ordering::Relaxed);
                    });

                    let app_handle = tray.app_handle();
                    if let Some(window) = app_handle.get_webview_window("main") {
                        match window.is_visible() {
                            Ok(true) => {
                                let _ = window.hide();
                            }
                            Ok(false) if main_window_just_hidden_on_blur() => {
                                log::info!(
                                    "setup_tray_icon: window was just hidden by this click, keeping it closed"
                                );
                            }
                            Ok(false) => {
                                if let Ok(mut location_set) = location_set.lock() {
                                    if !*location_set {
                                        *location_set = true;
                                    }
                                }
                                if let Ok(Some(rect)) = tray.rect() {
                                    center_window_on_tray(&window, rect, true);
                                }
                            }
                            Err(e) => log::error!(
                                "setup_tray_icon: Failed to check window visibility: {e:?}"
                            ),
                        }
                    }
                }
            })
            .on_menu_event(|app, event| {
                if event.id.as_ref() == "quit" {
                    log::info!("Quit menu item clicked");
                    app.exit(0);
                }
            })
            .build(app)?;

        // Store the tray state in AppData for dynamic icon updates
        let tray_state = tray::TrayState::new(tray.clone());
        {
            let data = app.state::<Mutex<AppData>>();
            let mut data = data.lock().unwrap();
            data.tray_state = Some(tray_state);
        }

        let app_handle = app.handle().clone();

        /*
         * Spawns an async task to manage window positioning relative to the tray icon.
         * This runs once during app initialization and continues indefinitely.
         *
         * Initially it waits for the OS to assign a valid tray icon position (y == 0 indicates
         * the menu bar). Polls every 100ms for up to 100 attempts. Once valid,
         * centers the window on the tray if it's not visible.
         *
         * After initial centering, it polls every 200ms to detect tray icon position changes
         * (e.g., when the user rearranges menu bar items). If the position changed and the window
         * is visible, re-centers it to follow the tray icon.
         * See: https://github.com/gethopp/hopp/issues/211
         */
        tauri::async_runtime::spawn(async move {
            let mut tray_rect = match tray.rect() {
                Ok(Some(rect)) => rect,
                _ => {
                    log::warn!("setup_tray_icon: Initial tray rect not available");
                    return;
                }
            };
            for _ in 0..100 {
                if tray_rect.position.to_physical::<i32>(1.0).y == 0 {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
                if let Ok(Some(rect)) = tray.rect() {
                    tray_rect = rect;
                }
            }

            // Initial centering
            let mut last_pos = tray_rect.position.to_physical::<i32>(1.0);
            if let Some(window) = app_handle.get_webview_window("main") {
                match window.is_visible() {
                    Ok(false) => {
                        if let Ok(mut location_set) = location_set_clone.lock() {
                            if !*location_set {
                                *location_set = true;
                            }
                        }
                        center_window_on_tray(&window, tray_rect, false);
                    }
                    Ok(true) => {}
                    Err(e) => log::error!(
                        "setup_tray_icon: Failed to check window visibility in loop: {e:?}"
                    ),
                }
            }

            loop {
                tokio::time::sleep(Duration::from_millis(200)).await;

                if let Ok(Some(rect)) = tray.rect() {
                    let pos = rect.position.to_physical::<i32>(1.0);

                    if pos.x != last_pos.x || pos.y != last_pos.y {
                        last_pos = pos;
                        if let Some(window) = app_handle.get_webview_window("main") {
                            let is_visible = window.is_visible();

                            if let Ok(true) = is_visible {
                                center_window_on_tray(&window, rect, false);
                            }
                        }
                    }
                } else {
                    log::warn!("cannot pull tray rect");
                }
            }
        });
    }
    Ok(())
}

/// Setup start on launch.
#[allow(unused)]
pub fn setup_start_on_launch(manager: &AutoLaunchManager, first_run: bool) {
    // Only on macos call set_login_item
    #[cfg(all(target_os = "macos", not(debug_assertions)))]
    {
        let service = AppService::new(ServiceType::MainApp);
        let status = service.status();
        if status != ServiceStatus::Enabled && first_run {
            let res = service.register();
            if let Err(e) = res {
                log::error!("Failed to register app service: {:?}", e);
            }
        }
    }

    #[cfg(all(target_os = "windows", not(debug_assertions)))]
    {
        if first_run {
            let _ = manager.enable();
        }
    }
}

pub fn get_sentry_dsn() -> String {
    env!("SENTRY_DSN_RUST").to_string()
}

#[cfg(target_os = "macos")]
pub fn set_window_corner_radius_and_decorations(
    window: &tauri::WebviewWindow,
    radius: f64,
    decorations: bool,
) {
    use objc2_app_kit::NSWindowButton;

    let ns_window: &objc2_app_kit::NSWindow = match window.ns_window() {
        Ok(ns_window) => unsafe { &*ns_window.cast() },
        Err(e) => {
            log::error!("set_window_corner_radius: Failed to get NSWindow: {e:?}");
            return;
        }
    };

    if !decorations {
        if let Some(button) = ns_window.standardWindowButton(NSWindowButton::CloseButton) {
            button.setHidden(true);
        }
        if let Some(button) = ns_window.standardWindowButton(NSWindowButton::MiniaturizeButton) {
            button.setHidden(true);
        }
        if let Some(button) = ns_window.standardWindowButton(NSWindowButton::ZoomButton) {
            button.setHidden(true);
        }
    }

    let ns_view = match ns_window.contentView() {
        Some(view) => view,
        None => {
            log::error!("set_window_corner_radius: Failed to get NSView");
            return;
        }
    };
    ns_view.setWantsLayer(true);

    if let Some(layer) = ns_view.layer() {
        layer.setCornerRadius(radius);
        layer.setMasksToBounds(true);
    }
}

/// The 360Geo build has its own app ID (`nl.360geo.hopp`), so it starts
/// with an empty data folder. The first time, copy the settings of the
/// official Hopp (`com.hopp.app`): login, server URL and preferences.
pub fn migrate_state_from_official_app(app_data_dir: &std::path::Path) {
    const STATE_FILE: &str = "app_state.json";
    let target = app_data_dir.join(STATE_FILE);
    if target.exists() {
        return;
    }
    let Some(source) = app_data_dir
        .parent()
        .map(|parent| parent.join("com.hopp.app").join(STATE_FILE))
        .filter(|source| source.exists())
    else {
        return;
    };
    match std::fs::copy(&source, &target) {
        Ok(_) => log::info!("Copied settings from the official Hopp app ({source:?})"),
        Err(e) => log::error!("Failed to copy settings from {source:?}: {e:?}"),
    }
}

/// Lets the menu bar window open on top of a fullscreen app. Without this,
/// macOS keeps it on a regular desktop, so a tray click while a fullscreen
/// app is in front shows nothing.
#[cfg(target_os = "macos")]
pub fn show_window_over_fullscreen_apps(window: &tauri::WebviewWindow) {
    use objc2_app_kit::NSWindowCollectionBehavior;

    let ns_window: &objc2_app_kit::NSWindow = match window.ns_window() {
        Ok(ns_window) => unsafe { &*ns_window.cast() },
        Err(e) => {
            log::error!("show_window_over_fullscreen_apps: Failed to get NSWindow: {e:?}");
            return;
        }
    };

    let behavior = ns_window.collectionBehavior()
        | NSWindowCollectionBehavior::CanJoinAllSpaces
        | NSWindowCollectionBehavior::FullScreenAuxiliary;
    ns_window.setCollectionBehavior(behavior);
}

/// Turns the menu bar window into a non-activating panel, as Tuple's popover
/// is: it takes keyboard input without making Hopp the active app, so the app
/// behind it keeps its focus. Show it with `show()`, not `set_focus()`, which
/// activates Hopp.
///
/// The window is tao's `TaoWindow`, an NSWindow subclass, and only an NSPanel
/// honours the non-activating style. So its class is swapped for an NSPanel
/// subclass that keeps what `TaoWindow` adds: the `focusable` ivar at the same
/// place, and being able to become the key window. Call on the main thread.
#[cfg(target_os = "macos")]
pub fn make_main_window_a_panel(window: &tauri::WebviewWindow) {
    use objc2::runtime::{AnyClass, AnyObject, Bool, ClassBuilder, Sel};
    use objc2::{sel, ClassType};
    use objc2_app_kit::{NSPanel, NSWindow, NSWindowStyleMask};
    use std::sync::OnceLock;

    extern "C-unwind" fn yes(_: &AnyObject, _: Sel) -> Bool {
        Bool::YES
    }
    extern "C-unwind" fn no(_: &AnyObject, _: Sel) -> Bool {
        Bool::NO
    }

    static PANEL_CLASS: OnceLock<Option<&'static AnyClass>> = OnceLock::new();

    let ns_window: &NSWindow = match window.ns_window() {
        Ok(ns_window) => unsafe { &*ns_window.cast() },
        Err(e) => {
            log::error!("make_main_window_a_panel: Failed to get NSWindow: {e:?}");
            return;
        }
    };
    let panel_class = PANEL_CLASS.get_or_init(|| {
        let mut builder = ClassBuilder::new(c"HoppPopoverPanel", NSPanel::class())?;
        builder.add_ivar::<Bool>(c"focusable");
        unsafe {
            builder.add_method(
                sel!(canBecomeKeyWindow),
                yes as extern "C-unwind" fn(_, _) -> _,
            );
            builder.add_method(
                sel!(canBecomeMainWindow),
                no as extern "C-unwind" fn(_, _) -> _,
            );
        }
        Some(builder.register())
    });
    let Some(panel_class) = *panel_class else {
        log::error!("make_main_window_a_panel: Failed to register the panel class");
        return;
    };

    let object: &AnyObject = ns_window.as_ref();
    let current_class = object.class();
    if current_class.instance_size() != panel_class.instance_size() {
        log::error!(
            "make_main_window_a_panel: {} and the panel differ in layout ({} vs {} bytes), keeping a normal window",
            current_class.name().to_string_lossy(),
            current_class.instance_size(),
            panel_class.instance_size()
        );
        return;
    }
    unsafe { AnyObject::set_class(object, panel_class) };

    ns_window.setStyleMask(ns_window.styleMask() | NSWindowStyleMask::NonactivatingPanel);
    let panel: &NSPanel = unsafe { &*(ns_window as *const NSWindow).cast() };
    // A panel hides when its app deactivates, and Hopp is never the active app here.
    panel.setHidesOnDeactivate(false);
    panel.setBecomesKeyOnlyIfNeeded(false);
    log::info!("make_main_window_a_panel: the menu bar window is a non-activating panel");
}

/// Lets the core process become the active app (macOS 14+): Hopp is active
/// after a click in its window, and macOS no longer lets a background process
/// take activation on its own.
#[cfg(target_os = "macos")]
pub fn yield_activation_to_core() {
    use objc2::{msg_send, sel, MainThreadMarker};
    use objc2_app_kit::{NSApplication, NSWorkspace};
    use objc2_foundation::NSObjectProtocol;

    let Some(main_thread) = MainThreadMarker::new() else {
        log::error!("yield_activation_to_core: not on the main thread");
        return;
    };
    let app = NSApplication::sharedApplication(main_thread);
    if !app.respondsToSelector(sel!(yieldActivationToApplication:)) {
        return;
    }
    let own_pid = std::process::id() as i32;
    let core = NSWorkspace::sharedWorkspace()
        .runningApplications()
        .iter()
        .find(|running| {
            running.processIdentifier() != own_pid
                && running
                    .executableURL()
                    .and_then(|url| url.lastPathComponent())
                    .is_some_and(|name| name.to_string().starts_with("hopp_core"))
        });
    match core {
        Some(core) => {
            let _: () = unsafe { msg_send![&app, yieldActivationToApplication: &*core] };
        }
        None => log::warn!("yield_activation_to_core: core process not found"),
    }
}

#[cfg(target_os = "macos")]
pub fn disable_app_nap() {
    use objc2_foundation::{NSActivityOptions, NSProcessInfo, NSString};

    let process_info = NSProcessInfo::processInfo();
    let reason = NSString::from_str("Avoid WebKit throttling for uninterrupted operation");

    let activity = process_info.beginActivityWithOptions_reason(
        NSActivityOptions::UserInitiatedAllowingIdleSystemSleep,
        &reason,
    );

    // Leak the activity token so App Nap stays disabled for the lifetime of the process.
    std::mem::forget(activity);

    log::info!("App Nap disabled");
}

fn create_random_suffix() -> String {
    rand::thread_rng()
        .sample_iter(&Alphanumeric)
        .take(10)
        .map(char::from)
        .collect()
}

pub struct MediaWindowConfig<'a> {
    pub label: &'a str,
    pub title: &'a str,
    pub url: &'a str,
    pub width: f64,
    pub height: f64,
    pub resizable: bool,
    pub always_on_top: bool,
    pub content_protected: bool,
    pub maximizable: bool,
    pub minimizable: bool,
    pub decorations: bool,
    pub transparent: bool,
    pub background_color: Option<tauri::webview::Color>,
}

pub fn create_media_window(app: &AppHandle, config: MediaWindowConfig<'_>) -> Result<(), String> {
    if let Some(window) = app.get_webview_window(config.label) {
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }

    #[allow(unused_mut)]
    let mut window_builder =
        WebviewWindowBuilder::new(app, config.label, WebviewUrl::App(config.url.into()))
            .title(config.title)
            .inner_size(config.width, config.height)
            .resizable(config.resizable)
            .visible(false)
            .transparent(config.transparent)
            .shadow(true)
            .always_on_top(config.always_on_top)
            .maximizable(config.maximizable)
            .minimizable(config.minimizable)
            .content_protected(config.content_protected);

    if let Some(bg_color) = config.background_color {
        window_builder = window_builder.background_color(bg_color);
    }

    #[cfg(target_os = "macos")]
    {
        window_builder = window_builder.hidden_title(true);
        window_builder = window_builder.title_bar_style(TitleBarStyle::Overlay);
    }

    #[cfg(target_os = "windows")]
    {
        window_builder = window_builder.decorations(config.decorations);
    }

    let window = window_builder
        .build()
        .map_err(|e| format!("Failed to create {} window: {}", config.label, e))?;

    let window_clone = window.clone();
    let label_clone = config.label.to_string();

    window
        .run_on_main_thread(move || {
            #[cfg(target_os = "macos")]
            {
                set_window_corner_radius_and_decorations(
                    &window_clone,
                    CORNER_RADIUS,
                    config.decorations,
                );
            }

            #[cfg(target_os = "windows")]
            {
                use window_vibrancy::apply_blur;

                if let Err(e) = apply_blur(&window_clone, Some((18, 18, 18, 125))) {
                    log::warn!("Failed to apply blur to {} window: {}", label_clone, e);
                }
            }

            if let Err(e) = window_clone.show() {
                log::error!("Failed to show {} window: {}", label_clone, e);
            }

            if let Err(e) = window_clone.set_focus() {
                log::error!("Failed to focus {} window: {}", label_clone, e);
            }
        })
        .map_err(|e| format!("Failed to run on main thread: {}", e))?;

    Ok(())
}
