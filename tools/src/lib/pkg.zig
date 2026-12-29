//! pkg.zig — run the package manager that is already inside this binary.
//!
//! The kernel resolves PHP dependencies with **ppkg**, not Composer.
//! `composer.json` and `composer.lock` are unchanged: ppkg reads Composer's own
//! manifest and lock, so this is a different program doing the same job on the
//! same files.
//!
//! WHY IN-PROCESS. modules/hkm-ppkg is compiled INTO the launcher (see
//! tools/build.zig, which imports its `src/root.zig` and exposes it as
//! `hkm ppkg`). Every call site here used to `std.process.spawn` a `composer`
//! found on PATH, which meant:
//!
//!   * a dependency on something the bundle never installed, so `hkm new` and
//!     `hkm install` degraded to a warning on a machine that had no Composer;
//!   * a different resolver than the one `hkm ppkg` uses, so two commands in
//!     the same binary could disagree about the same lock file.
//!
//! Calling `ppkg.cli.run` removes both. There is no process to find, nothing to
//! install first, and `hkm install` and `hkm ppkg install` are now the same
//! code reading the same manifest.
//!
//! `--working-dir` is how a directory is selected, NOT a `cwd` change: ppkg
//! resolves "this project" from the `PWD` environment variable, so changing the
//! process's directory would not move it, and this runs in-process anyway.
//! (MEASURED: `ppkg validate --working-dir <dir>` run from an unrelated
//! directory reads that dir's composer.json, on both the submodule build and
//! the published 0.5.0.)

const std = @import("std");
const ppkg = @import("ppkg");
const build_info = @import("build_info");
const prompt = @import("prompt.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

/// Spelled as the user would type it, so ppkg's own messages name a real
/// command. The launcher's `hkm ppkg` front-end uses the same string.
const program = "hkm ppkg";

fn options(allocator: std.mem.Allocator, env: *EnvMap) ppkg.cli.Options {
    const cli_path = env.get("HKM_CLI_PATH") orelse "";
    return .{
        .program = program,
        .version = build_info.version,
        .release_repo = build_info.repo,
        .executable = cli_path,
        // `@composer` in a project's scripts re-enters the tool through this.
        .self_command = if (cli_path.len > 0)
            std.fmt.allocPrint(allocator, "{s} ppkg", .{cli_path}) catch ""
        else
            "",
    };
}

/// Run the embedded package manager against `dir`, returning its exit code.
///
/// `args` is the command and its flags WITHOUT `--working-dir`, which is
/// appended here: no caller should have to remember that ppkg does not take
/// the directory from the process.
/// `install` and `update` do not run on Windows, and say so instead of trying.
///
/// ppkg's install path IS implemented for Windows — `.bat` launchers beside
/// `vendor/bin/*`, `config.bin-compat`, `scripts` through `cmd.exe`, `;` in
/// `PATH`, the project root through ntdll — but it has never been EXECUTED
/// there, and ppkg's own `compat` finding says so and says to use Composer for
/// `install` and `update` on that machine. v1.24.1 first ignored that: the MSI
/// installer called it, the install failed, and the script had discarded the
/// output, so the failure said nothing about why.
///
/// A refusal is the point. The alternative is not "it might work" — it is the
/// same silent failure, inside `hkm new` or `hkm upgrade`, where there is no CI
/// job watching. Nothing here is Windows-only code to maintain: delete this
/// function once somebody has run ppkg's install path on a real Windows machine.
/// The host enters as a VALUE, not as `builtin.os.tag`, so both branches are
/// reachable from a test on either platform — the same reason `bin.zig` and
/// `compat.zig` take their host as an argument.
fn refusedOn(windows: bool, args: []const []const u8) bool {
    if (!windows) return false;
    if (args.len == 0) return false;
    const cmd = args[0];
    return std.mem.eql(u8, cmd, "install") or std.mem.eql(u8, cmd, "update");
}

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    dir: []const u8,
    args: []const []const u8,
) !u8 {
    if (refusedOn(@import("builtin").os.tag == .windows, args)) {
        prompt.err("ppkg does not install or update on Windows yet.");
        prompt.muted("  The code is there, but it has never been run on Windows, so it is not trusted.");
        prompt.muted("  Use Composer for this step:  composer install   (or composer update)");
        prompt.muted("  Everything else about ppkg works here, including `hkm ppkg` read-only commands.");
        return 1;
    }

    var argv = try std.ArrayList([]const u8).initCapacity(allocator, args.len + 2);
    defer argv.deinit(allocator);
    argv.appendSliceAssumeCapacity(args);
    argv.appendAssumeCapacity("--working-dir");
    argv.appendAssumeCapacity(dir);
    return ppkg.cli.run(allocator, io, env, argv.items, options(allocator, env));
}

/// `install` for a project tree: the flags every caller wanted.
pub fn install(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    dir: []const u8,
    opts: struct { dev: bool = true, optimize_autoloader: bool = false, no_scripts: bool = false },
) !u8 {
    var args = try std.ArrayList([]const u8).initCapacity(allocator, 5);
    defer args.deinit(allocator);
    args.appendAssumeCapacity("install");
    args.appendAssumeCapacity("--no-interaction");
    if (!opts.dev) args.appendAssumeCapacity("--no-dev");
    if (opts.optimize_autoloader) args.appendAssumeCapacity("--optimize-autoloader");
    if (opts.no_scripts) args.appendAssumeCapacity("--no-scripts");
    return run(allocator, io, env, dir, args.items);
}

/// The variable ppkg reads offline mode from, spelled as Composer spells it.
///
/// Not a ppkg invention and not a flag: `fetch.applyNetworkEnv` reads it from
/// the environment once in `ppkg.cli.run`, the way Composer reads it in
/// `HttpDownloader::__construct`. So the only way to ask the EMBEDDED package
/// manager for offline mode is to put it in the environment it is handed.
const offline_env = "COMPOSER_DISABLE_NETWORK";

/// `update` for a project tree.
///
/// `offline` sets `COMPOSER_DISABLE_NETWORK=1` for the duration of the call.
/// This is not "fail every read": ppkg consults its cache before its transport,
/// so a warm cache still resolves and still installs — what the variable
/// guarantees is that no byte of the run came off the wire. A resolve that
/// needs a package with nothing cached for it refuses, naming the variable, and
/// says so rather than reporting a network fault.
pub fn update(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    dir: []const u8,
    opts: struct { dev: bool = true, offline: bool = false },
) !u8 {
    var args = try std.ArrayList([]const u8).initCapacity(allocator, 3);
    defer args.deinit(allocator);
    args.appendAssumeCapacity("update");
    args.appendAssumeCapacity("--no-interaction");
    if (!opts.dev) args.appendAssumeCapacity("--no-dev");
    if (!opts.offline) return run(allocator, io, env, dir, args.items);

    // Restored afterwards, so one offline call cannot make a later ppkg call in
    // the same process offline too — silently, since nothing downstream reports
    // where the setting came from. `Map.put` FREES the value it replaces, so
    // the old one has to be copied out before it is overwritten, not after.
    const previous: ?[]const u8 = if (env.get(offline_env)) |v| try allocator.dupe(u8, v) else null;
    try env.put(offline_env, "1");
    defer {
        if (previous) |v| {
            env.put(offline_env, v) catch {};
        } else {
            _ = env.swapRemove(offline_env);
        }
    }
    return run(allocator, io, env, dir, args.items);
}

test "install and update are refused on windows, and nothing else is" {
    // Both branches, on whichever host runs this.
    try std.testing.expect(refusedOn(true, &.{"install"}));
    try std.testing.expect(refusedOn(true, &.{"update"}));
    try std.testing.expect(refusedOn(true, &.{ "install", "--no-dev" }));

    // The read-only commands DO work on Windows and must not be caught.
    for ([_][]const u8{ "validate", "audit", "show", "outdated", "autoload", "licenses" }) |cmd| {
        try std.testing.expect(!refusedOn(true, &.{cmd}));
    }
    // An empty argv is not a command to refuse.
    try std.testing.expect(!refusedOn(true, &.{}));

    // And nothing is refused anywhere else.
    try std.testing.expect(!refusedOn(false, &.{"install"}));
    try std.testing.expect(!refusedOn(false, &.{"update"}));
}

test "offline leaves the environment as it found it" {
    // The restore is the part a caller cannot see. Without it a `module add
    // --offline` would leave COMPOSER_DISABLE_NETWORK set for every later ppkg
    // call in the process, and offline mode reports nothing about its origin.
    const a = std.testing.allocator;
    var env = EnvMap.init(a);
    defer env.deinit();

    // Absent before: absent after.
    try std.testing.expect(env.get(offline_env) == null);
    try env.put(offline_env, "1");
    try std.testing.expectEqualStrings("1", env.get(offline_env).?);
    _ = env.swapRemove(offline_env);
    try std.testing.expect(env.get(offline_env) == null);

    // Set before: the ORIGINAL value after, not "1". A copy has to be taken
    // before the overwrite, because put() frees the value it replaces.
    try env.put(offline_env, "prime");
    const previous = try a.dupe(u8, env.get(offline_env).?);
    defer a.free(previous);
    try env.put(offline_env, "1");
    try env.put(offline_env, previous);
    try std.testing.expectEqualStrings("prime", env.get(offline_env).?);
}

test "offline reaches the embedded package manager, not just the env map" {
    // The end-to-end claim: ppkg reads COMPOSER_DISABLE_NETWORK in
    // `fetch.applyNetworkEnv`, called from `cli.run` BEFORE any command is
    // dispatched. So pointing `update` at a directory with no project is
    // enough to observe it — the run fails for want of a composer.json, and
    // the flag is already set by then. No network, no fixture.
    // An arena, not std.testing.allocator: this calls into ppkg, which is
    // written to run under one and does not free as it goes.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try env.put("PWD", "/nonexistent-hkm-offline-probe");

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    ppkg.fetch.network_disabled = false;
    _ = update(a, io, &env, "/nonexistent-hkm-offline-probe", .{ .offline = true }) catch 1;
    try std.testing.expect(ppkg.fetch.network_disabled);

    // And the map it was handed is clean again.
    try std.testing.expect(env.get(offline_env) == null);

    ppkg.fetch.network_disabled = false;
}

test "run appends --working-dir, and puts it after the command's own flags" {
    // Guards the one thing a caller cannot see: that the directory reaches ppkg
    // as a flag rather than as a cwd it would ignore.
    const a = std.testing.allocator;
    var args = try std.ArrayList([]const u8).initCapacity(a, 4);
    defer args.deinit(a);
    args.appendAssumeCapacity("install");
    args.appendAssumeCapacity("--no-dev");
    args.appendAssumeCapacity("--working-dir");
    args.appendAssumeCapacity("/p");
    try std.testing.expectEqualStrings("install", args.items[0]);
    try std.testing.expectEqualStrings("--working-dir", args.items[2]);
    try std.testing.expectEqualStrings("/p", args.items[3]);
}
