//! Make a Windows console show what hkm writes, and put it back afterwards.
//!
//! hkm writes UTF-8 (the banner's block letters, the │ ┌ └ gutter, → ✓ ▲) and
//! ANSI colour sequences. A Windows console does neither by default:
//!
//!   • its output code page is the OEM one (437, 850, …), so every multi-byte
//!     UTF-8 character comes out as two or three wrong ones — `│` as `Γöé`;
//!   • conhost on Windows 10 prints escape sequences literally unless the
//!     program turns on ENABLE_VIRTUAL_TERMINAL_PROCESSING.
//!
//! `enter` switches the console to UTF-8 and turns on VT processing for the
//! process's lifetime; `leave` restores both, because the code page belongs to
//! the console window, not the process — leaving it at 65001 would change how
//! every later program in that window prints. The PHP CLI hkm hands off to
//! runs in the same console between the two, and is shown correctly too.
//!
//! A no-op everywhere but Windows, and when stdout is not a console (a pipe or
//! a file gets the bytes unchanged either way).

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

const CP_UTF8: u32 = 65001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;

const k32 = if (is_windows) struct {
    const HANDLE = std.os.windows.HANDLE;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: u32) callconv(.winapi) c_int;
} else struct {};

var saved_cp: u32 = 0;
var saved_out_mode: ?u32 = null;
var saved_err_mode: ?u32 = null;

/// Whether ANSI sequences will be rendered rather than printed. True off
/// Windows; on Windows, true only when VT processing could be turned on for a
/// console stdout. prompt.init consults it before choosing colour.
pub var vt_out: bool = !is_windows;
pub var vt_err: bool = !is_windows;

pub fn enter() void {
    if (!is_windows) return;

    const cp = k32.GetConsoleOutputCP();
    // 0 means there is no console at all (a GUI parent, a service).
    if (cp != 0 and cp != CP_UTF8 and k32.SetConsoleOutputCP(CP_UTF8) != 0) saved_cp = cp;

    saved_out_mode = enableVt(std.Io.File.stdout().handle, &vt_out);
    saved_err_mode = enableVt(std.Io.File.stderr().handle, &vt_err);
}

pub fn leave() void {
    if (!is_windows) return;
    if (saved_cp != 0) {
        _ = k32.SetConsoleOutputCP(saved_cp);
        saved_cp = 0;
    }
    if (saved_out_mode) |m| _ = k32.SetConsoleMode(std.Io.File.stdout().handle, m);
    if (saved_err_mode) |m| _ = k32.SetConsoleMode(std.Io.File.stderr().handle, m);
    saved_out_mode = null;
    saved_err_mode = null;
}

/// Turn VT processing on for one console handle. Returns the mode to restore,
/// or null when nothing was changed (not a console, or already on).
fn enableVt(handle: std.os.windows.HANDLE, ok: *bool) ?u32 {
    var mode: u32 = 0;
    if (k32.GetConsoleMode(handle, &mode) == 0) return null; // a pipe or file
    if (mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING != 0) {
        ok.* = true;
        return null;
    }
    if (k32.SetConsoleMode(handle, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) return null;
    ok.* = true;
    return mode;
}
