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

fn phpBin(allocator: std.mem.Allocator, env: *EnvMap) ![]const u8 {
    if (env.get("HKM_PHP_BIN")) |v| return allocator.dupe(u8, v);
    return allocator.dupe(u8, "php");
}

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    _ = args;
    prompt.intro("hkm doctor");

    var rep = Report{ .allocator = allocator };
    const cwd = Dir.cwd();

    // ── Platform ────────────────────────────────────────────────────────────
    prompt.section("Platform");
    prompt.item("os", @tagName(builtin.os.tag));
    prompt.item("arch", @tagName(builtin.cpu.arch));

    // ── Launcher ────────────────────────────────────────────────────────────
    prompt.section("Launcher");
    var own_dir: ?[]const u8 = null;
    if (std.process.executableDirPathAlloc(io, allocator)) |d| {
        own_dir = d;
        prompt.item("this binary", d);
        if (dirOnPath(env, d)) {
            prompt.item("on PATH", "yes");
        } else if (wrapperOnPathTargets(allocator, io, env, d)) {
            prompt.item("on PATH", "yes — via a wrapper script earlier on PATH");
        } else {
            prompt.item("on PATH", "NO — `hkm` will not be found in a new shell");
            rep.hint(if (builtin.os.tag == .windows)
                try std.fmt.allocPrint(allocator, "add to PATH: run hkm-kernel\\install.bat, or add {s} to your user Path and open a new terminal", .{d})
            else
                try std.fmt.allocPrint(allocator, "add to PATH: export PATH=\"{s}:$PATH\"", .{d}));
        }
    } else |_| {
        prompt.item("this binary", "unknown");
    }

    // Two installs (a .deb in /usr/bin and a user install in ~/.local/bin) is a
    // normal state, and the one that wins is decided by PATH order — silently.
    const n_hkm = countOnPath(allocator, io, env, "hkm");
    if (n_hkm > 1) {
        const first = findOnPath(allocator, io, env, "hkm") orelse "?";
        prompt.item("copies on PATH", try std.fmt.allocPrint(allocator, "{d} — first is {s}", .{ n_hkm, first }));
        if (own_dir) |d| {
            const own_exe = try std.fs.path.join(allocator, &.{ d, install_scope.launcher_name });
            if (!util.leadsTo(allocator, io, first, own_exe)) {
                prompt.warn("another hkm earlier on PATH shadows this one.");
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
    prompt.section("Installs");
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
    prompt.table(allocator, &.{ "", "scope", "kernel root", "version", "deps" }, install_rows.items);
    if (!any_install) {
        // A self-located kernel means a SELF-CONTAINED install — Homebrew's
        // Cellar, /Applications/HKM.app, an extracted portable tarball. The
        // launcher carries its own kernel and whatever installed it owns the
        // upgrades, so the two managed scopes being empty is the normal,
        // correct state rather than something missing. Advising `hkm upgrade
        // --user` there tells a perfectly working install to build a SECOND,
        // competing kernel that nothing but PATH order would arbitrate.
        if (home_early.root != null and home_early.source == .self_located) {
            prompt.item("scopes", "none — this launcher carries its own kernel");
        } else {
            rep.hint("no kernel installed in either scope — `hkm upgrade --user` installs one without root");
        }
    }

    // ── Kernel ──────────────────────────────────────────────────────────────
    prompt.section("Kernel");
    const k = try kernel.resolve(allocator, io, env);
    prompt.item("cli path", k.path);
    prompt.item("resolved via", kernel.sourceLabel(k.source));
    prompt.item("cli present", if (k.exists) OK else "MISSING — reinstall or set HKM_KERNEL_HOME");
    if (!k.exists) rep.fail("kernel CLI missing — reinstall, or: hkm-config set-kernel-home <path>");

    const home_opt = home_early.root;
    var vendor_ok = false;
    if (home_opt) |home| {
        prompt.item("kernel root", home);

        const composer_json = try std.fs.path.join(allocator, &.{ home, "composer.json" });
        const has_manifest = util.fileExists(io, composer_json);
        prompt.item("composer.json", mark(has_manifest));
        if (!has_manifest) rep.fail("kernel root has no composer.json — the install is incomplete");

        const src_dir = try std.fs.path.join(allocator, &.{ home, "src" });
        prompt.item("src/", mark(util.dirExists(cwd, io, src_dir)));

        // The first-party packages are composer PATH repositories. When they are
        // absent, `composer install` fails outright rather than degrading — so
        // this is worth naming individually.
        const mods = [_][]const u8{ "bind-it", "php-io-cli", "let-migrate", "http" };
        var missing_mods: usize = 0;
        for (mods) |m| {
            const p = try std.fs.path.join(allocator, &.{ home, "modules", m, "composer.json" });
            if (!util.fileExists(io, p)) missing_mods += 1;
        }
        prompt.item("modules/ (4 first-party)", if (missing_mods == 0)
            OK
        else
            try std.fmt.allocPrint(allocator, "{d} MISSING — composer install will fail", .{missing_mods}));
        if (missing_mods > 0) {
            rep.fail("first-party modules missing — reinstall the bundle, or: git submodule update --init");
        }

        const autoload = try std.fs.path.join(allocator, &.{ home, "vendor", "autoload.php" });
        vendor_ok = util.fileExists(io, autoload);
        prompt.item("vendor/autoload.php", if (vendor_ok) OK else "MISSING — dependencies not installed");
        if (!vendor_ok) {
            rep.fail(try std.fmt.allocPrint(allocator, "install dependencies: cd {s} && ./install.sh", .{home}));
        }

        prompt.item("root writable", if (util.canWrite(io, home)) "yes" else "no — composer install will fail here");
        if (!util.canWrite(io, home)) {
            rep.hint("kernel root is not writable by you (a root-owned /opt install?) — prefer a user install");
        }
    } else {
        prompt.item("kernel root", "NOT FOUND");
        rep.fail("no kernel found — install it, or: hkm-config set-kernel-home <path>");
    }

    // ── Configuration ───────────────────────────────────────────────────────
    prompt.section("Configuration");
    if (try userconfig.path(allocator, env)) |cfg| {
        prompt.item("config file", cfg);
        prompt.item("exists", if (util.fileExists(io, cfg)) "yes" else "no (defaults in use)");
    }

    // A config-file pin is shared by EVERY launcher on the machine, so one left
    // behind by a user install used to redirect the system launcher's kernel
    // too. Self-location now outranks it (lib/kernel.zig), which makes a
    // leftover pin harmless but still worth removing: it is consulted whenever
    // a launcher cannot self-locate, and that is a hard failure to read.
    if (try userconfig.get(allocator, io, env, "HKM_KERNEL_HOME")) |pin| {
        prompt.item("HKM_KERNEL_HOME", pin);
        const in_use = if (home_opt) |h| std.mem.eql(u8, util.trimSlash(pin), util.trimSlash(h)) else false;
        if (home_early.source == .kernel_home_config) {
            prompt.warn("this kernel comes from the config pin — the launcher could not self-locate one.");
        } else if (!in_use) {
            prompt.warn("the pin points at a different kernel than the one in use (self-location wins).");
            rep.hint("remove the stale pin: hkm-config unset HKM_KERNEL_HOME");
        } else {
            rep.hint("the pin is redundant (self-location finds the same kernel): hkm-config unset HKM_KERNEL_HOME");
        }
    } else {
        prompt.item("HKM_KERNEL_HOME", "not pinned (self-locating)");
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
        prompt.item("userdata dir", ud);
        // Name the file that actually pinned it: %LOCALAPPDATA%\HKM\config.env
        // on Windows, ~/.config/hkm/config.env elsewhere.
        const cfg_file = (try userconfig.path(allocator, env)) orelse "the config file";
        prompt.item("pinned by", if (userconfig.isFileSourced(env, "HKM_USERDATA_DIR"))
            cfg_file
        else
            "the environment (HKM_USERDATA_DIR)");
        prompt.item("writable", if (util.canWrite(io, ud)) "yes" else "NO — the registry cannot be updated");
        if (!util.canWrite(io, ud)) rep.fail("userdata dir is not writable — check its ownership");

        const proj = try std.fs.path.join(allocator, &.{ ud, "projects.json" });
        prompt.item("projects.json", if (util.fileExists(io, proj)) OK else "absent (no projects registered yet)");
    } else {
        prompt.item("userdata dir", "not pinned — run: hkm-config check");
        rep.hint("pin a persistent registry dir so upgrades cannot touch it: hkm-config check");
    }

    // ── Tooling ─────────────────────────────────────────────────────────────
    prompt.section("Tooling");
    const php = try phpBin(allocator, env);
    const php_path = findOnPath(allocator, io, env, php);
    prompt.item("php", php_path orelse "MISSING — required to run anything");
    if (php_path == null) {
        rep.fail("install PHP >= 8.4  (Debian: sudo apt install php8.4-cli)");
    }

    const composer_path = findOnPath(allocator, io, env, "composer");
    prompt.item("composer", composer_path orelse "absent — needed only to build vendor/");
    if (composer_path == null and !vendor_ok) {
        // The kernel's install.sh downloads composer.phar when composer is not
        // installed, so this is a hint rather than a hard failure.
        rep.hint("no composer — the kernel's install.sh will fetch composer.phar instead");
    }

    prompt.item("git", findOnPath(allocator, io, env, "git") orelse "absent — needed by `hkm plugins` git sources");
    prompt.item("node", findOnPath(allocator, io, env, "node") orelse "absent — needed by `hkm ui` (frontend only)");
    prompt.item("npm", findOnPath(allocator, io, env, "npm") orelse "absent — needed by `hkm ui` (frontend only)");
    prompt.item("vips", findOnPath(allocator, io, env, "vips") orelse "absent — needed by libvips-based image processing (e.g. the Vips image driver)");

    // ── PHP runtime & extensions ────────────────────────────────────────────
    prompt.section("PHP runtime & extensions");
    if (php_path == null) {
        prompt.warn("skipped — no php binary to ask.");
        prompt.item("Debian/Ubuntu", "sudo apt install php8.4-cli php8.4-{mbstring,curl,xml,zip,mysql}");
        prompt.item("macOS (brew)", "brew install php");
        prompt.item("Windows", "winget install PHP.PHP");
        prompt.item("override", "set HKM_PHP_BIN=/full/path/to/php");
    } else {
        var argv = [_][]const u8{ php, "-d", "display_errors=stderr", "-r", preflight };
        const code = run_cmd.spawnWait(io, env, &argv) catch |e| blk: {
            prompt.err("could not execute the PHP binary.");
            prompt.item("tried", php);
            prompt.item("detail", @errorName(e));
            break :blk @as(u8, 1);
        };
        if (code != 0) {
            rep.fail("PHP runtime does not meet requirements — see the table above");
        }
    }

    // ── Verdict ─────────────────────────────────────────────────────────────
    prompt.blank();
    if (rep.hard.items.len == 0 and rep.soft.items.len == 0) {
        prompt.ok("everything the kernel needs is present.");
        return 0;
    }

    if (rep.hard.items.len > 0) {
        prompt.section("Must fix");
        for (rep.hard.items) |f| prompt.item("→", f);
    }
    if (rep.soft.items.len > 0) {
        prompt.section("Worth fixing");
        for (rep.soft.items) |f| prompt.item("→", f);
    }

    prompt.blank();
    if (rep.hard.items.len > 0) {
        prompt.warn("environment is INCOMPLETE — the items under \"Must fix\" block the kernel.");
        return 1;
    }
    prompt.ok("environment is usable; the notes above are optional improvements.");
    return 0;
}
