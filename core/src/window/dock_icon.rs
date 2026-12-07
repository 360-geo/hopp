//! hopp_core in the Dock and in Cmd-Tab while a teammate's screen is shown.
//!
//! hopp_core runs from Hopp's bundle, so macOS shows it as Hopp, with Hopp's
//! icon. The Cmd-Tab switcher orders apps by when each was last active and
//! leaves out apps that aren't in the Dock, as hopp_core otherwise isn't. A
//! Dock icon of the Hopp app's own didn't help: that app never became the
//! active one, so it stayed far back in the switcher, behind the app used
//! before the shared screen came up.
//!
//! Quit in the Dock icon's menu asks the Hopp app, which asks before leaving
//! a call, instead of quitting hopp_core under it.

use std::sync::atomic::{AtomicBool, Ordering};

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{class, define_class, msg_send, sel, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{NSApplication, NSApplicationActivationPolicy};
use objc2_foundation::{NSObject, NSObjectProtocol};
use winit::event_loop::EventLoopProxy;

use crate::UserEvent;

/// `kCoreEventClass` and `kAEQuitApplication`: the Apple event asking an app
/// to quit.
const CORE_EVENT_CLASS: u32 = u32::from_be_bytes(*b"aevt");
const QUIT_APPLICATION: u32 = u32::from_be_bytes(*b"quit");

define_class!(
    #[unsafe(super = NSObject)]
    #[thread_kind = MainThreadOnly]
    #[ivars = EventLoopProxy<UserEvent>]
    struct QuitHandler;

    unsafe impl NSObjectProtocol for QuitHandler {}

    impl QuitHandler {
        #[unsafe(method(handleQuit:withReplyEvent:))]
        fn handle_quit(&self, _event: Option<&AnyObject>, _reply: Option<&AnyObject>) {
            log::info!("dock_icon: asked to quit, asking Hopp");
            if let Err(e) = self.ivars().send_event(UserEvent::ExitRequested) {
                log::error!("dock_icon: Error sending ExitRequested: {e:?}");
            }
        }
    }
);

/// Shows or hides hopp_core's Dock icon, which also puts it in Cmd-Tab.
pub(crate) fn show_in_dock(show: bool, event_loop_proxy: &EventLoopProxy<UserEvent>) {
    let Some(main_thread) = MainThreadMarker::new() else {
        log::error!("dock_icon: not on the main thread");
        return;
    };
    if show {
        ask_hopp_to_quit(main_thread, event_loop_proxy);
    }
    let policy = if show {
        NSApplicationActivationPolicy::Regular
    } else {
        NSApplicationActivationPolicy::Accessory
    };
    let app = NSApplication::sharedApplication(main_thread);
    if app.activationPolicy() != policy {
        log::info!("dock_icon: shown: {show}");
        app.setActivationPolicy(policy);
    }
}

/// Replaces AppKit's handler of the quit Apple event, the one the Dock sends.
/// Installed once, after AppKit installed its own at launch.
fn ask_hopp_to_quit(main_thread: MainThreadMarker, event_loop_proxy: &EventLoopProxy<UserEvent>) {
    static INSTALLED: AtomicBool = AtomicBool::new(false);
    if INSTALLED.swap(true, Ordering::Relaxed) {
        return;
    }
    let handler = QuitHandler::alloc(main_thread).set_ivars(event_loop_proxy.clone());
    let handler: Retained<QuitHandler> = unsafe { msg_send![super(handler), init] };
    unsafe {
        let manager: Retained<AnyObject> =
            msg_send![class!(NSAppleEventManager), sharedAppleEventManager];
        let _: () = msg_send![
            &manager,
            setEventHandler: &*handler,
            andSelector: sel!(handleQuit:withReplyEvent:),
            forEventClass: CORE_EVENT_CLASS,
            andEventID: QUIT_APPLICATION
        ];
    }
    // The manager doesn't retain its handlers: this one lives as long as
    // hopp_core does.
    std::mem::forget(handler);
}
