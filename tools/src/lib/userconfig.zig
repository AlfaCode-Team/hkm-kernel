//! Persistent user config for the hkm launcher: `~/.config/hkm/config.env`
//! (`%LOCALAPPDATA%\HKM\config.env` on Windows).
//!
//! A tiny KEY=VALUE file (e.g. HKM_KERNEL_HOME=/opt/hkm-kernel). The launcher
//! LOADS it into the environment at startup, so values written by `hkm-config`
//! actually take effect for `hkm run`, the registry, and the PHP passthrough.
//! REAL process-environment values always win (a shell export overrides the file).

const std = @import("std");
const util = @import("util.zig");
const install_scope = @import("install_scope.zig");
const Io = std.Io;
const EnvMap = std.process.Environ.Map;
const Dir = std.Io.Dir;

const on_windows = @import("builtin").os.tag == .windows;

/// hkm's own per-user folder on Windows: `%LOCALAPPDATA%\HKM`.
///
/// Holds config.env and the `data\` registry. Deliberately NOT inside the
/// program folder (`%LOCALAPPDATA%\Programs\HKM`), so uninstalling or
/// reinstalling hkm never touches the user's settings or project list.
pub fn windowsAppDir(allocator: std.mem.Allocator, env: *EnvMap) ?[]const u8 {
    const local = env.get("LOCALAPPDATA") orelse return null;
    if (local.len == 0) return null;
    return std.fs.path.join(allocator, &.{ util.trimSlash(local), "HKM" }) catch null;
}

/// The directory holding config.env: `$XDG_CONFIG_HOME/hkm`, else
/// `%LOCALAPPDATA%\HKM` on Windows, else `~/.config/hkm`.
///
/// Does not apply the SUDO_USER redirect `path()` makes; uninstall only needs
/// the directory of the invoking user, which homeDir already resolves.
pub fn configDir(allocator: std.mem.Allocator, env: *EnvMap) ?[]const u8 {
    if (env.get("XDG_CONFIG_HOME")) |x| {
        if (x.len > 0) return std.fs.path.join(allocator, &.{ util.trimSlash(x), "hkm" }) catch null;
    }
    if (on_windows) {
        if (windowsAppDir(allocator, env)) |d| return d;
    }
    const home = install_scope.homeDir(allocator, env) orelse return null;
    return std.fs.path.join(allocator, &.{ home, ".config", "hkm" }) catch null;
}

/// Where `hkm-config check` puts the persistent registry (projects.json +
/// platform.json) when HKM_USERDATA_DIR is not set: `$XDG_DATA_HOME/hkm`, else
/// `%LOCALAPPDATA%\HKM\data` on Windows, else `~/.local/share/hkm`.
///
/// One definition, shared by hkm-config (which creates it) and uninstall
/// (which must preserve it), so the two cannot disagree.
pub fn defaultDataDir(allocator: std.mem.Allocator, env: *EnvMap) ?[]const u8 {
    if (env.get("XDG_DATA_HOME")) |x| {
        if (x.len > 0) return std.fs.path.join(allocator, &.{ util.trimSlash(x), "hkm" }) catch null;
    }
    if (on_windows) {
        if (windowsAppDir(allocator, env)) |d| return std.fs.path.join(allocator, &.{ d, "data" }) catch null;
    }
    // install_scope.homeDir, not env HOME: under `sudo` HOME is root's.
    const home = install_scope.homeDir(allocator, env) orelse return null;
    return std.fs.path.join(allocator, &.{ home, ".local", "share", "hkm" }) catch null;
}

/// Absolute path to the config file, honouring XDG_CONFIG_HOME then HOME
/// (`%LOCALAPPDATA%\HKM\config.env` on Windows).
///
/// Under `sudo`, HOME is root's (/root) but the config was written by the
/// invoking user — so `sudo hkm --dev` would otherwise lose HKM_DEV_HOME and
/// everything else in config.env. When SUDO_USER is set we resolve the config in
/// that user's home instead, so a privileged run (e.g. editing /etc/hosts) still
/// sees the same configuration as a normal run.
pub fn path(allocator: std.mem.Allocator, env: *EnvMap) !?[]const u8 {
    if (!on_windows) {
        if (env.get("SUDO_USER")) |user| {
            if (util.sudoUserHome(allocator, user)) |h| {
                return try std.fmt.allocPrint(allocator, "{s}/.config/hkm/config.env", .{h});
            }
        }
    }
    const dir = configDir(allocator, env) orelse return null;
    return try std.fs.path.join(allocator, &.{ dir, "config.env" });
}

/// Move a pre-1.22.6 Windows config to `%LOCALAPPDATA%\HKM`. Runs at most once.
///
/// Up to 1.22.5 the Windows launcher used the Linux layout under the home
/// folder: `%USERPROFILE%\.config\hkm\config.env`, and `hkm-config check`
/// pinned the registry at `%USERPROFILE%\.local\share\hkm`. When the new
/// config file does not exist yet but the old one does, this moves it - and,
/// if it pins the registry at that old default, moves projects.json and
/// platform.json to `%LOCALAPPDATA%\HKM\data` and repoints the pin.
///
/// Best-effort and conservative: a registry file that cannot be moved leaves
/// the pin at the old folder (which still works), and the old config is only
/// deleted after the new one is written.
pub fn migrateLegacyWindows(allocator: std.mem.Allocator, io: Io, env: *EnvMap) void {
    if (!on_windows) return;
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return;

    const app = windowsAppDir(allocator, env) orelse return;
    const new_cfg = std.fs.path.join(allocator, &.{ app, "config.env" }) catch return;
    if (util.fileExists(io, new_cfg)) return;

    const home = env.get("USERPROFILE") orelse env.get("HOME") orelse return;
    if (home.len == 0) return;
    const old_cfg_dir = std.fs.path.join(allocator, &.{ home, ".config", "hkm" }) catch return;
    const old_cfg = std.fs.path.join(allocator, &.{ old_cfg_dir, "config.env" }) catch return;
    const cwd = Dir.cwd();
    const content = cwd.readFileAlloc(io, old_cfg, allocator, .limited(64 * 1024)) catch return;

    const old_data = std.fs.path.join(allocator, &.{ home, ".local", "share", "hkm" }) catch return;
    const new_data = std.fs.path.join(allocator, &.{ app, "data" }) catch return;

    cwd.createDirPath(io, app) catch return;

    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (std.mem.eql(u8, key, "HKM_USERDATA_DIR") and install_scope.samePath(val, old_data) and
                moveRegistry(allocator, io, old_data, new_data))
            {
                out.print(allocator, "HKM_USERDATA_DIR={s}\n", .{new_data}) catch return;
                continue;
            }
        }
        out.appendSlice(allocator, line) catch return;
        out.append(allocator, '\n') catch return;
    }

    cwd.writeFile(io, .{ .sub_path = new_cfg, .data = out.items }) catch return;
    cwd.deleteFile(io, old_cfg) catch {};
    // Only removes the folders when empty: anything else a user put there stays.
    cwd.deleteDir(io, old_cfg_dir) catch {};
}

/// Move projects.json and platform.json from `from` to `to`. True when `to`
/// now holds every file `from` had (a file already at `to` is kept, not
/// overwritten). Removes `from` when that leaves it empty.
fn moveRegistry(allocator: std.mem.Allocator, io: Io, from: []const u8, to: []const u8) bool {
    const cwd = Dir.cwd();
    cwd.createDirPath(io, to) catch return false;
    for ([_][]const u8{ "projects.json", "platform.json" }) |name| {
        const src = std.fs.path.join(allocator, &.{ from, name }) catch return false;
        const dst = std.fs.path.join(allocator, &.{ to, name }) catch return false;
        if (!util.fileExists(io, src)) continue;
        if (!util.fileExists(io, dst)) {
            const data = cwd.readFileAlloc(io, src, allocator, .limited(8 * 1024 * 1024)) catch return false;
            cwd.writeFile(io, .{ .sub_path = dst, .data = data }) catch return false;
        }
        cwd.deleteFile(io, src) catch {};
    }
    cwd.deleteDir(io, from) catch {};
    return true;
}

/// Sentinel variable recording which keys in `env` came from the CONFIG FILE
/// rather than from the real process environment.
///
/// The distinction matters because the two carry different authority. A real
/// `export HKM_KERNEL_HOME=…` is this invocation's explicit instruction. A value
/// in config.env is a machine-wide default that BOTH the system launcher
/// (/usr/bin/hkm) and a user launcher (~/.local/bin/hkm) read — so treating it
/// as an override let whichever installer wrote it last silently redirect the
/// other install's kernel. Resolution (lib/kernel.zig) demotes a file-sourced
/// pin below self-location for exactly that reason, and needs this to tell them
/// apart after load() has flattened both into one map.
pub const file_keys_marker = "HKM_CONFIG_FILE_KEYS";

/// Load KEY=VALUE lines into `env`, WITHOUT overriding keys already set in the
/// real environment. Silently no-ops if the file is absent. Best-effort.
///
/// Also records the loaded keys under `file_keys_marker`, so a later reader can
/// ask whether a value was the operator's explicit export or just the config
/// file's default. See `isFileSourced`.
pub fn load(allocator: std.mem.Allocator, io: Io, env: *EnvMap) void {
    migrateLegacyWindows(allocator, io, env);
    const cfg = (path(allocator, env) catch return) orelse return;
    const content = Dir.cwd().readFileAlloc(io, cfg, allocator, .limited(64 * 1024)) catch return;

    var sourced: std.ArrayList(u8) = .empty;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0) continue;
        // Process env wins — only fill in what isn't already set.
        if (env.get(key) != null) continue;
        env.put(key, val) catch continue;

        if (sourced.items.len > 0) sourced.append(allocator, ',') catch {};
        sourced.appendSlice(allocator, key) catch {};
    }

    if (sourced.items.len > 0) env.put(file_keys_marker, sourced.items) catch {};
}

/// Did `key`'s current value in `env` come from the config file?
///
/// False for a key the operator exported themselves (load() skips those), and
/// false in any process that never called load().
pub fn isFileSourced(env: *EnvMap, key: []const u8) bool {
    const list = env.get(file_keys_marker) orelse return false;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// Read a single key from the config file (not the environment). Null if absent.
pub fn get(allocator: std.mem.Allocator, io: Io, env: *EnvMap, key: []const u8) !?[]const u8 {
    const cfg = (try path(allocator, env)) orelse return null;
    const content = Dir.cwd().readFileAlloc(io, cfg, allocator, .limited(64 * 1024)) catch return null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), key)) {
            return try allocator.dupe(u8, std.mem.trim(u8, line[eq + 1 ..], " \t"));
        }
    }
    return null;
}

/// Set (insert or replace) KEY=VALUE in the config file, preserving other keys.
pub fn set(allocator: std.mem.Allocator, io: Io, env: *EnvMap, key: []const u8, value: []const u8) !void {
    const cfg = (try path(allocator, env)) orelse return error.MissingHome;
    if (std.fs.path.dirname(cfg)) |dir| try Dir.cwd().createDirPath(io, dir);

    var out: std.ArrayList(u8) = .empty;
    var replaced = false;

    if (Dir.cwd().readFileAlloc(io, cfg, allocator, .limited(64 * 1024))) |content| {
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, "\r");
            if (line.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=');
            if (eq != null and std.mem.eql(u8, std.mem.trim(u8, line[0..eq.?], " \t"), key)) {
                try out.appendSlice(allocator, key);
                try out.append(allocator, '=');
                try out.appendSlice(allocator, value);
                try out.append(allocator, '\n');
                replaced = true;
            } else {
                try out.appendSlice(allocator, line);
                try out.append(allocator, '\n');
            }
        }
    } else |_| {}

    if (!replaced) {
        try out.appendSlice(allocator, key);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, value);
        try out.append(allocator, '\n');
    }
    try Dir.cwd().writeFile(io, .{ .sub_path = cfg, .data = out.items });
    // Owner-only: this file may later hold overrides an operator considers private.
    @import("util.zig").chmod600(io, cfg);
}

/// Remove KEY from the config file, preserving every other line. Returns true
/// when a line was actually removed.
///
/// The counterpart to `set`, and needed for one specific repair: a stale
/// `HKM_KERNEL_HOME` pointing at an install that no longer exists (or at the
/// OTHER scope's kernel). Repointing it perpetuates a machine-wide pin that
/// both launchers read; deleting it hands resolution back to self-location,
/// where each launcher finds its own kernel and neither can affect the other.
pub fn unset(allocator: std.mem.Allocator, io: Io, env: *EnvMap, key: []const u8) !bool {
    const cfg = (try path(allocator, env)) orelse return error.MissingHome;

    const content = Dir.cwd().readFileAlloc(io, cfg, allocator, .limited(64 * 1024)) catch return false;

    var out: std.ArrayList(u8) = .empty;
    var removed = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=');
        if (eq != null and std.mem.eql(u8, std.mem.trim(u8, line[0..eq.?], " \t"), key)) {
            removed = true;
            continue;
        }
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
    if (!removed) return false;

    try Dir.cwd().writeFile(io, .{ .sub_path = cfg, .data = out.items });
    @import("util.zig").chmod600(io, cfg);
    return true;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "isFileSourced separates a config default from an explicit export" {
    // The whole point: a value the operator exported is this invocation's
    // instruction, while a value from config.env is a machine-wide default that
    // BOTH launchers read. Conflating them let a user install's pin redirect the
    // system launcher's kernel.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();

    try env.put(file_keys_marker, "HKM_KERNEL_HOME,HKM_USERDATA_DIR");

    try std.testing.expect(isFileSourced(&env, "HKM_KERNEL_HOME"));
    try std.testing.expect(isFileSourced(&env, "HKM_USERDATA_DIR"));
    try std.testing.expect(!isFileSourced(&env, "HKM_DEV_HOME"));
    // A prefix of a listed key must not match — splitting on ',' is what makes
    // that true, and a substring search would not.
    try std.testing.expect(!isFileSourced(&env, "HKM_KERNEL"));
}

test "isFileSourced is false when nothing was loaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("HKM_KERNEL_HOME", "/opt/hkm-kernel");

    // No marker → the value can only have come from the real environment.
    try std.testing.expect(!isFileSourced(&env, "HKM_KERNEL_HOME"));
}

test "windows: config and registry live under %LOCALAPPDATA%\\HKM, not the home folder" {
    if (!on_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");
    try env.put("USERPROFILE", "C:\\Users\\me");
    // Git Bash sets HOME; it must not pull the config back into the home folder.
    try env.put("HOME", "C:\\Users\\me");

    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Local\\HKM\\config.env", (try path(a, &env)).?);
    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Local\\HKM", configDir(a, &env).?);
    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Local\\HKM\\data", defaultDataDir(a, &env).?);
}

test "windows: an explicit XDG_* still wins over %LOCALAPPDATA%" {
    if (!on_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");
    try env.put("XDG_CONFIG_HOME", "D:\\cfg");
    try env.put("XDG_DATA_HOME", "D:\\data");

    try std.testing.expectEqualStrings("D:\\cfg\\hkm\\config.env", (try path(a, &env)).?);
    try std.testing.expectEqualStrings("D:\\data\\hkm", defaultDataDir(a, &env).?);
}

test "windows: no LOCALAPPDATA falls back to the home folder" {
    if (!on_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("USERPROFILE", "C:\\Users\\me");

    try std.testing.expectEqualStrings("C:\\Users\\me\\.config\\hkm\\config.env", (try path(a, &env)).?);
}

test "posix: config and registry keep the XDG layout" {
    if (on_windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("HOME", "/home/me");
    // LOCALAPPDATA means nothing off Windows, even if something exported it.
    try env.put("LOCALAPPDATA", "/tmp/x");

    try std.testing.expectEqualStrings("/home/me/.config/hkm/config.env", (try path(a, &env)).?);
    try std.testing.expectEqualStrings("/home/me/.local/share/hkm", defaultDataDir(a, &env).?);
}
