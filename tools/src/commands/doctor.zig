//! `hkm doctor` — the single authority on "can this machine run the kernel?".
//!
//! Installing is deliberately unconditional: `tools/install.sh` only copies
//! files into your home and never demands PHP, composer or an administrator.
//! That trade means SOMETHING has to tell you what is still missing, in one
//! place, with the command to fix each item. This is that something.
//!
//! It walks every requirement the kernel actually has, in the order they matter:
//!
//!   Launcher       this binary, whether its dir is on PATH, and whether another
//!                  `hkm` earlier on PATH would shadow it
//!   Kernel         the kernel root, its PHP CLI, the first-party modules/
//!                  path-repositories, and vendor/autoload.php
//!   Configuration  ~/.config/hkm/config.env, a STALE HKM_KERNEL_HOME pin, the
//!                  userdata dir and the project registry
//!   Tooling        php, composer, git, node/npm — each with what needs it
//!   PHP runtime    version, required extensions, a PDO driver (asked of PHP
//!                  itself via a `php -r` preflight, so it reflects the exact
//!                  runtime a project will use rather than a guess)
//!
//! Exit code is 0 only when every HARD requirement passes, so it works as a CI
//! gate. Soft findings (no git, no node, PATH not set up) warn and do not fail.

const std = @import("std");
const builtin = @import("builtin");
const run_cmd = @import("run.zig");
const envfile = @import("../lib/env_file.zig");
const plugin_env = @import("../lib/plugin_env.zig");
const registry = @import("../lib/registry.zig");
const services = @import("../lib/services.zig");
const install_scope = @import("../lib/install_scope.zig");
const kernel = @import("../lib/kernel.zig");
const prompt = @import("../lib/prompt.zig");
const userconfig = @import("../lib/userconfig.zig");
const util = @import("../lib/util.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// Accumulates findings so the run never stops at the first problem — someone
/// with three things missing should learn all three from one command.
const Report = struct {
    hard: std.ArrayList([]const u8) = .empty,
    soft: std.ArrayList([]const u8) = .empty,
    allocator: std.mem.Allocator,

    fn fail(self: *Report, fix: []const u8) void {
        self.hard.append(self.allocator, fix) catch {};
    }
    fn hint(self: *Report, fix: []const u8) void {
        self.soft.append(self.allocator, fix) catch {};
    }
};

/// Everything the run prints, captured as it goes.
///
/// `hkm doctor` is the one command another program most wants to read — a
/// deploy gate, a provisioning script, a CI job — and box drawing is not an
/// interface. So every line goes through here: in human mode each call
/// forwards straight to `prompt`, so the text output is what it always was,
/// and `--json` prints the same findings as data instead.
const Out = struct {
    allocator: std.mem.Allocator,
    json: bool,
    sections: std.ArrayList(Section) = .empty,

    const Item = struct { key: []const u8, value: []const u8 };
    const Section = struct {
        name: []const u8,
        items: std.ArrayList(Item) = .empty,
        notes: std.ArrayList([]const u8) = .empty,
    };

    fn init(allocator: std.mem.Allocator, json: bool) Out {
        return .{ .allocator = allocator, .json = json };
    }

    fn current(self: *Out) *Section {
        if (self.sections.items.len == 0) {
            self.sections.append(self.allocator, .{ .name = "" }) catch {};
        }
        return &self.sections.items[self.sections.items.len - 1];
    }

    fn intro(self: *Out, title: []const u8) void {
        if (!self.json) prompt.intro(title);
    }
    fn blank(self: *Out) void {
        if (!self.json) prompt.blank();
    }
    fn section(self: *Out, name: []const u8) void {
        self.sections.append(self.allocator, .{ .name = name }) catch {};
        if (!self.json) prompt.section(name);
    }
    fn item(self: *Out, key: []const u8, value: []const u8) void {
        self.current().items.append(self.allocator, .{ .key = key, .value = value }) catch {};
        if (!self.json) prompt.item(key, value);
    }
    fn note(self: *Out, text: []const u8) void {
        self.current().notes.append(self.allocator, text) catch {};
    }
    fn warn(self: *Out, text: []const u8) void {
        self.note(text);
        if (!self.json) prompt.warn(text);
    }
    fn err(self: *Out, text: []const u8) void {
        self.note(text);
        if (!self.json) prompt.err(text);
    }
    fn ok(self: *Out, text: []const u8) void {
        self.note(text);
        if (!self.json) prompt.ok(text);
    }
    /// A table is rows of cells in human mode and one item per row in JSON,
    /// keyed by the row's first non-empty cell — enough for a consumer to find
    /// the install it cares about without inventing a second schema for it.
    fn table(self: *Out, headers: []const []const u8, rows: []const []const []const u8) void {
        for (rows) |row| {
            var key: []const u8 = "";
            var value: std.ArrayList(u8) = .empty;
            for (row, 0..) |cell, i| {
                const trimmed = std.mem.trim(u8, cell, " ");
                if (key.len == 0 and trimmed.len > 0 and i > 0) {
                    key = trimmed;
                    continue;
                }
                if (trimmed.len == 0) continue;
                if (value.items.len > 0) value.appendSlice(self.allocator, " · ") catch {};
                value.appendSlice(self.allocator, trimmed) catch {};
            }
            if (key.len > 0) self.item(key, value.items) else self.current().items.append(
                self.allocator,
                .{ .key = "row", .value = value.items },
            ) catch {};
        }
        if (!self.json) prompt.table(self.allocator, headers, rows);
    }

    /// The JSON document. `php` is the preflight's own object, spliced in raw
    /// because PHP is the only thing that can answer those questions and it
    /// already answers them in JSON.
    fn emit(self: *Out, io: Io, rep: *const Report, php_json: ?[]const u8, failed: bool) void {
        var buf: std.ArrayList(u8) = .empty;
        const a = self.allocator;
        buf.appendSlice(a, "{\n  \"tool\": \"hkm doctor\",\n  \"ok\": ") catch {};
        buf.appendSlice(a, if (failed) "false" else "true") catch {};
        buf.appendSlice(a, ",\n  \"sections\": [") catch {};
        for (self.sections.items, 0..) |sec, si| {
            if (si > 0) buf.appendSlice(a, ",") catch {};
            buf.appendSlice(a, "\n    { \"name\": ") catch {};
            util.appendJsonString(a, &buf, sec.name) catch {};
            buf.appendSlice(a, ", \"items\": [") catch {};
            for (sec.items.items, 0..) |it, ii| {
                if (ii > 0) buf.appendSlice(a, ", ") catch {};
                buf.appendSlice(a, "{ \"key\": ") catch {};
                util.appendJsonString(a, &buf, it.key) catch {};
                buf.appendSlice(a, ", \"value\": ") catch {};
                util.appendJsonString(a, &buf, it.value) catch {};
                buf.appendSlice(a, " }") catch {};
            }
            buf.appendSlice(a, "], \"notes\": [") catch {};
            for (sec.notes.items, 0..) |n, ni| {
                if (ni > 0) buf.appendSlice(a, ", ") catch {};
                util.appendJsonString(a, &buf, n) catch {};
            }
            buf.appendSlice(a, "] }") catch {};
        }
        buf.appendSlice(a, "\n  ],\n  \"php\": ") catch {};
        buf.appendSlice(a, php_json orelse "null") catch {};
        buf.appendSlice(a, ",\n  \"must_fix\": [") catch {};
        for (rep.hard.items, 0..) |f, i| {
            if (i > 0) buf.appendSlice(a, ", ") catch {};
            util.appendJsonString(a, &buf, f) catch {};
        }
        buf.appendSlice(a, "],\n  \"worth_fixing\": [") catch {};
        for (rep.soft.items, 0..) |f, i| {
            if (i > 0) buf.appendSlice(a, ", ") catch {};
            util.appendJsonString(a, &buf, f) catch {};
        }
        buf.appendSlice(a, "]\n}\n") catch {};
        std.Io.File.stdout().writeStreamingAll(io, buf.items) catch {};
    }
};

const OK = "OK";
const MISSING = "MISSING";

fn mark(present: bool) []const u8 {
    return if (present) OK else MISSING;
}

// findOnPath / countOnPath now live in lib/util.zig — doctor, version and the
// passthrough diagnostic in main.zig all needed the same walk, and three copies
// of "which binary would actually run" is three chances to disagree.
const findOnPath = util.findOnPath;
const countOnPath = util.countOnPath;

fn dirOnPath(env: *EnvMap, dir: []const u8) bool {
    return util.dirOnPath(env, dir);
}

/// Whether an `hkm` found on PATH is a WRAPPER SCRIPT that execs the launcher
/// living in `own_dir` — i.e. this binary is reachable as `hkm` even though its
/// own directory is not itself a PATH entry.
///
/// Two shipped installs are wrapper-based on purpose, because the launcher
/// self-locates its kernel from its own executable path and must therefore stay
/// where it was installed (see tools/install-macos.sh's header):
///
///   HKM.app          ~/.local/bin/hkm  ->  /Applications/HKM.app/Contents/MacOS/hkm
///   Homebrew         <prefix>/bin/hkm  ->  <prefix>/Cellar/hkm/<ver>/libexec/bin/hkm
///
/// Judging those by `dirOnPath` alone reported "on PATH: NO" on an install that
/// works perfectly, and then advised adding the REAL directory to PATH. For the
/// Homebrew layout that advice is worse than useless: the Cellar path it names
/// is version-scoped, so following it breaks at the next `brew upgrade`.
fn wrapperOnPathTargets(allocator: std.mem.Allocator, io: Io, env: *EnvMap, own_dir: []const u8) bool {
    const on_path = findOnPath(allocator, io, env, "hkm") orelse return false;
    const own_exe = std.fs.path.join(allocator, &.{ own_dir, install_scope.launcher_name }) catch return false;
    return util.leadsTo(allocator, io, on_path, own_exe);
}

/// The PHP preflight. A single `-r` program so `hkm doctor` needs no files on
/// disk. Prints a table and exits non-zero on a hard failure.
const preflight =
    \\$reqPhp = '8.4.1';
    \\$okPhp  = version_compare(PHP_VERSION, $reqPhp, '>=');
    \\printf("  php %-13s runtime %s (need >= %s) [%s]\n", '', PHP_VERSION, $reqPhp, $okPhp ? 'OK' : 'FAIL');
    \\$required = ['json','mbstring','ctype','tokenizer','filter','pdo','openssl','curl','fileinfo'];
    \\$missing = [];
    \\foreach ($required as $e) {
    \\    $has = extension_loaded($e);
    \\    if (!$has) $missing[] = $e;
    \\    printf("  ext-%-11s %s\n", $e, $has ? 'OK' : 'MISSING <-- required');
    \\}
    \\$drivers = class_exists('PDO') ? PDO::getAvailableDrivers() : [];
    \\$hasDriver = (bool) array_intersect(['mysql','pgsql','sqlite','sqlsrv'], $drivers);
    \\printf("  pdo-driver     %s (%s)\n", $hasDriver ? 'OK' : 'MISSING <-- need one', $drivers ? implode(',', $drivers) : 'none');
    \\$ml = ini_get('memory_limit');
    \\printf("  memory_limit   %s\n", $ml === false ? 'unknown' : $ml);
    \\$optional = [
    \\  'redis'      => 'RedisCache plugin (cache + queue)',
    \\  'swoole'     => 'Swoole HTTP server (api face)',
    \\  'openswoole' => 'OpenSwoole HTTP server (api face)',
    \\  'gd'         => 'image processing',
    \\  'intl'       => 'i18n / locale formatting',
    \\  'zip'        => 'archive support',
    \\  'sodium'     => 'modern crypto (recommended)',
    \\  'opcache'    => 'production performance',
    \\];
    \\echo "\n  optional:\n";
    \\// extension_loaded() matches the name PHP REGISTERED, and OPcache registers
    \\// itself as "Zend OPcache" — so extension_loaded('opcache') is false on every
    \\// machine that has it. Compare against the real list instead, or this reports
    \\// the one setting that matters most for production as missing, always.
    \\$loadedNames = array_map('strtolower', get_loaded_extensions());
    \\$isLoaded = static function (string $e) use ($loadedNames): bool {
    \\    if (in_array(strtolower($e), $loadedNames, true)) { return true; }
    \\    return strtolower($e) === 'opcache' && in_array('zend opcache', $loadedNames, true);
    \\};
    \\// On native Windows: OpenSwoole has no build at all, and Swoole's (6.x,
    \\// on IOCP) has the coroutine server but not the multi-process
    \\// Swoole\\Http\\Server. app/swoole/index.php (1.22.7+) falls back to the
    \\// coroutine one there; say what that means rather than "ready".
    \\$win = PHP_OS_FAMILY === 'Windows';
    \\foreach ($optional as $e => $why) {
    \\    $state = $isLoaded($e) ? 'present' : 'absent';
    \\    if ($win && $e === 'openswoole' && $state === 'absent') {
    \\        $why .= ' -- no Windows build; swoole is the Windows one';
    \\    } elseif ($win && $e === 'swoole' && $state === 'present' && !class_exists('Swoole\\Http\\Server')) {
    \\        $why .= ' -- Windows build: app/swoole/index.php runs as ONE process (coroutine server)';
    \\    } elseif ($win && $e === 'swoole' && $state === 'absent') {
    \\        $why .= ' -- install.bat or the .msi adds it';
    \\    }
    \\    if ($e === 'opcache' && $state === 'present' && !filter_var(ini_get('opcache.enable'), FILTER_VALIDATE_BOOL)) {
    \\        $state = 'OFF';
    \\        $why   = 'production performance -- loaded but opcache.enable=0';
    \\    }
    \\    printf("  ext-%-11s %-9s %s\n", $e, $state, $why);
    \\}
    \\exit((!$okPhp || $missing || !$hasDriver) ? 1 : 0);
;

/// The same questions, answered as one JSON object.
///
/// A second program rather than a reformat of the first: the human table is
/// read top to bottom and the JSON is read by key, and trying to make one
/// string do both is how a table ends up with quotes in it.
const preflight_json =
    \\$req = '8.4.1';
    \\$required = ['json','mbstring','ctype','tokenizer','filter','pdo','openssl','curl','fileinfo'];
    \\$missing = [];
    \\foreach ($required as $e) { if (!extension_loaded($e)) $missing[] = $e; }
    \\$drivers = class_exists('PDO') ? PDO::getAvailableDrivers() : [];
    \\$hasDriver = (bool) array_intersect(['mysql','pgsql','sqlite','sqlsrv'], $drivers);
    \\$loaded = array_map('strtolower', get_loaded_extensions());
    \\$isLoaded = static function (string $e) use ($loaded): bool {
    \\    if (in_array(strtolower($e), $loaded, true)) { return true; }
    \\    return strtolower($e) === 'opcache' && in_array('zend opcache', $loaded, true);
    \\};
    \\$optional = [];
    \\foreach (['redis','swoole','openswoole','gd','intl','zip','sodium','opcache'] as $e) {
    \\    $state = $isLoaded($e) ? 'present' : 'absent';
    \\    if ($e === 'opcache' && $state === 'present' && !filter_var(ini_get('opcache.enable'), FILTER_VALIDATE_BOOL)) {
    \\        $state = 'off';
    \\    }
    \\    $optional[$e] = $state;
    \\}
    \\echo json_encode([
    \\    'version' => PHP_VERSION,
    \\    'required_version' => $req,
    \\    'version_ok' => version_compare(PHP_VERSION, $req, '>='),
    \\    'missing_extensions' => array_values($missing),
    \\    'pdo_drivers' => array_values($drivers),
    \\    'memory_limit' => ini_get('memory_limit'),
    \\    'optional' => $optional,
    \\], JSON_UNESCAPED_SLASHES);
    \\exit((!version_compare(PHP_VERSION, $req, '>=') || $missing || !$hasDriver) ? 1 : 0);
;

fn phpBin(allocator: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    if (env.get("HKM_PHP_BIN")) |v| return allocator.dupe(u8, v);
    return allocator.dupe(u8, "php");
}

/// Run a command and return its trimmed stdout, or null if it could not run or
/// exited non-zero. Used for the small interrogations — `php-fpm -v`, `pgrep`.
fn capture(allocator: std.mem.Allocator, io: Io, env: *EnvMap, argv: []const []const u8) ?[]const u8 {
    const res = std.process.run(allocator, io, .{ .argv = argv, .environ_map = env }) catch return null;
    switch (res.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// "PHP 8.4.3 (fpm-fcgi) (built: …)" → "8.4.3".
fn versionFromBanner(line: []const u8) ?[]const u8 {
    const after = std.mem.indexOf(u8, line, "PHP ") orelse return null;
    const rest = line[after + 4 ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) : (end += 1) {}
    return if (end == 0) null else rest[0..end];
}

/// Major.minor only — a patch bump does not require anything of an operator.
fn sameSeries(a: []const u8, b: []const u8) bool {
    var ita = std.mem.splitScalar(u8, a, '.');
    var itb = std.mem.splitScalar(u8, b, '.');
    const a1 = ita.next() orelse return false;
    const b1 = itb.next() orelse return false;
    if (!std.mem.eql(u8, a1, b1)) return false;
    const a2 = ita.next() orelse return true;
    const b2 = itb.next() orelse return true;
    return std.mem.eql(u8, a2, b2);
}

/// Where a running process's executable lives, when the OS will say.
fn exePathOf(allocator: std.mem.Allocator, io: Io, env: *EnvMap, pid: []const u8) ?[]const u8 {
    if (builtin.os.tag == .linux) {
        const link = std.fmt.allocPrint(allocator, "/proc/{s}/exe", .{pid}) catch return null;
        return util.linkTarget(allocator, io, link);
    }
    // macOS has no /proc. `ps -o comm=` prints the full path the process was
    // started from, which is exactly the question being asked.
    return capture(allocator, io, env, &.{ "ps", "-o", "comm=", "-p", pid });
}

/// php-fpm: is one running, and is it still the PHP this machine has?
///
/// This is here because of a failure that costs a whole afternoon and gives no
/// useful error: `brew upgrade php` replaces the binary under a version-scoped
/// Cellar path, the RUNNING master keeps serving from the old one, and every
/// site answers 500 with nothing in its own log to explain it. `php -v` looks
/// perfect the whole time, which is why a doctor that only asks the CLI cannot
/// see it.
fn fpmSection(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    out: *Out,
    rep: *Report,
    cli_version: ?[]const u8,
) !void {
    if (builtin.os.tag == .windows) return;

    out.section("PHP-FPM");

    const bin = findOnPath(allocator, io, env, "php-fpm") orelse blk: {
        for ([_][]const u8{
            "/opt/homebrew/sbin/php-fpm",
            "/usr/local/sbin/php-fpm",
            "/usr/sbin/php-fpm",
        }) |candidate| {
            if (util.fileExists(io, candidate)) break :blk candidate;
        }
        break :blk null;
    };

    const pids_raw = capture(allocator, io, env, &.{ "pgrep", "-x", "php-fpm" });
    var pids: std.ArrayList([]const u8) = .empty;
    if (pids_raw) |raw| {
        var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
        while (it.next()) |pid| try pids.append(allocator, pid);
    }

    if (bin == null and pids.items.len == 0) {
        out.item("php-fpm", "absent — not installed, and nothing running (fine for the dev server)");
        return;
    }

    out.item("php-fpm", bin orelse "not on PATH");
    out.item("running", if (pids.items.len == 0)
        "no — nothing to restart"
    else
        try std.fmt.allocPrint(allocator, "yes — {d} process(es)", .{pids.items.len}));

    const installed_version: ?[]const u8 = if (bin) |b| blk: {
        const banner = capture(allocator, io, env, &.{ b, "-v" }) orelse break :blk null;
        break :blk versionFromBanner(banner);
    } else null;
    if (installed_version) |v| out.item("fpm version", v);

    // Two runtimes on one machine is its own hazard — different extensions,
    // different php.ini — and it is true whether or not a master is up, so it
    // is reported before the liveness checks that need one.
    if (cli_version) |cli| {
        if (installed_version) |fpmv| {
            if (!sameSeries(cli, fpmv)) {
                out.warn(try std.fmt.allocPrint(
                    allocator,
                    "the php CLI is {s} and php-fpm is {s} — two runtimes, two sets of extensions and two php.ini files",
                    .{ cli, fpmv },
                ));
                rep.hint("make the CLI and php-fpm the same PHP, or expect them to disagree about extensions");
            }
        }
    }

    if (pids.items.len == 0) return;

    // The decisive check: the binary the RUNNING master was started from. If it
    // is gone, an upgrade moved out from under it.
    if (exePathOf(allocator, io, env, pids.items[0])) |exe| {
        const alive = util.fileExists(io, exe);
        out.item("running from", if (alive)
            exe
        else
            try std.fmt.allocPrint(allocator, "{s} — THAT FILE IS GONE", .{exe}));
        if (!alive) {
            out.warn("php-fpm is serving from a binary that no longer exists — an upgrade replaced it underneath.");
            rep.fail("restart php-fpm — until you do, every site it serves answers 500 (macOS: brew services restart php)");
            return;
        }
    }

    // A running master predating its own config is the second half of the same
    // story, and nothing on the machine says so either.
    out.item("note", "a running master keeps the binary, php.ini and pool config it started with — restart it after any PHP change");
}

/// Is `key` ACTIVELY set in this .env, and does it have a value?
///
/// `plugin_env.hasKey` deliberately counts a commented entry as present — it
/// answers "has a seed already put this knob in front of someone", which is the
/// right question when seeding and the wrong one here. The boot reads values,
/// not intentions: `# KEY=x` is not set, and `KEY=` is set to nothing, which
/// for a required key fails just as hard and much more confusingly.
const KeyState = enum { absent, empty, set };

fn envKeyState(content: []const u8, key: []const u8) KeyState {
    var it = std.mem.splitScalar(u8, content, '\n');
    var state: KeyState = .absent;
    while (it.next()) |line| {
        const asg = envfile.assignment(line) orelse continue;
        if (!asg.active or !std.mem.eql(u8, asg.key, key)) continue;
        // Last active assignment wins, exactly as the loader reads it.
        state = if (std.mem.trim(u8, asg.value, " \"'\t\r").len == 0) .empty else .set;
    }
    return state;
}

/// `--project`: the checks that are about one project rather than the machine.
///
/// Everything here is a failure that has actually cost someone a morning: an
/// env key a plugin declares and the project never set (the boot fails, loudly
/// but late), BOOT_CACHE unset under FPM (every request recompiles every
/// manifest), a project the registry does not know (so `hkm run <name>` cannot
/// find it), domains edited in proj.json and never registered.
fn projectSection(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    out: *Out,
    rep: *Report,
    target: []const u8,
) !void {
    out.section("Project");

    const root = (try services.resolveRoot(allocator, io, env, target)) orelse {
        out.item("project", if (target.len == 0) "." else target);
        out.err("no project there — a project is a directory holding proj.json");
        rep.fail(try std.fmt.allocPrint(
            allocator,
            "point --project at a project directory or a registered name (hkm list shows them)",
            .{},
        ));
        return;
    };
    out.item("root", root);

    const autoload = try std.fmt.allocPrint(allocator, "{s}/vendor/autoload.php", .{root});
    const has_vendor = util.fileExists(io, autoload);
    out.item("vendor/autoload.php", if (has_vendor) OK else "MISSING — run hkm ppkg install");
    if (!has_vendor) rep.fail("hkm ppkg install in the project — nothing boots without vendor/autoload.php");

    // ── .env, and what the enabled plugins require of it ────────────────────
    const env_path = try std.fmt.allocPrint(allocator, "{s}/.env", .{root});
    const env_content: ?[]const u8 = blk: {
        const f = envfile.read(allocator, io, root) catch break :blk null;
        break :blk f.content;
    };
    out.item(".env", if (env_content != null) OK else "MISSING — the boot reads it for every declared key");
    if (env_content == null) {
        rep.fail(try std.fmt.allocPrint(allocator, "create {s} — plugins declare keys the boot requires", .{env_path}));
    }

    const plugins_dir = try std.fmt.allocPrint(allocator, "{s}/plugins", .{root});
    var missing_required: std.ArrayList([]const u8) = .empty;
    var missing_defaulted: usize = 0;
    var plugin_count: usize = 0;
    if (Dir.cwd().openDir(io, plugins_dir, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const name = try allocator.dupe(u8, entry.name);
            const vars = plugin_env.readVars(allocator, io, plugins_dir, name) catch continue;
            plugin_count += 1;
            for (vars) |v| {
                const state = if (env_content) |c| envKeyState(c, v.key) else .absent;
                if (state == .set) continue;
                if (v.required and v.default == null) {
                    try missing_required.append(allocator, try std.fmt.allocPrint(
                        allocator,
                        "{s} ({s}, declared by {s})",
                        .{ v.key, if (state == .empty) "set but EMPTY" else "absent", name },
                    ));
                } else if (state == .absent) {
                    missing_defaulted += 1;
                }
            }
        }
    } else |_| {}
    out.item("plugins", try std.fmt.allocPrint(allocator, "{d} installed", .{plugin_count}));

    if (missing_required.items.len == 0) {
        out.item("declared env keys", "every required key a plugin declares is set");
    } else {
        for (missing_required.items) |m| out.item("env key MISSING", m);
        rep.fail(try std.fmt.allocPrint(
            allocator,
            "{d} declared env key(s) are not in .env — the boot fails on the first one (hkm plugins update re-seeds them)",
            .{missing_required.items.len},
        ));
    }
    if (missing_defaulted > 0) {
        out.item("declared env keys", try std.fmt.allocPrint(
            allocator,
            "{d} optional key(s) absent — each falls back to its declared default",
            .{missing_defaulted},
        ));
    }

    // ── BOOT_CACHE: the one setting that silently costs every request ───────
    const boot_cache_on = if (env_content) |c| blk: {
        var it = std.mem.splitScalar(u8, c, '\n');
        while (it.next()) |line| {
            const asg = envfile.assignment(line) orelse continue;
            if (!asg.active or !std.mem.eql(u8, asg.key, "BOOT_CACHE")) continue;
            const v = std.mem.trim(u8, asg.value, " \"'");
            break :blk std.mem.eql(u8, v, "1") or util.eqlIgnoreCase(v, "true");
        }
        break :blk false;
    } else false;
    out.item("BOOT_CACHE", if (boot_cache_on) "1 — manifests are compiled once" else "not set");
    if (!boot_cache_on) {
        rep.hint("set BOOT_CACHE=1 before serving this under PHP-FPM: without it every request recompiles every manifest, and clear var/cache/manifests on deploy");
    }

    // ── writable var/ ───────────────────────────────────────────────────────
    const var_dir = try std.fmt.allocPrint(allocator, "{s}/var", .{root});
    if (util.dirExists(Dir.cwd(), io, var_dir)) {
        const writable = util.canWrite(io, var_dir);
        out.item("var/", if (writable) "writable" else "NOT writable — caches, locks and logs all fail");
        if (!writable) rep.fail(try std.fmt.allocPrint(allocator, "make {s} writable by the user that serves the site", .{var_dir}));
    } else {
        out.item("var/", "absent — created on first run");
    }

    // ── the registry, and proj.json domains ─────────────────────────────────
    const proj_json = try std.fmt.allocPrint(allocator, "{s}/proj.json", .{root});
    const domains = countDomains(allocator, io, proj_json);
    out.item("proj.json domains", try std.fmt.allocPrint(allocator, "{d}", .{domains}));

    var registered = false;
    const registry_path = try registry.resolvePath(allocator, io, env);
    if (registry_path) |jsonPath| {
        // Which registry this run consulted. There can be more than one on a
        // machine — the userdata copy that survives upgrades and the one inside
        // a kernel root — and which one answers depends on the environment, so
        // "not registered" is only meaningful next to the file it was not in.
        out.item("registry", jsonPath);
        const entries = registry.list(allocator, io, jsonPath) catch &[_]registry.Entry{};
        for (entries) |e| {
            if (std.mem.eql(u8, util.trimSlash(e.path), util.trimSlash(root))) {
                registered = true;
                out.item("registered as", e.name);
                // The registry carries its own copy of the host list, written
                // at `hkm install`/`hkm update`. proj.json is the source of
                // truth, and when the two disagree the kernel serves the
                // registry's — so a host added to proj.json and never
                // registered falls back to __platform__ and nothing says why.
                if (domains != e.domains.len) {
                    out.item("registry domains", try std.fmt.allocPrint(
                        allocator,
                        "{d} — proj.json has {d}, so the registry is STALE",
                        .{ e.domains.len, domains },
                    ));
                    rep.hint(try std.fmt.allocPrint(
                        allocator,
                        "run `hkm update {s}` — proj.json and the registry disagree about which hosts this project serves",
                        .{e.name},
                    ));
                }
                break;
            }
        }
    }
    if (registry_path == null) {
        // No registry to look in is a different answer from "looked, not
        // there" — and saying NO here would tell someone to re-register a
        // project that is registered perfectly well somewhere this run cannot
        // see, which is how a working install gets "fixed" into a broken one.
        out.item("registered", "unknown — no project registry on this machine (see the Kernel section)");
    } else if (!registered) {
        out.item("registered", "NO — `hkm run <name>` cannot find this project");
        rep.hint(try std.fmt.allocPrint(allocator, "register it: hkm install {s}", .{root}));
    } else if (domains > 0) {
        out.item("note", "domains live in proj.json; after editing them run `hkm update` or the boot falls back to __platform__");
    }

    out.item("deeper checks", "hkm plugins verify — wiring, assets, views and migrations per plugin");
}

/// How many hosts proj.json declares. Counted rather than parsed: this is a
/// report line, and a doctor that cannot read a malformed file should say zero
/// rather than fail the run.
fn countDomains(allocator: std.mem.Allocator, io: Io, path: []const u8) usize {
    const content = Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch return 0;
    const key = std.mem.indexOf(u8, content, "\"domains\"") orelse return 0;
    const open_bracket = std.mem.indexOfScalarPos(u8, content, key, '[') orelse return 0;
    const close_bracket = std.mem.indexOfScalarPos(u8, content, open_bracket, ']') orelse return 0;
    var n: usize = 0;
    var i = open_bracket;
    while (i < close_bracket) : (i += 1) {
        if (content[i] != '"') continue;
        n += 1;
        // Skip to this string's CLOSING quote, so a two-quote string counts once.
        i = std.mem.indexOfScalarPos(u8, content, i + 1, '"') orelse break;
    }
    return n;
}

const Args = struct {
    json: bool = false,
    /// Empty means "machine only". `--project` with no value means "the project
    /// I am standing in", which is how every other verb reads a bare target.
    project: ?[]const u8 = null,
    help: bool = false,
    bad: ?[]const u8 = null,
};

fn parseArgs(args: []const []const u8) Args {
    var a: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            a.json = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            a.help = true;
        } else if (std.mem.eql(u8, arg, "--project") or std.mem.eql(u8, arg, "-p")) {
            // The value is optional, and a following flag is NOT it.
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                a.project = args[i];
            } else {
                a.project = "";
            }
        } else if (std.mem.startsWith(u8, arg, "--project=")) {
            a.project = arg["--project=".len..];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            a.bad = arg;
        } else {
            // A bare path or name is a project to check — `hkm doctor hkmvote`.
            a.project = arg;
        }
    }
    return a;
}

fn usage() void {
    prompt.intro("hkm doctor");
    prompt.blank();
    prompt.item("hkm doctor", "check this machine: launcher, kernel, tooling, PHP, php-fpm");
    prompt.item("hkm doctor --project [path|name]", "…and check one project: .env, plugins, caches, registry");
    prompt.item("hkm doctor --json", "the same findings as JSON, for a deploy gate or CI");
    prompt.blank();
    prompt.muted("exit 0 only when every HARD requirement passes, so it works as a gate.");
}

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    // argv is `hkm doctor …`
    const rest = if (args.len > 2) args[2..] else args[0..0];
    const opts = parseArgs(rest);
    if (opts.help) {
        usage();
        return 0;
    }
    if (opts.bad) |flag| {
        prompt.err(try std.fmt.allocPrint(allocator, "unknown option: {s}", .{flag}));
        prompt.hint("see the options", "hkm doctor --help");
        return 1;
    }

    var out_val = Out.init(allocator, opts.json);
    const out = &out_val;

    out.intro("hkm doctor");

    var rep = Report{ .allocator = allocator };
    const cwd = Dir.cwd();
    // The preflight's own JSON, spliced into the document at the end.
    var php_json: ?[]const u8 = null;

    // ── Platform ────────────────────────────────────────────────────────────
    out.section("Platform");
    out.item("os", @tagName(builtin.os.tag));
    out.item("arch", @tagName(builtin.cpu.arch));

    // ── Launcher ────────────────────────────────────────────────────────────
    out.section("Launcher");
    var own_dir: ?[]const u8 = null;
    if (std.process.executableDirPathAlloc(io, allocator)) |d| {
        own_dir = d;
        out.item("launcher dir", d);
        if (dirOnPath(env, d)) {
            out.item("on PATH", "yes");
        } else if (wrapperOnPathTargets(allocator, io, env, d)) {
            out.item("on PATH", "yes — via a wrapper script earlier on PATH");
        } else {
            out.item("on PATH", "NO — `hkm` will not be found in a new shell");
            rep.hint(if (builtin.os.tag == .windows)
                try std.fmt.allocPrint(allocator, "add to PATH: run hkm-kernel\\install.bat, or add {s} to your user Path and open a new terminal", .{d})
            else
                try std.fmt.allocPrint(allocator, "add to PATH: export PATH=\"{s}:$PATH\"", .{d}));
        }
    } else |_| {
        out.item("launcher dir", "unknown");
    }

    // Two installs (a .deb in /usr/bin and a user install in ~/.local/bin) is a
    // normal state, and the one that wins is decided by PATH order — silently.
    const n_hkm = countOnPath(allocator, io, env, "hkm");
    if (n_hkm > 1) {
        const first = findOnPath(allocator, io, env, "hkm") orelse "?";
        out.item("copies on PATH", try std.fmt.allocPrint(allocator, "{d} — first is {s}", .{ n_hkm, first }));
        if (own_dir) |d| {
            const own_exe = try std.fs.path.join(allocator, &.{ d, install_scope.launcher_name });
            if (!util.leadsTo(allocator, io, first, own_exe)) {
                out.warn("another hkm earlier on PATH shadows this one.");
                rep.hint("remove the system copy (sudo apt remove hkm-kernel) or reorder PATH");
            }
        }
    }

    // ── Installs ────────────────────────────────────────────────────────────
    //
    // Listed before the kernel section because the two scopes are the context
    // everything below it is read in. A machine can hold both, they upgrade
    // separately, and PATH silently decides which launcher a bare `hkm` runs —
    // so "which kernel am I even looking at" has to be answered first.
    const home_early = try kernel.resolveHomeDetailed(allocator, io, env);
    out.section("Installs");
    var install_rows: std.ArrayList([]const []const u8) = .empty;
    var any_install = false;
    for ([_]install_scope.Scope{ .system, .user }) |sc| {
        const inst = install_scope.detect(allocator, io, env, sc);
        if (inst.present) any_install = true;

        const active: []const u8 = blk: {
            const root = home_early.root orelse break :blk " ";
            break :blk if (std.mem.eql(u8, util.trimSlash(root), util.trimSlash(inst.root))) "→" else " ";
        };

        try install_rows.append(allocator, try allocator.dupe([]const u8, &.{
            active,
            sc.label(),
            inst.root,
            if (!inst.present) "not installed" else install_scope.versionLabel(inst.version),
            if (!inst.present) "-" else if (inst.vendor) OK else "no vendor/",
        }));

        if (inst.legacy_root) |legacy| {
            rep.hint(try std.fmt.allocPrint(
                allocator,
                "a stale user kernel remains at {s} — migrate with `hkm upgrade --user`, then delete it",
                .{legacy},
            ));
        }
    }
    out.table(&.{ "", "scope", "kernel root", "version", "deps" }, install_rows.items);
    if (!any_install) {
        // A self-located kernel means a SELF-CONTAINED install — Homebrew's
        // Cellar, /Applications/HKM.app, an extracted portable tarball. The
        // launcher carries its own kernel and whatever installed it owns the
        // upgrades, so the two managed scopes being empty is the normal,
        // correct state rather than something missing. Advising `hkm upgrade
        // --user` there tells a perfectly working install to build a SECOND,
        // competing kernel that nothing but PATH order would arbitrate.
        if (home_early.root != null and home_early.source == .self_located) {
            out.item("scopes", "none — this launcher carries its own kernel");
        } else {
            rep.hint("no kernel installed in either scope — `hkm upgrade --user` installs one without root");
        }
    }

    // ── Kernel ──────────────────────────────────────────────────────────────
    out.section("Kernel");
    const k = try kernel.resolve(allocator, io, env);
    out.item("cli path", k.path);
    out.item("resolved via", kernel.sourceLabel(k.source));
    out.item("cli present", if (k.exists) OK else "MISSING — reinstall or set HKM_KERNEL_HOME");
    if (!k.exists) rep.fail("kernel CLI missing — reinstall, or: hkm-config set-kernel-home <path>");

    const home_opt = home_early.root;
    var vendor_ok = false;
    if (home_opt) |home| {
        out.item("kernel root", home);

        const composer_json = try std.fs.path.join(allocator, &.{ home, "composer.json" });
        const has_manifest = util.fileExists(io, composer_json);
        out.item("composer.json", mark(has_manifest));
        if (!has_manifest) rep.fail("kernel root has no composer.json — the install is incomplete");

        const src_dir = try std.fs.path.join(allocator, &.{ home, "src" });
        out.item("src/", mark(util.dirExists(cwd, io, src_dir)));

        // The first-party packages are composer PATH repositories. When they are
        // absent, `ppkg install` fails outright rather than degrading — so
        // this is worth naming individually.
        const mods = [_][]const u8{ "bind-it", "php-io-cli", "let-migrate", "http" };
        var missing_mods: usize = 0;
        for (mods) |m| {
            const p = try std.fs.path.join(allocator, &.{ home, "modules", m, "composer.json" });
            if (!util.fileExists(io, p)) missing_mods += 1;
        }
        out.item("modules/ (4 first-party)", if (missing_mods == 0)
            OK
        else
            try std.fmt.allocPrint(allocator, "{d} MISSING — ppkg install will fail", .{missing_mods}));
        if (missing_mods > 0) {
            rep.fail("first-party modules missing — reinstall the bundle, or: git submodule update --init");
        }

        const autoload = try std.fs.path.join(allocator, &.{ home, "vendor", "autoload.php" });
        vendor_ok = util.fileExists(io, autoload);
        out.item("vendor/autoload.php", if (vendor_ok) OK else "MISSING — dependencies not installed");
        if (!vendor_ok) {
            rep.fail(try std.fmt.allocPrint(allocator, "install dependencies: cd {s} && ./install.sh", .{home}));
        }

        out.item("root writable", if (util.canWrite(io, home)) "yes" else "no — ppkg install will fail here");
        if (!util.canWrite(io, home)) {
            rep.hint("kernel root is not writable by you (a root-owned /opt install?) — prefer a user install");
        }
    } else {
        out.item("kernel root", "NOT FOUND");
        rep.fail("no kernel found — install it, or: hkm-config set-kernel-home <path>");
    }

    // ── Configuration ───────────────────────────────────────────────────────
    out.section("Configuration");
    if (try userconfig.path(allocator, env)) |cfg| {
        out.item("config file", cfg);
        out.item("exists", if (util.fileExists(io, cfg)) "yes" else "no (defaults in use)");
    }

    // A config-file pin is shared by EVERY launcher on the machine, so one left
    // behind by a user install used to redirect the system launcher's kernel
    // too. Self-location now outranks it (lib/kernel.zig), which makes a
    // leftover pin harmless but still worth removing: it is consulted whenever
    // a launcher cannot self-locate, and that is a hard failure to read.
    if (try userconfig.get(allocator, io, env, "HKM_KERNEL_HOME")) |pin| {
        out.item("HKM_KERNEL_HOME", pin);
        const in_use = if (home_opt) |h| std.mem.eql(u8, util.trimSlash(pin), util.trimSlash(h)) else false;
        if (home_early.source == .kernel_home_config) {
            out.warn("this kernel comes from the config pin — the launcher could not self-locate one.");
        } else if (!in_use) {
            out.warn("the pin points at a different kernel than the one in use (self-location wins).");
            rep.hint("remove the stale pin: hkm-config unset HKM_KERNEL_HOME");
        } else {
            rep.hint("the pin is redundant (self-location finds the same kernel): hkm-config unset HKM_KERNEL_HOME");
        }
    } else {
        out.item("HKM_KERNEL_HOME", "not pinned (self-locating)");
    }

    // Ask the ENVIRONMENT, not the config file. registry.zig resolvePath()
    // consults env first, and userconfig.load() has already folded
    // ~/.config/hkm/config.env into that same env — so the env is the complete
    // answer and the file is only part of it. Reading the file alone answered a
    // different question than "where does the registry actually go": an
    // exported HKM_USERDATA_DIR (a shell profile, a CI job, the wrapper script
    // the Homebrew formula installs) was reported "not pinned", and doctor
    // advised pinning what was already pinned and working.
    const userdata = env.get("HKM_USERDATA_DIR");
    if (userdata) |ud| {
        out.item("userdata dir", ud);
        // Name the file that actually pinned it: %LOCALAPPDATA%\HKM\config.env
        // on Windows, ~/.config/hkm/config.env elsewhere.
        const cfg_file = (try userconfig.path(allocator, env)) orelse "the config file";
        out.item("pinned by", if (userconfig.isFileSourced(env, "HKM_USERDATA_DIR"))
            cfg_file
        else
            "the environment (HKM_USERDATA_DIR)");
        out.item("writable", if (util.canWrite(io, ud)) "yes" else "NO — the registry cannot be updated");
        if (!util.canWrite(io, ud)) rep.fail("userdata dir is not writable — check its ownership");

        const proj = try std.fs.path.join(allocator, &.{ ud, "projects.json" });
        out.item("projects.json", if (util.fileExists(io, proj)) OK else "absent (no projects registered yet)");
    } else {
        out.item("userdata dir", "not pinned — run: hkm-config check");
        rep.hint("pin a persistent registry dir so upgrades cannot touch it: hkm-config check");
    }

    // ── Tooling ─────────────────────────────────────────────────────────────
    out.section("Tooling");
    const php = try phpBin(allocator, env);
    const php_path = findOnPath(allocator, io, env, php);
    out.item("php", php_path orelse "MISSING — required to run anything");
    if (php_path == null) {
        rep.fail("install PHP >= 8.4  (Debian: sudo apt install php8.4-cli)");
    }

    // No composer row, and no probe for one. The resolver is COMPILED INTO this
    // binary (modules/hkm-ppkg via tools/build.zig), so there is nothing on PATH
    // to find and nothing a machine can be missing. Reporting a tool the kernel
    // no longer uses would send people to install it for no reason — and this
    // command is meant to be the single authority on what is actually required.
    out.item("package manager", "ppkg, built in — `hkm ppkg --version`");

    out.item("git", findOnPath(allocator, io, env, "git") orelse "absent — needed by `hkm plugins` git sources");
    out.item("node", findOnPath(allocator, io, env, "node") orelse "absent — needed by `hkm ui` (frontend only)");
    out.item("npm", findOnPath(allocator, io, env, "npm") orelse "absent — needed by `hkm ui` (frontend only)");
    out.item("vips", findOnPath(allocator, io, env, "vips") orelse "absent — needed by libvips-based image processing (e.g. the Vips image driver)");

    // ── PHP runtime & extensions ────────────────────────────────────────────
    out.section("PHP runtime & extensions");
    if (php_path == null) {
        out.warn("skipped — no php binary to ask.");
        out.item("Debian/Ubuntu", "sudo apt install php8.4-cli php8.4-{mbstring,curl,xml,zip,mysql}");
        out.item("macOS (brew)", "brew install php");
        out.item("Windows", "winget install PHP.PHP");
        out.item("override", "set HKM_PHP_BIN=/full/path/to/php");
    } else if (opts.json) {
        // JSON mode asks the same questions and keeps the answer: a child that
        // prints a table into the middle of a JSON document is not a document.
        const res = std.process.run(allocator, io, .{
            .argv = &.{ php, "-d", "display_errors=stderr", "-r", preflight_json },
            .environ_map = env,
        }) catch null;
        if (res) |r| {
            const body = std.mem.trim(u8, r.stdout, " \t\r\n");
            if (body.len > 0 and body[0] == '{') php_json = body;
            const code: u8 = switch (r.term) {
                .exited => |c| c,
                else => 1,
            };
            if (code != 0) rep.fail("PHP runtime does not meet requirements — see \"php\" in this document");
        } else {
            rep.fail("could not execute the PHP binary");
        }
    } else {
        var argv = [_][]const u8{ php, "-d", "display_errors=stderr", "-r", preflight };
        const code = run_cmd.spawnWait(io, env, &argv) catch |e| blk: {
            out.err("could not execute the PHP binary.");
            out.item("tried", php);
            out.item("detail", @errorName(e));
            break :blk @as(u8, 1);
        };
        if (code != 0) {
            rep.fail("PHP runtime does not meet requirements — see the table above");
        }
    }

    // ── PHP-FPM ─────────────────────────────────────────────────────────────
    const cli_version: ?[]const u8 = if (php_path == null) null else capture(
        allocator,
        io,
        env,
        &.{ php, "-r", "echo PHP_VERSION;" },
    );
    try fpmSection(allocator, io, env, out, &rep, cli_version);

    // ── Project (only when asked) ───────────────────────────────────────────
    if (opts.project) |target| {
        try projectSection(allocator, io, env, out, &rep, target);
    }

    // ── Verdict ─────────────────────────────────────────────────────────────
    const failed = rep.hard.items.len > 0;

    if (opts.json) {
        out.emit(io, &rep, php_json, failed);
        return if (failed) 1 else 0;
    }

    out.blank();
    if (rep.hard.items.len == 0 and rep.soft.items.len == 0) {
        out.ok("everything the kernel needs is present.");
        return 0;
    }

    if (rep.hard.items.len > 0) {
        out.section("Must fix");
        for (rep.hard.items) |f| out.item("→", f);
    }
    if (rep.soft.items.len > 0) {
        out.section("Worth fixing");
        for (rep.soft.items) |f| out.item("→", f);
    }

    out.blank();
    if (failed) {
        out.warn("environment is INCOMPLETE — the items under \"Must fix\" block the kernel.");
        return 1;
    }
    out.ok("environment is usable; the notes above are optional improvements.");
    return 0;
}

const testing = std.testing;

test "parseArgs reads the flags a deploy gate would pass" {
    const plain = parseArgs(&.{});
    try testing.expect(!plain.json);
    try testing.expect(plain.project == null);

    const json = parseArgs(&.{"--json"});
    try testing.expect(json.json);

    // `--project` with no value means "the project I am standing in", the way
    // every other verb reads a bare target.
    const bare = parseArgs(&.{"--project"});
    try testing.expectEqualStrings("", bare.project.?);

    // …and a FLAG after it is not its value. Reading it as one would make
    // `hkm doctor --project --json` check a project named "--json" and print a
    // table instead of the document the caller asked for.
    const flag_after = parseArgs(&.{ "--project", "--json" });
    try testing.expectEqualStrings("", flag_after.project.?);
    try testing.expect(flag_after.json);

    const named = parseArgs(&.{ "--project", "hkmvote" });
    try testing.expectEqualStrings("hkmvote", named.project.?);

    const equals = parseArgs(&.{"--project=hkmvote"});
    try testing.expectEqualStrings("hkmvote", equals.project.?);

    // A bare word is a project, so `hkm doctor hkmvote` works.
    const positional = parseArgs(&.{"hkmvote"});
    try testing.expectEqualStrings("hkmvote", positional.project.?);
}

test "an unknown flag is named rather than ignored" {
    const bad = parseArgs(&.{"--jsonn"});
    try testing.expectEqualStrings("--jsonn", bad.bad.?);
    try testing.expect(!bad.json);
}

test "versionFromBanner reads the version out of php-fpm -v" {
    try testing.expectEqualStrings(
        "8.4.3",
        versionFromBanner("PHP 8.4.3 (fpm-fcgi) (built: Oct 19 2026 17:02:46) (NTS)").?,
    );
    try testing.expectEqualStrings("8.5.12", versionFromBanner("PHP 8.5.12 (cli)").?);
    try testing.expect(versionFromBanner("not a php banner at all") == null);
}

test "sameSeries compares major.minor, not the patch" {
    try testing.expect(sameSeries("8.4.3", "8.4.19"));
    try testing.expect(!sameSeries("8.4.3", "8.5.0"));
    try testing.expect(!sameSeries("8.4.3", "7.4.3"));
    // A patch bump asks nothing of an operator; a minor bump means a different
    // extension directory and a different php.ini.
    try testing.expect(sameSeries("8.4", "8.4.1"));
}

test "envKeyState tells set from empty from commented" {
    const content =
        \\# a seeded key nobody filled in
        \\APP_NAME=hkm
        \\EMPTY_KEY=
        \\# COMMENTED_KEY=value
        \\QUOTED=""
        \\
    ;
    try testing.expectEqual(KeyState.set, envKeyState(content, "APP_NAME"));
    // `KEY=` is what seeding writes for a required key with no default: it is
    // present, and the boot still fails on it. Reporting it as "set" would hide
    // exactly the case the seeding was designed to make loud.
    try testing.expectEqual(KeyState.empty, envKeyState(content, "EMPTY_KEY"));
    try testing.expectEqual(KeyState.empty, envKeyState(content, "QUOTED"));
    // A commented key is not set, whatever a seeder thinks of it.
    try testing.expectEqual(KeyState.absent, envKeyState(content, "COMMENTED_KEY"));
    try testing.expectEqual(KeyState.absent, envKeyState(content, "NEVER_MENTIONED"));
}

test "the last active assignment wins, as the loader reads it" {
    const content =
        \\DB_HOST=first
        \\DB_HOST=
        \\
    ;
    // A duplicate key is `hkm env audit`'s business; here the only question is
    // which value the boot will see, and that is the last one.
    try testing.expectEqual(KeyState.empty, envKeyState(content, "DB_HOST"));
}
