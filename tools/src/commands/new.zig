//! `hkm new <path>` — native project scaffolder.
//!
//! Creates a FLAT standalone PSP project (the hybrid global-kernel model: the
//! kernel is installed globally, the project owns its own plugins + src/ via a
//! local composer.json + vendor/). The generated layout matches the working
//! demo at psp-shop: a scaffolded directory IS the project root.
//!
//! This is implemented natively in Zig so a packaged install can scaffold a
//! project with NO PHP / Composer present — only `composer install` is needed
//! afterwards to pull the kernel + plugins.
//!
//! The generated files are kept as real templates under `templates/`
//! and read from a templates DIRECTORY at runtime — they are NOT embedded in the
//! binary, so they can be edited without recompiling. Resolution order for the
//! directory (first hit wins):
//!
//!   1. HKM_TEMPLATES_DIR                         (explicit override)
//!   2. HKM_KERNEL_HOME/templates       (dev / installed kernel)
//!   3. <exe_dir>/templates                       (packaged alongside binary)
//!   4. <exe_dir>/../share/hkm/templates          (packaged FHS layout)
//!   5. <kernel_root>/templates         (inferred from the registry)
//!
//! If none can be found, `new` fails with a clear message — there is no
//! compiled-in fallback. Templates use three tokens substituted per project:
//! `{{PROJECT_NAME}}`, `{{STUDLY}}` and `{{DOMAINS_JSON}}`.

const std = @import("std");
const registry = @import("../lib/registry.zig");
const prompt = @import("../lib/prompt.zig");
const util = @import("../lib/util.zig");
const services = @import("../lib/services.zig");
const plugin_assets = @import("../lib/plugin_assets.zig");
const plugins_cmd = @import("plugins.zig");
const plugin_provision = @import("../lib/plugin_provision.zig");

const Dir = std.Io.Dir;
const Io = std.Io;
const EnvMap = std.process.Environ.Map;

/// One generated file:
///   dest — path written inside the new project
///   src  — relative path under the templates dir (null = always-empty file)
const Template = struct {
    dest: []const u8,
    src: ?[]const u8 = null,
};

/// Every file the scaffolder writes. `src` is read from the resolved templates
/// dir at runtime (relative to the templates dir).
const templates = [_]Template{
    .{ .dest = "proj.json", .src = "proj.json" },
    .{ .dest = "composer.json", .src = "composer.json" },
    .{ .dest = ".env.example", .src = "env.example" },
    .{ .dest = ".env", .src = "env.example" },
    .{ .dest = ".gitignore", .src = "gitignore" },
    .{ .dest = "README.md", .src = "README.md" },
    .{ .dest = "app/bootstrap/kernel-autoload.php", .src = "app/bootstrap/kernel-autoload.php" },
    .{ .dest = "app/bootstrap/app.php", .src = "app/bootstrap/app.php" },
    .{ .dest = "app/public/index.php", .src = "app/public/index.php" },
    .{ .dest = "app/public/.htaccess", .src = "app/public/.htaccess" },
    .{ .dest = "app/swoole/index.php", .src = "app/swoole/index.php" },
    .{ .dest = "app/cli/run.php", .src = "app/cli/run.php" },
    .{ .dest = "app/worker/run.php", .src = "app/worker/run.php" },
    .{ .dest = "config/storage.php", .src = "config/storage.php" },
    .{ .dest = "config/let-migrate.php", .src = "config/let-migrate.php" },
    .{ .dest = "config/environments/local.php", .src = "config/environments/local.php" },
    .{ .dest = "config/environments/production.php", .src = "config/environments/production.php" },
    .{ .dest = "config/environments/staging.php", .src = "config/environments/staging.php" },
    .{ .dest = "config/environments/testing.php", .src = "config/environments/testing.php" },
    .{ .dest = "src/README.md", .src = "src/README.md" },
    .{ .dest = "src/Domain/Greeting.php", .src = "src/Domain/Greeting.php" },
    .{ .dest = "src/Application/GreetingService.php", .src = "src/Application/GreetingService.php" },
    .{ .dest = "src/Infrastructure/Http/HomeController.php", .src = "src/Infrastructure/Http/HomeController.php" },
    .{ .dest = "src/Application/Ports/.gitkeep" },
    .{ .dest = "src/Infrastructure/Persistence/.gitkeep" },
    .{ .dest = "resources/welcome.php", .src = "resources/welcome.php" },
    .{ .dest = "var/.gitkeep" },
    .{ .dest = "userdata/.gitkeep" },
};

/// Directory tree created before any file is written.
const dirs = [_][]const u8{
    "app/bootstrap",
    "app/public",
    "app/swoole",
    "app/cli",
    "app/worker",
    "src/Domain",
    "src/Application/Ports",
    "src/Infrastructure/Http",
    "src/Infrastructure/Persistence",
    "config",
    "config/environments",
    "database/migrations",
    "database/seeders",
    "database/factories",
    "resources/layouts",
    "var/logs",
    "var/cache/manifests",
    "var/tmp",
    "var/locks",
    "var/sessions",
    "var/queue",
    "userdata/storage",
};

/// Options parsed from argv for the `new` command.
const Options = struct {
    /// Target directory the project is created in.
    path: []const u8,
    /// Lower-case project name (proj.json "name"); defaults to basename(path).
    name: []const u8,
    /// StudlyCase form of `name` — the project src/ PSR-4 root namespace.
    studly: []const u8,
    /// Domains for proj.json + the kernel registry. Null until resolved (flag or
    /// interactive prompt); see resolveDomains().
    domains: ?[]const []const u8 = null,
    /// --verify-plugins: run each plugin's own test suite while installing.
    /// Off by default — scaffolding installs ~19 pinned, already-released
    /// plugins, and testing each costs a composer install plus a phpunit run.
    verify_plugins: bool = false,
    /// Template variant: "" for the full starter, "simple" for the empty one.
    variant: []const u8 = "",
    /// --no-register skips writing to the kernel projects.json registry.
    register: bool = true,
    /// --no-install skips running `composer install` after scaffolding.
    install: bool = true,
    /// --no-key skips generating + writing APP_KEY into .env.
    key: bool = true,
};

/// Parse `hkm new <path> [--project=<name>] [--domains=a,b]
///                       [--no-register] [--no-install] [--no-key]`.
/// argv[0] = exe, argv[1] = "new", argv[2] = path, then flags.
fn parse(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !?Options {
    var path: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var domains_csv: ?[]const u8 = null;
    var register = true;
    var install = true;
    var key = true;
    var verify_plugins = false;
    var variant: []const u8 = "";

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--project=")) {
            name = a["--project=".len..];
        } else if (std.mem.eql(u8, a, "--project")) {
            if (i + 1 >= args.len) return error.MissingProjectValue;
            i += 1;
            name = args[i];
        } else if (std.mem.startsWith(u8, a, "--domains=")) {
            domains_csv = a["--domains=".len..];
        } else if (std.mem.eql(u8, a, "--domains")) {
            if (i + 1 >= args.len) return error.MissingDomainsValue;
            i += 1;
            domains_csv = args[i];
        } else if (std.mem.eql(u8, a, "--simple") or std.mem.eql(u8, a, "--empty") or
            std.mem.eql(u8, a, "--minimal"))
        {
            variant = "simple";
        } else if (std.mem.startsWith(u8, a, "--template=")) {
            variant = a["--template=".len..];
        } else if (std.mem.eql(u8, a, "--verify-plugins")) {
            verify_plugins = true;
        } else if (std.mem.eql(u8, a, "--no-register")) {
            register = false;
        } else if (std.mem.eql(u8, a, "--no-install")) {
            install = false;
        } else if (std.mem.eql(u8, a, "--no-key")) {
            key = false;
        } else if (std.mem.startsWith(u8, a, "--")) {
            // Unreachable: every flag was checked against known_flags in run().
            continue;
        } else if (path == null) {
            path = a;
        }
    }

    if (path == null) return null;

    const resolved_name = name orelse try defaultName(allocator, io, path.?);
    return Options{
        .path = path.?,
        .name = try allocator.dupe(u8, resolved_name),
        .studly = try studly(allocator, resolved_name),
        .domains = if (domains_csv) |csv| try splitDomains(allocator, csv) else null,
        .verify_plugins = verify_plugins,
        .variant = variant,
        .register = register,
        .install = install,
        .key = key,
    };
}

/// Split a comma-separated domain list, trimming blanks. Returns null if the
/// list has no usable entries (caller falls back to a prompt/default).
fn splitDomains(allocator: std.mem.Allocator, csv: []const u8) !?[]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t\r\n");
        if (d.len > 0) try list.append(allocator, try allocator.dupe(u8, d));
    }
    if (list.items.len == 0) return null;
    return try list.toOwnedSlice(allocator);
}

/// Last path component of a (possibly trailing-slash) path.
fn basename(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var start = end;
    while (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') start -= 1;
    return path[start..end];
}

/// The project name to use when `--project` was not given.
///
/// Normally the last component of the path, but `hkm new .` — the usual way to
/// scaffold into a directory you are already standing in — makes that a literal
/// ".", which then lands in proj.json as `"name": "."`, in composer.json as the
/// package `hkm/.` (a name composer rejects) and in the kernel registry as a
/// project called ".". The same goes for `./`, `..` and a bare `/`. For those,
/// resolve the path on disk and use the real directory's name.
fn defaultName(allocator: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    const base = basename(path);
    const literal_ok = base.len > 0 and
        !std.mem.eql(u8, base, ".") and
        !std.mem.eql(u8, base, "..");
    if (literal_ok) return base;

    const real = Dir.cwd().realPathFileAlloc(io, path, allocator) catch return base;
    defer allocator.free(real);
    const resolved = basename(real);
    // `/` resolves to itself and has no basename; nothing better to offer, so
    // let studly()'s fallback name it.
    return if (resolved.len == 0) base else try allocator.dupe(u8, resolved);
}

/// Convert "psp-shop" / "psp_shop" / "psp shop" → "PspShop".
///
/// The result is written into composer.json as the project's PSR-4 root
/// namespace, so it must be a legal PHP identifier: letters, digits and `_`,
/// not starting with a digit. `util.studly` only treats `-`, `_` and ` ` as
/// separators and passes everything else through, so `hkm new .` — the common
/// way to scaffold in place — used to yield the namespace `".\\": "src/"`,
/// which composer rejects when it dumps the autoloader. Anything that does not
/// survive the filter falls back to "Project" — NOT "App", which the
/// composer.json template already maps to `app/`; a second `App\\` key would
/// be a duplicate, and composer keeps only the last one.
fn studly(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const s = try util.studly(allocator, name);
    defer allocator.free(s);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') try out.append(allocator, c);
    }
    // A namespace may not start with a digit.
    while (out.items.len > 0 and std.ascii.isDigit(out.items[0])) _ = out.orderedRemove(0);

    if (out.items.len == 0) {
        out.deinit(allocator);
        return allocator.dupe(u8, "Project");
    }
    return out.toOwnedSlice(allocator);
}

/// Scaffold the project. Returns the process exit code.
fn printHelp() void {
    prompt.intro("hkm new — create a new PhpServicePlatform project");
    prompt.section("Usage");
    prompt.item("hkm new <path>", "scaffold into <path>");
    prompt.item("  --project=<name>", "project name (default: derived from path)");
    prompt.item("  --domains=a.com,b.com", "comma-separated domains to register");
    prompt.item("  --no-register", "skip kernel registry registration");
    prompt.item("  --simple", "empty project: no plugins at all (aliases: --empty/--minimal)");
    prompt.item("  --template=<name>", "scaffold from a template variant under templates/<name>/");
    prompt.item("  --verify-plugins", "run each plugin's test suite while installing (slow)");
    prompt.item("  --help, -h", "show this help");
    prompt.blank();
    prompt.section("Example");
    prompt.note("hkm new ./my-shop --project=shop --domains=shop.localhost,shop.local");
    prompt.outro("Pass a target path to begin");
}

/// Every flag this command accepts, in one list, so an unrecognised one can be
/// refused before anything is written.
///
/// Scaffolding writes a tree, generates an APP_KEY, runs composer and
/// registers the project. The flags here mostly SUPPRESS one of those
/// (`--no-install`, `--no-key`, `--no-register`), so ignoring a misspelling —
/// which is what this parser used to do — does the thing the operator was
/// explicitly asking it not to.
pub const known_flags = [_][]const u8{
    "--project",
    "--domains",
    "--simple",
    "--empty",
    "--minimal",
    "--template",
    "--verify-plugins",
    "--no-register",
    "--no-install",
    "--no-key",
    "--no-interaction",
    "--help",
    "-h",
};

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    if (util.unknownFlag(args[2..], &known_flags)) |bad| {
        prompt.err(std.fmt.allocPrint(allocator, "unknown option: {s}", .{bad}) catch "unknown option");
        prompt.hintLine("nothing was created. `hkm new --help` lists the accepted flags.");
        return 1;
    }

    // An explicit --help is a successful request and must exit 0; reaching the
    // null branch below means the arguments were wrong, which is an error.
    for (args[@min(2, args.len)..]) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printHelp();
            return 0;
        }
    }

    var opts = (try parse(allocator, io, args)) orelse {
        printHelp();
        return 2;
    };

    const cwd = Dir.cwd();

    prompt.intro(try std.fmt.allocPrint(allocator, "Create project '{s}'", .{opts.name}));

    // Refuse to scaffold into an existing non-empty target (don't clobber).
    if (util.dirExists(cwd, io, opts.path) and !util.dirIsEmpty(cwd, io, opts.path)) {
        prompt.err(try std.fmt.allocPrint(allocator, "Target '{s}' already exists and is not empty.", .{opts.path}));
        return 1;
    }

    // Resolve domains: --domains flag wins; otherwise ask interactively, falling
    // back to "<name>.localhost". These feed BOTH proj.json and the registry.
    opts.domains = try resolveDomains(allocator, io, opts);

    // 1. directory tree
    for (dirs) |sub| {
        const p = try util.join(allocator, opts.path, sub);
        try cwd.createDirPath(io, p);
    }

    // 2. files — read each template from the resolved templates dir, then
    //    substitute tokens. Templates are NOT embedded: a dir is required.
    const tpl_dir = (try services.resolveTemplatesDir(allocator, io, env)) orelse {
        prompt.err("Could not locate the scaffolding templates directory.");
        prompt.muted("Set HKM_TEMPLATES_DIR or HKM_KERNEL_HOME, or run from inside the kernel repo.");
        return 1;
    };
    prompt.muted(try std.fmt.allocPrint(allocator, "templates: {s}", .{tpl_dir}));
    var written: usize = 0;
    for (templates) |t| {
        if (skippedByVariant(opts.variant, t.dest)) continue;
        const raw = (try templateBody(allocator, io, tpl_dir, t, opts.variant)) orelse {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Missing template '{s}' in {s}",
                .{ t.src.?, tpl_dir },
            ));
            return 1;
        };
        const data = try render(allocator, raw, opts);
        const p = try util.join(allocator, opts.path, t.dest);
        try cwd.writeFile(io, .{ .sub_path = p, .data = data });
        written += 1;
    }
    prompt.ok(try std.fmt.allocPrint(allocator, "Scaffolded {d} files", .{written}));

    // 3. register the project in the kernel's projects.json registry.
    if (opts.register) {
        try registerProject(allocator, io, env, opts);
    }

    // 4. generate APP_KEY and write it into .env (done natively — no PHP needed).
    if (opts.key) {
        try generateAppKey(allocator, io, opts);
    }

    // 5. composer install (pull the global kernel + plugins).
    if (opts.install) {
        try composerInstall(allocator, io, env, opts);
    }

    // 6. fetch the plugins the scaffolded bootstrap wires.
    //
    // The template enables a dozen providers (Logger, Crypto, Database, …) and
    // maps Plugins\ to the project's plugins/ directory — but nothing put them
    // there. The kernel stopped shipping plugins when they moved to their own
    // repositories, so a freshly scaffolded project died on its first request
    // with `Class "Plugins\Logger\Provider" does not exist`. They are fetched
    // from git here, which is the same path `hkm plugins install` uses.
    var plugins_missing: usize = 0;
    if (opts.install) {
        plugins_missing = plugin_provision.installEnabled(allocator, io, env, opts.path, .{
            .verify = opts.verify_plugins,
        }) catch blk: {
            prompt.warn("Could not install the bootstrap's plugins — run 'hkm plugins install <name>' later.");
            break :blk 1;
        };
    }

    // 6b. wire each installed plugin's Support/helpers.php require.
    //
    // A helpers file defines global functions (`view()`, `cookie()`, …) that the
    // plugin's own code calls. Nothing autoloads a bare function file, so an
    // unwired one is an undefined-function fatal at the first call — a project
    // that scaffolds cleanly and dies on its first request.
    if (opts.install) {
        _ = plugins_cmd.healSupportRequires(allocator, io, env, opts.path, false) catch 0;
    }

    // 7. publish the assets (config/migrations/seeders/factories/resources) of
    //    every plugin the project bootstrap enables (copy only — no migrate).
    plugin_assets.publishEnabled(allocator, io, env, opts.path) catch {
        prompt.warn("Could not publish plugin assets — run 'hkm plugins enable <p>' later.");
    };

    // What's left for the user to do by hand.
    prompt.note("");
    prompt.note("Next steps:");
    prompt.muted(try std.fmt.allocPrint(allocator, "  cd {s}", .{opts.path}));
    if (!opts.install) prompt.muted("  composer install");
    // Only offer `hkm run` when running it would actually work — otherwise the
    // next step is installing what is missing, listed above.
    if (plugins_missing > 0) {
        prompt.muted("  # install the missing plugins listed above first");
    } else {
        prompt.muted("  hkm run                       # or: php -S localhost:8000 -t app/public");
    }

    // Saying "ready" when the providers the bootstrap wires are not on disk
    // sends the user to `hkm run` for a fatal they were already warned about
    // twenty lines earlier — and the last line is the one that gets read.
    if (plugins_missing > 0) {
        prompt.outro(try std.fmt.allocPrint(
            allocator,
            "Project '{s}' scaffolded — but {d} plugin(s) are missing, so it will not boot yet",
            .{ opts.name, plugins_missing },
        ));
        return 1;
    }

    prompt.outro(try std.fmt.allocPrint(allocator, "Project '{s}' is ready", .{opts.name}));
    return 0;
}

/// Generate a 32-byte APP_KEY (base64), and write it into the project's .env by
/// replacing the empty `APP_KEY=` line. Done in pure Zig so it works even when
/// PHP is not installed.
fn generateAppKey(allocator: std.mem.Allocator, io: Io, opts: Options) !void {
    var raw: [32]u8 = undefined;
    io.random(&raw);

    const Enc = std.base64.standard.Encoder;
    const key = try allocator.alloc(u8, Enc.calcSize(raw.len));
    _ = Enc.encode(key, &raw);

    const env_path = try util.join(allocator, opts.path, ".env");
    const content = Dir.cwd().readFileAlloc(io, env_path, allocator, .limited(1024 * 1024)) catch {
        prompt.warn("Could not read .env — APP_KEY not set.");
        return;
    };

    // Replace the first line beginning with "APP_KEY=" (the empty placeholder).
    var out: std.ArrayList(u8) = .empty;
    var replaced = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        if (!replaced and std.mem.startsWith(u8, line, "APP_KEY=")) {
            try out.appendSlice(allocator, "APP_KEY=");
            try out.appendSlice(allocator, key);
            replaced = true;
        } else {
            try out.appendSlice(allocator, line);
        }
    }

    if (!replaced) {
        prompt.warn("No APP_KEY= line in .env — left unchanged.");
        return;
    }

    try Dir.cwd().writeFile(io, .{ .sub_path = env_path, .data = out.items });

    // The .env now holds the freshly generated APP_KEY (and will hold DB creds,
    // JWT secrets, …). Lock it down to owner-only so it is never world-readable.
    util.chmod600(io, env_path);
    prompt.ok("Generated APP_KEY in .env (chmod 600)");
}

/// Run `composer install` inside the new project. Inherits stdio so the user
/// sees progress; a missing/failing composer is a warning, not a hard error.
fn composerInstall(allocator: std.mem.Allocator, io: Io, env: *EnvMap, opts: Options) !void {
    const composer = env.get("HKM_COMPOSER_BIN") orelse "composer";
    prompt.note("");
    prompt.ok("Running composer install…");

    var child = std.process.spawn(io, .{
        .argv = &.{ composer, "install", "--no-interaction" },
        .environ_map = env,
        .cwd = .{ .path = opts.path },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        prompt.warn("composer not found — skipped. Run `composer install` yourself.");
        prompt.muted("(override the binary with HKM_COMPOSER_BIN)");
        return;
    };

    const term = child.wait(io) catch {
        prompt.warn("composer install did not complete cleanly.");
        return;
    };
    switch (term) {
        .exited => |code| {
            if (code == 0) {
                prompt.ok("Dependencies installed");
            } else {
                prompt.warn(try std.fmt.allocPrint(allocator, "composer install exited with code {d}.", .{code}));
            }
        },
        else => prompt.warn("composer install was interrupted."),
    }
}

/// Decide the project's domains: the --domains flag if given, else an interactive
/// prompt, else the "<name>.localhost" default.
fn resolveDomains(allocator: std.mem.Allocator, io: Io, opts: Options) ![]const []const u8 {
    if (opts.domains) |d| {
        prompt.ok(try std.fmt.allocPrint(allocator, "Domains: {s}", .{try util.joinList(allocator, d)}));
        return d;
    }

    const default = try std.fmt.allocPrint(allocator, "{s}.localhost", .{opts.name});
    const answer = try prompt.text(allocator, io, "Domains (comma-separated)", default);

    return (try splitDomains(allocator, answer)) orelse blk: {
        var one: std.ArrayList([]const u8) = .empty;
        try one.append(allocator, default);
        break :blk try one.toOwnedSlice(allocator);
    };
}

/// Write/refresh this project's entry in the kernel registry (projects.json).
fn registerProject(allocator: std.mem.Allocator, io: Io, env: *EnvMap, opts: Options) !void {
    const jsonPath = (try registry.resolvePath(allocator, io, env)) orelse {
        prompt.warn("Kernel registry not found — skipping registration.");
        prompt.muted("set PSP_PROJECTS_DIR or HKM_KERNEL_HOME, or run `hkm update` later.");
        return;
    };

    try registry.upsert(allocator, io, jsonPath, .{
        .name = opts.name,
        .version = "1.0.0",
        .path = try util.absPath(allocator, env, opts.path),
        .domains = opts.domains orelse &.{},
    });

    prompt.ok(try std.fmt.allocPrint(allocator, "Registered in {s}", .{jsonPath}));
}

// --------------------------------------------------------------------------
// template directory resolution
// --------------------------------------------------------------------------

/// The body for one template: read `<dir>/<src>` from disk. Templates with no
/// `src` (.gitkeep) are always empty. Returns null when a required source file
/// is missing on disk (the caller turns this into a clear error).
/// Read a template file, letting a VARIANT override individual files.
///
/// A variant ships only what differs — `templates/simple/` is one file, the
/// bootstrap — and everything else resolves to the shared template. A full
/// parallel tree would double every file in it and start drifting on the first
/// edit that only landed in one copy.
fn templateBody(allocator: std.mem.Allocator, io: Io, dir: []const u8, t: Template, variant: []const u8) !?[]const u8 {
    const src = t.src orelse return "";

    if (variant.len > 0) {
        const override = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ dir, variant, src });
        if (Dir.cwd().readFileAlloc(io, override, allocator, .limited(8 * 1024 * 1024))) |body| {
            return body;
        } else |_| {}
    }

    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, src });
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch null;
}

/// Files that only make sense alongside the plugin they configure.
///
/// `config/storage.php` configures the Storage plugin, `config/let-migrate.php`
/// the Database one. Scaffolding them into a project with no plugins leaves a
/// beginner reading configuration for something that is not installed and
/// wondering what they are missing. `hkm plugins install storage` publishes its
/// own config when the plugin actually arrives.
const plugin_owned_config = [_][]const u8{
    "config/storage.php",
    "config/let-migrate.php",
    "resources/welcome.php",
};

fn skippedByVariant(variant: []const u8, dest: []const u8) bool {
    if (!std.mem.eql(u8, variant, "simple")) return false;
    for (plugin_owned_config) |p| {
        if (std.mem.eql(u8, p, dest)) return true;
    }
    return false;
}

// --------------------------------------------------------------------------
// template rendering
// --------------------------------------------------------------------------

/// Replace `{{PROJECT_NAME}}`, `{{STUDLY}}` and `{{DOMAINS_JSON}}` in a body.
fn render(allocator: std.mem.Allocator, body: []const u8, opts: Options) ![]const u8 {
    const a = try services.replace(allocator, body, "{{PROJECT_NAME}}", opts.name);
    const b = try services.replace(allocator, a, "{{STUDLY}}", opts.studly);
    return services.replace(allocator, b, "{{DOMAINS_JSON}}", try domainsJson(allocator, opts.domains orelse &.{}));
}

/// Render the domains as a JSON array literal for proj.json, e.g.
///   ["shop.localhost", "shop.local"]  →  multi-line with 8-space item indent.
fn domainsJson(allocator: std.mem.Allocator, domains: []const []const u8) ![]const u8 {
    if (domains.len == 0) return allocator.dupe(u8, "[]");

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "[\n");
    for (domains, 0..) |d, i| {
        try out.appendSlice(allocator, "        \"");
        for (d) |c| switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            else => try out.append(allocator, c),
        };
        try out.appendSlice(allocator, "\"");
        if (i + 1 < domains.len) try out.appendSlice(allocator, ",");
        try out.appendSlice(allocator, "\n");
    }
    try out.appendSlice(allocator, "    ]");
    return out.toOwnedSlice(allocator);
}

// Bootstrap plugin installation now lives in lib/plugin_provision.zig — shared
// with `hkm install`, which needs the identical fetch-and-lock behaviour for
// an existing project whose gitignored plugins/ did not travel with git.

// --------------------------------------------------------------------------
// tests
// --------------------------------------------------------------------------

const testing = std.testing;
const testfs = @import("../lib/testfs.zig");

test "basename takes the last component, trailing slashes and all" {
    try testing.expectEqualStrings("shop", basename("shop"));
    try testing.expectEqualStrings("shop", basename("/srv/www/shop"));
    try testing.expectEqualStrings("shop", basename("/srv/www/shop/"));
    try testing.expectEqualStrings("shop", basename("/srv/www/shop///"));
    try testing.expectEqualStrings("shop", basename("C:\\sites\\shop"));
    try testing.expectEqualStrings("", basename("/"));
    try testing.expectEqualStrings("", basename(""));
    // `hkm new .` is the common way to scaffold in place; the name it yields is
    // a dot, which `studly` has to turn into something usable — see below.
    try testing.expectEqualStrings(".", basename("."));
}

test "studly never returns an empty namespace" {
    // The result is written into composer.json as the project's PSR-4 root, so
    // an empty string there produces `"": "src/"` — a manifest composer rejects.
    const a = testing.allocator;
    inline for (.{
        .{ "psp-shop", "PspShop" },
        .{ "psp_shop", "PspShop" },
        .{ "psp shop", "PspShop" },
        .{ "shop", "Shop" },
    }) |pair| {
        const got = try studly(a, pair[0]);
        defer a.free(got);
        try testing.expectEqualStrings(pair[1], got);
    }
    // Each of these is a path people really type — `hkm new .` most of all.
    // None of them is a legal PHP namespace, and the composer.json this writes
    // is only valid if they all land on the same fallback.
    for ([_][]const u8{ "", ".", "-", "..", "///", "2024", "@", "..." }) |weird| {
        const got = try studly(a, weird);
        defer a.free(got);
        try testing.expectEqualStrings("Project", got);
    }
}

test "splitDomains trims, drops blanks, and reports an empty list as null" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const two = (try splitDomains(aa, "shop.localhost, shop.local")).?;
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("shop.localhost", two[0]);
    try testing.expectEqualStrings("shop.local", two[1]);

    const one = (try splitDomains(aa, " \tshop.test\n ")).?;
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("shop.test", one[0]);

    // A trailing comma is the usual typo and must not produce an empty domain:
    // an empty host in proj.json domains[] fails the kernel boot.
    const trailing = (try splitDomains(aa, "a.test,b.test,")).?;
    try testing.expectEqual(@as(usize, 2), trailing.len);

    try testing.expect(try splitDomains(aa, "") == null);
    try testing.expect(try splitDomains(aa, "   ") == null);
    try testing.expect(try splitDomains(aa, ",,,") == null);
}

test "parse resolves the project name from the path and honours every suppressor" {
    var tree = try testfs.Tree.create(testing.allocator, "new-parse");
    defer tree.deinit();
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const plain = (try parse(aa, tree.io, &.{ "hkm", "new", "/srv/www/shop" })).?;
    try testing.expectEqualStrings("/srv/www/shop", plain.path);
    try testing.expectEqualStrings("shop", plain.name);
    try testing.expectEqualStrings("Shop", plain.studly);
    try testing.expect(plain.domains == null);
    try testing.expect(plain.register and plain.install and plain.key);
    try testing.expect(!plain.verify_plugins);
    try testing.expectEqualStrings("", plain.variant);

    // --project overrides the basename, and the namespace follows it.
    const named = (try parse(aa, tree.io, &.{ "hkm", "new", "/srv/www/shop", "--project=my-store" })).?;
    try testing.expectEqualStrings("my-store", named.name);
    try testing.expectEqualStrings("MyStore", named.studly);

    // Separated form, for every valued flag.
    const sep = (try parse(aa, tree.io, &.{ "hkm", "new", "shop", "--project", "my-store", "--domains", "a.test,b.test" })).?;
    try testing.expectEqualStrings("my-store", sep.name);
    try testing.expectEqual(@as(usize, 2), sep.domains.?.len);

    const off = (try parse(aa, tree.io, &.{ "hkm", "new", "shop", "--no-register", "--no-install", "--no-key", "--verify-plugins" })).?;
    try testing.expect(!off.register and !off.install and !off.key);
    try testing.expect(off.verify_plugins);

    // Three spellings of the same variant, because all three are documented.
    for ([_][]const u8{ "--simple", "--empty", "--minimal" }) |flag| {
        const v = (try parse(aa, tree.io, &.{ "hkm", "new", "shop", flag })).?;
        try testing.expectEqualStrings("simple", v.variant);
    }
    const t = (try parse(aa, tree.io, &.{ "hkm", "new", "shop", "--template=simple" })).?;
    try testing.expectEqualStrings("simple", t.variant);
}

test "parse refuses a valued flag with nothing after it, and no path at all" {
    var tree = try testfs.Tree.create(testing.allocator, "new-parse");
    defer tree.deinit();
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // Without these the flag would swallow the end of argv and the command
    // would scaffold under a name the operator never typed.
    try testing.expectError(error.MissingProjectValue, parse(aa, tree.io, &.{ "hkm", "new", "shop", "--project" }));
    try testing.expectError(error.MissingDomainsValue, parse(aa, tree.io, &.{ "hkm", "new", "shop", "--domains" }));

    // No path: run() prints the help rather than scaffolding into the cwd.
    try testing.expect(try parse(aa, tree.io, &.{ "hkm", "new" }) == null);
    try testing.expect(try parse(aa, tree.io, &.{ "hkm", "new", "--no-install" }) == null);
}

test "a mistyped new flag is refused, not ignored" {
    // `hkm new` writes a tree and an APP_KEY and registers the project; the
    // three `--no-*` flags are the only way to hold any of that back.
    try testing.expectEqualStrings(
        "--no-registry",
        util.unknownFlag(&.{ "new", "shop", "--no-registry" }, &known_flags).?,
    );
    try testing.expectEqualStrings(
        "--nokey",
        util.unknownFlag(&.{ "new", "shop", "--nokey" }, &known_flags).?,
    );
    for ([_][]const u8{
        "--project",  "--domains", "--simple", "--empty",
        "--minimal",  "--template", "--verify-plugins",
        "--no-register", "--no-install", "--no-key", "--help", "-h",
    }) |flag| {
        try testing.expect(util.unknownFlag(&.{flag}, &known_flags) == null);
    }
    try testing.expect(util.unknownFlag(&.{"--domains=a.test,b.test"}, &known_flags) == null);
}

test "domainsJson emits a proj.json array, and escapes what JSON requires" {
    const a = testing.allocator;

    const empty = try domainsJson(a, &.{});
    defer a.free(empty);
    try testing.expectEqualStrings("[]", empty);

    const one = try domainsJson(a, &.{"shop.localhost"});
    defer a.free(one);
    try testing.expectEqualStrings("[\n        \"shop.localhost\"\n    ]", one);

    const two = try domainsJson(a, &.{ "a.test", "b.test" });
    defer a.free(two);
    try testing.expectEqualStrings("[\n        \"a.test\",\n        \"b.test\"\n    ]", two);

    // A quote or a backslash in a host would otherwise produce a proj.json the
    // kernel cannot parse — and the boot failure names the JSON, not the flag.
    const nasty = try domainsJson(a, &.{"a\"b\\c"});
    defer a.free(nasty);
    try testing.expectEqualStrings("[\n        \"a\\\"b\\\\c\"\n    ]", nasty);

    // Whatever it emits must parse as JSON.
    const parsed = try std.json.parseFromSlice([]const []const u8, a, two, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.len);
}

test "skippedByVariant withholds plugin-owned config from the simple template only" {
    try testing.expect(skippedByVariant("simple", "config/storage.php"));
    try testing.expect(skippedByVariant("simple", "config/let-migrate.php"));
    try testing.expect(skippedByVariant("simple", "resources/welcome.php"));
    try testing.expect(!skippedByVariant("simple", "proj.json"));
    try testing.expect(!skippedByVariant("simple", "composer.json"));
    // The full starter ships all of it.
    try testing.expect(!skippedByVariant("", "config/storage.php"));
    try testing.expect(!skippedByVariant("full", "config/storage.php"));
}

test "templateBody prefers a variant override and falls back to the shared file" {
    const a = testing.allocator;
    var tree = try testfs.Tree.create(a, "new-templates");
    defer tree.deinit();

    _ = try tree.write("proj.json", "SHARED");
    _ = try tree.mkdir("simple");
    _ = try tree.write("simple/proj.json", "OVERRIDE");
    _ = try tree.write("composer.json", "SHARED COMPOSER");

    const tpl = Template{ .dest = "proj.json", .src = "proj.json" };

    // No variant → the shared file.
    const shared = (try templateBody(tree.allocator, tree.io, tree.root, tpl, "")).?;
    try testing.expectEqualStrings("SHARED", shared);

    // Variant with an override → the override.
    const over = (try templateBody(tree.allocator, tree.io, tree.root, tpl, "simple")).?;
    try testing.expectEqualStrings("OVERRIDE", over);

    // Variant WITHOUT an override → the shared file, not an error. This is the
    // branch that matters: `simple/` only overrides a handful of files, and if
    // a miss were fatal the simple template would scaffold an empty project.
    const composer = Template{ .dest = "composer.json", .src = "composer.json" };
    const fellback = (try templateBody(tree.allocator, tree.io, tree.root, composer, "simple")).?;
    try testing.expectEqualStrings("SHARED COMPOSER", fellback);

    // A template with no source at all renders as empty, not null.
    const dirOnly = Template{ .dest = "var/cache", .src = null };
    try testing.expectEqualStrings("", (try templateBody(tree.allocator, tree.io, tree.root, dirOnly, "")).?);

    // A missing source is null, so the caller can report it by name.
    const gone = Template{ .dest = "x", .src = "not-there" };
    try testing.expect(try templateBody(tree.allocator, tree.io, tree.root, gone, "") == null);
}

test "render substitutes every placeholder the templates use" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const opts = Options{
        .path = "/srv/www/shop",
        .name = "my-store",
        .studly = "MyStore",
        .domains = &.{ "a.test", "b.test" },
    };
    const out = try render(aa,
        \\{"name":"acme/{{PROJECT_NAME}}","autoload":{"psr-4":{"{{STUDLY}}\\":"src/"}},"domains":{{DOMAINS_JSON}}}
    , opts);

    try testing.expect(std.mem.indexOf(u8, out, "acme/my-store") != null);
    try testing.expect(std.mem.indexOf(u8, out, "MyStore") != null);
    try testing.expect(std.mem.indexOf(u8, out, "a.test") != null);
    // No placeholder may survive into a written file.
    try testing.expect(std.mem.indexOf(u8, out, "{{") == null);

    // A project with no domains yet renders `[]`, which still parses.
    const bare = Options{ .path = "p", .name = "p", .studly = "P" };
    const out2 = try render(aa, "{{DOMAINS_JSON}}", bare);
    try testing.expectEqualStrings("[]", out2);
}

test "hkm new . is named after the directory, not after the dot" {
    // `"name": "."` would reach proj.json, the composer package name `hkm/.`
    // (which composer rejects) and the kernel registry.
    const a = testing.allocator;
    var tree = try testfs.Tree.create(a, "new-dotname");
    defer tree.deinit();
    const nested = try tree.mkdir("acme-shop");

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    for ([_][]const u8{ "", "/", "/." }) |suffix| {
        const path = try std.fmt.allocPrint(aa, "{s}{s}", .{ nested, suffix });
        const opts = (try parse(aa, tree.io, &.{ "hkm", "new", path })).?;
        try testing.expectEqualStrings("acme-shop", opts.name);
        try testing.expectEqualStrings("AcmeShop", opts.studly);
    }

    // `..` from inside the nested directory resolves to the tree itself.
    const up = try std.fmt.allocPrint(aa, "{s}/..", .{nested});
    const parent = (try parse(aa, tree.io, &.{ "hkm", "new", up })).?;
    try testing.expectEqualStrings(basename(tree.root), parent.name);

    // A path that does not exist yet cannot be resolved; the literal stands,
    // and studly() still has to produce a legal namespace from it.
    const missing = (try parse(aa, tree.io, &.{ "hkm", "new", "./not-created-yet/." })).?;
    try testing.expectEqualStrings("Project", missing.studly);

    // --project always wins, resolution or not.
    const named = (try parse(aa, tree.io, &.{ "hkm", "new", ".", "--project=explicit" })).?;
    try testing.expectEqualStrings("explicit", named.name);
}
