//! Notification-area icon with "Open Relay Deck" and "Quit".

use anyhow::Result;
use std::sync::mpsc::Receiver;
use std::time::Duration;
use tray_icon::menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem};
use tray_icon::{Icon, TrayIconBuilder};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, MsgWaitForMultipleObjects, PeekMessageW, TranslateMessage, MSG, PM_REMOVE, QS_ALLINPUT, WM_QUIT,
};

/// The desktop GUI executable, expected next to the core.
const GUI_EXE: &str = "relay_deck_desktop.exe";

/// Pumps Windows messages for the tray icon until "Quit" is chosen or `stop`
/// delivers a result (the IPC server ended or Ctrl+C). `on_quit` runs when
/// the user chooses "Quit".
pub fn run(stop: Receiver<Result<()>>, on_quit: impl FnOnce()) -> Result<()> {
    let open = MenuItem::new("Open Relay Deck", true, None);
    let quit = MenuItem::new("Quit Relay Deck", true, None);
    let menu = Menu::new();
    menu.append_items(&[&open, &PredefinedMenuItem::separator(), &quit])?;
    let _tray = TrayIconBuilder::new()
        .with_menu(Box::new(menu))
        .with_tooltip("Relay Deck")
        .with_icon(icon()?)
        .build()?;

    loop {
        // Wait for a window message or 250 ms, whichever comes first.
        // SAFETY: plain Win32 message pump on the thread that owns the icon.
        unsafe {
            MsgWaitForMultipleObjects(0, std::ptr::null(), 0, 250, QS_ALLINPUT);
            let mut msg: MSG = std::mem::zeroed();
            while PeekMessageW(&mut msg, std::ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                if msg.message == WM_QUIT {
                    return Ok(());
                }
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
        while let Ok(event) = MenuEvent::receiver().try_recv() {
            if event.id == *quit.id() {
                tracing::info!("quit from tray");
                on_quit();
                return Ok(());
            }
            if event.id == *open.id() {
                open_gui();
            }
        }
        match stop.recv_timeout(Duration::ZERO) {
            Ok(result) => return result,
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => return Ok(()),
        }
    }
}

fn open_gui() {
    let Some(path) = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join(GUI_EXE))) else {
        return;
    };
    if let Err(e) = std::process::Command::new(&path).spawn() {
        tracing::warn!("cannot start {}: {e}", path.display());
    }
}

/// A 32x32 icon drawn in code: a rounded blue tile with a 3x2 grid of keys.
fn icon() -> Result<Icon> {
    const N: usize = 32;
    let mut rgba = vec![0u8; N * N * 4];
    let inside_rounded = |x: i32, y: i32, x0: i32, y0: i32, x1: i32, y1: i32, r: i32| {
        if x < x0 || x > x1 || y < y0 || y > y1 {
            return false;
        }
        let cx = x.clamp(x0 + r, x1 - r);
        let cy = y.clamp(y0 + r, y1 - r);
        (x - cx).pow(2) + (y - cy).pow(2) <= r * r
    };
    for y in 0..N as i32 {
        for x in 0..N as i32 {
            let mut px = [0u8, 0, 0, 0];
            if inside_rounded(x, y, 1, 3, 30, 28, 5) {
                px = [0x1E, 0x3A, 0x8A, 0xFF];
                for row in 0..2 {
                    for col in 0..3 {
                        let (kx, ky) = (5 + col * 8, 8 + row * 9);
                        if inside_rounded(x, y, kx, ky, kx + 5, ky + 6, 1) {
                            px = [0x93, 0xC5, 0xFD, 0xFF];
                        }
                    }
                }
            }
            let i = (y as usize * N + x as usize) * 4;
            rgba[i..i + 4].copy_from_slice(&px);
        }
    }
    Ok(Icon::from_rgba(rgba, N as u32, N as u32)?)
}
