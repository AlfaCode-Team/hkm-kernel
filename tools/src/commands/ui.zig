//! `hkm ui` — federate enabled plugins' UIs into a project's frontend.
//!
//!   hkm ui [sync] [path|name]        mirror every enabled plugin's ui/ + glue
//!   hkm ui list [path|name]          show enabled plugins that ship a UI
//!   hkm ui link <plugin> [path|name] symlink a plugin ui/ for live co-dev
//!   hkm ui unlink <plugin> [path]    drop the symlink, restore a copied mirror
//!   hkm ui clean [path|name]         remove all generated mirrors + glue
//!
//! A plugin OWNS its UI under `plugins/<Name>/ui/` (independently developed and
//! tested there). A project ACTIVATES that UI only while the plugin is enabled in
//! its bootstrap. This command copies a read-only mirror into
//! `frontend/plugins/<slug>/` and regenerates the registry barrel, manifest and
//! tsconfig path aliases — deterministic, project-over-plugin, never touching the
//! project's own frontend source.

const std = @import("std");
const prompt = @import("../lib/prompt.zig");
const util = @import("../lib/util.zig");
const services = @import("../lib/services.zig");
const ui = @import("../lib/plugin_ui.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;
const UiPlugin = ui.UiPlugin;

const Action = enum { sync, list, link, unlink, clean, init, build };

/// Every flag this command accepts. `hkm ui clean` deletes generated mirrors
/// and `sync` overwrites them, so a mistyped `--force` must not be read as its
/// absence — nor the reverse.
pub const known_flags = [_][]const u8{
    "--force", "-f",
    "--help",  "-h",
    "--list",  "-l",
    "--surface", "-s",
};

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    if (util.unknownFlag(args[2..], &known_flags)) |bad| {
        prompt.err(std.fmt.allocPrint(allocator, "unknown option: {s}", .{bad}) catch "unknown option");
        prompt.hintLine("nothing was changed. `hkm ui --help` lists the accepted flags.");
        return 1;
    }

    var action: Action = .sync;
    var force = false;
    var saw_action = false;
    var list_only = false;
    var surface: ?[]const u8 = null;

    var operands: std.ArrayList([]const u8) = .empty;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printHelp();
            return 0;
        } else if (std.mem.eql(u8, a, "--force") or std.mem.eql(u8, a, "-f")) {
            force = true;
        } else if (std.mem.eql(u8, a, "--list") or std.mem.eql(u8, a, "-l")) {
            list_only = true;
        } else if (std.mem.eql(u8, a, "--surface") or std.mem.eql(u8, a, "-s")) {
            if (i + 1 < args.len) {
                i += 1;
                surface = args[i];
            }
        } else if (std.mem.startsWith(u8, a, "--surface=")) {
            surface = a["--surface=".len..];
        } else if (a.len > 0 and a[0] == '-') {
            // Unreachable: every flag was checked against known_flags above.
        } else if (!saw_action and operands.items.len == 0 and actionFromWord(a) != null) {
            action = actionFromWord(a).?;
            saw_action = true;
        } else {
            try operands.append(allocator, a);
        }
    }

    const ops = operands.items;
    switch (action) {
        .build => return buildCmd(allocator, io, env, op(ops, 0), .{
            .surface = surface,
            .list_only = list_only,
        }),
        .sync => return sync(allocator, io, env, op(ops, 0), force),
        .list => return list(allocator, io, env, op(ops, 0)),
        .init => return initCmd(allocator, io, env, op(ops, 0), force),
        .clean => return cleanCmd(allocator, io, env, op(ops, 0)),
        .link, .unlink => {
            if (ops.len == 0) {
                prompt.err("Usage: hkm ui link|unlink <plugin> [path|name]");
                return 2;
            }
            return linkCmd(allocator, io, env, action, op(ops, 0), op(ops, 1));
        },
    }
}

fn op(l: []const []const u8, n: usize) []const u8 {
    return if (n < l.len) l[n] else "";
}

fn actionFromWord(a: []const u8) ?Action {
    if (std.mem.eql(u8, a, "init") or std.mem.eql(u8, a, "scaffold") or std.mem.eql(u8, a, "new")) return .init;
    // `build` used to be an alias for `sync`, which federated plugin UIs and
    // compiled nothing — so the one word somebody types when they want bundles
    // produced none, said it had succeeded, and left the old ones being served.
    if (std.mem.eql(u8, a, "sync") or std.mem.eql(u8, a, "publish")) return .sync;
    if (std.mem.eql(u8, a, "build") or std.mem.eql(u8, a, "bundle")) return .build;
    if (std.mem.eql(u8, a, "list") or std.mem.eql(u8, a, "ls")) return .list;
    if (std.mem.eql(u8, a, "link")) return .link;
    if (std.mem.eql(u8, a, "unlink")) return .unlink;
    if (std.mem.eql(u8, a, "clean") or std.mem.eql(u8, a, "clear")) return .clean;
    return null;
}

fn requireRoot(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: []const u8) !?[]const u8 {
    return (try services.resolveRoot(allocator, io, env, target)) orelse {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "'{s}' is neither a project folder (with proj.json) nor a registered name.",
            .{if (target.len == 0) "." else target},
        ));
        return null;
    };
}

// ── sync ──────────────────────────────────────────────────────────────────────

fn sync(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: []const u8, force: bool) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;
    prompt.intro("hkm ui sync");

    var plugins: std.ArrayList(UiPlugin) = .empty;
    try ui.discover(allocator, io, env, root, &plugins);

    if (plugins.items.len == 0) {
        prompt.note("No enabled plugin ships a ui/ folder. Nothing to federate.");
        try ui.writeGlue(allocator, io, root, plugins.items);
        prompt.outro("Wrote empty registry (frontend/plugins/).");
        return 0;
    }

    var files: usize = 0;
    var linked: usize = 0;
    for (plugins.items) |p| {
        if (p.linked) {
            linked += 1;
            prompt.ok(try std.fmt.allocPrint(allocator, "{s}  →  {s} (linked, live)", .{ p.name, p.alias }));
            continue;
        }
        const n = try ui.syncPlugin(allocator, io, root, p, force);
        files += n;
        prompt.ok(try std.fmt.allocPrint(allocator, "{s}  →  {s}  ({d} file{s})", .{
            p.name, p.alias, n, if (n == 1) "" else "s",
        }));
    }

    try ui.writeGlue(allocator, io, root, plugins.items);

    prompt.blank();
    prompt.muted(try std.fmt.allocPrint(
        allocator,
        "mirrored {d} file(s) across {d} plugin(s){s} → frontend/plugins/",
        .{ files, plugins.items.len, if (linked > 0) " (some linked)" else "" },
    ));
    prompt.item("frontend/plugins/index.ts", "generated registry barrel");
    prompt.item("frontend/plugins/manifest.json", "machine-readable inventory");
    prompt.item("frontend/tsconfig.plugins.json", "path aliases for TS/bundler");
    prompt.outro("Extend your vite/tsconfig paths from tsconfig.plugins.json.");
    return 0;
}

// ── list ──────────────────────────────────────────────────────────────────────

fn list(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: []const u8) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;
    prompt.intro("hkm ui list");

    var plugins: std.ArrayList(UiPlugin) = .empty;
    try ui.discover(allocator, io, env, root, &plugins);

    if (plugins.items.len == 0) {
        prompt.note("No enabled plugin ships a ui/ folder.");
        return 0;
    }

    for (plugins.items) |p| {
        const state = if (p.linked) "linked" else "copy ";
        prompt.item(
            try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ p.name, state }),
            try std.fmt.allocPrint(allocator, "{s}  ({s}, v{s})", .{ p.alias, p.framework, p.version }),
        );
    }
    prompt.outro("Run `hkm ui sync` to (re)generate the project mirror + glue.");
    return 0;
}

// ── link / unlink ───────────────────────────────────────────────────────────

fn linkCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, action: Action, plugin: []const u8, target: []const u8) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;

    var plugins: std.ArrayList(UiPlugin) = .empty;
    try ui.discover(allocator, io, env, root, &plugins);

    var found: ?UiPlugin = null;
    for (plugins.items) |p| {
        if (util.eqlIgnoreCase(p.name, plugin) or util.eqlIgnoreCase(p.slug, plugin)) {
            found = p;
            break;
        }
    }
    const p = found orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "'{s}' is not an enabled UI plugin in this project.", .{plugin}));
        return 1;
    };

    if (action == .link) {
        if (try ui.linkPlugin(allocator, io, root, p)) {
            prompt.ok(try std.fmt.allocPrint(allocator, "linked frontend/plugins/{s} → {s}", .{ p.slug, p.uiDir }));
        } else {
            prompt.warn("symlink unsupported here — falling back to a copied mirror.");
            _ = try ui.syncPlugin(allocator, io, root, p, true);
        }
    } else {
        if (try ui.unlinkPlugin(allocator, io, root, p.slug)) {
            const n = try ui.syncPlugin(allocator, io, root, p, true);
            prompt.ok(try std.fmt.allocPrint(allocator, "unlinked {s}; restored copied mirror ({d} file(s)).", .{ p.slug, n }));
        } else {
            prompt.note("Not linked — nothing to unlink.");
        }
    }

    // Refresh linked-state + glue.
    var refreshed: std.ArrayList(UiPlugin) = .empty;
    try ui.discover(allocator, io, env, root, &refreshed);
    try ui.writeGlue(allocator, io, root, refreshed.items);
    return 0;
}

// ── init ──────────────────────────────────────────────────────────────────────

fn initCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: []const u8, force: bool) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;
    prompt.intro("hkm ui init");

    var written: usize = 0;
    const ok = ui.initFrontend(allocator, io, env, root, force, &written) catch false;
    if (!ok) {
        prompt.err("Could not locate the frontend template (set HKM_KERNEL_HOME or HKM_TEMPLATES_DIR).");
        return 1;
    }

    if (written == 0) {
        prompt.note("frontend/ already scaffolded — nothing new written (use --force to overwrite).");
    } else {
        prompt.ok(try std.fmt.allocPrint(allocator, "scaffolded frontend/ ({d} file(s))", .{written}));
    }

    // Immediately federate any enabled plugin UIs so the project builds.
    var plugins: std.ArrayList(UiPlugin) = .empty;
    try ui.discover(allocator, io, env, root, &plugins);
    for (plugins.items) |p| {
        if (p.linked) continue;
        _ = try ui.syncPlugin(allocator, io, root, p, false);
        prompt.ok(try std.fmt.allocPrint(allocator, "federated {s} → {s}", .{ p.name, p.alias }));
    }
    try ui.writeGlue(allocator, io, root, plugins.items);

    prompt.blank();
    prompt.section("Next");
    prompt.item("cd frontend && npm install", "install project frontend deps");
    prompt.item("npm run dev", "start the vite dev server (surface: admin)");
    prompt.item("hkm ui sync", "re-federate plugin UIs after enabling a plugin");
    prompt.outro("Add an app: copy src/surfaces/admin → src/surfaces/<name>.");
    return 0;
}

// ── clean ─────────────────────────────────────────────────────────────────────

fn cleanCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, target: []const u8) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;
    try ui.clean(allocator, io, root);
    prompt.ok("removed frontend/plugins/ and tsconfig.plugins.json");
    return 0;
}


// ── hkm ui build ────────────────────────────────────────────────────────────
//
// A project's frontend is not one app. Every directory under
// `frontend/src/surfaces/` is its own buildable surface, selected by vite's
// `--mode <name>`, and a bare `vite build` builds exactly ONE of them — the
// default. Everything else keeps serving whatever was in `app/public/build`
// from the last time somebody remembered, which looks like a caching bug and
// is reported as "my change did not deploy".
//
// So this builds every surface by default, and then CHECKS each one landed:
// vite exiting 0 while a surface produced no chunk is the failure that reaches
// production, because nothing downstream distinguishes "not built today" from
// "not built at all".

const BuildOpts = struct {
    surface: ?[]const u8 = null,
    list_only: bool = false,
};

const Surface = struct {
    name: []const u8,
    dir: []const u8,
};

/// Discover surfaces the way `vite/build-all.mjs` does: a directory under
/// `src/surfaces/` holding an entry, named by its `surface.json` when that
/// names one. Reimplemented rather than shelled out to, because this has to
/// work for `--list` on a machine with no node installed.
fn discoverSurfaces(allocator: std.mem.Allocator, io: Io, frontend: []const u8) ![]Surface {
    var found: std.ArrayList(Surface) = .empty;
    const root = try std.fmt.allocPrint(allocator, "{s}/src/surfaces", .{frontend});
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return found.items;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const name = try allocator.dupe(u8, entry.name);
        const sdir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, name });
        if (!util.dirExists(Io.Dir.cwd(), io, sdir)) continue;

        var label = name;
        const cfg = try std.fmt.allocPrint(allocator, "{s}/surface.json", .{sdir});
        if (Io.Dir.cwd().readFileAlloc(io, cfg, allocator, .limited(64 * 1024))) |body| {
            if (jsonStringField(body, "name")) |declared| label = try allocator.dupe(u8, declared);
        } else |_| {
            // No surface.json is fine — then the entry must be index.tsx, which
            // is the convention the template scaffolds.
            const entry_file = try std.fmt.allocPrint(allocator, "{s}/index.tsx", .{sdir});
            if (!util.fileExists(io, entry_file)) continue;
        }
        try found.append(allocator, .{ .name = label, .dir = sdir });
    }
    return found.items;
}

/// The value of a top-level `"key": "value"` in a small JSON document. Enough
/// for surface.json, and it cannot fail on a file this command does not own.
fn jsonStringField(body: []const u8, key: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&buf, "\"{s}\"", .{key}) catch return null;
    const at = std.mem.indexOf(u8, body, needle) orelse return null;
    const colon = std.mem.indexOfScalarPos(u8, body, at + needle.len, ':') orelse return null;
    const open_quote = std.mem.indexOfScalarPos(u8, body, colon, '"') orelse return null;
    const close_quote = std.mem.indexOfScalarPos(u8, body, open_quote + 1, '"') orelse return null;
    return body[open_quote + 1 .. close_quote];
}

/// Newest mtime anywhere under `path`, in nanoseconds, skipping one named
/// child. Bounded: a frontend has node_modules in it, and walking that would
/// cost more than the build.
///
/// `skip` is how the shared tree is measured without the surfaces: a change in
/// `src/surfaces/africavoting` does not make the `admin` bundle stale, because
/// vite excludes every other surface's directory from the build it is doing.
/// Counting it would mark twenty surfaces stale for an edit that cannot reach
/// them, and a staleness report that cries wolf is one nobody reads.
fn newestMtime(allocator: std.mem.Allocator, io: Io, path: []const u8, depth: usize, skip: ?[]const u8) i128 {
    if (depth == 0) return 0;
    var newest: i128 = 0;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "node_modules")) continue;
        if (skip) |sk| if (std.mem.eql(u8, entry.name, sk)) continue;
        const child = std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, entry.name }) catch continue;
        if (Io.Dir.cwd().statFile(io, child, .{ .follow_symlinks = false })) |st| {
            const m: i128 = st.mtime.nanoseconds;
            if (m > newest) newest = m;
            if (st.kind == .directory) {
                const deeper = newestMtime(allocator, io, child, depth - 1, null);
                if (deeper > newest) newest = deeper;
            }
        } else |_| {}
    }
    return newest;
}

fn mtimeOf(io: Io, path: []const u8) ?i128 {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return st.mtime.nanoseconds;
}

/// Did this surface produce output, and is that output newer than the sources?
const BuildState = enum { missing, stale, current };

fn stateOf(
    allocator: std.mem.Allocator,
    io: Io,
    root: []const u8,
    name: []const u8,
    source_mtime: i128,
) BuildState {
    const out_dir = std.fmt.allocPrint(allocator, "{s}/app/public/build/{s}", .{ root, name }) catch return .missing;
    const manifest = std.fmt.allocPrint(allocator, "{s}/app/public/build/manifest-{s}.json", .{ root, name }) catch return .missing;
    if (!util.dirExists(Io.Dir.cwd(), io, out_dir)) return .missing;
    if (util.dirIsEmpty(Io.Dir.cwd(), io, out_dir)) return .missing;
    const built = mtimeOf(io, manifest) orelse return .missing;
    return if (built < source_mtime) .stale else .current;
}

fn buildCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    target: []const u8,
    opts: BuildOpts,
) !u8 {
    const root = (try requireRoot(allocator, io, env, target)) orelse return 1;
    const frontend = try std.fmt.allocPrint(allocator, "{s}/frontend", .{root});

    prompt.intro("hkm ui build");
    prompt.muted(root);

    if (!util.dirExists(Io.Dir.cwd(), io, frontend)) {
        prompt.err("this project has no frontend/");
        prompt.hint("scaffold one", "hkm ui init");
        return 1;
    }

    const surfaces = try discoverSurfaces(allocator, io, frontend);
    if (surfaces.len == 0) {
        prompt.err("no surfaces under frontend/src/surfaces/");
        prompt.hintLine("a surface is a directory with an index.tsx (or a surface.json naming its entry).");
        return 1;
    }

    // Two mtimes decide staleness: the SHARED tree (components, theme, every
    // federated plugin mirror), which makes every surface stale when it moves,
    // and the surface's own directory, which makes only that one stale.
    const shared_mtime = @max(
        newestMtime(allocator, io, try std.fmt.allocPrint(allocator, "{s}/src", .{frontend}), 6, "surfaces"),
        newestMtime(allocator, io, try std.fmt.allocPrint(allocator, "{s}/plugins", .{frontend}), 4, null),
    );

    if (opts.list_only) {
        prompt.blank();
        prompt.section("Surfaces");
        var stale: usize = 0;
        var missing: usize = 0;
        for (surfaces) |s| {
            const own = newestMtime(allocator, io, s.dir, 6, null);
            const state = stateOf(allocator, io, root, s.name, @max(shared_mtime, own));
            if (state == .stale) stale += 1;
            if (state == .missing) missing += 1;
            prompt.item(s.name, switch (state) {
                .current => "built — newer than every source file",
                .stale => "STALE — sources changed since this was built",
                .missing => "NOT BUILT — nothing is served for this surface",
            });
        }
        prompt.blank();
        if (stale + missing == 0) {
            prompt.ok("every surface is built and current.");
        } else {
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "{d} surface(s) stale, {d} never built",
                .{ stale, missing },
            ));
        }
        return 0;
    }

    // The binary to drive. node_modules/.bin/vite first: that is the version
    // this project pinned, and it is what `npm run build` would run anyway.
    const local_vite = try std.fmt.allocPrint(allocator, "{s}/node_modules/.bin/vite", .{frontend});
    const vite: []const u8 = if (util.fileExists(io, local_vite)) local_vite else "vite";
    if (!util.fileExists(io, local_vite)) {
        prompt.warn("frontend/node_modules/.bin/vite is missing — falling back to a `vite` on PATH.");
        prompt.hint("install deps first", "npm install --prefix frontend");
    }

    var built: usize = 0;
    var failed: std.ArrayList([]const u8) = .empty;
    var empty: std.ArrayList([]const u8) = .empty;

    for (surfaces) |s| {
        if (opts.surface) |only| {
            if (!std.mem.eql(u8, only, s.name)) continue;
        }
        prompt.blank();
        prompt.section(try std.fmt.allocPrint(allocator, "building {s}", .{s.name}));

        var child = std.process.spawn(io, .{
            .argv = &.{ vite, "build", "--mode", s.name },
            .environ_map = env,
            .cwd = .{ .path = frontend },
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch {
            prompt.err("could not run vite.");
            prompt.hint("install the frontend deps", "npm install --prefix frontend");
            return 1;
        };
        const term = child.wait(io) catch {
            try failed.append(allocator, s.name);
            continue;
        };
        const code: u8 = switch (term) {
            .exited => |c| c,
            else => 1,
        };
        if (code != 0) {
            try failed.append(allocator, s.name);
            continue;
        }
        built += 1;

        // vite exiting 0 is not the same as this surface having output. A mode
        // that matches no surface config builds the default one again, under
        // ITS name, and says nothing.
        if (stateOf(allocator, io, root, s.name, 0) == .missing) {
            try empty.append(allocator, s.name);
        }
    }

    if (opts.surface) |only| {
        if (built == 0 and failed.items.len == 0) {
            prompt.err(try std.fmt.allocPrint(allocator, "no surface named '{s}'", .{only}));
            prompt.hint("list them", "hkm ui build --list");
            return 1;
        }
    }

    prompt.blank();
    prompt.item("surfaces built", try std.fmt.allocPrint(allocator, "{d}", .{built}));
    for (empty.items) |name| {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s} built without error but produced no bundle — check its surface.json entry",
            .{name},
        ));
    }
    if (failed.items.len > 0) {
        for (failed.items) |name| {
            prompt.err(try std.fmt.allocPrint(allocator, "{s} failed to build", .{name}));
        }
        return 1;
    }
    if (empty.items.len > 0) return 1;
    prompt.ok("every surface built — app/public/build is current.");
    return 0;
}

fn printHelp() void {
    prompt.intro("hkm ui");
    prompt.section("Usage");
    prompt.item("hkm ui init [path|name]", "scaffold frontend/ from the template + federate UIs");
    prompt.item("hkm ui [sync] [path|name]", "mirror enabled plugins' ui/ + regenerate glue");
    prompt.item("hkm ui list [path|name]", "list enabled plugins that ship a UI");
    prompt.item("hkm ui link <plugin> [path]", "symlink a plugin ui/ for live co-development");
    prompt.item("hkm ui unlink <plugin> [path]", "drop the symlink, restore a copied mirror");
    prompt.item("hkm ui build [path|name]", "build EVERY surface with vite (--surface one, --list to inspect)");
    prompt.item("hkm ui clean [path|name]", "remove all generated mirrors + glue");
    prompt.blank();
    prompt.section("Flags");
    prompt.item("--force, -f", "overwrite even a linked mirror on sync");
    prompt.item("--surface, -s <name>", "build: just this one surface");
    prompt.item("--list, -l", "build: list surfaces and whether each is built and current");
    prompt.blank();
    prompt.section("Convention");
    prompt.item("plugins/<Name>/ui/", "the plugin owns its UI (dev + test in place)");
    prompt.item("plugins/<Name>/ui/ui.json", "optional: alias, entry, framework overrides");
    prompt.item("frontend/plugins/<slug>/", "generated project mirror (do not edit)");
    prompt.outro("Federation activates only for plugins enabled in the bootstrap.");
}

const testing = std.testing;
const testfs = @import("../lib/testfs.zig");

test "surfaces are discovered the way build-all.mjs discovers them" {
    const a = testing.allocator;
    var t = try testfs.Tree.create(a, "surfaces");
    defer t.deinit();

    _ = try t.write("frontend/src/surfaces/admin/index.tsx", "export default 1");
    _ = try t.write("frontend/src/surfaces/app/index.tsx", "export default 1");
    // A surface.json may RENAME the surface: the directory is not the mode.
    _ = try t.write("frontend/src/surfaces/legacy/surface.json", "{ \"name\": \"tickets\" }");
    _ = try t.write("frontend/src/surfaces/legacy/index.tsx", "export default 1");
    // A directory with neither an entry nor a surface.json is not a surface —
    // scratch dirs and editor leftovers live under src/surfaces too.
    _ = try t.mkdir("frontend/src/surfaces/notes");

    const frontend = try t.path("frontend");
    const found = try discoverSurfaces(t.allocator, t.io, frontend);

    var names: [8][]const u8 = undefined;
    for (found, 0..) |s, i| names[i] = s.name;
    try testing.expectEqual(@as(usize, 3), found.len);

    var saw_tickets = false;
    var saw_notes = false;
    for (found) |s| {
        if (std.mem.eql(u8, s.name, "tickets")) saw_tickets = true;
        if (std.mem.eql(u8, s.name, "notes")) saw_notes = true;
    }
    try testing.expect(saw_tickets);
    try testing.expect(!saw_notes);
}

test "a surface with no output is reported as never built" {
    const a = testing.allocator;
    var t = try testfs.Tree.create(a, "unbuilt");
    defer t.deinit();

    _ = try t.write("frontend/src/surfaces/admin/index.tsx", "export default 1");
    try testing.expectEqual(BuildState.missing, stateOf(t.allocator, t.io, t.root, "admin", 0));

    // A manifest with an EMPTY chunk directory is still nothing being served:
    // vite can exit 0 having written no bundle for the mode it was given.
    _ = try t.write("app/public/build/manifest-admin.json", "{}");
    _ = try t.mkdir("app/public/build/admin");
    try testing.expectEqual(BuildState.missing, stateOf(t.allocator, t.io, t.root, "admin", 0));
}

test "a bundle older than its sources is stale, newer is current" {
    const a = testing.allocator;
    var t = try testfs.Tree.create(a, "stale");
    defer t.deinit();

    _ = try t.write("frontend/src/surfaces/admin/index.tsx", "export default 1");
    _ = try t.write("app/public/build/admin/main.js", "built");
    const manifest = try t.write("app/public/build/manifest-admin.json", "{}");
    _ = manifest;

    const built_at = mtimeOf(t.io, try t.path("app/public/build/manifest-admin.json")).?;

    try testing.expectEqual(BuildState.current, stateOf(t.allocator, t.io, t.root, "admin", built_at - 1));
    try testing.expectEqual(BuildState.stale, stateOf(t.allocator, t.io, t.root, "admin", built_at + 1));
}

test "another surface's edit does not make this one stale" {
    const a = testing.allocator;
    var t = try testfs.Tree.create(a, "crosstalk");
    defer t.deinit();

    _ = try t.write("frontend/src/shared/theme.css", "body{}");
    _ = try t.write("frontend/src/surfaces/admin/index.tsx", "export default 1");
    _ = try t.write("frontend/src/surfaces/app/index.tsx", "export default 1");
    // The newest file in the whole tree now belongs to ONE surface. Stamped a
    // second ahead rather than "now", because every file here is written in
    // the same handful of microseconds and a coarser mtime granularity puts
    // them on the same value — which is what the strict `<` below asserts away.
    try t.touchAhead("frontend/src/surfaces/app/index.tsx", 1);

    const src = try t.path("frontend/src");
    const app_file = try t.path("frontend/src/surfaces/app/index.tsx");
    const app_mtime = mtimeOf(t.io, app_file).?;

    // Measured WITH the surfaces, the newest file is app's — which is why the
    // first version of this check marked every other surface stale for an edit
    // vite would not even read: the config excludes other surfaces' directories
    // from the build it is doing.
    const with_surfaces = newestMtime(t.allocator, t.io, src, 6, null);
    try testing.expectEqual(app_mtime, with_surfaces);

    // Measured WITHOUT them, it is the shared file — strictly older.
    const shared = newestMtime(t.allocator, t.io, src, 6, "surfaces");
    try testing.expect(shared < app_mtime);

    // So `admin`, whose bundle was written just after the shared file, is
    // current even though a newer file exists elsewhere in src/.
    _ = try t.write("app/public/build/admin/main.js", "built");
    _ = try t.write("app/public/build/manifest-admin.json", "{}");
    const admin_dir = try t.path("frontend/src/surfaces/admin");
    const own = newestMtime(t.allocator, t.io, admin_dir, 6, null);
    try testing.expectEqual(BuildState.current, stateOf(t.allocator, t.io, t.root, "admin", @max(shared, own)));
}

test "jsonStringField reads a surface.json name and tolerates a broken file" {
    try testing.expectEqualStrings("tickets", jsonStringField("{ \"name\": \"tickets\" }", "name").?);
    try testing.expectEqualStrings("app.tsx", jsonStringField("{\"entry\":\"app.tsx\",\"name\":\"a\"}", "entry").?);
    try testing.expect(jsonStringField("{ \"name\": }", "name") == null);
    // This command does not own surface.json, so a malformed one must not take
    // the build down — it falls back to the directory name.
    try testing.expect(jsonStringField("not json at all", "name") == null);
}

test "unknown flags are refused before anything is deleted" {
    // `hkm ui clean --dryrun` must not be read as `clean`.
    try testing.expectEqualStrings("--dryrun", util.unknownFlag(&.{ "clean", "--dryrun" }, &known_flags).?);
    try testing.expect(util.unknownFlag(&.{ "build", "--surface", "admin" }, &known_flags) == null);
    try testing.expect(util.unknownFlag(&.{ "sync", "--force" }, &known_flags) == null);
}

test "build is its own verb, not an alias for sync" {
    // It was an alias: `hkm ui build` federated plugin mirrors, compiled
    // nothing, and said it had succeeded.
    try testing.expectEqual(Action.build, actionFromWord("build").?);
    try testing.expectEqual(Action.sync, actionFromWord("sync").?);
    try testing.expectEqual(Action.sync, actionFromWord("publish").?);
}
