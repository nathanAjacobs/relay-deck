//! The pairing window: a short-lived, single-use pairing code.
//! Adapted from VirtualKmSwitch `vkms-net/src/pairing/window.rs`.

use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::crypto;

pub const WINDOW_DURATION: Duration = Duration::from_secs(5 * 60);
pub const MAX_ATTEMPTS: u32 = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenWindow {
    /// Increases every time a window opens, so stale timers can tell.
    pub generation: u64,
    /// `XXXX-XXXX-XXXX-XXXX`.
    pub display_code: String,
    pub normalized_code: String,
    pub expires_at_ms: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    NotOpen,
}

#[derive(Default)]
pub struct PairingWindow {
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    generation: u64,
    open: Option<(OpenWindow, Instant, u32)>,
}

impl PairingWindow {
    /// Opens a new window with a fresh code, replacing any open one.
    pub fn open(&self, duration: Duration) -> OpenWindow {
        let display_code = crypto::create_pairing_code();
        let mut s = self.state.lock().unwrap();
        s.generation += 1;
        let window = OpenWindow {
            generation: s.generation,
            normalized_code: crypto::normalize_pairing_code(&display_code).expect("valid code"),
            display_code,
            expires_at_ms: relay_model::now_millis() + duration.as_millis() as u64,
        };
        s.open = Some((window.clone(), Instant::now() + duration, 0));
        window
    }

    /// Returns the open window, closing it first if it has expired.
    pub fn current(&self) -> Option<OpenWindow> {
        let mut s = self.state.lock().unwrap();
        if matches!(&s.open, Some((_, deadline, _)) if Instant::now() >= *deadline) {
            s.open = None;
        }
        s.open.as_ref().map(|(w, _, _)| w.clone())
    }

    /// Starts an attempt; returns the normalized code to check proofs against.
    pub fn begin_attempt(&self) -> Result<String, Refusal> {
        let mut s = self.state.lock().unwrap();
        match &mut s.open {
            Some((w, deadline, attempts)) if Instant::now() < *deadline && *attempts < MAX_ATTEMPTS => {
                *attempts += 1;
                Ok(w.normalized_code.clone())
            }
            _ => {
                s.open = None;
                Err(Refusal::NotOpen)
            }
        }
    }

    /// After a failed attempt: closes the window if the attempts are used up.
    /// Returns true if it closed.
    pub fn attempt_failed(&self) -> bool {
        let mut s = self.state.lock().unwrap();
        if matches!(&s.open, Some((_, _, attempts)) if *attempts >= MAX_ATTEMPTS) {
            s.open = None;
            return true;
        }
        false
    }

    /// Closes the window. With `generation`, only if that window is still open.
    /// Returns true if a window was closed.
    pub fn close(&self, generation: Option<u64>) -> bool {
        let mut s = self.state.lock().unwrap();
        let matches = match (&s.open, generation) {
            (Some(_), None) => true,
            (Some((w, _, _)), Some(g)) => w.generation == g,
            (None, _) => false,
        };
        if matches {
            s.open = None;
        }
        matches
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn attempts_are_limited() {
        let w = PairingWindow::default();
        assert_eq!(w.begin_attempt(), Err(Refusal::NotOpen));
        w.open(WINDOW_DURATION);
        for _ in 0..MAX_ATTEMPTS - 1 {
            w.begin_attempt().unwrap();
            assert!(!w.attempt_failed());
        }
        w.begin_attempt().unwrap();
        assert!(w.attempt_failed());
        assert_eq!(w.begin_attempt(), Err(Refusal::NotOpen));
    }

    #[test]
    fn expires() {
        let w = PairingWindow::default();
        w.open(Duration::from_millis(0));
        assert!(w.current().is_none());
        assert_eq!(w.begin_attempt(), Err(Refusal::NotOpen));
    }

    #[test]
    fn stale_close_is_ignored() {
        let w = PairingWindow::default();
        let first = w.open(WINDOW_DURATION);
        let second = w.open(WINDOW_DURATION);
        assert_ne!(first.display_code, second.display_code);
        assert!(!w.close(Some(first.generation)));
        assert!(w.current().is_some());
        assert!(w.close(Some(second.generation)));
        assert!(w.current().is_none());
    }
}
