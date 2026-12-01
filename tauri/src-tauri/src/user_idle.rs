//! How long ago the user last touched the mouse or keyboard, for the idle
//! status teammates see. Needs no permission.

#[cfg(target_os = "macos")]
pub fn seconds_since_input() -> f64 {
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventSourceSecondsSinceLastEventType(state_id: i32, event_type: u32) -> f64;
    }
    const COMBINED_SESSION_STATE: i32 = 0; // kCGEventSourceStateCombinedSessionState
    const ANY_INPUT_EVENT: u32 = u32::MAX; // kCGAnyInputEventType
                                           // SAFETY: A plain query with no pointers involved.
    unsafe { CGEventSourceSecondsSinceLastEventType(COMBINED_SESSION_STATE, ANY_INPUT_EVENT) }
}

#[cfg(not(target_os = "macos"))]
pub fn seconds_since_input() -> f64 {
    0.0
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    #[test]
    fn reads_the_time_since_the_last_input() {
        let seconds = super::seconds_since_input();
        assert!(seconds.is_finite() && seconds >= 0.0, "got {seconds}");
        println!("seconds since the last input: {seconds:.1}");
    }
}
