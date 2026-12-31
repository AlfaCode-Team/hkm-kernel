//! `hkm upgrade` — check for and apply kernel updates, per INSTALL SCOPE.
//!
//!   hkm upgrade            # update the install this user owns (~/.local) — no root
//!   sudo hkm upgrade       # update the system install (/opt + /usr/bin)
//!   hkm upgrade --check    # compare each scope's kernel to the latest release
//!   hkm upgrade --local    # install THIS checkout over an installed kernel
//!
//! WHY THE SCOPE SPLIT EXISTS
//! --------------------------
//! Linux publishes TWO artifacts and the tarball is the primary one (see
//! tools/bundle.sh): a user-local tarball that needs no root, and a .deb for
//! multi-user machines. `hkm upgrade` only ever fetched the .deb and shelled
//! out to `sudo apt-get`, so:
//!
//!   • a user install could not update itself at all — the command "succeeded",
//!     updated /opt, and left ~/.local/bin/hkm exactly as it was;
//!   • PATH usually resolves ~/.local/bin BEFORE /usr/bin, so the very next
//!     command ran the old launcher and the version had not moved;
//!   • and a non-root user was prompted for a password to update a copy of the
//!     kernel they were not running.
//!
//! So the target is now chosen by privilege, which makes the two forms two
//! predictable commands rather than one command with a machine-dependent
//! target: root → system, otherwise → user. `--system` / `--user` override it.
//!
//! "Latest" is the highest v* tag on the kernel repo, discovered with
//! `git ls-remote` (no API token, works for the public repo).
//!
//! VERSIONS ARE READ FROM THE KERNEL, NOT FROM THIS BINARY. `banner.version()`
//! is stamped into the launcher at compile time, so comparing it to the latest
//! tag answered "is this BINARY current" while the command went on to replace a
//! KERNEL somewhere else entirely. With two scopes present those two are
//! routinely different numbers.

const std = @import("std");
const banner = @import("../lib/banner.zig");
const composer_version = @import("../lib/composer_version.zig");
const install_scope = @import("../lib/install_scope.zig");
const kernel = @import("../lib/kernel.zig");
const run_cmd = @import("run.zig");
const util = @import("../lib/util.zig");
const userconfig = @import("../lib/userconfig.zig");
const semver = @import("../lib/semver.zig");
const prompt = @import("../lib/prompt.zig");
const pkg = @import("../lib/pkg.zig");

const Dir = std.Io.Dir;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;
const Scope = install_scope.Scope;

/// Version handling comes from lib/semver.zig rather than a local copy.
///
/// The local `Ver` this replaces STRIPPED any pre-release suffix before
/// comparing, so "v1.1.0-dev.1" was indistinguishable from a stable "v1.1.0"
/// and sorted above "v1.0.21" — meaning publishing a single dev tag would have
/// offered, and installed, that dev build to every stable user running
/// `hkm upgrade`. semver.Version sorts a pre-release BELOW its release, which
/// is what makes a dev tag safe to publish at all.
const Ver = semver.Version;

/// Parse a tag or stamped version, tolerating the `git describe` trailer that
/// tools/bundle.sh produces for builds between releases.
fn parseVer(s_: []const u8) Ver {
    return semver.parseDescribed(s_) orelse .{};
}

const Latest = union(enum) {
    tag: []const u8, // highest matching tag found
    none, // repo reachable but has no release tags yet
    unreachable_, // git failed / offline
};

/// Query the remote repo for the highest v* tag.
///
/// PRE-RELEASE TAGS ARE SKIPPED unless `include_pre` is set. A dev or rc tag is
/// published precisely so people can opt IN to it; treating it as the latest
/// release would push unfinished work to everyone who runs `hkm upgrade`, which
/// is the opposite of what publishing a pre-release is for.
fn latestTag(allocator: std.mem.Allocator, io: Io, env: *EnvMap, include_pre: bool) Latest {
    const url = std.fmt.allocPrint(allocator, "https://github.com/{s}.git", .{banner.repo()}) catch return .unreachable_;
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "git", "ls-remote", "--tags", "--refs", url },
        .environ_map = env,
    }) catch return .unreachable_;
    switch (res.term) {
        .exited => |c| if (c != 0) return .unreachable_,
        else => return .unreachable_,
    }

    var best: ?[]const u8 = null;
    var best_ver: Ver = .{};
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        const marker = "refs/tags/";
        const idx = std.mem.indexOf(u8, line, marker) orelse continue;
        const tag = std.mem.trim(u8, line[idx + marker.len ..], " \t\r");
        if (tag.len == 0) continue;
        const v = semver.Version.parse(tag) orelse continue; // skip non-semver tags
        if (v.pre.len > 0 and !include_pre) continue;
        if (best == null or v.order(best_ver) == .gt) {
            best = allocator.dupe(u8, tag) catch continue;
            best_ver = v;
        }
    }
    return if (best) |b| .{ .tag = b } else .none;
}

/// The file set a release ships, mirroring SRC_PATHS in tools/bundle.sh.
///
/// Kept in step with that script deliberately: a local install that copied a
/// DIFFERENT set than a packaged release would produce an installed kernel that
/// behaves unlike anything a user could get from a .deb, which is the opposite
/// of what testing a local build is for.
const shipped_paths = [_][]const u8{
    "src",           "plugins",       "projects", "templates",
    "composer.json", "composer.lock", "bin/hkm-cli",  "README.md",
    "LICENSE",       "modules",
};

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var check_only = false;
    var from_local = false;
    var dry_run = false;
    var assume_yes = false;
    // Opt IN to dev / rc releases. Off by default: a pre-release must never
    // reach someone who did not ask for one.
    var include_pre = false;
    // --local builds the checkout before copying it. Without this the tools/
    // binaries in zig-out could be older than the source being installed, so
    // "install my local changes" would ship a launcher that predates them —
    // the one failure mode a local test install must not have.
    var build_first = true;
    // Which install to act on. Null = decide from privilege (root → system,
    // otherwise → user), which is what makes `sudo hkm upgrade` and plain
    // `hkm upgrade` two different, predictable commands.
    var scope: ?Scope = null;

    // Same reasoning as `uninstall`: an ignored typo here silently changes WHICH
    // install is replaced. `--systm` would fall through to the privilege default
    // and upgrade the user's install while the operator believed they had named
    // the system one.
    const known = [_][]const u8{
        "--check",  "-c", "--local",  "-l", "--dry-run", "-n",
        "--yes",    "-y", "--pre",    "--user", "-u", "--system",
        "-s",       "--no-build", "--help", "-h",
    };
    if (util.unknownFlag(args[1..], &known)) |bad| {
        prompt.err(std.fmt.allocPrint(allocator, "unknown option: {s}", .{bad}) catch "unknown option");
        prompt.muted("  nothing was changed. Run `hkm upgrade --help` for the accepted flags.");
        return 1;
    }

    for (args[1..]) |a| {
        // Stop where unknownFlag stops. Without this the validator tolerated
        // everything after a `--` while the parser below kept interpreting it,
        // so `hkm upgrade -- --system` passed validation and then selected the
        // system scope from an argument that was explicitly quoted out.
        if (std.mem.eql(u8, a, "--")) break;
        if (std.mem.eql(u8, a, "--check") or std.mem.eql(u8, a, "-c")) check_only = true;
        if (std.mem.eql(u8, a, "--local") or std.mem.eql(u8, a, "-l")) from_local = true;
        if (std.mem.eql(u8, a, "--dry-run") or std.mem.eql(u8, a, "-n")) dry_run = true;
        if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "-y")) assume_yes = true;
        if (std.mem.eql(u8, a, "--pre")) include_pre = true;
        if (std.mem.eql(u8, a, "--user") or std.mem.eql(u8, a, "-u")) scope = .user;
        if (std.mem.eql(u8, a, "--system") or std.mem.eql(u8, a, "-s")) scope = .system;
        if (std.mem.eql(u8, a, "--no-build")) build_first = false;
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printHelp();
            return 0;
        }
    }

    const explicit_scope = scope != null;
    const target = scope orelse install_scope.defaultScope(env);

    banner.print(allocator, io, env);

    // A system upgrade that is not root cannot write /opt, and every step after
    // this point would fail one at a time with a permission error. Say it once,
    // at the top, with the command that works.
    // On macOS the system scope is /Applications/HKM.app, which an admin can
    // usually write without sudo — so the root check below, which is about
    // /opt and dpkg, must not gate it. The real permission question is asked
    // against the actual directory just before the download.
    if (target == .system and !install_scope.bundles_apps and !install_scope.isRoot(env)) {
        prompt.warn("a system upgrade needs root — re-run it as:  sudo hkm upgrade --system");
        prompt.muted("  (or drop --system to update your own user install, which needs no root)");
        return 1;
    }

    if (from_local) return localUpgrade(allocator, io, env, target, dry_run, assume_yes, build_first);

    // Refuse a Homebrew-owned install before ANY plan is printed. The scope
    // machinery below describes the .deb/tarball scopes, which have nothing to
    // do with where a brew-installed launcher actually lives — so reaching the
    // guard later meant first announcing "Target: user-local ~/.local/lib/…,
    // this will be a fresh install" and only then refusing, naming a different
    // path. One accurate sentence beats a plan the command will not carry out.
    if (@import("builtin").os.tag == .macos) {
        if (try kernel.resolveHome(allocator, io, env)) |root| {
            if (homebrewManaged(root)) {
                prompt.warn("this install is managed by Homebrew — hkm must not upgrade it.");
                prompt.item("kernel", root);
                prompt.item("update it", "brew upgrade hkm");
                prompt.muted("  brew replaces the whole Cellar directory, so anything unpacked");
                prompt.muted("  into it is undone by the next `brew upgrade`.");
                return 1;
            }
        }
    }

    // Naming a scope names a LOCATION; naming none means "the install I am
    // running". That distinction matters only where a bundle can legitimately
    // live outside both canonical spots (a custom HKM_APPDIR): defaulting to
    // the scope path there would install a second bundle beside the one in use
    // rather than updating it.
    const on_macos = install_scope.bundles_apps;
    const inst = if (on_macos and !explicit_scope)
        macInstall(allocator, io, env)
    else
        install_scope.detect(allocator, io, env, target);
    if (!inst.resolved) {
        prompt.err("cannot locate a user install directory (no HOME and no HKM_PREFIX).");
        prompt.muted("  set one:  HKM_PREFIX=/srv/hkm hkm upgrade --user");
        return 1;
    }

    prompt.section("Target");
    prompt.item("scope", if (on_macos) macScopeLabel(allocator, env, inst.root) else target.how());
    prompt.item("kernel", inst.root);
    prompt.item("installed", if (inst.present) install_scope.versionLabel(inst.version) else "not installed");

    prompt.muted("checking for updates…");
    const latest = switch (latestTag(allocator, io, env, include_pre)) {
        .tag => |t| t,
        .none => {
            prompt.item("repo", banner.repo());
            prompt.ok("no releases published yet — nothing to update to.");
            return 0;
        },
        .unreachable_ => {
            prompt.warn("could not reach the update server (offline or git missing).");
            prompt.item("repo", banner.repo());
            return 1;
        },
    };
    const latest_ver = parseVer(latest);
    prompt.item("latest", latest);

    // The version of the KERNEL BEING REPLACED, not of this binary. Those are
    // different numbers whenever the launcher on PATH belongs to the other
    // scope — which is the state that made upgrades look like no-ops.
    const current = if (inst.present and inst.version != null)
        parseVer(inst.version.?)
    else
        Ver{}; // absent or unstamped → treat as older than anything, so it installs

    if (!inst.present) {
        prompt.warn(if (on_macos)
            "no install here yet — this will be a fresh install."
        else
            "nothing installed in this scope yet — this will be a fresh install.");
    } else if (inst.version == null) {
        // A `--local` install carries the checkout's composer.json, which is
        // deliberately unstamped. There is nothing to compare, so proceed
        // rather than refuse.
        prompt.warn("the installed kernel carries no version — installing the latest release over it.");
    } else switch (current.order(latest_ver)) {
        .eq => {
            prompt.ok(if (on_macos) "already on the latest version." else "this scope is on the latest version.");
            if (!on_macos) try reportOtherScope(allocator, io, env, target, latest_ver);
            return 0;
        },
        .gt => {
            prompt.ok(if (on_macos)
                "newer than the latest release (dev build)."
            else
                "this scope is newer than the latest release (dev build).");
            if (!on_macos) try reportOtherScope(allocator, io, env, target, latest_ver);
            return 0;
        },
        .lt => prompt.warn("an update is available."),
    }

    if (check_only) {
        prompt.item("to update", if (target == .system) "run: sudo hkm upgrade --system" else "run: hkm upgrade");
        try reportOtherScope(allocator, io, env, target, latest_ver);
        return 0;
    }

    // A git checkout is updated with git, not by unpacking a release over it.
    const git_dir = try std.fs.path.join(allocator, &.{ inst.root, ".git" });
    if (inst.present and util.fileExists(io, git_dir)) {
        prompt.section("Updating (git)");
        var pull = [_][]const u8{ "git", "-C", inst.root, "pull", "--ff-only", "--tags" };
        _ = run_cmd.spawnWait(io, env, &pull) catch {};
        const installer = try std.fs.path.join(allocator, &.{ inst.root, "install.sh" });
        if (util.fileExists(io, installer)) {
            var sh = [_][]const u8{ "sh", installer };
            _ = run_cmd.spawnWait(io, env, &sh) catch {};
        }
        prompt.ok("kernel updated. Verify with: hkm doctor");
        try reportOtherScope(allocator, io, env, target, latest_ver);
        return 0;
    }

    const code = try performPackagedUpgrade(allocator, io, env, target, latest, inst.root);

    // Say what was NOT updated, right after saying what was. This is the exact
    // moment the old behaviour misled: the command reported success, and the
    // very next `hkm` ran the other scope's launcher at the old version with
    // nothing on screen connecting the two.
    if (code == 0) try reportOtherScope(allocator, io, env, target, latest_ver);
    return code;
}

/// Mention the OTHER scope when it is also installed and also behind.
///
/// Without this, "you are on the latest version" is true of the scope that was
/// checked and false of the one the user's PATH actually runs — which is the
/// precise shape of "I upgraded and the version did not change".
fn reportOtherScope(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: Scope, latest: Ver) !void {
    const other: Scope = if (target == .system) .user else .system;
    const inst = install_scope.detect(allocator, io, env, other);
    if (!inst.resolved or !inst.present) return;

    const v = inst.version orelse {
        prompt.blank();
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "note: a {s} install also exists at {s} (unstamped version).",
            .{ other.label(), inst.root },
        ));
        return;
    };

    if (parseVer(v).order(latest) != .lt) return;

    prompt.blank();
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "the {s} install is still on {s} and was NOT touched.",
        .{ other.label(), v },
    ));
    prompt.item("kernel", inst.root);
    prompt.item("update it", if (other == .system) "sudo hkm upgrade --system" else "hkm upgrade --user");
}

/// Where a FRESH macOS install goes: `~/Applications`, never `/Applications`.
///
/// Same default as tools/install-macos.sh, and for the same reason — an install
/// should need no administrator and write nothing outside $HOME. This used to
/// fall back to /Applications, so `hkm upgrade --user` on a machine with no
/// install yet asked for a user-local install and produced a system-wide one.
fn defaultUserAppRoot(allocator: std.mem.Allocator, env: *EnvMap) []const u8 {
    // install_scope owns the layout for both scopes; with no HOME there is no
    // user location, and the machine-wide one is all that is left to name.
    return install_scope.macAppRoot(allocator, env, .user) orelse
        install_scope.macAppRoot(allocator, env, .system).?;
}

/// The install `hkm upgrade` acts on when the platform ships .app bundles.
///
/// install_scope models the Debian/tarball pair — /opt/hkm-kernel and
/// ~/.local/lib/hkm-kernel — which on macOS describes nothing that exists.
/// Reporting through it made `hkm upgrade --user` announce a kernel at
/// ~/.local/lib/hkm-kernel and then write to /Applications: two different
/// places, and neither the one the flag asked for. macOS has exactly one
/// install to speak of — the bundle this launcher self-locates into, or the
/// user-local one a fresh install would create.
fn macInstall(allocator: std.mem.Allocator, io: Io, env: *EnvMap) install_scope.Install {
    const root = (kernel.resolveHome(allocator, io, env) catch null) orelse
        defaultUserAppRoot(allocator, env);

    var out = install_scope.Install{
        .scope = .user,
        .resolved = true,
        .root = root,
        .bin_dir = null,
        .present = false,
        .version = null,
        .launcher = null,
        .vendor = false,
    };
    const manifest = std.fs.path.join(allocator, &.{ root, "composer.json" }) catch return out;
    out.present = util.fileExists(io, manifest);
    if (out.present) out.version = composer_version.ofKernel(allocator, io, root);
    return out;
}

/// How to describe a macOS target: whose directory is it, and does writing
/// there need anything the user has not already got?
fn macScopeLabel(allocator: std.mem.Allocator, env: *EnvMap, root: []const u8) []const u8 {
    if (install_scope.homeDir(allocator, env)) |home| {
        if (util.isInside(root, home)) return "user-local (HKM.app in your home, no root)";
    }
    return "system-wide (/Applications — needs write access there)";
}

/// The directory that CONTAINS the `.app` bundle a kernel root lives inside,
/// or null when this is not a bundle layout at all.
///
/// Walks up looking for the `.app` component rather than counting dirname()
/// calls off the kernel root: the count is a silent trap the moment the layout
/// or the install prefix changes, and getting it wrong does not fail — tar
/// happily unpacks a nested bundle into whatever directory it was handed.
/// Returning null is meaningful: a Homebrew Cellar or a portable extraction has
/// no `.app`, and neither can be upgraded by unpacking a bundle over it.
fn appContainerDir(root: []const u8) ?[]const u8 {
    var dir: ?[]const u8 = root;
    while (dir) |d| {
        if (std.mem.endsWith(u8, d, ".app")) return std.fs.path.dirname(d);
        dir = std.fs.path.dirname(d);
    }
    return null;
}

/// Is this kernel root inside a Homebrew Cellar?
///
/// `/Cellar/` is the marker for both prefixes — /opt/homebrew on Apple Silicon
/// and /usr/local on Intel — and it is what a brew-installed formula always
/// sits under, whatever the tap.
fn homebrewManaged(root: []const u8) bool {
    return std.mem.indexOf(u8, root, "/Cellar/") != null;
}

/// Scratch directory for a downloaded artifact: $TMPDIR, else /tmp — and on
/// Windows %TMP%, else %TEMP%, the order GetTempPath uses.
///
/// macOS gives every user a private, auto-cleaned TMPDIR and only falls back to
/// the world-writable /tmp. Since the artifact name is entirely predictable
/// (hkm-kernel-<version>-<platform>.tar.gz), writing it to a shared /tmp on a
/// multi-user machine is a file another user can pre-create and control.
///
/// Windows has no TMPDIR and no /tmp: falling through to "/tmp" there joined
/// into `/tmp\hkm-kernel-....zip`, a folder that does not exist, and every
/// Windows `hkm upgrade` died with curl's "Failed to open the file".
fn tmpDir(env: *EnvMap) []const u8 {
    return tmpDirFor(env, @import("builtin").os.tag);
}

fn tmpDirFor(env: *EnvMap, os: std.Target.Os.Tag) []const u8 {
    const names: []const []const u8 = if (os == .windows) &.{ "TMP", "TEMP" } else &.{"TMPDIR"};
    for (names) |name| {
        if (env.get(name)) |t| {
            const trimmed = util.trimSlash(std.mem.trim(u8, t, " \t\r\n"));
            if (trimmed.len > 0) return trimmed;
        }
    }
    // Windows always sets TMP/TEMP; this is a last resort, and a folder that
    // exists on every Windows install, unlike /tmp.
    return if (os == .windows) "C:\\Windows\\Temp" else "/tmp";
}

/// Download the release artifact for THIS OS + scope and install it. The binary
/// is built per-OS, so builtin.os.tag / cpu.arch are comptime — only this
/// platform's path is compiled in.
fn performPackagedUpgrade(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    target: Scope,
    latest: []const u8,
    /// The kernel root run() decided on and already reported. Passed in rather
    /// than re-resolved: self-locating again here would silently disagree with
    /// the announced target whenever they differ — `--system` reporting
    /// /Applications and then writing the bundle in your home.
    root: []const u8,
) !u8 {
    const os = @import("builtin").os.tag;
    const ver = composer_version.normalize(latest); // "1.0.1"

    if (os == .linux) return linuxUpgrade(allocator, io, env, target, latest, ver);

    // Decide WHERE this would land before spending a download on it. On macOS
    // an install can be one another package manager owns, and the answer there
    // is to say so rather than to unpack over the top of it.
    const mac_root: ?[]const u8 = if (os == .macos) root else null;

    // Homebrew was already refused in run(), before any plan was printed. What
    // is left to reject here is a layout that is neither: a portable tree, or a
    // kernel reached through an HKM_KERNEL_HOME pin. Unpacking a bundle over
    // one of those has no correct destination, and picking a wrong one is
    // exactly the silent corruption this check exists to prevent.
    if (os == .macos) {
        const container = appContainerDir(mac_root.?) orelse {
            prompt.blank();
            prompt.err("this is not an HKM.app install — hkm cannot upgrade it in place.");
            prompt.item("kernel", mac_root.?);
            prompt.item("update it", "re-run the installer: tools/install-macos.sh");
            return 1;
        };

        // ~/Applications does not exist on a fresh account, and a fresh
        // user-local install is the default path here.
        Dir.cwd().createDirPath(io, container) catch {};

        // Fail on the permission BEFORE spending a download on it, and name the
        // no-root alternative. Discovering this halfway through tar leaves a
        // partly-replaced bundle, which is the one outcome worse than refusing.
        if (!util.canWrite(io, container)) {
            prompt.blank();
            prompt.err("cannot write the install directory.");
            prompt.item("directory", container);
            prompt.item("install without root", "tools/install-macos.sh --user");
            prompt.item("or update in place as root", "sudo hkm upgrade");
            return 1;
        }
    }

    const asset: []const u8 = switch (os) {
        .macos => try std.fmt.allocPrint(allocator, "hkm-kernel-{s}-macos-universal.tar.gz", .{ver}),
        // The .msi, not the zip: it carries a MajorUpgrade, so Windows replaces
        // the installed version in place — same folder, same PATH, same entry in
        // Add or Remove Programs — where unpacking the zip beside it would leave
        // two kernels and an install.bat to run by hand.
        .windows => try std.fmt.allocPrint(allocator, "hkm-kernel-{s}-windows-x64.msi", .{ver}),
        else => return errUnsupported(),
    };

    const url = try assetUrl(allocator, latest, asset);
    const tmp = try std.fs.path.join(allocator, &.{ tmpDir(env), asset });

    prompt.section("Downloading update");
    prompt.item("asset", asset);
    prompt.item("from", url);
    if (!download(io, env, url, tmp)) {
        prompt.err("download failed — check your connection and try again.");
        return 1;
    }

    prompt.section("Installing");
    switch (os) {
        .macos => {
            // Replace the whole .app, then re-resolve composer.
            //
            // The extraction target is the directory CONTAINING HKM.app, not
            // anything inside it: the tarball's top-level entry is `HKM.app/`,
            // so tar recreates the bundle by name. This used to be three
            // dirname() calls off the kernel root, which lands on
            // HKM.app/Contents and therefore unpacked a whole second bundle at
            // HKM.app/Contents/HKM.app while leaving the real kernel untouched
            // — install.sh then re-resolved the OLD tree and the command still
            // printed "updated".
            const app_root = appContainerDir(root).?;
            // Name the member. The tarball also carries install-macos.sh at the
            // top level (so the release asset is usable on its own), and an
            // unrestricted extract drops that script beside the bundle — i.e.
            // straight into /Applications on a default install.
            var untar = [_][]const u8{ "tar", "-xzf", tmp, "-C", app_root, "HKM.app" };
            if ((run_cmd.spawnWait(io, env, &untar) catch 1) != 0) {
                prompt.err("could not unpack the release — the previous kernel is still in place.");
                prompt.muted(try std.fmt.allocPrint(allocator, "  the archive is at {s}", .{tmp}));
                return 1;
            }
            const installer = try std.fs.path.join(allocator, &.{ root, "install.sh" });
            if (util.fileExists(io, installer)) {
                var sh = [_][]const u8{ "sh", installer };
                if ((run_cmd.spawnWait(io, env, &sh) catch 1) != 0) {
                    prompt.err("unpacked, but install.sh failed — the install may be half-updated.");
                    prompt.muted("  re-run it by hand, then check: hkm doctor");
                    return 1;
                }
            }
        },
        .windows => return startMsiUpgrade(allocator, io, env, target, tmp),
        else => return errUnsupported(),
    }

    prompt.blank();
    prompt.ok("updated. Verify with: hkm version");
    return 0;
}

/// Hand the downloaded .msi to Windows Installer and return at once.
///
/// hkm.exe is one of the files the package replaces, and Windows cannot
/// overwrite a running executable. So msiexec is started WITHOUT waiting: this
/// process exits right after, long before the installer reaches the file copy
/// (it costs and validates first). /passive shows a progress bar and asks
/// nothing — except the UAC prompt Windows itself raises for an everyone
/// (per-machine) install.
fn startMsiUpgrade(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: Scope, msi: []const u8) !u8 {
    const log = try std.fmt.allocPrint(allocator, "{s}.log", .{msi});
    const argv = try msiArgv(allocator, target, msi, log);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {
        prompt.err("could not start the Windows Installer (msiexec).");
        prompt.item("run it yourself", msi);
        return 1;
    };
    _ = &child; // not waited on: see above

    prompt.ok("the installer is running — a progress window shows it finishing.");
    prompt.item("installer log", log);
    prompt.muted("  when it closes, open a new terminal and check: hkm version");
    return 0;
}

/// The msiexec command line for an upgrade of `target`. The scope must match
/// the installed one: a per-user package does not replace a per-machine one.
/// Per-user is the package's default (MSIINSTALLPERUSER=1); everyone is
/// ALLUSERS=1 — the same properties CI installs each scope with.
fn msiArgv(allocator: std.mem.Allocator, target: Scope, msi: []const u8, log: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ "msiexec", "/i", msi });
    if (target == .system) try argv.append(allocator, "ALLUSERS=1");
    try argv.appendSlice(allocator, &.{ "/passive", "/norestart", "/l*v", log });
    return argv.toOwnedSlice(allocator);
}

/// Linux publishes one artifact per scope; pick the one that matches.
fn linuxUpgrade(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    target: Scope,
    tag: []const u8,
    ver: []const u8,
) !u8 {
    const arch = switch (@import("builtin").cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => "",
    };

    return switch (target) {
        // ── user: the portable tarball + its own installer. No root anywhere. ──
        .user => blk: {
            if (arch.len == 0) {
                prompt.err("no user-local tarball is published for this architecture.");
                break :blk 1;
            }
            const asset = try std.fmt.allocPrint(allocator, "hkm-kernel-{s}-linux-{s}.tar.gz", .{ ver, arch });
            const url = try assetUrl(allocator, tag, asset);
            const tmp = try std.fs.path.join(allocator, &.{ tmpDir(env), asset });

            prompt.section("Downloading update");
            prompt.item("asset", asset);
            prompt.item("from", url);
            if (!download(io, env, url, tmp)) {
                prompt.err("download failed — check your connection and try again.");
                break :blk 1;
            }

            // The tarball carries the user installer at its top level. Running
            // it — rather than reimplementing the copy here — is what keeps the
            // upgrade identical to a first install: it preserves the project
            // registry, swaps the tree atomically, resolves composer against
            // THIS machine's PHP, and repairs a stale config pin.
            // Unpack into a directory cleared first. A leftover tree from an
            // interrupted run could otherwise supply an install.sh from a
            // different build than the archive just downloaded.
            const work = try std.fmt.allocPrint(allocator, "{s}/hkm-upgrade-{d}", .{ tmpDir(env), std.Thread.getCurrentId() });
            var rm = [_][]const u8{ "rm", "-rf", work };
            _ = run_cmd.spawnWait(io, env, &rm) catch {};
            Dir.cwd().createDirPath(io, work) catch {};
            var untar = [_][]const u8{ "tar", "-xzf", tmp, "-C", work };
            if ((run_cmd.spawnWait(io, env, &untar) catch 1) != 0) {
                prompt.err("could not unpack the release — the previous kernel is still in place.");
                prompt.muted(try std.fmt.allocPrint(allocator, "  the archive is at {s}", .{tmp}));
                break :blk 1;
            }

            const installer = try findInstaller(allocator, io, work, ver, arch);
            if (installer == null) {
                prompt.err("the archive has no install.sh at its top level — cannot continue.");
                prompt.muted(try std.fmt.allocPrint(allocator, "  unpacked at {s}", .{work}));
                break :blk 1;
            }

            prompt.section("Installing (user-local, no root)");
            var sh = [_][]const u8{ "sh", installer.?, tmp };
            const code = run_cmd.spawnWait(io, env, &sh) catch 1;
            if (code != 0) {
                prompt.err("the installer reported a failure — check the output above.");
                break :blk 1;
            }

            prompt.blank();
            prompt.ok("user install updated. Verify with: hkm version");
            break :blk 0;
        },

        // ── system: the .deb, via apt so its dependencies resolve. ────────────
        .system => blk: {
            if (@import("builtin").cpu.arch != .x86_64) {
                prompt.err("only an amd64 .deb is published; your architecture has no prebuilt package.");
                prompt.muted("  the user-local tarball has no such limit:  hkm upgrade --user");
                break :blk 1;
            }
            const asset = try std.fmt.allocPrint(allocator, "hkm-kernel_{s}_amd64.deb", .{ver});
            const url = try assetUrl(allocator, tag, asset);
            const tmp = try std.fs.path.join(allocator, &.{ tmpDir(env), asset });

            prompt.section("Downloading update");
            prompt.item("asset", asset);
            prompt.item("from", url);
            if (!download(io, env, url, tmp)) {
                prompt.err("download failed — check your connection and try again.");
                break :blk 1;
            }

            prompt.section("Installing (system-wide)");
            // Already root by the time we get here (run() refuses otherwise),
            // so call apt directly. Prefixing `sudo` unconditionally broke on
            // the machines where a system install is most useful — containers
            // and CI images run as root and frequently ship no sudo at all.
            var argv = [_][]const u8{ "apt-get", "install", "-y", tmp };
            const code = run_cmd.spawnWait(io, env, &argv) catch 1;
            if (code != 0) {
                // Fallback: dpkg, then repair dependencies, then dpkg AGAIN —
                // and the verdict is that SECOND dpkg, never the repair.
                //
                // `apt-get -f install -y` exits 0 when it finds nothing to
                // repair. So when `dpkg -i` failed for a reason that is not a
                // missing dependency — a truncated download, a corrupt .deb —
                // the repair returned 0 and the old condition
                // (`dpkg_code != 0 and fix_code != 0`) was false. The command
                // then printed "updated" with the previous kernel still
                // installed: the exact outcome this block exists to prevent,
                // and the same "upgrade did nothing" the rest of this release
                // is about. Only a dpkg that succeeds proves the package landed.
                var dpkg = [_][]const u8{ "dpkg", "-i", tmp };
                var verdict = run_cmd.spawnWait(io, env, &dpkg) catch 1;
                if (verdict != 0) {
                    var fix = [_][]const u8{ "apt-get", "-f", "install", "-y" };
                    _ = run_cmd.spawnWait(io, env, &fix) catch {};
                    verdict = run_cmd.spawnWait(io, env, &dpkg) catch 1;
                }
                if (verdict != 0) {
                    prompt.err("installation FAILED — the previous kernel is still in place.");
                    prompt.muted(try std.fmt.allocPrint(allocator, "  the package is downloaded at {s}", .{tmp}));
                    prompt.muted("  try it by hand:  sudo apt-get install -y <path>");
                    break :blk 1;
                }
            }

            prompt.blank();
            prompt.ok("system install updated. Verify with: hkm version");
            break :blk 0;
        },
    };
}

/// `<work>/hkm-kernel-<ver>-linux-<arch>/install.sh`, verified to exist.
///
/// The archive's top-level directory name is fixed by bundle.sh, so it is
/// derived rather than discovered — a directory listing would need a readdir
/// whose API differs across the toolchains this has to build on.
fn findInstaller(allocator: std.mem.Allocator, io: Io, work: []const u8, ver: []const u8, arch: []const u8) !?[]const u8 {
    const top = try std.fmt.allocPrint(allocator, "hkm-kernel-{s}-linux-{s}", .{ ver, arch });
    const path = try std.fs.path.join(allocator, &.{ work, top, "install.sh" });
    return if (util.fileExists(io, path)) path else null;
}

fn assetUrl(allocator: std.mem.Allocator, tag: []const u8, asset: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "https://github.com/{s}/releases/download/{s}/{s}",
        .{ banner.repo(), tag, asset },
    );
}

fn errUnsupported() u8 {
    prompt.err("automatic upgrade is not supported on this platform — download from the releases page.");
    return 1;
}

/// Download url → dest with curl (fallback wget), stdio inherited for a progress bar.
fn download(io: Io, env: *EnvMap, url: []const u8, dest: []const u8) bool {
    var curl = [_][]const u8{ "curl", "-fSL", "--progress-bar", "-o", dest, url };
    if ((run_cmd.spawnWait(io, env, &curl) catch 1) == 0) return true;
    var wget = [_][]const u8{ "wget", "-O", dest, url };
    return (run_cmd.spawnWait(io, env, &wget) catch 1) == 0;
}

fn printHelp() void {
    prompt.intro("hkm upgrade");
    prompt.section("Usage");
    prompt.item("hkm upgrade", "update YOUR install (~/.local) from the latest release — no root");
    prompt.item("sudo hkm upgrade", "update the SYSTEM install (/opt + /usr/bin)");
    prompt.item("hkm upgrade --check", "report what each scope is on, install nothing");
    prompt.item("hkm upgrade --local", "install THIS checkout over an installed kernel");
    prompt.blank();
    prompt.section("Scope");
    prompt.muted("chosen from privilege unless you say otherwise: root → system, else → user");
    prompt.item("--user, -u", "act on ~/.local/lib/hkm-kernel + ~/.local/bin (never needs root)");
    prompt.item("--system, -s", "act on /opt/hkm-kernel + /usr/bin (needs root)");
    prompt.blank();
    prompt.section("Options");
    prompt.item("--local, -l", "source the update from the local checkout instead of GitHub");
    prompt.item("--dry-run, -n", "show what --local would copy, write nothing");
    prompt.item("--yes, -y", "skip the confirmation prompt");
    prompt.item("--no-build", "with --local: skip `zig build`, install what is in tools/zig-out");
    prompt.item("--pre", "consider pre-releases (dev / rc) when checking for updates");
    prompt.item("--check, -c", "check only");
    prompt.item("--help, -h", "show this help");
    prompt.outro("`hkm version` shows both scopes and which one your PATH actually runs");
}

/// `hkm upgrade --local` — install the LOCAL checkout over an INSTALLED kernel.
///
/// The normal upgrade path fetches a published release. This one exists for the
/// case that path cannot serve: you have changed the kernel and want an
/// installed copy — the one projects on this machine actually run — to be that
/// change, without tagging a release first.
///
/// It copies the same file set a release ships (shipped_paths, mirroring
/// bundle.sh), so the result behaves like a real install rather than a
/// half-synced hybrid.
fn localUpgrade(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    target: Scope,
    dry_run: bool,
    assume_yes: bool,
    build_first: bool,
) !u8 {
    // SOURCE: the checkout this command is being run from or pointed at.
    const src = (try resolveSource(allocator, io, env)) orelse {
        prompt.err("no local kernel checkout found.");
        prompt.muted("  set one:  hkm-config set HKM_DEV_HOME /path/to/the/checkout");
        prompt.muted("  or run this from inside it.");
        return 1;
    };

    const inst = install_scope.detect(allocator, io, env, target);
    if (!inst.resolved) {
        prompt.err("cannot locate a user install directory (no HOME and no HKM_PREFIX).");
        prompt.muted("  set one:  HKM_PREFIX=/srv/hkm hkm upgrade --local --user");
        return 1;
    }
    const dest = inst.root;

    // The user scope may not exist yet — creating it is the correct outcome of
    // "install my checkout for me", and refusing would leave a non-root user
    // with no way to get a kernel at all.
    if (target == .user) Dir.cwd().createDirPath(io, dest) catch {};

    // Copying a checkout over itself would delete files mid-walk and leave the
    // only copy of the kernel in an unknown state.
    if (std.mem.eql(u8, util.trimSlash(src), util.trimSlash(dest))) {
        prompt.err("the local checkout IS the installed kernel — there is nothing to copy.");
        prompt.muted(src);
        return 1;
    }

    if (!kernel.isKernelDir(io, src)) {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not a kernel checkout (no composer.json).", .{src}));
        return 1;
    }

    const version = localVersion(allocator, io, env, src) orelse "unknown";

    prompt.section("Local upgrade");
    prompt.item("source", src);
    prompt.item("target", dest);
    prompt.item("scope", target.how());
    prompt.item("version", version);
    prompt.item("installed", if (inst.present) install_scope.versionLabel(inst.version) else "not installed");

    if (dry_run) {
        prompt.blank();
        prompt.section("Would copy");
        for (shipped_paths) |p| prompt.muted(p);
        prompt.outro("Dry run — nothing was written");
        return 0;
    }

    // Overwriting a kernel that projects on this machine run is not something
    // to do on a typo.
    if (!assume_yes and !prompt.confirm(io, "Overwrite the installed kernel with this checkout?", false)) {
        prompt.muted("cancelled");
        return 1;
    }

    // Build the checkout first, so the launcher that gets installed is the one
    // built from the source being installed.
    if (build_first) buildCheckout(allocator, io, env, src);

    // Untracked files under the installed paths are NOT copied — see below —
    // so say which ones, before the install silently omits them.
    warnUntracked(allocator, io, env, src);

    // git ls-files gives exactly the TRACKED files, so build artifacts, vendor/
    // and local scratch never leak into the install — the same guarantee
    // bundle.sh relies on.
    const listing = std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", src, "ls-files", "--recurse-submodules", "--", "src", "plugins", "projects", "templates", "composer.json", "composer.lock", "bin/hkm-cli", "README.md", "LICENSE", "modules" },
        .environ_map = env,
    }) catch {
        prompt.err("could not list the checkout's tracked files (is git installed?).");
        return 1;
    };
    switch (listing.term) {
        .exited => |c| if (c != 0) {
            prompt.err("git ls-files failed in the local checkout.");
            return 1;
        },
        else => return 1,
    }

    const needs_root = !util.canWrite(io, dest);
    if (needs_root) prompt.muted("target is not writable — using sudo");

    var copied: usize = 0;
    var skipped: usize = 0; // tracked by git, absent from the working tree
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, listing.stdout, '\n');
    while (lines.next()) |raw| {
        const rel = std.mem.trim(u8, raw, " \t\r");
        if (rel.len == 0) continue;

        const from = try std.fs.path.join(allocator, &.{ src, rel });
        // bin/hkm-cli is installed under the name the launcher's passthrough
        // expects; bundle.sh does the same rename.
        const rel_dest = if (std.mem.eql(u8, rel, "bin/hkm-cli")) "bin/hkm" else rel;
        const to = try std.fs.path.join(allocator, &.{ dest, rel_dest });

        copyOne(allocator, io, env, from, to, needs_root) catch |e| {
            // A file git tracks but the working tree no longer has is NOT a
            // write failure — nothing was lost, because there was nothing to
            // copy. Treating it as one aborted the install before the launcher
            // was replaced, so a checkout with one uncommitted deletion could
            // never update its own `hkm` binary: every upgrade errored, the
            // stale launcher stayed, and the cause looked unrelated.
            if (e == error.FileNotFound) {
                skipped += 1;
                if (skipped <= 10) {
                    prompt.muted(try std.fmt.allocPrint(
                        allocator,
                        "  skipped {s} — tracked by git, missing from the working tree",
                        .{rel_dest},
                    ));
                }
                continue;
            }
            failed += 1;
            // Every failure, with its cause — capped so a systemic problem does
            // not bury the summary. Reporting only the first meant "7 file(s)
            // could not be written" alongside ONE filename, leaving the reader
            // to guess whether the other six shared that cause.
            if (failed <= 10) {
                prompt.err(try std.fmt.allocPrint(allocator, "{s}: {t}", .{ rel_dest, e }));
            } else if (failed == 11) {
                prompt.muted("  (further failures not listed)");
            }
            continue;
        };
        copied += 1;
        // bin/hkm is the PHP CLI the launcher hands off to — it must stay
        // executable for the same reason.
        if (std.mem.eql(u8, rel_dest, "bin/hkm")) util.chmodExec(io, to);
    }

    prompt.ok(try std.fmt.allocPrint(allocator, "copied {d} file(s)", .{copied}));

    if (skipped > 0) {
        // Worth saying, not worth failing over: the installed kernel matches
        // the working tree, which is what --local promises.
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{d} file(s) are tracked by git but deleted locally — not installed.",
            .{skipped},
        ));
        prompt.muted("    git status --short | grep '^ D'      # see them");
        prompt.muted("    git checkout -- <path>               # restore, or commit the deletion");
    }

    if (failed > 0) {
        prompt.err(try std.fmt.allocPrint(allocator, "{d} file(s) could not be written — the install may be inconsistent.", .{failed}));
        return 1;
    }

    // Record what was installed, so the result can report its own version.
    //
    // The checkout's composer.json has NO version field — build.zig only stamps
    // a release build, deliberately. Copying it verbatim therefore produced an
    // installed kernel that could never say what it was: `hkm version` read
    // "unstamped" forever and `hkm upgrade` had nothing to compare, which is a
    // large part of why a local install looked like it "did not upgrade".
    if (composer_version.writeTo(allocator, io, dest, version)) {
        // Report what actually landed in the file. A `git describe` version is
        // re-spelled as build metadata to satisfy Composer, so echoing the
        // input would name a string the installed kernel does not carry — and
        // the next `hkm version` would appear to contradict this line.
        prompt.item("stamped", composer_version.ofKernel(allocator, io, dest) orelse version);
    } else {
        prompt.muted("  could not record the version in the installed composer.json");
    }

    // The native launcher is built, not tracked, so it is copied separately —
    // and only when it exists, since a checkout that has never run `zig build`
    // has nothing to install.
    installLauncher(allocator, io, env, src, target, needs_root);

    // vendor/ is deliberately not shipped, so dependencies are resolved against
    // the TARGET's PHP rather than whatever the checkout happened to resolve.
    prompt.section("Resolving PHP dependencies");
    const installer = try std.fs.path.join(allocator, &.{ dest, "install.sh" });
    if (util.fileExists(io, installer)) {
        var sh = [_][]const u8{ "sh", installer };
        var sudo_sh = [_][]const u8{ "sudo", "sh", installer };
        const code = run_cmd.spawnWait(io, env, if (needs_root) &sudo_sh else &sh) catch 1;
        if (code != 0) prompt.warn("install.sh reported an error — run it manually in the target to finish.");
    } else {
        // A --local copy carries only tracked files, and install.sh is written
        // by bundle.sh at package time — so it is absent here. Resolve directly,
        // or the target has no vendor/ and cannot boot.
        // --no-scripts: the target is an INSTALLED kernel, never a git
        // checkout, and the only scripts this package defines set up developer
        // git hooks. Running them there printed "fatal: not in a git directory"
        // on every install; guarding the script itself silenced the error but
        // left the resolver echoing a long command line instead. Skipping
        // scripts for a destination that cannot use them removes both, and
        // leaves the script simple for the checkout where it does apply.
        //
        // TWO PATHS, one resolver. When `dest` is writable the package manager
        // compiled into this binary does the work in-process. When it is not,
        // hkm RE-ENTERS ITSELF under sudo — `sudo <hkm> ppkg install` — rather
        // than looking for an external tool: this is the same resolver either
        // way, and nothing but hkm has to be installed for it to work.
        const ccode = blk: {
            if (!needs_root) {
                break :blk pkg.install(allocator, io, env, dest, .{
                    .dev = false,
                    .optimize_autoloader = true,
                    .no_scripts = true,
                }) catch 1;
            }
            const self = env.get("HKM_CLI_PATH") orelse "";
            if (self.len == 0) {
                prompt.warn("this kernel needs root to write vendor/, and hkm cannot find its own path to re-run under sudo.");
                prompt.muted("  set HKM_CLI_PATH, or make the destination writable and try again.");
                break :blk 1;
            }
            var sudo_self = [_][]const u8{ "sudo", self, "ppkg", "install", "--no-dev", "--optimize-autoloader", "--no-interaction", "--no-scripts", "--working-dir", dest };
            break :blk run_cmd.spawnWait(io, env, &sudo_self) catch 1;
        };
        if (ccode != 0) {
            prompt.warn("ppkg install failed — the kernel has no vendor/ and cannot boot.");
            // Name the usual cause. A bare "install failed" sends people to
            // their network or their PHP version, when in practice it is almost
            // always a cache left root-owned by an earlier elevated run — the
            // error surfaces as "Permission denied" on an archive deep inside
            // the download cache.
            prompt.muted("  if it said 'Permission denied' inside the download cache, the cache is root-owned.");
            prompt.muted("  `hkm ppkg diagnose` prints its path; then:");
            prompt.muted("    sudo chown -R \"$USER\" <that path>");
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "  then re-run:  hkm ppkg install --no-dev --working-dir {s}",
                .{dest},
            ));
        }
    }

    try clearStalePin(allocator, io, env, dest);

    prompt.outro("Installed kernel updated from the local checkout. Verify with: hkm version");
    return 0;
}

/// Remove a config.env HKM_KERNEL_HOME pin that this install makes redundant.
///
/// A user install at ~/.local/lib/hkm-kernel is self-located by
/// ~/.local/bin/hkm, so no pin is needed to reach it. Writing one anyway is what
/// created the original fault: config.env is read by BOTH launchers, so the pin
/// a user-level install left behind also redirected /usr/bin/hkm to the user's
/// kernel. Deleting it hands resolution back to self-location, where each
/// launcher finds its own install.
///
/// A pin pointing somewhere ELSE is left alone — that is an operator's
/// deliberate choice about a custom layout, and silently discarding it would be
/// its own surprise. It is reported instead.
fn clearStalePin(allocator: std.mem.Allocator, io: Io, env: *EnvMap, dest: []const u8) !void {
    const pinned = (userconfig.get(allocator, io, env, "HKM_KERNEL_HOME") catch null) orelse return;
    const p = util.trimSlash(std.mem.trim(u8, pinned, " \t\r\n"));
    if (p.len == 0) return;

    if (std.mem.eql(u8, p, util.trimSlash(dest))) {
        if (userconfig.unset(allocator, io, env, "HKM_KERNEL_HOME") catch false) {
            prompt.muted("  removed the now-redundant HKM_KERNEL_HOME pin (the launcher self-locates)");
        }
        return;
    }

    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "config.env still pins HKM_KERNEL_HOME={s}",
        .{p},
    ));
    prompt.muted("  that is only a fallback now, but it will be used if a launcher cannot self-locate.");
    prompt.muted("  clear it with:  hkm-config unset HKM_KERNEL_HOME");
}

/// The checkout to install FROM.
///
/// Order: HKM_DEV_HOME, then the working directory, then the launcher's own
/// location.
///
/// The last of those used to be the only one, via kernel.resolveDevHome — which
/// climbs from the EXECUTABLE's directory. Once the launcher is installed to
/// ~/.local/bin that climb can never reach a checkout, so `hkm upgrade --local`
/// failed for the very user who had just installed it, while HKM_DEV_HOME sat
/// in config.env pointing straight at the answer.
fn resolveSource(allocator: std.mem.Allocator, io: Io, env: *EnvMap) !?[]const u8 {
    if (env.get("HKM_DEV_HOME")) |h| {
        const t = util.trimSlash(std.mem.trim(u8, h, " \t\r\n"));
        if (t.len > 0 and kernel.isKernelDir(io, t)) return try allocator.dupe(u8, t);
    }

    // Walk up from the working directory: running it from anywhere inside the
    // checkout should just work.
    if (env.get("PWD")) |pwd| {
        var cur = util.trimSlash(pwd);
        var depth: usize = 0;
        while (depth < 32 and cur.len > 0) : (depth += 1) {
            if (kernel.isKernelDir(io, cur)) return try allocator.dupe(u8, cur);
            const parent = std.fs.path.dirname(cur) orelse break;
            if (std.mem.eql(u8, parent, cur)) break;
            cur = parent;
        }
    }

    return kernel.resolveDevHome(allocator, io);
}

/// Run `zig build` in the checkout's tools/ before installing it.
///
/// The version passed is `git describe`, so the installed binary reports the
/// exact commit it came from — which is the whole point of a local test
/// install. That string is deliberately NOT composer-valid for a dev checkout
/// ("1.1.0-dev.2-12-g29dccfb"), so the stamper skips composer.json and the
/// working tree stays clean; only the binary carries it.
fn buildCheckout(allocator: std.mem.Allocator, io: Io, env: *EnvMap, src: []const u8) void {
    const tools = std.fs.path.join(allocator, &.{ src, "tools" }) catch return;
    const build_zig = std.fs.path.join(allocator, &.{ tools, "build.zig" }) catch return;
    if (!util.fileExists(io, build_zig)) return; // not a checkout with tools/

    prompt.section("Building");

    const version = localVersion(allocator, io, env, src) orelse "0.0.0-dev";
    const dversion = std.fmt.allocPrint(allocator, "-Dversion={s}", .{version}) catch return;

    var argv = [_][]const u8{ "zig", "build", dversion, "--build-file", build_zig };
    const code = run_cmd.spawnWait(io, env, &argv) catch {
        prompt.warn("zig not found — installing whatever is already in tools/zig-out.");
        return;
    };
    if (code != 0) {
        prompt.warn("build failed — installing whatever is already in tools/zig-out.");
        return;
    }
    prompt.ok(std.fmt.allocPrint(allocator, "built {s}", .{version}) catch "built");
}

/// `git describe` in the checkout, so the source's real version is reported
/// rather than the version this BINARY was stamped with — they differ exactly
/// when a local upgrade is worth doing.
fn localVersion(allocator: std.mem.Allocator, io: Io, env: *EnvMap, src: []const u8) ?[]const u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", src, "describe", "--tags", "--always" },
        .environ_map = env,
    }) catch return null;
    switch (res.term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }
    const t = std.mem.trim(u8, res.stdout, " \t\r\n");
    return if (t.len == 0) null else t;
}

/// Copy one tracked file, creating its parent directory.
fn copyOne(allocator: std.mem.Allocator, io: Io, env: *EnvMap, from: []const u8, to: []const u8, needs_root: bool) !void {
    const parent = std.fs.path.dirname(to) orelse return error.NoParentDir;

    if (needs_root) {
        var mk = [_][]const u8{ "sudo", "mkdir", "-p", parent };
        _ = try run_cmd.spawnWait(io, env, &mk);
        var cp = [_][]const u8{ "sudo", "cp", "-f", from, to };
        if ((try run_cmd.spawnWait(io, env, &cp)) != 0) return error.SudoCopyFailed;
        return;
    }

    Dir.cwd().createDirPath(io, parent) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    const data = try Dir.cwd().readFileAlloc(io, from, allocator, .limited(64 * 1024 * 1024));
    try Dir.cwd().writeFile(io, .{ .sub_path = to, .data = data });
}

/// Name the untracked files that this install will skip.
///
/// `--local` installs `git ls-files` output, which is the right rule: it is what
/// keeps vendor/, build output and scratch files out of the installed kernel.
/// The cost is that a NEW file — a template variant, a new source file — is
/// invisible to it, and the install silently produces a kernel without it. That
/// failure is near-impossible to read from the outside: the command reports
/// success and the feature simply is not there.
fn warnUntracked(allocator: std.mem.Allocator, io: Io, env: *EnvMap, src: []const u8) void {
    const res = std.process.run(allocator, io, .{
        .argv = &.{
            "git",                 "-C",  src, "ls-files", "--others", "--exclude-standard",
            "--",                  "src", "plugins",       "projects", "templates",
            "composer.json",       "bin", "modules",
        },
        .environ_map = env,
    }) catch return;

    var shown: usize = 0;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (shown == 0) {
            prompt.warn("untracked files will NOT be installed — `git add` them first:");
        }
        if (shown < 10) {
            prompt.muted(std.fmt.allocPrint(allocator, "  {s}", .{line}) catch continue);
        }
        shown += 1;
    }
    if (shown > 10) {
        prompt.muted(std.fmt.allocPrint(allocator, "  … and {d} more", .{shown - 10}) catch return);
    }
}

/// Install the freshly built native launcher into the target scope's bin dir.
///
/// The bin dir follows the SCOPE, not the kernel path: a user install's
/// launcher belongs beside its kernel in ~/.local/bin, and writing it to
/// /usr/bin would both need root and overwrite the other install's binary — the
/// two-installs-one-file collision this whole change is about.
fn installLauncher(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    src: []const u8,
    target: Scope,
    needs_root: bool,
) void {
    const built = std.fs.path.join(allocator, &.{ src, "tools", "zig-out", "bin", "hkm" }) catch return;
    if (!util.fileExists(io, built)) {
        prompt.muted("no built launcher in tools/zig-out — run `zig build` there to update the hkm binary too.");
        return;
    }

    const bin_dir = switch (target) {
        .system => install_scope.systemBinDir(allocator, env),
        .user => install_scope.userBinDir(allocator, env) orelse {
            prompt.warn("could not determine a user bin directory (no HOME) — launcher not installed.");
            return;
        },
    };
    if (target == .user) Dir.cwd().createDirPath(io, bin_dir) catch {};

    const targets = [_][]const u8{ "hkm", "hkm-config" };
    var failed: usize = 0;
    var installed_any = false;
    for (targets) |name| {
        const from = std.fs.path.join(allocator, &.{ src, "tools", "zig-out", "bin", name }) catch continue;
        if (!util.fileExists(io, from)) continue;
        const to = std.fs.path.join(allocator, &.{ bin_dir, name }) catch continue;

        var copied = true;
        if (needs_root and target == .system) {
            var cp = [_][]const u8{ "sudo", "cp", "-f", from, to };
            const code = run_cmd.spawnWait(io, env, &cp) catch blk: {
                break :blk @as(u8, 1);
            };
            copied = code == 0;
        } else {
            // Write beside it, then rename over.
            //
            // A running executable cannot be written to (ETXTBSY), and the most
            // ordinary reason for one to be running is a dev server started
            // with this very launcher. Overwriting in place made `hkm upgrade`
            // fail for the entire time `hkm run` was up. rename() replaces the
            // directory entry instead of the file: the running process keeps
            // its old inode and finishes normally, and the next invocation
            // picks up the new build.
            const staged = std.fmt.allocPrint(allocator, "{s}.hkm-new", .{to}) catch continue;
            copyOne(allocator, io, env, from, staged, false) catch {
                copied = false;
            };
            if (copied) {
                util.chmodExec(io, staged);
                Dir.cwd().rename(staged, Dir.cwd(), to, io) catch {
                    Dir.cwd().deleteFile(io, staged) catch {};
                    copied = false;
                };
            }
        }

        if (!copied) {
            // Reported, never swallowed. This used to `catch continue` and then
            // print "native launcher updated" regardless, so an upgrade that
            // installed NOTHING looked identical to one that worked — and the
            // next command silently ran the old binary. The usual cause is the
            // launcher being executed right now (ETXTBSY): a background `hkm`
            // still running holds it busy and every write to it fails.
            failed += 1;
            prompt.warn(std.fmt.allocPrint(
                allocator,
                "could not replace {s} — it is still the OLD build.",
                .{to},
            ) catch "could not replace the launcher — it is still the OLD build.");
            prompt.muted("  check what still holds it:  pgrep -af hkm");
            continue;
        }

        // The copy above writes bytes only, so the executable bit is lost. A
        // launcher installed without it fails at the first invocation with
        // "permission denied", long after the install reported success.
        util.chmodExec(io, to);
        installed_any = true;
    }

    if (failed > 0) return;
    if (installed_any) {
        prompt.ok(std.fmt.allocPrint(allocator, "native launcher updated in {s}", .{bin_dir}) catch "native launcher updated");
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "a release artifact URL is built for the requested tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const url = try assetUrl(a, "v1.3.1", "hkm-kernel-1.3.1-linux-x86_64.tar.gz");
    try std.testing.expect(std.mem.endsWith(u8, url, "/releases/download/v1.3.1/hkm-kernel-1.3.1-linux-x86_64.tar.gz"));
}

test "asset names drop the tag's leading v but the URL path keeps it" {
    // The tag is "v1.3.1" and every artifact is named "1.3.1" — mixing the two
    // up yields a 404 that reads as "download failed, check your connection".
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ver = composer_version.normalize("v1.3.1");
    try std.testing.expectEqualStrings("1.3.1", ver);

    const asset = try std.fmt.allocPrint(a, "hkm-kernel-{s}-linux-x86_64.tar.gz", .{ver});
    const url = try assetUrl(a, "v1.3.1", asset);
    try std.testing.expect(std.mem.indexOf(u8, url, "/v1.3.1/") != null);
    try std.testing.expect(std.mem.indexOf(u8, url, "hkm-kernel-1.3.1-linux") != null);
}

test "an unstamped install compares as older than any release" {
    // A --local install has no version in composer.json. Treating that as
    // "equal" would make `hkm upgrade` refuse to replace it forever, which is
    // the state a user reads as "upgrading does not change the version".
    const latest = parseVer("v1.3.1");
    const unstamped = Ver{};
    try std.testing.expectEqual(std.math.Order.lt, unstamped.order(latest));
}

test "a pre-release sorts below its release so a dev tag is opt-in" {
    try std.testing.expectEqual(std.math.Order.lt, parseVer("1.4.0-dev").order(parseVer("1.4.0")));
    try std.testing.expectEqual(std.math.Order.gt, parseVer("1.4.0").order(parseVer("1.3.1")));
}

test "the .app extraction target is the directory holding the bundle" {
    // The tarball's top-level entry is `HKM.app/`, so tar must be pointed at the
    // bundle's PARENT. The previous three-dirname arithmetic landed on
    // HKM.app/Contents and quietly produced HKM.app/Contents/HKM.app, leaving
    // the real kernel untouched while the command reported success.
    try std.testing.expectEqualStrings(
        "/Applications",
        appContainerDir("/Applications/HKM.app/Contents/Resources/opt/hkm-kernel").?,
    );

    // Depth and prefix are not assumptions — a custom HKM_APPDIR works too.
    try std.testing.expectEqualStrings(
        "/opt/apps",
        appContainerDir("/opt/apps/HKM.app/Contents/Resources/opt/hkm-kernel").?,
    );
}

test "a layout with no .app bundle reports no extraction target" {
    // Null is the signal that this install cannot be upgraded by unpacking a
    // bundle over it — a Homebrew Cellar, or a portable tree.
    try std.testing.expect(appContainerDir("/opt/homebrew/Cellar/hkm/1.4.4/libexec/lib/hkm-kernel") == null);
    try std.testing.expect(appContainerDir("/opt/hkm-kernel") == null);
}

test "a Homebrew-managed kernel is recognised under either prefix" {
    // Apple Silicon and Intel prefixes both contain /Cellar/.
    try std.testing.expect(homebrewManaged("/opt/homebrew/Cellar/hkm/1.4.4/libexec/lib/hkm-kernel"));
    try std.testing.expect(homebrewManaged("/usr/local/Cellar/hkm/1.4.4/libexec/lib/hkm-kernel"));

    try std.testing.expect(!homebrewManaged("/Applications/HKM.app/Contents/Resources/opt/hkm-kernel"));
    try std.testing.expect(!homebrewManaged("/opt/hkm-kernel"));
}

test "on Windows the scratch directory is TMP, then TEMP, never /tmp" {
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();

    // TMPDIR means nothing on Windows; /tmp does not exist there.
    try env.put("TMPDIR", "/tmp");
    try std.testing.expectEqualStrings("C:\\Windows\\Temp", tmpDirFor(&env, .windows));

    try env.put("TEMP", "C:\\Users\\me\\AppData\\Local\\Temp");
    try std.testing.expectEqualStrings("C:\\Users\\me\\AppData\\Local\\Temp", tmpDirFor(&env, .windows));

    // TMP wins over TEMP, as in GetTempPath.
    try env.put("TMP", "D:\\scratch");
    try std.testing.expectEqualStrings("D:\\scratch", tmpDirFor(&env, .windows));

    // ...and neither is read anywhere else.
    try std.testing.expectEqualStrings("/tmp", tmpDirFor(&env, .linux));
}

test "the Windows upgrade runs the .msi for the scope that is installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const user = try msiArgv(a, .user, "C:\\T\\k.msi", "C:\\T\\k.msi.log");
    try std.testing.expectEqual(@as(usize, 7), user.len);
    try std.testing.expectEqualStrings("msiexec", user[0]);
    try std.testing.expectEqualStrings("/i", user[1]);
    try std.testing.expectEqualStrings("C:\\T\\k.msi", user[2]);
    // Per-user is the package default: no ALLUSERS that would turn it per-machine.
    for (user) |arg| try std.testing.expect(!std.mem.startsWith(u8, arg, "ALLUSERS"));
    try std.testing.expectEqualStrings("/passive", user[3]);

    const system = try msiArgv(a, .system, "C:\\T\\k.msi", "C:\\T\\k.msi.log");
    try std.testing.expectEqualStrings("ALLUSERS=1", system[3]);
    try std.testing.expectEqualStrings("/passive", system[4]);
}

test "the scratch directory honours TMPDIR and falls back to /tmp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = EnvMap.init(a);
    defer env.deinit();
    try std.testing.expectEqualStrings("/tmp", tmpDirFor(&env, .linux));

    // macOS hands every user a private TMPDIR, with a trailing slash.
    try env.put("TMPDIR", "/var/folders/ab/T/");
    try std.testing.expectEqualStrings("/var/folders/ab/T", tmpDirFor(&env, .linux));

    // An empty value is not a directory — fall back rather than build "/asset".
    try env.put("TMPDIR", "");
    try std.testing.expectEqualStrings("/tmp", tmpDirFor(&env, .linux));
}
