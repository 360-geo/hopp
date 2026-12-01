//! Takes Hopp offline while the Mac sleeps.
//!
//! A closed MacBook isn't fully asleep: macOS wakes it in the dark every few
//! minutes for a few seconds, with network ("DarkWake" in `pmset -g log`).
//! Hopp's web view keeps running then (it must not be paused, or calls
//! wouldn't ring), so it reconnected its websocket on every dark wake and
//! showed up online to teammates all night.
//!
//! So when macOS says it's going to sleep, the web view closes the socket and
//! leaves it closed until a wake someone can see: a screen coming on. A dark
//! wake doesn't turn a screen on.

use block2::RcBlock;
use core_graphics::display::CGDisplay;
use objc2::rc::Retained;
use objc2::runtime::ProtocolObject;
use objc2_app_kit::{
    NSWorkspace, NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification,
    NSWorkspaceWillSleepNotification,
};
use objc2_foundation::{NSNotification, NSNotificationName, NSObjectProtocol};
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tauri::Emitter;

/// Sent to the web view when the Mac goes to sleep, and when it's back.
pub const WILL_SLEEP_EVENT: &str = "system_will_sleep";
pub const DID_WAKE_EVENT: &str = "system_did_wake";

// SAFETY: The observers are only kept so they stay registered; they're never
// touched from another thread.
struct Observer(#[allow(dead_code)] Retained<ProtocolObject<dyn NSObjectProtocol>>);
unsafe impl Send for Observer {}
unsafe impl Sync for Observer {}

pub struct SystemSleepObserver {
    _observers: Vec<Observer>,
}

/// Whether a screen is on, which a dark wake never does.
fn screen_is_on() -> bool {
    let any_active = CGDisplay::active_displays().is_ok_and(|displays| !displays.is_empty());
    any_active && !CGDisplay::main().is_asleep()
}

impl SystemSleepObserver {
    pub fn new(app_handle: tauri::AppHandle) -> Self {
        let asleep = Arc::new(AtomicBool::new(false));

        let will_sleep = {
            let app_handle = app_handle.clone();
            let asleep = asleep.clone();
            move || {
                log::info!("system_sleep: the Mac is going to sleep, going offline");
                asleep.store(true, Ordering::Relaxed);
                let _ = app_handle.emit(WILL_SLEEP_EVENT, ());
            }
        };
        let woke = move |screens_woke: bool| {
            if !(screens_woke || screen_is_on()) {
                log::info!("system_sleep: woke without a screen on, staying offline");
                return;
            }
            if asleep.swap(false, Ordering::Relaxed) {
                log::info!("system_sleep: the Mac is awake, going online");
                let _ = app_handle.emit(DID_WAKE_EVENT, ());
            }
        };
        let screens_woke = {
            let woke = woke.clone();
            move || woke(true)
        };
        let did_wake = move || woke(false);

        // SAFETY: NSWorkspace posts these on the main thread, where this runs too.
        let observers = unsafe {
            let center = NSWorkspace::sharedWorkspace().notificationCenter();
            let observe = |name: &NSNotificationName, handler: Box<dyn Fn()>| {
                let block = RcBlock::new(move |_: NonNull<NSNotification>| handler());
                Observer(center.addObserverForName_object_queue_usingBlock(
                    Some(name),
                    None,
                    None,
                    &block,
                ))
            };
            vec![
                observe(NSWorkspaceWillSleepNotification, Box::new(will_sleep)),
                observe(NSWorkspaceDidWakeNotification, Box::new(did_wake)),
                observe(
                    NSWorkspaceScreensDidWakeNotification,
                    Box::new(screens_woke),
                ),
            ]
        };

        Self {
            _observers: observers,
        }
    }
}
