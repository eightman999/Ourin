//! Borrowed SHIORI byte interface to the original Minato interpreter.

use super::{
    decode_request, encode_response, error_response, handle_request, init, lock_state, unload,
};
use super::{PANICKED, RESPONSE_UTF8};
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Mutex, MutexGuard};

static ACTIVE: Mutex<()> = Mutex::new(());

pub struct Session {
    _exclusive: MutexGuard<'static, ()>,
}

impl Session {
    pub fn load(directory: &Path) -> Result<Self, String> {
        let exclusive = ACTIVE.try_lock().map_err(|_| "Minato is already loaded")?;
        let state = std::panic::catch_unwind(|| init(directory))
            .map_err(|_| "Minato panicked while loading")??;
        *lock_state() = Some(state);
        Ok(Self {
            _exclusive: exclusive,
        })
    }

    pub fn request(&mut self, bytes: &[u8]) -> Vec<u8> {
        let response = std::panic::catch_unwind(|| handle_request(&decode_request(bytes)))
            .unwrap_or_else(|panic| {
                let _message = panic
                    .downcast_ref::<&str>()
                    .copied()
                    .or_else(|| panic.downcast_ref::<String>().map(String::as_str))
                    .unwrap_or("unknown panic");
                append_log!(format!("request: panic: {}", _message));
                PANICKED.store(true, Ordering::Relaxed);
                error_response("panic")
            });
        encode_response(&response, RESPONSE_UTF8.load(Ordering::Relaxed))
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        unload();
    }
}
