//! Sends the engine's logs where the platform shows them: the unified log on
//! Apple platforms (Console.app, Xcode), stderr elsewhere.

use std::sync::Once;

pub(crate) fn init() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        {
            let _ = oslog::OsLogger::new("nl.360geo.hopp.engine")
                .level_filter(log::LevelFilter::Info)
                .init();
        }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        {
            let _ =
                env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"))
                    .try_init();
        }
    });
}
