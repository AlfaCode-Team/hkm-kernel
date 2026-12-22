//! `hkm sync` — the device synchronisation engine's command surface.
//!
//! Everything here is a thin shell over src/sync: parse flags, open the realm,
//! call one function, print the result. The engine holds no opinion about
//! terminals and this file holds none about merging.
//!
//! WHERE THE REALM LIVES
//!     --dir PATH, else $HKM_SYNC_DIR, else ./var/sync/default
//! A project keeps its realms under var/sync/<name>, beside var/cache — they
//! are state, not configuration, and nothing there belongs in git.

const std = @import("std");
const builtin = @import("builtin");
const memory = @import("../lib/memory.zig");
const prompt = @import("../lib/prompt.zig");
const sync = @import("../sync/root.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const Store = sync.Store;
const Op = sync.Op;

const default_dir = "var/sync/default";

const Args = struct {
    dir: []const u8 = default_dir,
    token: []const u8 = "",
    listen: ?[]const u8 = null,
    socket: ?[]const u8 = null,
    name: []const u8 = "",
    /// Sync partition — the unit of subscription and of access control. Empty
    /// is the realm's default partition.
    partition: []const u8 = "",
    since: u64 = 0,
    limit: usize = 50,
    prune: bool = false,
    keep_days: ?u64 = null,
    wait_ms: u64 = 0,
    json: bool = false,
    /// Origins a browser may upgrade from. Empty refuses every request that
    /// carries an `Origin` header at all.
    origins: [][]const u8 = &.{},
    partition_tokens: []sync.PartitionToken = &.{},
    idle_ms: u64 = 0,
    repair: bool = false,
    /// Match every scope BENEATH `partition` too — one subscription for a
    /// whole project rather than a list of rooms to keep in step.
    /// `--deep` was parsed and never read by anything.
    ///
    /// It was advertised in the help as "...and every scope beneath it" and in
    /// `room create`'s closing hint as the way to take "a project-wide pull" —
    /// and neither was true. A sync and a live pull already carry every scope
    /// (`client.zig` defaults `deep` to true and the CLI never narrows it), so
    /// there is nothing the flag could switch on. It is still ACCEPTED, so a
    /// script that passes it does not start failing, but it now says plainly
    /// that it does nothing rather than letting an operator believe a pull was
    /// narrower or wider than it was.
    deep: bool = false,
    /// serve: refuse the HTTP/1.1 bridge, leaving only the line protocol and
    /// WebSockets.
    no_http: bool = false,
    /// serve: refuse a scope unless the device is a member of it in the
    /// directory.
    require_membership: bool = false,
    insecure_cleartext: bool = false,
    tls_verify: sync.tls.Verify = .system,
    tls_ca: ?[]const u8 = null,
    /// cred issue: the credential may read but never write.
    read_only: bool = false,
    /// cred issue: let this credential push ops attributed to OTHER devices.
    /// Off by default; see `creds.Entry.may_forward`.
    may_forward: bool = false,
    /// cred issue / renew: how long the credential lasts, in milliseconds
    /// from now. Null never expires.
    expires_in_ms: ?u64 = null,
    /// Where the encryption key comes from. At most one of these is set; the
    /// parser refuses two, because guessing which one an operator meant is how
    /// a realm gets written under a key nobody recorded.
    key_file: ?[]const u8 = null,
    passphrase_env: ?[]const u8 = null,
    passphrase_file: ?[]const u8 = null,
    /// `key set` / `key rotate`: the key to move TO, as against the one that
    /// opens the realm now.
    new_key_file: ?[]const u8 = null,
    new_passphrase_env: ?[]const u8 = null,
    new_passphrase_file: ?[]const u8 = null,
    /// `key clear`: yes, really decrypt this realm.
    yes: bool = false,
    /// The key as resolved from the flags above. Filled in by `run`, where the
    /// environment and the io are both in reach; `.none` is a cleartext realm.
    secret: sync.vault.Secret = .none,
    /// Ceiling on the oplog, in MiB. Zero means the built-in default.
    ///
    /// Worth setting explicitly on a server: the log is read into memory
    /// whole, so this number is also the realm's resident size, and the
    /// default is sized for a device rather than for a host.
    max_log_mb: usize = 0,
    /// Consumer group name, for `consume` / `commit` / `retire`.
    group: []const u8 = "",
    /// consume: start here instead of the group's committed offset.
    from: ?u64 = null,
    /// consume / watch: keep going instead of returning after one page.
    follow: bool = false,
    /// grant: the role to give — owner, editor or viewer.
    role: []const u8 = "editor",
    /// grant / revoke: the device id, 16 hex digits.
    device: []const u8 = "",
    /// watch: hold a live socket only when at least this many devices are
    /// connected. Zero always goes live.
    live_above: usize = 0,
    /// The first unrecognised `--flag`, if there was one. Reported before any
    /// work happens rather than silently absorbed.
    bad_flag: ?[]const u8 = null,
    /// A recognised flag whose VALUE could not be parsed. Separate from
    /// `bad_flag` because "unknown option: --expires-in" is a lie when the
    /// option is perfectly well known and `30x` is the problem.
    bad_value: ?[]const u8 = null,
    rest: [][]const u8 = &.{},
};

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    // argv is `hkm sync <verb> …`
    if (argv.len < 3) {
        printHelp();
        return 0;
    }
    const verb = argv[2];
    if (std.mem.eql(u8, verb, "help") or std.mem.eql(u8, verb, "--help") or std.mem.eql(u8, verb, "-h")) {
        printHelp();
        return 0;
    }

    var args = try parseArgs(allocator, env, argv[3..]);
    if (args.bad_flag) |flag| {
        prompt.err(try std.fmt.allocPrint(allocator, "unknown option: {s}", .{flag}));
        prompt.hint("see the options", "hkm sync help");
        return 1;
    }
    if (args.bad_value) |why| {
        prompt.err(why);
        prompt.hint("see the options", "hkm sync help");
        return 1;
    }
    if (args.deep) {
        prompt.warn("--deep does nothing: a sync and a live pull already carry every scope beneath the one named");
    }

    // Resolved once, here, for every verb: the encryption key is not a
    // per-command concern and a verb that forgot to ask for it would open an
    // encrypted realm and fail with a confusing error — or, worse, create a
    // cleartext one beside it.
    args.secret = resolveSecret(allocator, io, env, .{
        .key_file = args.key_file,
        .passphrase_env = args.passphrase_env,
        .passphrase_file = args.passphrase_file,
    }) catch |e| return reportSecretFailure(allocator, e);

    const Verb = enum {
        init,
        clone,
        serve,
        set,
        inc,
        add,
        rm,
        del,
        get,
        ls,
        log,
        stat,
        devices,
        forget,
        verify,
        compact,
        push,
        pull,
        now,
        watch,
        group,
        project,
        room,
        rooms,
        members,
        grant,
        revoke,
        who,
        consume,
        consumers,
        retire,
        cred,
        backup,
        key,
        unknown,
    };
    const which: Verb = blk: {
        const names = .{
            .{ "init", Verb.init },       .{ "clone", Verb.clone },     .{ "serve", Verb.serve },
            .{ "set", Verb.set },         .{ "inc", Verb.inc },         .{ "add", Verb.add },
            .{ "rm", Verb.rm },           .{ "del", Verb.del },         .{ "get", Verb.get },
            .{ "ls", Verb.ls },           .{ "log", Verb.log },         .{ "stat", Verb.stat },
            .{ "devices", Verb.devices }, .{ "verify", Verb.verify },   .{ "compact", Verb.compact },
            .{ "forget", Verb.forget },   .{ "push", Verb.push },       .{ "pull", Verb.pull },
            .{ "now", Verb.now },         .{ "watch", Verb.watch },     .{ "group", Verb.group },
            .{ "project", Verb.project }, .{ "room", Verb.room },       .{ "rooms", Verb.rooms },
            .{ "members", Verb.members }, .{ "grant", Verb.grant },     .{ "revoke", Verb.revoke },
            .{ "who", Verb.who },         .{ "consume", Verb.consume }, .{ "consumers", Verb.consumers },
            .{ "retire", Verb.retire },   .{ "cred", Verb.cred },       .{ "backup", Verb.backup },
            .{ "key", Verb.key },
        };
        inline for (names) |n| if (std.mem.eql(u8, verb, n[0])) break :blk n[1];
        break :blk .unknown;
    };

    return switch (which) {
        .init => cmdInit(allocator, io, args),
        .clone => cmdClone(allocator, io, args),
        .serve => cmdServe(allocator, io, args),
        .set, .inc, .add, .rm, .del => cmdWrite(allocator, io, verb, args),
        .get => cmdGet(allocator, io, args),
        .ls => cmdList(allocator, io, args),
        .log => cmdLog(allocator, io, args),
        .stat => cmdStat(allocator, io, args),
        .devices => cmdDevices(allocator, io, args),
        .forget => cmdForget(allocator, io, args),
        .verify => cmdVerify(allocator, io, args),
        .compact => cmdCompact(allocator, io, args),
        .push, .pull, .now => cmdSync(allocator, io, verb, args),
        .watch => cmdWatch(allocator, io, args),
        .group => cmdDirectory(allocator, io, .group, args),
        .project => cmdDirectory(allocator, io, .project, args),
        .room => cmdDirectory(allocator, io, .room, args),
        .rooms => cmdRooms(allocator, io, args),
        .members => cmdMembers(allocator, io, args),
        .grant => cmdGrant(allocator, io, args),
        .revoke => cmdRevoke(allocator, io, args),
        .who => cmdWho(allocator, io, args),
        .consume => cmdConsume(allocator, io, args),
        .consumers => cmdConsumers(allocator, io, args),
        .retire => cmdRetire(allocator, io, args),
        .cred => cmdCred(allocator, io, args),
        .backup => cmdBackup(allocator, io, args),
        .key => cmdKey(allocator, io, env, args),
        .unknown => {
            prompt.err(try std.fmt.allocPrint(allocator, "unknown sync command: {s}", .{verb}));
            prompt.hint("see the verbs", "hkm sync help");
            return 1;
        },
    };
}

fn parseArgs(
    allocator: std.mem.Allocator,
    env: *std.process.Environ.Map,
    tail: []const []const u8,
) !Args {
    var a: Args = .{};
    if (env.get("HKM_SYNC_DIR")) |d| if (d.len > 0) {
        a.dir = d;
    };
    if (env.get("HKM_SYNC_TOKEN")) |t| if (t.len > 0) {
        a.token = t;
    };
    // The key's own environment defaults, so a server unit file names the key
    // once rather than on every invocation. A flag overrides them.
    if (env.get("HKM_SYNC_KEY_FILE")) |f| if (f.len > 0) {
        a.key_file = f;
    };
    if (env.get("HKM_SYNC_PASSPHRASE")) |pp| if (pp.len > 0) {
        // The variable itself, not its value: `resolveSecret` reads it back
        // out of the environment, so the passphrase never becomes a command
        // line argument and never shows up in `ps`.
        a.passphrase_env = "HKM_SYNC_PASSPHRASE";
    };

    var rest: std.ArrayList([]const u8) = .empty;
    var origins: std.ArrayList([]const u8) = .empty;
    var partition_tokens: std.ArrayList(sync.PartitionToken) = .empty;
    var i: usize = 0;
    while (i < tail.len) : (i += 1) {
        const arg = tail[i];
        const Pair = struct {
            flag: []const u8,
            field: enum { dir, token, listen, socket, name, partition, group, role, device },
        };
        const pairs = [_]Pair{
            .{ .flag = "--dir", .field = .dir },
            .{ .flag = "--token", .field = .token },
            .{ .flag = "--listen", .field = .listen },
            .{ .flag = "--socket", .field = .socket },
            .{ .flag = "--name", .field = .name },
            .{ .flag = "--partition", .field = .partition },
            // `--scope` and `--room` are the same field: a scope IS the path
            // `group.project.room`, and a room is simply the deepest one. Two
            // spellings because an operator typing `--room` means a room and
            // should not have to know that the engine calls it a partition.
            .{ .flag = "--scope", .field = .partition },
            .{ .flag = "--room", .field = .partition },
            .{ .flag = "--group-scope", .field = .partition },
            .{ .flag = "--group", .field = .group },
            .{ .flag = "--role", .field = .role },
            .{ .flag = "--device", .field = .device },
        };
        var matched = false;
        for (pairs) |p| {
            if (!std.mem.eql(u8, arg, p.flag)) continue;
            matched = true;
            if (i + 1 >= tail.len) break;
            i += 1;
            switch (p.field) {
                .dir => a.dir = tail[i],
                .token => a.token = tail[i],
                .listen => a.listen = tail[i],
                .socket => a.socket = tail[i],
                .name => a.name = tail[i],
                .partition => a.partition = tail[i],
                .group => a.group = tail[i],
                .role => a.role = tail[i],
                .device => a.device = tail[i],
            }
            break;
        }
        if (matched) continue;

        if (std.mem.eql(u8, arg, "--prune")) {
            a.prune = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            a.json = true;
        } else if (std.mem.eql(u8, arg, "--since") and i + 1 < tail.len) {
            i += 1;
            a.since = std.fmt.parseInt(u64, tail[i], 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--limit") and i + 1 < tail.len) {
            i += 1;
            a.limit = std.fmt.parseInt(usize, tail[i], 10) catch 50;
        } else if (std.mem.eql(u8, arg, "--wait") and i + 1 < tail.len) {
            i += 1;
            a.wait_ms = std.fmt.parseInt(u64, tail[i], 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--partition-token") and i + 1 < tail.len) {
            i += 1;
            // `<partition>:<secret>`. Split at the FIRST colon: a partition
            // name cannot contain one, a secret very well might.
            const spec = tail[i];
            const colon = std.mem.indexOfScalar(u8, spec, ':') orelse {
                a.bad_flag = "--partition-token (expected <partition>:<secret>)";
                return a;
            };
            try partition_tokens.append(allocator, .{
                .partition = spec[0..colon],
                .token = spec[colon + 1 ..],
            });
        } else if (std.mem.eql(u8, arg, "--origin") and i + 1 < tail.len) {
            i += 1;
            try origins.append(allocator, tail[i]);
        } else if (std.mem.eql(u8, arg, "--idle") and i + 1 < tail.len) {
            i += 1;
            a.idle_ms = (std.fmt.parseInt(u64, tail[i], 10) catch 0) * 1000;
        } else if (std.mem.eql(u8, arg, "--repair")) {
            a.repair = true;
        } else if (std.mem.eql(u8, arg, "--deep")) {
            a.deep = true;
        } else if (std.mem.eql(u8, arg, "--no-http")) {
            a.no_http = true;
        } else if (std.mem.eql(u8, arg, "--require-membership")) {
            a.require_membership = true;
        } else if (std.mem.eql(u8, arg, "--insecure-cleartext")) {
            a.insecure_cleartext = true;
        } else if (std.mem.eql(u8, arg, "--max-log-mb") and i + 1 < tail.len) {
            i += 1;
            a.max_log_mb = std.fmt.parseInt(usize, tail[i], 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            a.read_only = true;
        } else if (std.mem.eql(u8, arg, "--may-forward")) {
            a.may_forward = true;
        } else if (std.mem.eql(u8, arg, "--yes")) {
            a.yes = true;
        } else if (std.mem.eql(u8, arg, "--expires-in") and i + 1 < tail.len) {
            i += 1;
            a.expires_in_ms = parseDuration(tail[i]) orelse {
                a.bad_value = "--expires-in wants a duration: 30d, 12h, 90m, 3w, 45s — or a bare number of days";
                return a;
            };
        } else if (std.mem.eql(u8, arg, "--never-expires")) {
            a.expires_in_ms = 0;
        } else if (std.mem.eql(u8, arg, "--key-file") and i + 1 < tail.len) {
            i += 1;
            a.key_file = tail[i];
        } else if (std.mem.eql(u8, arg, "--passphrase-env") and i + 1 < tail.len) {
            i += 1;
            a.passphrase_env = tail[i];
        } else if (std.mem.eql(u8, arg, "--passphrase-file") and i + 1 < tail.len) {
            i += 1;
            a.passphrase_file = tail[i];
        } else if (std.mem.eql(u8, arg, "--new-key-file") and i + 1 < tail.len) {
            i += 1;
            a.new_key_file = tail[i];
        } else if (std.mem.eql(u8, arg, "--new-passphrase-env") and i + 1 < tail.len) {
            i += 1;
            a.new_passphrase_env = tail[i];
        } else if (std.mem.eql(u8, arg, "--new-passphrase-file") and i + 1 < tail.len) {
            i += 1;
            a.new_passphrase_file = tail[i];
        } else if (std.mem.eql(u8, arg, "--tls-insecure")) {
            a.tls_verify = .insecure;
        } else if (std.mem.eql(u8, arg, "--tls-self-signed")) {
            a.tls_verify = .self_signed;
        } else if (std.mem.eql(u8, arg, "--tls-ca") and i + 1 < tail.len) {
            i += 1;
            a.tls_ca = tail[i];
        } else if (std.mem.eql(u8, arg, "--follow")) {
            a.follow = true;
        } else if (std.mem.eql(u8, arg, "--from") and i + 1 < tail.len) {
            i += 1;
            a.from = std.fmt.parseInt(u64, tail[i], 10) catch null;
        } else if (std.mem.eql(u8, arg, "--live-above") and i + 1 < tail.len) {
            i += 1;
            a.live_above = std.fmt.parseInt(usize, tail[i], 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--keep") and i + 1 < tail.len) {
            i += 1;
            a.keep_days = std.fmt.parseInt(u64, tail[i], 10) catch null;
        } else if (arg.len > 2 and std.mem.startsWith(u8, arg, "--")) {
            // An UNRECOGNISED flag is an error, not a positional.
            //
            // It used to fall through to `rest`, where the damage depended on
            // the verb and was always silent: `--tcp 127.0.0.1:9811` left the
            // server listening on the default port, `set c d f --str value`
            // wrote the literal string `--str` into a permanent log, and a
            // mistyped `--tokn` started a server with no authentication at
            // all.
            a.bad_flag = arg;
            return a;
        } else {
            try rest.append(allocator, arg);
        }
    }
    a.rest = rest.items;
    a.origins = origins.items;
    a.partition_tokens = partition_tokens.items;
    return a;
}

fn openStore(allocator: std.mem.Allocator, io: Io, args: Args, read_only: bool) !Store {
    return Store.open(allocator, io, args.dir, .{
        .read_only = read_only,
        .max_bytes = if (args.max_log_mb > 0)
            args.max_log_mb << 20
        else
            sync.log.default_max_bytes,
        .secret = args.secret,
    });
}

/// `30d`, `12h`, `90m`, `3w`, `45s` — or a bare number of days.
///
/// Deliberately not a date. An expiry is nearly always expressed as "for the
/// length of the contract" or "until the end of the sprint", and a relative
/// duration cannot be got wrong by a time zone.
fn parseDuration(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const unit = text[text.len - 1];
    const digits = if (std.ascii.isDigit(unit)) text else text[0 .. text.len - 1];
    if (digits.len == 0) return null;
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const ms: u64 = switch (unit) {
        's' => 1000,
        'm' => 60 * 1000,
        'h' => 60 * 60 * 1000,
        'd' => 24 * 60 * 60 * 1000,
        'w' => 7 * 24 * 60 * 60 * 1000,
        // A bare number means days, because that is what every operator means
        // by `--expires-in 30`.
        '0'...'9' => 24 * 60 * 60 * 1000,
        else => return null,
    };
    // A duration big enough to overflow is a typo, not a very long contract.
    return std.math.mul(u64, n, ms) catch null;
}

/// How long is left, for a human.
///
/// Rounded to the NEAREST unit, not truncated. Truncation read as an
/// off-by-one: a credential issued `--expires-in 7d` and listed a second later
/// showed "6d left", because 7 days minus a second is six-and-a-bit days. Half
/// a unit either way is close enough for a field whose whole purpose is "is
/// this about to stop working".
fn formatLeft(allocator: std.mem.Allocator, ms: u64) []const u8 {
    const minute = 60 * 1000;
    const hour = 60 * minute;
    const day = 24 * hour;
    if (ms >= day) {
        return std.fmt.allocPrint(allocator, "{d}d left", .{(ms + day / 2) / day}) catch "left";
    }
    if (ms >= hour) {
        return std.fmt.allocPrint(allocator, "{d}h left", .{(ms + hour / 2) / hour}) catch "left";
    }
    if (ms >= minute) {
        return std.fmt.allocPrint(allocator, "{d}m left", .{(ms + minute / 2) / minute}) catch "left";
    }
    return std.fmt.allocPrint(allocator, "{d}s left", .{(ms + 500) / 1000}) catch "left";
}

const SecretFlags = struct {
    key_file: ?[]const u8 = null,
    passphrase_env: ?[]const u8 = null,
    passphrase_file: ?[]const u8 = null,
};

const SecretError = error{
    /// Two ways of naming the key at once. Refused rather than resolved by
    /// precedence: a realm written under the wrong one of two keys is a realm
    /// nobody can open, and the operator would not find out until the next
    /// restart.
    AmbiguousKey,
    /// The named variable is not in the environment, or is empty.
    PassphraseEnvMissing,
    EmptyPassphrase,
} || std.mem.Allocator.Error;

/// Turn the key flags into a `vault.Secret`, or `.none`.
///
/// NOTE THAT THERE IS NO `--passphrase <value>`. A passphrase on the command
/// line is in the shell history and in `ps` output for every user on the
/// machine, and a key that has been in `ps` is not a key any more. The ways in
/// are a key file, a file holding the passphrase, or the NAME of an
/// environment variable holding it.
fn resolveSecret(
    allocator: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    flags: SecretFlags,
) !sync.vault.Secret {
    var named: usize = 0;
    if (flags.key_file != null) named += 1;
    if (flags.passphrase_env != null) named += 1;
    if (flags.passphrase_file != null) named += 1;
    if (named == 0) return .none;
    if (named > 1) return error.AmbiguousKey;

    if (flags.key_file) |path| {
        const kf = try sync.vault.readKeyFile(allocator, io, path);
        if (kf.world_readable) {
            prompt.warn(std.fmt.allocPrint(
                allocator,
                "{s} is readable by other users on this machine",
                .{path},
            ) catch "the key file is readable by other users");
            prompt.hintLine("a key file is the realm; `chmod 600` it.");
        }
        return .{ .key = kf.key };
    }
    if (flags.passphrase_env) |name| {
        const value = env.get(name) orelse return error.PassphraseEnvMissing;
        if (value.len == 0) return error.PassphraseEnvMissing;
        return .{ .passphrase = value };
    }
    const raw = try Dir.cwd().readFileAlloc(io, flags.passphrase_file.?, allocator, .limited(4096));
    // Trailing newlines are what an editor adds and what `echo` adds, and a
    // passphrase that silently depends on one is a passphrase that stops
    // working when the file is re-saved.
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyPassphrase;
    return .{ .passphrase = trimmed };
}

fn reportSecretFailure(allocator: std.mem.Allocator, e: anyerror) u8 {
    switch (e) {
        error.AmbiguousKey => {
            prompt.err("more than one key was named");
            prompt.hintLine("--key-file, --passphrase-env and --passphrase-file are alternatives, and which one you meant is not a guess worth making: a realm written under the wrong key is a realm nobody can open.");
        },
        error.PassphraseEnvMissing => {
            prompt.err("the named environment variable is not set, or is empty");
            prompt.hint("set it for one command", "HKM_SYNC_PASSPHRASE=… hkm sync …");
        },
        error.EmptyPassphrase => prompt.err("the passphrase file is empty"),
        error.BadKeyFile => {
            prompt.err("that is not a key file");
            prompt.hintLine("a key file holds exactly 64 hex characters — one 256-bit key.");
            prompt.hint("make one", "hkm sync key new realm.key");
        },
        error.FileNotFound => {
            prompt.err("no such key file");
            prompt.hint("make one", "hkm sync key new realm.key");
        },
        else => prompt.err(std.fmt.allocPrint(
            allocator,
            "the key could not be read ({t})",
            .{e},
        ) catch "the key could not be read"),
    }
    return 1;
}

/// Print the log-ceiling warning, if the log is close enough to it to matter.
///
/// 75% is early enough that a nightly compaction still has room to work, and
/// late enough that it is not noise. Shown by `serve` and by `stat`, because
/// those are the two places an operator looks.
fn warnLogPressure(allocator: std.mem.Allocator, store: *const Store) void {
    const pct = store.logPressure();
    if (pct < 75) return;
    prompt.warn(std.fmt.allocPrint(
        allocator,
        "the oplog is {d}% of its {d} MiB ceiling",
        .{ pct, store.log.options.max_bytes >> 20 },
    ) catch "the oplog is close to its ceiling");
    prompt.hintLine("at the ceiling writes are REFUSED, not slowed — and the whole log is held in memory.");
    prompt.hint("reclaim", "hkm sync compact --prune");
    prompt.hint("or raise it", "--max-log-mb <n>");
}

fn reportOpenFailure(allocator: std.mem.Allocator, args: Args, e: anyerror) u8 {
    switch (e) {
        error.RealmBusy => {
            prompt.err(try2(allocator, "another process already has this realm open for writing", args.dir));
            prompt.hintLine("two writers on one realm overwrite each other's ops, and both are told the write succeeded.");
            prompt.hint("find it", "pgrep -fl 'hkm sync serve'");
            prompt.hintLine("read-only commands — stat, log, verify, devices, get, ls — work while a server is running.");
            return 1;
        },
        error.LogTooLarge => {
            prompt.err("this log is larger than the ceiling it is being opened with.");
            prompt.hintLine("the whole log is read into memory at open, so the ceiling is also a memory limit.");
            prompt.hint("open it anyway", "--max-log-mb <n> above the file's size on disk");
            return 1;
        },
        error.LogCorrupt => {
            prompt.err("the log is corrupt: a complete record failed its checksum or its hash chain.");
            prompt.hintLine("opening for writing is refused on purpose — the only repair is to truncate, and that discards every record behind the damage.");
            prompt.hint("see what is at stake", "hkm sync verify");
            prompt.hint("then, if you accept the loss", "hkm sync verify --repair");
            return 1;
        },
        error.KeyRequired => {
            prompt.err("this realm's oplog is encrypted and no key was given");
            prompt.hint("a key file", "--key-file /etc/hkm/realm.key");
            prompt.hint("or a passphrase", "--passphrase-env HKM_SYNC_PASSPHRASE");
            prompt.hint("set it once", "export HKM_SYNC_KEY_FILE=/etc/hkm/realm.key");
            prompt.hintLine("there is no recovery without it. That is what encryption at rest means.");
            return 1;
        },
        error.WrongKey => {
            prompt.err("that key does not open this realm");
            prompt.hintLine("the header's key check value says so before any record is read, so this is not a corrupt log and nothing was changed.");
            prompt.hint("see which kind of key it wants", "hkm sync key show");
            return 1;
        },
        error.NotEncrypted => {
            prompt.err("a key was given, but this realm's oplog is NOT encrypted");
            prompt.hintLine("refused rather than ignored: a command that passes a key believes its writes are being encrypted, and quietly appending cleartext would make that false with nothing to show it.");
            prompt.hint("encrypt the realm", "hkm sync key set --key-file <file>");
            prompt.hint("or drop the key flag", "unset HKM_SYNC_KEY_FILE");
            return 1;
        },
        error.KeyDerivationFailed => {
            prompt.err("the key could not be derived from that passphrase");
            prompt.hintLine("argon2 needs its working memory — the cost is recorded in the oplog header and this machine may have less than the one that wrote it.");
            return 1;
        },
        error.NotARealm => {
            prompt.err(std.fmt.allocPrint(allocator, "no realm at {s}", .{args.dir}) catch
                "no realm there");
            prompt.hint("create one", "hkm sync init --dir <path>");
            prompt.hint("or clone a server's", "hkm sync clone <host:port> --dir <path>");
        },
        else => {
            prompt.err(std.fmt.allocPrint(allocator, "could not open the realm at {s} ({t})", .{ args.dir, e }) catch
                "could not open the realm");
            prompt.hint("check the log", "hkm sync verify --dir <path>");
        },
    }
    return 1;
}

/// Every client command connects through here.
///
/// Not a convenience: it is the only place that pairs an endpoint with a
/// verification mode, and routing all of them through one function is what
/// stops a new subcommand from quietly defaulting to an unverified
/// connection. It also carries the cleartext-token warning, which belongs
/// wherever a credential meets a socket rather than in five copies.
/// `hkm sync backup <dest>` — a consistent copy of a realm, hot.
///
/// WHY THIS IS SAFE WHILE A SERVER IS WRITING
///     The oplog is append-only and every record carries its own length,
///     CRC32 and chain hash. A copy taken mid-append can therefore end in
///     exactly one bad way — a final record that is short — and that is the
///     same shape as a crash, which the log layer already knows how to
///     handle: recovery stops at the first record that fails and drops the
///     torn tail. So the worst case for a hot copy is a backup missing the
///     single op that was in flight, never a corrupt one.
///
///     This command does not leave that to the restore. It verifies the copy
///     and truncates a torn tail itself, so what lands on the shelf is a
///     clean realm rather than one that needs repairing under pressure.
///
///     It takes no lock and does not open the source for writing, which is
///     the point: a backup that needed the realm idle would never be taken.
fn cmdBackup(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err("hkm sync backup needs a destination: hkm sync backup <dir>");
        prompt.hintLine("the destination is a new directory; an existing realm is never overwritten.");
        return 1;
    }
    const dest = args.rest[0];

    // Read-only, so no lock is taken and a running server is undisturbed.
    var src = openStore(allocator, io, args, true) catch |e|
        return reportOpenFailure(allocator, args, e);
    const src_ops = src.log.count();
    const src_seq = src.log.lastSeq();
    src.close();

    // Refuse to write into something that already holds a realm. Overwriting
    // a backup with a different realm's log is unrecoverable, and the mistake
    // is one mistyped path away.
    {
        const probe = try std.fs.path.join(allocator, &.{ dest, sync.store.realm_file });
        defer allocator.free(probe);
        if (Io.Dir.cwd().statFile(io, probe, .{})) |_| {
            prompt.err(try2(allocator, "that destination already holds a realm", dest));
            prompt.hintLine("pick a new directory; this never overwrites one.");
            return 1;
        } else |_| {}
    }
    Io.Dir.cwd().createDirPath(io, dest) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not create {s} ({t})", .{ dest, e }));
        return 1;
    };

    // `lock` is deliberately absent: it is the running server's, not the
    // realm's, and copying it would carry a held lock into the backup.
    const files = [_][]const u8{
        sync.store.realm_file,
        sync.store.oplog_file,
        sync.store.devices_file,
        sync.store.consumers_file,
        sync.store.peers_file,
        sync.creds.creds_file,
    };
    var copied: usize = 0;
    for (files) |name| {
        const from = try std.fs.path.join(allocator, &.{ args.dir, name });
        defer allocator.free(from);
        const to = try std.fs.path.join(allocator, &.{ dest, name });
        defer allocator.free(to);
        Io.Dir.cwd().copyFile(from, Io.Dir.cwd(), to, io, .{}) catch |e| switch (e) {
            // Several of these are optional: a realm that has never had a
            // consumer group has no consumers.json, and that is not a failure.
            error.FileNotFound => continue,
            else => {
                prompt.err(try std.fmt.allocPrint(allocator, "could not copy {s} ({t})", .{ name, e }));
                return 1;
            },
        };
        copied += 1;
    }

    // Verify by OPENING the copy, which is the only check that means
    // anything: it parses every record, validates every checksum and rebuilds
    // both indexes, exactly as a restore would.
    var ok = Store.open(allocator, io, dest, .{
        .no_lock = true,
        .max_bytes = if (args.max_log_mb > 0) args.max_log_mb << 20 else sync.log.default_max_bytes,
        // A backup of an encrypted realm is encrypted — it is a byte copy —
        // so verifying it needs the same key. Which also means the check
        // proves something extra and worth proving: that the key you hold
        // opens the backup you just took.
        .secret = args.secret,
    }) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "the copy does not open as a realm ({t})", .{e}));
        prompt.hintLine("the backup is NOT usable. Nothing was changed in the source.");
        return 1;
    };
    const dropped = ok.log.recovery.dropped_bytes;
    const got_ops = ok.log.count();
    const got_seq = ok.log.lastSeq();
    const backup_encrypted = ok.log.encrypted();
    ok.close();

    prompt.intro("realm backed up");
    prompt.item("from", args.dir);
    prompt.item("to", dest);
    prompt.item("files", try std.fmt.allocPrint(allocator, "{d}", .{copied}));
    prompt.item("ops", try std.fmt.allocPrint(allocator, "{d} at cursor {d}", .{ got_ops, got_seq }));
    if (dropped > 0) {
        // Expected on a busy realm, and already dealt with: the open above
        // repaired it. Reported rather than hidden so the number of ops not
        // matching the source is explained.
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "a {d}-byte torn tail was dropped — a write was in flight as the copy was taken",
            .{dropped},
        ));
    }
    if (got_ops != src_ops) {
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "source had {d} ops at cursor {d} when the copy began",
            .{ src_ops, src_seq },
        ));
    }
    prompt.muted("creds.json is included, so a restore keeps working device credentials");
    if (backup_encrypted) {
        prompt.item("at rest", "encrypted — and the key you gave opens this copy");
        prompt.warn("this backup is worthless without that key");
        prompt.hintLine("store the key somewhere the backup is NOT, or a single lost disk takes both. A backup taken before a 'key rotate' needs the key that was current when it was taken.");
    } else {
        prompt.item("at rest", "NOT encrypted — every op in this copy is readable");
        prompt.hintLine("a backup usually travels further than the realm does.");
    }
    // The check has to carry the key, or the first thing an operator runs on a
    // fresh backup fails — and "my backup will not open" is the one sentence
    // this command exists to prevent.
    prompt.hint("check it any time", if (backup_encrypted)
        try std.fmt.allocPrint(allocator, "hkm sync verify --dir {s} --key-file <key>", .{dest})
    else
        try std.fmt.allocPrint(allocator, "hkm sync verify --dir {s}", .{dest}));
    return 0;
}

/// `hkm sync cred issue|rotate|renew|revoke|ls` — per-device credentials.
///
/// Deliberately does NOT open the realm. A credential is kept in
/// `creds.json`, which is not part of the oplog, so issuing one needs neither
/// the log nor the write lock — and must not take them: the moment an
/// operator most needs to revoke a lost device is while the server is running,
/// and a command that waited for the realm lock would refuse exactly then.
fn cmdCred(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const sub = if (args.rest.len > 0) args.rest[0] else "ls";

    // Cheap realm check. Opening the Store read-only would also work and
    // would not lock, but it reads the WHOLE oplog into memory to do it —
    // up to half a gigabyte to print a list of credential names.
    {
        const meta = try std.fs.path.join(allocator, &.{ args.dir, "realm.json" });
        defer allocator.free(meta);
        _ = Io.Dir.cwd().statFile(io, meta, .{}) catch {
            prompt.err(try2(allocator, "not a realm", args.dir));
            prompt.hint("make one", "hkm sync init --dir <path> --name <realm>");
            return 1;
        };
    }

    var set = sync.creds.Set.init(allocator, io, args.dir);
    defer set.deinit();
    set.load() catch {
        prompt.err("could not read creds.json");
        return 1;
    };

    if (std.mem.eql(u8, sub, "ls")) {
        if (set.count() == 0) {
            prompt.intro("no device credentials");
            prompt.hintLine("this realm authenticates with the shared --token only.");
            prompt.hint("issue one", "hkm sync cred issue <id> --scope acme.clinic");
            return 0;
        }
        const now = sync.nowMs(io);
        prompt.intro(try std.fmt.allocPrint(allocator, "{d} credential(s)", .{set.count()}));
        for (set.entries.items) |e| {
            var hex: [16]u8 = undefined;
            // EXPIRED outranks read-only in the label: it is the state that
            // explains why a device has stopped working, and it is the one an
            // operator is scanning the list for.
            const state = if (e.revoked)
                "REVOKED"
            else if (e.isExpired(now))
                "EXPIRED"
            else if (e.read_only)
                "read-only"
            else
                "read-write";
            prompt.item(e.id, try std.fmt.allocPrint(allocator, "{s} · {s}{s}{s}{s}{s}", .{
                state,
                if (e.scope.len > 0) e.scope else "the whole realm",
                if (e.device) |_| " · device " else "",
                if (e.device) |d| d.text(&hex) else "",
                if (e.may_forward) " · may forward" else "",
                if (e.msLeft(now)) |left|
                    (if (left > 0) try std.fmt.allocPrint(allocator, " · {s}", .{formatLeft(allocator, left)}) else "")
                else
                    "",
            }));
            if (e.label.len > 0) prompt.muted(e.label);
        }
        const lapsed = set.expiredCount(now);
        if (lapsed > 0) {
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "{d} credential(s) have expired and are refusing connections",
                .{lapsed},
            ));
            prompt.hint("extend one", "hkm sync cred renew <id> --expires-in 30d");
        }
        return 0;
    }

    if (std.mem.eql(u8, sub, "revoke")) {
        if (args.rest.len < 2) {
            prompt.err("hkm sync cred revoke needs an id: hkm sync cred revoke <id>");
            return 1;
        }
        const id = args.rest[1];
        const did = set.revoke(id) catch {
            prompt.err("could not write creds.json");
            return 1;
        };
        if (!did) {
            if (set.find(id) != null) {
                prompt.warn(try2(allocator, "already revoked", id));
                return 0;
            }
            prompt.err(try2(allocator, "no such credential", id));
            prompt.hint("list them", "hkm sync cred ls");
            return 1;
        }
        prompt.intro("credential revoked");
        prompt.item("id", id);
        prompt.muted("a running server picks this up on the next connection — no restart needed");
        return 0;
    }

    if (std.mem.eql(u8, sub, "issue")) {
        if (args.rest.len < 2) {
            prompt.err("hkm sync cred issue needs an id: hkm sync cred issue <id> [--scope acme.clinic]");
            prompt.hintLine("the id is a handle for revoking later, not a secret.");
            return 1;
        }
        const id = args.rest[1];
        var device: ?sync.DeviceId = null;
        if (args.device.len > 0) {
            device = sync.DeviceId.parse(args.device) catch {
                prompt.err(try2(allocator, "not a device id (16 hex characters)", args.device));
                return 1;
            };
        }
        const issued_at = sync.nowMs(io);
        const expires_ms: u64 = if (args.expires_in_ms) |d|
            (if (d == 0) 0 else issued_at + d)
        else
            0;
        const secret = set.issue(id, .{
            .scope = args.partition,
            .label = args.name,
            .device = device,
            .read_only = args.read_only,
            .may_forward = args.may_forward,
            .now_ms = issued_at,
            .expires_ms = expires_ms,
        }) catch |e| {
            switch (e) {
                error.DuplicateCredential => {
                    prompt.err(try2(allocator, "that id is already in use", id));
                    prompt.hintLine("ids are kept after revocation, so one can never be reused.");
                },
                error.InvalidCredentialId => prompt.err("an id may hold letters, digits, dot, dash, underscore and colon"),
                error.InvalidScope => prompt.err(try2(allocator, "not a scope path", args.partition)),
                error.TooManyCredentials => prompt.err("this realm is at the credential ceiling"),
                else => prompt.err(try std.fmt.allocPrint(allocator, "could not issue ({t})", .{e})),
            }
            return 1;
        };
        defer allocator.free(secret);

        prompt.intro("credential issued");
        prompt.item("id", id);
        prompt.item("scope", if (args.partition.len > 0) args.partition else "the whole realm (data only)");
        prompt.item("writes", if (args.read_only) "refused — this credential may only read" else "allowed");
        if (device) |d| {
            var hex: [16]u8 = undefined;
            prompt.item("device", d.text(&hex));
        } else {
            prompt.muted("usable from any device — pass --device <id> to pin it to one");
        }
        if (expires_ms > 0) {
            prompt.item("expires", formatLeft(allocator, expires_ms - issued_at));
            prompt.muted("after that it is refused — at the hello and on every operation of a connection that was already open");
        } else {
            prompt.item("expires", "never");
            prompt.hintLine("--expires-in 30d is the control that works when nobody remembers to revoke: the returned tablet, the demo phone, the contractor who left.");
        }
        if (args.may_forward) {
            prompt.item("may forward", "yes — may write ops attributed to OTHER devices");
            prompt.muted("only a relay needs this; an ordinary device does not");
        }
        prompt.item("secret", secret);
        prompt.hintLine("this is the only time the secret is shown: only its hash is stored.");
        prompt.hint("use it", "hkm sync now https://realm.example.com --token <secret>");
        return 0;
    }

    if (std.mem.eql(u8, sub, "renew")) {
        if (args.rest.len < 2) {
            prompt.err("hkm sync cred renew needs an id: hkm sync cred renew <id> --expires-in 30d");
            return 1;
        }
        const id = args.rest[1];
        const d = args.expires_in_ms orelse {
            prompt.err("hkm sync cred renew needs --expires-in 30d, or --never-expires");
            return 1;
        };
        const now = sync.nowMs(io);
        const until: u64 = if (d == 0) 0 else now + d;
        const did = set.renew(id, until) catch {
            prompt.err("could not write creds.json");
            return 1;
        };
        if (!did) {
            if (set.find(id)) |e| {
                if (e.revoked) {
                    prompt.err(try2(allocator, "that credential is revoked", id));
                    prompt.hintLine("revocation is not undone by a date: the secret is out of circulation, usually because the device is. Issue a new credential.");
                    return 1;
                }
            }
            prompt.err(try2(allocator, "no such credential", id));
            prompt.hint("list them", "hkm sync cred ls");
            return 1;
        }
        prompt.intro("credential renewed");
        prompt.item("id", id);
        prompt.item("expires", if (until == 0) "never" else formatLeft(allocator, d));
        prompt.muted("the same secret — the device is not visited, because only the date was wrong");
        return 0;
    }

    if (std.mem.eql(u8, sub, "rotate")) {
        if (args.rest.len < 2) {
            prompt.err("hkm sync cred rotate needs an id: hkm sync cred rotate <id>");
            prompt.hintLine("this mints a NEW secret for the same credential. Use it when a secret has leaked.");
            return 1;
        }
        const id = args.rest[1];
        const fresh = set.rotate(id, sync.nowMs(io)) catch {
            prompt.err("could not write creds.json");
            return 1;
        };
        const secret = fresh orelse {
            if (set.find(id)) |e| {
                if (e.revoked) {
                    prompt.err(try2(allocator, "that credential is revoked", id));
                    return 1;
                }
            }
            prompt.err(try2(allocator, "no such credential", id));
            prompt.hint("list them", "hkm sync cred ls");
            return 1;
        };
        defer allocator.free(secret);

        prompt.intro("credential rotated");
        prompt.item("id", id);
        prompt.item("secret", secret);
        prompt.warn("the old secret stopped working just now — that device will not sync until it has this one");
        prompt.hintLine("the id, scope, device pin, read-only flag and expiry are all unchanged, so whatever was written against this id still reads true.");
        return 0;
    }

    prompt.err(try2(allocator, "unknown cred command", sub));
    prompt.hint("the verbs", "issue, rotate, renew, revoke, ls");
    return 1;
}

fn cmdKey(allocator: std.mem.Allocator, io: Io, env: *std.process.Environ.Map, args: Args) !u8 {
    const sub = if (args.rest.len > 0) args.rest[0] else "show";

    // ── key new ──────────────────────────────────────────────────────────
    if (std.mem.eql(u8, sub, "new")) {
        const out = if (args.rest.len > 1) args.rest[1] else {
            prompt.err("hkm sync key new needs a path: hkm sync key new <file>");
            prompt.hintLine("the file holds one 256-bit key as 64 hex characters, written 0600.");
            return 1;
        };
        const key = sync.vault.generate(io);
        sync.vault.writeKeyFile(io, out, key) catch |e| switch (e) {
            // Never silently: that file may be the only copy of the key a
            // realm is already encrypted with, and overwriting it would lose
            // the realm with no error at all.
            error.PathAlreadyExists => {
                prompt.err(try2(allocator, "that file already exists", out));
                prompt.hintLine("refusing to overwrite it: if a realm is encrypted with that key, replacing the file loses the realm.");
                return 1;
            },
            else => {
                prompt.err(try std.fmt.allocPrint(allocator, "could not write the key ({t})", .{e}));
                return 1;
            },
        };
        prompt.intro("key written");
        prompt.item("file", out);
        prompt.item("mode", "0600 — owner only");
        prompt.warn("there is no copy of this key and no way to recover it");
        prompt.hintLine("back it up where you keep other secrets. A realm encrypted with a lost key is lost: that is what encryption at rest means.");
        prompt.hint("encrypt a realm with it", try std.fmt.allocPrint(allocator, "hkm sync key set --key-file {s}", .{out}));
        return 0;
    }

    const oplog_path = try std.fs.path.join(allocator, &.{ args.dir, sync.oplog_file });
    defer allocator.free(oplog_path);
    const info = sync.inspectLog(io, oplog_path) catch |e| switch (e) {
        error.FileNotFound => {
            prompt.err(try2(allocator, "no oplog there", args.dir));
            prompt.hint("make a realm", "hkm sync init --dir <path> --name <realm>");
            return 1;
        },
        else => {
            prompt.err(try std.fmt.allocPrint(allocator, "could not read the oplog header ({t})", .{e}));
            return 1;
        },
    };

    // ── key show ─────────────────────────────────────────────────────────
    if (std.mem.eql(u8, sub, "show")) {
        prompt.intro(args.dir);
        if (!info.encrypted) {
            prompt.item("oplog", "NOT encrypted");
            prompt.hintLine("every op — every document, value, name and membership — is readable by anyone who can read this directory.");
            prompt.hint("encrypt it", "hkm sync key set --key-file realm.key");
            return 0;
        }
        prompt.item("oplog", "encrypted");
        prompt.item("cipher", "xchacha20-poly1305");
        prompt.item("key from", switch (info.kdf) {
            .argon2id => try std.fmt.allocPrint(
                allocator,
                "a passphrase (argon2id, t={d}, {d} MiB, p={d})",
                .{ info.kdf_params.t, info.kdf_params.m_kib / 1024, info.kdf_params.p },
            ),
            .raw => "a key file",
            else => "an unknown derivation",
        });
        if (!args.secret.given()) {
            prompt.muted("no key given, so whether yours opens it was not checked");
            prompt.hint("check a key", "hkm sync key show --key-file realm.key");
            return 0;
        }
        if (info.opensWith(allocator, io, args.secret)) {
            prompt.ok("the key you gave opens this realm");
            return 0;
        }
        prompt.err("the key you gave does NOT open this realm");
        prompt.hintLine("nothing was read and nothing was changed — this is the header's key check value, not a failed decrypt.");
        return 1;
    }

    // Two ends, and they are NOT the same flag. `key set` opens a CLEARTEXT
    // realm and moves it to the key you named; `key rotate` opens with the
    // key you named and moves to `--new-*`; `key clear` opens with the key you
    // named and moves to nothing. Opening with the target key was the first
    // version of this, and `key set` then failed with "a key was given, but
    // this realm is NOT encrypted" — correctly, since it had been handed the
    // key it was about to write rather than the one that opens the file.
    const current: sync.vault.Secret = if (std.mem.eql(u8, sub, "set")) .none else args.secret;

    // What `set`, `rotate` and `clear` are moving TO. `set` and `clear` are
    // the two ends; `rotate` needs a second set of flags because both ends
    // are keys.
    const target: sync.vault.Secret = if (std.mem.eql(u8, sub, "clear"))
        .none
    else if (std.mem.eql(u8, sub, "rotate"))
        resolveSecret(allocator, io, env, .{
            .key_file = args.new_key_file,
            .passphrase_env = args.new_passphrase_env,
            .passphrase_file = args.new_passphrase_file,
        }) catch |e| return reportSecretFailure(allocator, e)
    else
        args.secret;

    if (std.mem.eql(u8, sub, "set")) {
        if (info.encrypted) {
            prompt.err("this realm is already encrypted");
            prompt.hint("change the key", "hkm sync key rotate --key-file old.key --new-key-file new.key");
            return 1;
        }
        if (!target.given()) {
            prompt.err("hkm sync key set needs a key");
            prompt.hint("a key file", "hkm sync key set --key-file realm.key");
            prompt.hint("or a passphrase", "hkm sync key set --passphrase-env HKM_SYNC_PASSPHRASE");
            prompt.hintLine("there is no --passphrase <value>: it would be in your shell history and in `ps` for every user on the machine.");
            return 1;
        }
    } else if (std.mem.eql(u8, sub, "rotate")) {
        if (!info.encrypted) {
            prompt.err("this realm is not encrypted, so there is no key to rotate");
            prompt.hint("encrypt it", "hkm sync key set --key-file realm.key");
            return 1;
        }
        if (!target.given()) {
            prompt.err("hkm sync key rotate needs the key to move TO");
            prompt.hint("name it", "hkm sync key rotate --key-file old.key --new-key-file new.key");
            return 1;
        }
    } else if (std.mem.eql(u8, sub, "clear")) {
        if (!info.encrypted) {
            prompt.warn("this realm is already not encrypted — nothing to do");
            return 0;
        }
        if (!args.yes) {
            prompt.err("hkm sync key clear removes encryption at rest from this realm");
            prompt.hintLine("afterwards every op — document, value, name, membership — is readable by anyone who can read the directory.");
            prompt.hint("do it anyway", "hkm sync key clear --yes");
            return 1;
        }
    } else {
        prompt.err(try2(allocator, "unknown key command", sub));
        prompt.hint("the verbs", "new, show, set, rotate, clear");
        return 1;
    }

    // Opened for WRITING, and with the lock: the rewrite swaps the oplog, and
    // a server holding this realm open must not be doing so at the same time.
    var open_args = args;
    open_args.secret = current;
    var store = openStore(allocator, io, open_args, false) catch |e|
        return reportOpenFailure(allocator, open_args, e);
    defer store.close();

    const before_ops = store.log.count();
    prompt.muted(try std.fmt.allocPrint(
        allocator,
        "rewriting {d} op(s) — the original is left in place until the new file is complete and fsynced",
        .{before_ops},
    ));

    const r = store.rekey(target) catch |e| {
        switch (e) {
            error.LogFull => {
                prompt.err("the rewrite does not fit under the log ceiling");
                prompt.hintLine("an encrypted record costs 44 bytes more than a cleartext one, so a realm near its ceiling cannot be encrypted in place.");
                prompt.hint("raise the ceiling", "--max-log-mb <n>");
                prompt.hint("or reclaim first", "hkm sync compact --prune");
            },
            error.RekeyWouldChangeHistory => {
                prompt.err("the rewrite did not reproduce the history it was given — nothing was changed");
                prompt.hintLine("that is a bug, not a disk problem. The realm is untouched; please report it with the output of 'hkm sync verify'.");
            },
            error.ReadOnlyRealm => prompt.err("this realm is open read-only"),
            else => prompt.err(try std.fmt.allocPrint(allocator, "the rewrite failed ({t}) — the realm was left as it was", .{e})),
        }
        return 1;
    };

    prompt.ok(switch (sub[0]) {
        's' => "realm encrypted",
        'r' => "key rotated",
        else => "encryption removed",
    });
    prompt.item("ops rewritten", try std.fmt.allocPrint(allocator, "{d}", .{r.ops}));
    prompt.item("oplog", try std.fmt.allocPrint(allocator, "{d} → {d} bytes", .{ r.before_bytes, r.after_bytes }));
    prompt.item("encrypted", if (r.now_encrypted) "yes" else "no");
    if (r.now_encrypted) {
        prompt.warn("every command on this realm now needs that key, including 'hkm sync serve'");
        prompt.hint("set it once", "export HKM_SYNC_KEY_FILE=/etc/hkm/realm.key");
        if (std.mem.eql(u8, sub, "rotate")) {
            prompt.hintLine("the old key no longer opens this realm. Keep it only as long as you keep backups written under it — a backup taken before now needs the OLD key.");
        }
    }
    prompt.muted("device cursors are untouched: sequence numbers are preserved, so nothing re-sends its history");
    return 0;
}

/// Why the last TLS handshake failed, for `connectFailureHint` to print.
///
/// File-scope state, which is normally worth avoiding — justified here
/// because exactly one command runs per process, the connect path is a single
/// function, and the alternative is threading an out-parameter through five
/// call sites that otherwise have no interest in TLS. Only ever set to a
/// static string.
var last_tls_detail: []const u8 = "";

/// Print the reason a connection failed, when there is one worth printing.
/// Called right after the headline error at each call site.
fn connectFailureHint() void {
    if (last_tls_detail.len > 0) prompt.hintLine(last_tls_detail);
}

fn connectCli(
    allocator: std.mem.Allocator,
    io: Io,
    endpoint: sync.Endpoint,
    args: Args,
) !sync.Client {
    if (args.token.len > 0 and endpoint.isCleartextNetwork()) {
        switch (endpoint) {
            .tcp => |t| if (!isLocalHostName(t.host)) {
                prompt.warn("sending the token over an unencrypted connection");
                prompt.hintLine("anything on the path can read it and then has the realm. Use https:// instead.");
            },
            .unix => {},
        }
    }
    return sync.Client.connectWith(allocator, io, endpoint, .{
        .tls_verify = args.tls_verify,
        .tls_ca_file = args.tls_ca,
        .tls_detail_out = &last_tls_detail,
    });
}

/// Loopback by name or by literal. Used only to decide whether to nag about a
/// cleartext token: a token to 127.0.0.1 never leaves the machine.
fn isLocalHostName(host: []const u8) bool {
    return std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]");
}

fn cmdInit(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const name = if (args.name.len > 0) args.name else std.fs.path.basename(args.dir);
    var store = Store.create(allocator, io, args.dir, name, sync.nowMs(io), .{
        .secret = args.secret,
    }) catch |e| switch (e) {
        error.RealmAlreadyExists => {
            prompt.err(try std.fmt.allocPrint(allocator, "a realm already exists at {s}", .{args.dir}));
            prompt.hintLine("a realm is never overwritten: its log is the only copy of the writes in it.");
            return 1;
        },
        else => return reportOpenFailure(allocator, args, e),
    };
    defer store.close();

    var hex: [16]u8 = undefined;
    prompt.intro("realm created");
    prompt.item("path", args.dir);
    prompt.item("name", store.meta.name);
    prompt.item("realm id", try std.fmt.allocPrint(allocator, "{x:0>16}", .{store.meta.realm_id}));
    prompt.item("this device", store.meta.device.text(&hex));
    if (store.log.encrypted()) {
        prompt.item("oplog", "encrypted — xchacha20-poly1305");
        prompt.warn("every command on this realm needs that key, 'hkm sync serve' included");
        prompt.hintLine("there is no recovery without it, and the side files (devices.json, peers.json, consumers.json, creds.json) stay legible: they hold cursors, labels and hashes, never document content.");
    } else {
        prompt.item("oplog", "not encrypted");
        prompt.hint("encrypt it now", "hkm sync key set --key-file realm.key");
    }
    prompt.outro("serve it with 'hkm sync serve', or write to it with 'hkm sync set'");
    return 0;
}

fn cmdClone(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err("hkm sync clone needs an endpoint: hkm sync clone <host:port|unix:/path>");
        return 1;
    }
    const endpoint = sync.Endpoint.parse(args.rest[0]);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    var client = connectCli(allocator, io, endpoint, args) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not reach {f} ({t})", .{ endpoint, e }));
        connectFailureHint();
        return 1;
    };
    defer client.close();

    // Ask the server who it is BEFORE creating anything locally, so a bad
    // endpoint or a rejected token leaves no half-made realm behind.
    //
    // As the ANONYMOUS probe (device id zero), not as a freshly minted device:
    // a registered device's cursor vetoes compaction, and a clone that failed
    // — or one whose directory was later thrown away — would otherwise hold
    // the server's log hostage for ever.
    var hex: [16]u8 = undefined;
    const welcome = client.hello(ar, .zero, args.name, args.token, "") catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "the server refused the handshake ({t})", .{e}));
        if (client.last_error.len > 0) prompt.hintLine(client.last_error);
        prompt.hint("token", "--token <secret>, or $HKM_SYNC_TOKEN");
        return 1;
    };

    var store = Store.create(allocator, io, args.dir, welcome.realm_name, sync.nowMs(io), .{
        // The LOCAL replica's own encryption. It has nothing to do with the
        // server's: each replica holds its own key, because the oplog that
        // travels between them is ciphertext on neither side — the transport
        // is TLS and the file is sealed, and they are separate concerns.
        .secret = args.secret,
    }) catch |e| switch (e) {
        error.RealmAlreadyExists => {
            prompt.err(try std.fmt.allocPrint(allocator, "a realm already exists at {s}", .{args.dir}));
            return 1;
        },
        else => return reportOpenFailure(allocator, args, e),
    };
    defer store.close();
    try store.adoptRealm(welcome.realm_id);

    prompt.intro("realm cloned");
    prompt.item("path", args.dir);
    prompt.item("realm", try std.fmt.allocPrint(allocator, "{s} ({x:0>16})", .{ welcome.realm_name, welcome.realm_id }));
    prompt.item("this device", store.meta.device.text(&hex));
    prompt.item("server cursor", try std.fmt.allocPrint(allocator, "{d}", .{welcome.cursor}));
    prompt.muted("no data was pulled yet — that is the next step");
    prompt.outro(try std.fmt.allocPrint(allocator, "hkm sync now {s} --dir {s}", .{ args.rest[0], args.dir }));
    return 0;
}

/// Set by the signal handler, read by the watchdog task.
///
/// A handler may do almost nothing safely — not allocate, not take a lock, not
/// close a socket — so it sets one atomic and a task that is allowed to block
/// does the actual shutdown. Before this, ctrl-c and `SIGTERM` killed the
/// process wherever it happened to be: mid-reply, mid-append, mid-fsync. The
/// log recovers from that, but the device waiting for the reply does not learn
/// anything and the kernel's `servers[]` surface had no seam to stop through.
var shutdown_requested = std.atomic.Value(bool).init(false);

fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .seq_cst);
}

fn installShutdownHandler() void {
    if (builtin.os.tag == .windows) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

const ShutdownWatch = struct {
    io: Io,
    server: *sync.Server,
    done: std.atomic.Value(bool) = .init(false),

    fn watch(self: *ShutdownWatch) void {
        while (!self.done.load(.seq_cst)) {
            if (shutdown_requested.load(.seq_cst)) {
                prompt.muted("stopping — finishing what is in flight");
                self.server.stop();
                return;
            }
            self.io.sleep(.{ .nanoseconds = 200 * std.time.ns_per_ms }, .awake) catch return;
        }
    }
};

fn serverLog(level: sync.Level, msg: []const u8) void {
    switch (level) {
        .info => prompt.muted(msg),
        .warn => prompt.warn(msg),
    }
}

fn cmdServe(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    // THE SERVER DOES NOT RUN ON THE COMMAND ARENA.
    //
    // Every other verb here allocates a few strings and exits, which is what
    // the per-command arena is for. `serve` runs for weeks, and an arena never
    // gives memory back: every finished connection, every outgrown buffer and
    // every sent reply would stay resident, so RSS would track the total work
    // done instead of the work in flight. Measured before this split, on a
    // release build: sixty connections that each sent one 4 MiB message took
    // the server from 2.4 MB to 328 MB and it stayed there.
    //
    // Declared BEFORE the store so its teardown runs LAST — the store and the
    // server hold memory from it.
    var long = memory.LongLived.init();
    defer _ = long.deinit();
    const la = long.allocator();

    var store = openStore(la, io, args, false) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    // Default to loopback. A sync server reachable from the network is a
    // decision an operator makes out loud, with a token, not something a
    // default hands them.
    const listen: ?[]const u8 = if (args.socket != null and args.listen == null)
        null
    else
        args.listen orelse "127.0.0.1:9777";

    var server = sync.Server.init(la, io, &store, .{
        .token = args.token,
        .tcp = listen,
        .socket_path = args.socket,
        .allowed_origins = args.origins,
        .partition_tokens = args.partition_tokens,
        .http = !args.no_http,
        .require_membership = args.require_membership,
        .cleartext_ok = args.insecure_cleartext,
        .log = serverLog,
    });
    if (args.idle_ms > 0) server.options.idle_ms = args.idle_ms;
    server.listen() catch |e| switch (e) {
        error.RefusingOpenBind => {
            prompt.err("refusing to listen on a public interface without a token.");
            prompt.hintLine("an open sync port is write access to the whole realm.");
            prompt.hint("set one", "--token <secret>, or $HKM_SYNC_TOKEN");
            prompt.hint("or stay local", "--listen 127.0.0.1:9777");
            return 1;
        },
        error.RefusingWeakToken => {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "refusing a token shorter than {d} bytes on a public interface.",
                .{sync.server.min_public_token_len},
            ));
            prompt.hintLine("nothing here rate-limits a guess, so the token is the whole defence.");
            prompt.hint("generate one", "openssl rand -hex 32");
            return 1;
        },
        error.RefusingCleartextBind => {
            prompt.err("refusing a non-loopback port: this server speaks no TLS.");
            prompt.hintLine("the token and every op would cross that port as cleartext.");
            prompt.hint("do this instead", "terminate TLS upstream (nginx, Caddy) and --listen 127.0.0.1:9777");
            prompt.hint("already encrypted?", "--insecure-cleartext says the route here is a VPN or private subnet");
            return 1;
        },
        else => {
            prompt.err(try std.fmt.allocPrint(allocator, "could not listen ({t})", .{e}));
            return 1;
        },
    };
    defer server.deinit();

    var hex: [16]u8 = undefined;
    prompt.intro("hkm sync serving");
    prompt.item("realm", try std.fmt.allocPrint(allocator, "{s} ({x:0>16})", .{ store.meta.name, store.meta.realm_id }));
    prompt.item("device", store.meta.device.text(&hex));
    prompt.item("ops", try std.fmt.allocPrint(allocator, "{d} at cursor {d}", .{ store.log.count(), store.log.lastSeq() }));
    if (args.token.len == 0 and args.partition_tokens.len == 0) prompt.warn("no token set — loopback only");
    if (args.insecure_cleartext) {
        prompt.warn("--insecure-cleartext: this port is unencrypted and you have said that is intended");
        prompt.hintLine("anything that can reach it can read every token and every op on it.");
    }
    for (args.partition_tokens) |pt| {
        prompt.item("partition token", try std.fmt.allocPrint(allocator, "{s} (scoped)", .{pt.partition}));
    }
    if (!store.stats().locked) prompt.warn("this filesystem has no advisory locks — nothing stops a second writer");
    if (server.credentialCount() > 0) {
        prompt.item("credentials", try std.fmt.allocPrint(
            allocator,
            "{d} device credential(s) — revocable with hkm sync cred revoke",
            .{server.credentialCount()},
        ));
    }
    warnLogPressure(allocator, &store);
    if (args.origins.len == 0) {
        prompt.muted("browser origins: none allowed (--origin https://app.example.com)");
    } else {
        for (args.origins) |o| prompt.item("origin allowed", o);
    }
    prompt.item("idle timeout", try std.fmt.allocPrint(allocator, "{d}s", .{server.options.idle_ms / 1000}));
    prompt.item("transports", if (args.no_http)
        "line, websocket (HTTP bridge off)"
    else
        "line, websocket, http (POST /sync, GET /healthz)");
    if (args.require_membership) {
        prompt.item("membership", "enforced — a device must be in the room's member list");
        const groups = sync.directory.list(&store, allocator, .group, "") catch &[_]sync.directory.Entry{};
        if (groups.len == 0) {
            prompt.warn("no groups exist yet — every scoped token is refused until one does");
            prompt.hint("create one", "hkm sync group create <name>");
        }
    } else {
        prompt.muted("membership: not enforced (--require-membership)");
    }
    prompt.muted("ctrl-c to stop");

    installShutdownHandler();
    var watch: ShutdownWatch = .{ .io = io, .server = &server };
    var group: Io.Group = .init;
    group.concurrent(io, ShutdownWatch.watch, .{&watch}) catch {};

    const outcome = server.run();
    // Release the watchdog whichever way the server ended, then wait for it,
    // so the task cannot outlive the server it points at.
    watch.done.store(true, .seq_cst);
    group.await(io) catch {};

    outcome catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "server stopped ({t})", .{e}));
        return 1;
    };
    if (shutdown_requested.load(.seq_cst)) prompt.ok("stopped cleanly");
    return 0;
}

fn cmdWrite(allocator: std.mem.Allocator, io: Io, verb: []const u8, args: Args) !u8 {
    const kind: sync.Kind = if (std.mem.eql(u8, verb, "set"))
        .set
    else if (std.mem.eql(u8, verb, "inc"))
        .inc
    else if (std.mem.eql(u8, verb, "add"))
        .sadd
    else if (std.mem.eql(u8, verb, "rm"))
        .srem
    else
        .del;

    const needs_value = kind != .del;
    const want: usize = if (kind == .del) 2 else 4;
    if (args.rest.len < want) {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "hkm sync {s} needs {s}",
            .{ verb, if (kind == .del) "<collection> <doc> [path]" else "<collection> <doc> <path> <value>" },
        ));
        return 1;
    }

    const collection = args.rest[0];
    const doc = args.rest[1];
    // `del` with no path is a DOCUMENT tombstone; with one it removes a field.
    const path = if (args.rest.len > 2) args.rest[2] else "";
    const actual_kind: sync.Kind = if (kind == .del and path.len == 0) .docdel else kind;

    var store = openStore(allocator, io, args, false) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    const value: sync.Value = if (needs_value)
        try sync.valueFromText(allocator, args.rest[3])
    else
        .null;

    const seq = store.write(actual_kind, args.partition, collection, doc, path, value, sync.nowMs(io)) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "write refused ({t})", .{e}));
        explainWriteError(e);
        return 1;
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    prompt.ok(try std.fmt.allocPrint(allocator, "{s} {s}/{s}{s}{s} → seq {d}", .{
        actual_kind.name(),            collection, doc,
        if (path.len > 0) "." else "", path,       seq,
    }));
    if (try store.documentJson(ar, args.partition, collection, doc)) |json| {
        prompt.muted(json);
    } else {
        prompt.muted("(document does not exist)");
    }
    return 0;
}

fn try2(allocator: std.mem.Allocator, comptime what: []const u8, dir: []const u8) []const u8 {
    return std.fmt.allocPrint(allocator, what ++ " ({s})", .{dir}) catch what;
}

fn explainWriteError(e: anyerror) void {
    switch (e) {
        error.TooManyDevices => prompt.hintLine("this realm has reached its device ceiling — retire the dead ones with 'hkm sync forget <id>'"),
        error.CounterDeltaNotNumeric => prompt.hintLine("inc takes a number: hkm sync inc votes p1 total 1"),
        error.SetMemberNotKeyable => prompt.hintLine("a set member must be a string, an integer or binary — not a float or an object"),
        error.PathRequired => prompt.hintLine("that verb needs a field path"),
        error.InvalidNameChar => prompt.hintLine("names allow A-Z a-z 0-9 . _ - : and paths allow A-Z a-z 0-9 _ - with dots between them"),
        error.LogFull => {
            prompt.hintLine("the log is at its ceiling — writes are refused until it is reclaimed or raised.");
            prompt.hint("reclaim", "hkm sync compact --prune");
            prompt.hint("or raise it", "--max-log-mb <n>, which is also the memory this realm costs");
        },
        else => {},
    }
}

fn cmdGet(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 2) {
        prompt.err("hkm sync get needs <collection> <doc>");
        return 1;
    }
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const json = try store.documentJson(arena.allocator(), args.partition, args.rest[0], args.rest[1]);
    if (json) |j| {
        // prompt.raw already ends the line; a second newline here printed a
        // blank line after every document, which a caller piping this into
        // `jq` does not want.
        prompt.raw(j);
        return 0;
    }
    // Not an error: "it is not there" is a legitimate answer, and a script
    // asking for a document it may have deleted should not need to parse a
    // diagnostic. `null` on stdout, status 0.
    prompt.raw("null");
    return 0;
}

fn cmdList(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    if (args.rest.len == 0) {
        const cols = try store.collections(ar, args.partition);
        if (cols.len == 0) {
            // A collection exists per PARTITION, so "nothing here" on the
            // default partition does not mean the realm is empty. Naming the
            // other partitions is what stops an operator concluding their
            // data is gone.
            const parts = try store.partitions(ar);
            if (args.partition.len == 0 and parts.len > 0) {
                prompt.muted("no collections in the default partition");
                prompt.section("partitions that do have data");
                for (parts) |pt| prompt.raw(if (pt.len == 0) "(default)" else pt);
                prompt.hint("list one", "hkm sync ls --partition <name>");
                return 0;
            }
            prompt.muted("no collections yet");
            return 0;
        }
        prompt.section("collections");
        for (cols) |c| {
            const docs = try store.documentIds(ar, args.partition, c);
            prompt.item(c, try std.fmt.allocPrint(ar, "{d} document(s)", .{docs.len}));
        }
        return 0;
    }

    const docs = try store.documentIds(ar, args.partition, args.rest[0]);
    for (docs) |d| prompt.raw(d);
    return 0;
}

fn cmdLog(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const ops = try store.changesSince(ar, args.since, args.limit, .{ .partition = args.partition });
    if (args.json) {
        for (ops) |o| {
            var line: std.ArrayList(u8) = .empty;
            try sync.appendOpJson(ar, &line, o);
            prompt.raw(line.items);
        }
        return 0;
    }

    if (ops.len == 0) {
        prompt.muted("no ops in that range");
        return 0;
    }

    var rows: std.ArrayList([]const []const u8) = .empty;
    for (ops) |o| {
        var hex: [16]u8 = undefined;
        var value: std.ArrayList(u8) = .empty;
        try o.value.appendJson(ar, &value);
        const row = try ar.alloc([]const u8, 6);
        row[0] = try std.fmt.allocPrint(ar, "{d}", .{o.seq});
        row[1] = try std.fmt.allocPrint(ar, "{d}.{d}", .{ o.hlc.wall, o.hlc.counter });
        row[2] = try ar.dupe(u8, o.device.text(&hex));
        row[3] = o.kind.name();
        row[4] = try std.fmt.allocPrint(ar, "{s}/{s}{s}{s}", .{
            o.collection, o.doc, if (o.path.len > 0) "." else "", o.path,
        });
        row[5] = value.items;
        try rows.append(ar, row);
    }
    prompt.table(ar, &.{ "seq", "hlc", "device", "kind", "target", "value" }, rows.items);
    return 0;
}

fn cmdStat(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    const s = store.stats();
    var hex: [16]u8 = undefined;
    prompt.intro("realm");
    prompt.item("path", args.dir);
    prompt.item("name", store.meta.name);
    prompt.item("realm id", try std.fmt.allocPrint(allocator, "{x:0>16}", .{store.meta.realm_id}));
    prompt.item("this device", store.meta.device.text(&hex));
    prompt.item("ops", try std.fmt.allocPrint(allocator, "{d}", .{s.ops}));
    // The FILE's size, which is what the ceiling bounds and what fills a disk.
    // On an encrypted realm it is the larger of the two numbers.
    prompt.item("log size", try std.fmt.allocPrint(allocator, "{d} bytes ({d}% of the {d} MiB ceiling)", .{
        store.log.diskBytes(),
        store.logPressure(),
        store.log.options.max_bytes >> 20,
    }));
    if (store.log.encrypted()) {
        prompt.item("at rest", try std.fmt.allocPrint(
            allocator,
            "encrypted · xchacha20-poly1305 · key from {s}",
            .{switch (store.log.kdf) {
                .argon2id => "a passphrase",
                .raw => "a key file",
                else => "an unknown derivation",
            }},
        ));
    } else {
        prompt.item("at rest", "NOT encrypted");
    }
    warnLogPressure(allocator, &store);
    prompt.item("cursor", try std.fmt.allocPrint(allocator, "{d}", .{s.last_seq}));
    prompt.item("devices", try std.fmt.allocPrint(allocator, "{d}", .{s.devices}));
    const scopes: [][]const u8 = store.scopesUnder(allocator, "", 0) catch &.{};
    prompt.item("scopes", try std.fmt.allocPrint(allocator, "{d} with data", .{scopes.len}));
    if (s.consumer_groups > 0) {
        prompt.item("consumer groups", try std.fmt.allocPrint(allocator, "{d} live, worst lag {d}", .{
            s.consumer_groups,
            s.worst_consumer_lag,
        }));
    }
    prompt.item("prune horizon", try std.fmt.allocPrint(allocator, "{d}", .{s.horizon}));
    // A horizon stuck at zero is the single most common "why will my log not
    // shrink" question, and the answer is always one of these two lists.
    if (s.horizon == 0 and s.last_seq > 0) {
        prompt.muted("nothing can be reclaimed: some device or consumer group has acknowledged nothing");
        prompt.hint("which device", "hkm sync devices");
        if (s.consumer_groups > 0) prompt.hint("which group", "hkm sync consumers");
    }
    if (s.dropped_bytes > 0) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{d} bytes of a torn tail were dropped at open — this replica died mid-append",
            .{s.dropped_bytes},
        ));
    }
    // REPORTED SEPARATELY, and in the opposite tone. This used to be printed
    // as a torn tail too — the one description that tells an operator a
    // flipped byte in the middle of their history is routine.
    if (s.corrupt_at_offset) |at| {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "the log is CORRUPT at byte {d}: a complete record failed its checksum or its chain",
            .{at},
        ));
        prompt.hintLine(try std.fmt.allocPrint(
            allocator,
            "{d} bytes sit after the damage. They are not a torn tail and may be good history.",
            .{s.corrupt_tail_bytes},
        ));
        prompt.hintLine("this realm will not open for writing until it is repaired or restored.");
        prompt.hint("see the detail", "hkm sync verify");
        return 1;
    }
    return 0;
}

fn cmdDevices(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    if (store.devices.items.len == 0) {
        prompt.muted("no devices have written to this realm yet");
        return 0;
    }

    var rows: std.ArrayList([]const []const u8) = .empty;
    for (store.devices.items) |d| {
        var hex: [16]u8 = undefined;
        const row = try ar.alloc([]const u8, 5);
        row[0] = try ar.dupe(u8, d.id.text(&hex));
        row[1] = if (d.id.eql(store.meta.device))
            "this replica"
        else if (d.forgotten)
            try std.fmt.allocPrint(ar, "{s} (forgotten)", .{d.name})
        else
            d.name;
        row[2] = try std.fmt.allocPrint(ar, "{d}", .{d.ops});
        row[3] = try std.fmt.allocPrint(ar, "{d}", .{d.acked});
        row[4] = try std.fmt.allocPrint(ar, "{d}", .{d.last_seen_ms});
        try rows.append(ar, row);
    }
    prompt.table(ar, &.{ "device", "name", "ops", "acked", "last seen (ms)" }, rows.items);
    return 0;
}

fn cmdForget(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err("hkm sync forget needs a device id: hkm sync forget <16 hex digits>");
        prompt.hint("see them", "hkm sync devices");
        return 1;
    }
    const id = sync.DeviceId.parse(args.rest[0]) catch {
        prompt.err("a device id is exactly 16 lowercase hex digits");
        prompt.hint("see them", "hkm sync devices");
        return 1;
    };

    var store = openStore(allocator, io, args, false) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    if (id.eql(store.meta.device)) {
        prompt.err("that is this replica's own device id.");
        prompt.hintLine("a realm cannot forget itself — its own ops are in the log.");
        return 1;
    }

    if (!try store.forgetDevice(id)) {
        prompt.warn(try std.fmt.allocPrint(allocator, "no device {s} in this realm", .{args.rest[0]}));
        return 1;
    }
    prompt.ok(try std.fmt.allocPrint(allocator, "forgot {s} — its ops are kept, its hold on compaction is not", .{args.rest[0]}));
    prompt.muted("if it ever syncs again it re-registers, and holds compaction to its own cursor from then on");
    prompt.item("prune horizon", try std.fmt.allocPrint(allocator, "{d}", .{store.pruneHorizon()}));
    return 0;
}

fn cmdVerify(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    // Read-only on purpose: a verify that repairs what it finds destroys the
    // evidence it was run to collect.
    var store = openStore(allocator, io, args, true) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    const v = store.log.verify();
    if (v.ok) {
        prompt.ok(try std.fmt.allocPrint(allocator, "{d} records verified — every checksum and the whole hash chain", .{v.records}));
        if (v.torn_tail_bytes > 0) {
            // A warning, not a failure: this is what a power cut during an
            // append leaves behind, and it costs nothing but the incomplete
            // record. Exit status stays 0 so a monitoring check does not page
            // somebody for an orderly recovery.
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "{d} trailing bytes are an incomplete record (a torn tail) — ignored, and trimmed on the next write",
                .{v.torn_tail_bytes},
            ));
            prompt.hintLine("that is a crash during an append, not corruption: every complete record before it verified.");
        }
        return 0;
    }

    prompt.err(try std.fmt.allocPrint(allocator, "the log does not verify: {s}", .{v.reason}));
    if (v.failed_at_seq) |seq| {
        prompt.hintLine(try std.fmt.allocPrint(allocator, "first bad record: seq {d} (records before it are intact)", .{seq}));
    }

    const bad_at = store.log.recovery.corrupt_at_offset orelse {
        prompt.hintLine("ops up to that point are served; nothing after it is trusted.");
        prompt.hint("see the good prefix", "hkm sync log --limit 1000");
        return 1;
    };

    const lost_bytes = store.log.recovery.corrupt_tail_bytes;
    prompt.item("good prefix", try std.fmt.allocPrint(allocator, "{d} records, {d} bytes", .{ v.records, bad_at }));
    prompt.item("at stake", try std.fmt.allocPrint(allocator, "{d} bytes after the damage", .{lost_bytes}));
    prompt.hintLine("the realm cannot be opened for WRITING until this is dealt with — that is deliberate.");
    prompt.hintLine("everything after the bad record may be perfectly good history, and truncating is the only repair there is.");

    if (!args.repair) {
        prompt.hint("restore from a backup", "that is the only option that loses nothing");
        prompt.hint("or truncate to the good prefix", "hkm sync verify --repair");
        return 1;
    }

    // The read-only handle stays open; `repairTruncate` opens its own. Closing
    // the store here instead would leave the deferred `close` above operating
    // on a store that has already been torn down.
    const path = try std.fs.path.join(allocator, &.{ args.dir, sync.oplog_file });
    defer allocator.free(path);
    sync.repairTruncate(io, path, bad_at) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "the repair failed ({t}) — nothing was changed", .{e}));
        return 1;
    };
    prompt.ok(try std.fmt.allocPrint(allocator, "truncated to the good prefix — {d} bytes discarded", .{lost_bytes}));
    prompt.hintLine("run 'hkm sync verify' again, then 'hkm sync compact' to rebuild the chain.");
    return 0;
}

fn cmdCompact(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, false) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    const keep_ms: u64 = if (args.keep_days) |d| d * 24 * 60 * 60 * 1000 else Store.default_retention_ms;
    const r = store.compact(.{
        .prune = args.prune,
        .keep_ms = keep_ms,
        .now_ms = sync.nowMs(io),
    }) catch |e| switch (e) {
        error.CompactionWouldChangeState => {
            prompt.err("compaction was abandoned: the rebuilt log would have answered differently.");
            prompt.hintLine("nothing was changed. This is a bug in the engine, not in your data — please report it with 'hkm sync stat'.");
            return 1;
        },
        else => {
            prompt.err(try std.fmt.allocPrint(allocator, "compaction failed ({t})", .{e}));
            return 1;
        },
    };

    prompt.ok(try std.fmt.allocPrint(allocator, "{d} → {d} ops, {d} → {d} bytes", .{
        r.before_ops, r.after_ops, r.before_bytes, r.after_bytes,
    }));
    if (args.prune) {
        prompt.item("horizon", try std.fmt.allocPrint(allocator, "{d} (acknowledged by every device)", .{r.horizon}));
        if (r.before_ops == r.after_ops) {
            prompt.muted("nothing was eligible: ops are kept until every device has them AND they are older than the retention window");
            prompt.hint("reclaim everything", "--prune --keep 0");
        }
    } else {
        prompt.muted("rewritten with every op kept — pass --prune to drop superseded ones");
    }
    return 0;
}

fn cmdSync(allocator: std.mem.Allocator, io: Io, verb: []const u8, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err(try std.fmt.allocPrint(allocator, "hkm sync {s} needs an endpoint: <host:port|unix:/path>", .{verb}));
        return 1;
    }
    const endpoint = sync.Endpoint.parse(args.rest[0]);

    var store = openStore(allocator, io, args, false) catch |e| return reportOpenFailure(allocator, args, e);
    defer store.close();

    var client = connectCli(allocator, io, endpoint, args) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not reach {f} ({t})", .{ endpoint, e }));
        connectFailureHint();
        prompt.hint("is it running?", "hkm sync serve --dir <server realm>");
        return 1;
    };
    defer client.close();

    const direction: Direction = if (std.mem.eql(u8, verb, "push"))
        .push
    else if (std.mem.eql(u8, verb, "pull"))
        .pull
    else
        .both;

    var report = oneWay(allocator, &store, &client, args.rest[0], args.token, args.name, direction, sync.nowMs(io)) catch |e| switch (e) {
        error.RealmMismatch => {
            prompt.err("that server serves a different realm.");
            prompt.hintLine("merging two realms into one log cannot be undone, so the sync stopped before sending anything.");
            prompt.hint("check both", "hkm sync stat --dir <path>");
            return 1;
        },
        error.PeerRefused => {
            prompt.err("the server refused the handshake.");
            if (client.last_error.len > 0) prompt.hintLine(client.last_error);
            prompt.hint("token", "--token <secret>, or $HKM_SYNC_TOKEN");
            return 1;
        },
        else => {
            prompt.err(try std.fmt.allocPrint(allocator, "sync failed ({t})", .{e}));
            return 1;
        },
    };
    defer report.deinit(allocator);

    prompt.ok(try std.fmt.allocPrint(allocator, "pushed {d} ({d} already there), pulled {d}", .{
        report.pushed, report.push_duplicates, report.pulled,
    }));
    if (report.push_rejected > 0 or report.pull_rejected > 0) {
        prompt.warn(try std.fmt.allocPrint(allocator, "{d} ops the server refused, {d} we refused", .{
            report.push_rejected, report.pull_rejected,
        }));
        if (report.push_error) |e| prompt.hintLine(try std.fmt.allocPrint(allocator, "server said: {s}", .{e}));
        if (report.pull_error) |e| prompt.hintLine(try std.fmt.allocPrint(allocator, "we said: {s}", .{e}));
    }
    prompt.item("our cursor", try std.fmt.allocPrint(allocator, "{d}", .{report.our_cursor}));
    prompt.item("their cursor", try std.fmt.allocPrint(allocator, "{d}", .{report.their_cursor}));
    return 0;
}

const Direction = sync.client.Direction;

/// `hkm sync now` is a full two-way sync; `push` and `pull` are the halves.
///
/// The halves exist for the cases where one direction is the whole intent: a
/// backup that must not pull, a read-only reporting replica that must not
/// push.
///
/// This is a one-line call on purpose. It used to be a hand-rolled copy of the
/// engine's paging loops, under a comment claiming the halves were "built from
/// the same function so a one-way sync cannot drift from a two-way one" — and
/// they were not, so they did. The guard that stops a transient refusal from
/// being acknowledged, and then pruned by the peer, was fixed in the engine and
/// never reached this copy, which meant `hkm sync pull` could lose a write that
/// `hkm sync now` would have kept. The engine owns the loop now.
fn oneWay(
    allocator: std.mem.Allocator,
    store: *Store,
    client: *sync.Client,
    peer_key: []const u8,
    token: []const u8,
    name: []const u8,
    direction: Direction,
    wall_ms: u64,
) !sync.SyncReport {
    return sync.client.syncDirected(allocator, store, client, peer_key, token, name, wall_ms, direction);
}

// ─────────────────── rooms, project groups and membership ───────────────────

/// `hkm sync group|project|room create|ls`.
///
/// One function for all three because the only difference is the depth of the
/// scope: a group is `acme`, a project is `acme.clinic`, a room is
/// `acme.clinic.triage`. The directory enforces that the parent exists, so a
/// mistyped depth is refused rather than creating an orphan nobody can list.
fn cmdDirectory(
    allocator: std.mem.Allocator,
    io: Io,
    kind: sync.directory.Kind,
    args: Args,
) !u8 {
    const sub = if (args.rest.len > 0) args.rest[0] else "ls";

    if (std.mem.eql(u8, sub, "create") or std.mem.eql(u8, sub, "new")) {
        if (args.rest.len < 2) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "hkm sync {s} create needs a scope path, e.g. {s}",
                .{ kind.label(), examplePath(kind) },
            ));
            return 1;
        }
        const path = args.rest[1];
        var store = openStore(allocator, io, args, false) catch |e|
            return reportOpenFailure(allocator, args, e);
        defer store.close();

        sync.directory.create(&store, kind, path, args.name, sync.nowMs(io)) catch |e| switch (e) {
            error.WrongDepthForKind => {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "{s} is not a {s}: a {s} is {d} segment(s) deep, like {s}",
                    .{ path, kind.label(), kind.label(), kind.depth(), examplePath(kind) },
                ));
                return 1;
            },
            error.ParentMissing => {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "{s} has no parent in the directory yet",
                    .{path},
                ));
                prompt.hintLine("a room belongs to a project and a project to a group; the chain is created top down.");
                prompt.hint("create the parent", try std.fmt.allocPrint(allocator, "hkm sync {s} create {s}", .{
                    if (kind == .room) "project" else "group",
                    sync.scope.parent(path),
                }));
                return 1;
            },
            error.AlreadyExists => {
                prompt.err(try std.fmt.allocPrint(allocator, "{s} already exists", .{path}));
                return 1;
            },
            else => {
                prompt.err(try std.fmt.allocPrint(allocator, "could not create {s} ({t})", .{ path, e }));
                return 1;
            },
        };

        var hex: [16]u8 = undefined;
        prompt.intro(try std.fmt.allocPrint(allocator, "{s} created", .{kind.label()}));
        prompt.item("scope", path);
        prompt.item("owner", store.meta.device.text(&hex));
        if (kind == .room) {
            prompt.outro("devices reach it with --room; a sync carries every scope, so there is nothing extra to ask for");
        } else {
            prompt.outro(try std.fmt.allocPrint(allocator, "add to it with 'hkm sync {s} create {s}.<name>'", .{
                if (kind == .group) "project" else "room",
                path,
            }));
        }
        return 0;
    }

    if (!std.mem.eql(u8, sub, "ls") and !std.mem.eql(u8, sub, "list")) {
        prompt.err(try std.fmt.allocPrint(allocator, "unknown {s} command: {s}", .{ kind.label(), sub }));
        prompt.hint("create", try std.fmt.allocPrint(allocator, "hkm sync {s} create {s}", .{ kind.label(), examplePath(kind) }));
        prompt.hint("list", try std.fmt.allocPrint(allocator, "hkm sync {s} ls", .{kind.label()}));
        return 1;
    }

    const prefix = if (args.rest.len > 1) args.rest[1] else args.partition;
    var store = openStore(allocator, io, args, true) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const entries = sync.directory.list(&store, ar, kind, prefix) catch &[_]sync.directory.Entry{};
    if (entries.len == 0) {
        prompt.muted(try std.fmt.allocPrint(allocator, "no {s}s declared{s}{s}", .{
            kind.label(),
            if (prefix.len > 0) " under " else "",
            prefix,
        }));
        prompt.hint("create one", try std.fmt.allocPrint(allocator, "hkm sync {s} create {s}", .{ kind.label(), examplePath(kind) }));
        return 0;
    }

    prompt.intro(try std.fmt.allocPrint(allocator, "{d} {s}(s)", .{ entries.len, kind.label() }));
    for (entries) |e| {
        var hex: [16]u8 = undefined;
        prompt.item(e.scope, try std.fmt.allocPrint(ar, "{s} · created by {s}", .{
            e.name,
            e.created_by.text(&hex),
        }));
    }
    return 0;
}

fn examplePath(kind: sync.directory.Kind) []const u8 {
    return switch (kind) {
        .group => "acme",
        .project => "acme.clinic",
        .room => "acme.clinic.triage",
    };
}

/// `hkm sync rooms` — scopes that actually hold data.
///
/// Deliberately separate from `room ls`, which lists what the DIRECTORY
/// declares. The two differ exactly when something wrote to a scope nobody
/// declared, and an operator chasing "where did this data come from" wants to
/// see that difference rather than have it smoothed over.
fn cmdRooms(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const scopes = try store.scopesUnder(ar, args.partition, 0);
    if (scopes.len == 0) {
        prompt.muted("no scopes hold data yet");
        return 0;
    }
    prompt.intro(try std.fmt.allocPrint(allocator, "{d} scope(s) with data", .{scopes.len}));
    for (scopes) |sc| {
        const declared = sync.directory.exists(&store, .room, sc) or
            sync.directory.exists(&store, .project, sc) or
            sync.directory.exists(&store, .group, sc);
        const collections = store.collections(ar, sc) catch &[_][]const u8{};
        prompt.item(if (sc.len == 0) "(default)" else sc, try std.fmt.allocPrint(ar, "{d} collection(s){s}", .{
            collections.len,
            if (declared) "" else " · not in the directory",
        }));
    }
    return 0;
}

fn cmdMembers(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const path = if (args.rest.len > 0) args.rest[0] else args.partition;
    if (path.len == 0) {
        prompt.err("hkm sync members needs a scope: hkm sync members acme.clinic.triage");
        return 1;
    }
    var store = openStore(allocator, io, args, true) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    // Inherited, because that is who can actually reach the scope — a member
    // of the project is a member of every room in it, and listing only the
    // rows declared AT the room would show an empty room that four people can
    // enter.
    const all = sync.directory.members(&store, ar, path, true) catch &[_]sync.directory.Member{};
    if (all.len == 0) {
        prompt.muted(try std.fmt.allocPrint(allocator, "no device may enter {s}", .{path}));
        prompt.hint("grant one", try std.fmt.allocPrint(allocator, "hkm sync grant {s} <device> --role editor", .{path}));
        return 0;
    }
    prompt.intro(try std.fmt.allocPrint(allocator, "{d} member(s) of {s}", .{ all.len, path }));
    for (all) |m| {
        var hex: [16]u8 = undefined;
        prompt.item(m.device.text(&hex), try std.fmt.allocPrint(ar, "{s}{s}{s} · via {s}", .{
            m.role.name(),
            if (m.name.len > 0) " · " else "",
            m.name,
            m.scope,
        }));
    }
    return 0;
}

fn cmdGrant(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const path = if (args.rest.len > 0) args.rest[0] else args.partition;
    const device_text = if (args.rest.len > 1) args.rest[1] else args.device;
    if (path.len == 0 or device_text.len == 0) {
        prompt.err("hkm sync grant needs a scope and a device: hkm sync grant acme.clinic.triage <device> --role editor");
        prompt.hint("device ids", "hkm sync devices");
        return 1;
    }
    const role = sync.directory.Role.parse(args.role) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "unknown role: {s}", .{args.role}));
        prompt.hintLine("owner may change the directory, editor may write, viewer may only read.");
        return 1;
    };
    const device = sync.ids.DeviceId.parse(device_text) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "not a device id: {s}", .{device_text}));
        prompt.hintLine("a device id is exactly 16 lowercase hex digits.");
        return 1;
    };

    var store = openStore(allocator, io, args, false) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    sync.directory.addMember(&store, path, device, role, args.name, sync.nowMs(io)) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not grant ({t})", .{e}));
        return 1;
    };
    prompt.ok(try std.fmt.allocPrint(allocator, "{s} is now {s} of {s}", .{ device_text, role.name(), path }));
    if (!sync.directory.exists(&store, .room, path) and
        !sync.directory.exists(&store, .project, path) and
        !sync.directory.exists(&store, .group, path))
    {
        prompt.warn("that scope is not in the directory — the grant is stored, but nothing declares the room");
        prompt.hint("declare it", try std.fmt.allocPrint(allocator, "hkm sync room create {s}", .{path}));
    }
    return 0;
}

fn cmdRevoke(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const path = if (args.rest.len > 0) args.rest[0] else args.partition;
    const device_text = if (args.rest.len > 1) args.rest[1] else args.device;
    if (path.len == 0 or device_text.len == 0) {
        prompt.err("hkm sync revoke needs a scope and a device: hkm sync revoke acme.clinic.triage <device>");
        return 1;
    }
    const device = sync.ids.DeviceId.parse(device_text) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "not a device id: {s}", .{device_text}));
        return 1;
    };

    var store = openStore(allocator, io, args, false) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    const removed = sync.directory.removeMember(&store, path, device, sync.nowMs(io)) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not revoke ({t})", .{e}));
        return 1;
    };
    if (!removed) {
        prompt.muted(try std.fmt.allocPrint(allocator, "{s} held no membership of {s}", .{ device_text, path }));
        return 0;
    }
    prompt.ok(try std.fmt.allocPrint(allocator, "{s} can no longer enter {s}", .{ device_text, path }));
    prompt.muted("the ops that granted it stay in the log — who granted what, and when, is still answerable");
    return 0;
}

// ─────────────────────── live: who, and watch ───────────────────────

fn cmdWho(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err("hkm sync who needs an endpoint: hkm sync who <host:port> [--scope acme.clinic]");
        return 1;
    }
    const endpoint = sync.Endpoint.parse(args.rest[0]);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    var client = connectCli(allocator, io, endpoint, args) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not reach {f} ({t})", .{ endpoint, e }));
        connectFailureHint();
        return 1;
    };
    defer client.close();

    // The anonymous probe: asking who is here is a read, and a registered
    // device id would pin the server's prune horizon for ever.
    const welcome = client.hello(ar, .zero, args.name, args.token, "") catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "the server refused the handshake ({t})", .{e}));
        if (client.last_error.len > 0) prompt.hintLine(client.last_error);
        return 1;
    };

    const peers = client.who(ar, args.partition, true) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not read presence ({t})", .{e}));
        if (client.last_error.len > 0) prompt.hintLine(client.last_error);
        return 1;
    };

    prompt.intro(try std.fmt.allocPrint(allocator, "{d} device(s) connected to {s}", .{
        peers.len,
        welcome.realm_name,
    }));
    for (peers) |pr| {
        var hex: [16]u8 = undefined;
        var rooms_text: std.ArrayList(u8) = .empty;
        for (pr.rooms, 0..) |r, i| {
            if (i != 0) try rooms_text.appendSlice(ar, ", ");
            try rooms_text.appendSlice(ar, r);
        }
        prompt.item(if (pr.name.len > 0) pr.name else pr.device.text(&hex), try std.fmt.allocPrint(
            ar,
            "{s} · {d}s · {s}",
            .{
                pr.transport,
                pr.connected_ms / 1000,
                if (rooms_text.items.len > 0) rooms_text.items else "no room declared",
            },
        ));
    }
    if (peers.len == 0) prompt.muted("nobody is connected — a device that is offline is not a device that is lost");
    return 0;
}

/// `hkm sync watch <endpoint>` — the transport policy, as a command.
///
/// Reconciles over HTTP, then holds a WebSocket open. Pointed at a cloned
/// realm this is also the replication job: every op the server has lands in a
/// second durable log on another machine, which is the only real answer to
/// "the disk died".
fn cmdWatch(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1) {
        prompt.err("hkm sync watch needs an endpoint: hkm sync watch <host:port> [--room acme.clinic.triage]");
        return 1;
    }
    const endpoint = sync.Endpoint.parse(args.rest[0]);

    var store = openStore(allocator, io, args, false) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    var rooms: std.ArrayList([]const u8) = .empty;
    defer rooms.deinit(allocator);
    if (args.partition.len > 0) try rooms.append(allocator, args.partition);

    installShutdownHandler();

    prompt.intro("hkm sync watching");
    prompt.item("peer", try std.fmt.allocPrint(allocator, "{f}", .{endpoint}));
    prompt.item("realm", store.meta.name);
    prompt.item("scope", if (args.partition.len > 0) args.partition else "the whole realm");
    prompt.muted("reconciling over HTTP, then staying live over a WebSocket");
    prompt.muted("ctrl-c to stop");

    var rounds: usize = 0;
    while (!shutdown_requested.load(.seq_cst)) {
        rounds += 1;
        var report = sync.client.syncAndFollow(allocator, io, &store, endpoint, args.rest[0], .{
            .tls_verify = args.tls_verify,
            .tls_ca_file = args.tls_ca,
            .token = args.token,
            .name = args.name,
            .rooms = rooms.items,
            .scope = args.partition,
            .deep = true,
            .wait_ms = if (args.wait_ms > 0) args.wait_ms else 25_000,
            .stop = &shutdown_requested,
            .live_above = args.live_above,
            // Without --follow this is one reconcile and one live pull, which
            // is what a cron job or a CI step wants.
            .max_cycles = if (args.follow) 0 else 1,
        }) catch |e| {
            prompt.warn(try std.fmt.allocPrint(allocator, "sync interrupted ({t})", .{e}));
            if (!args.follow) return 1;
            // A dropped link is the expected ending, not a failure: the
            // cursors make the next attempt resume rather than restart.
            io.sleep(.{ .nanoseconds = 2 * std.time.ns_per_s }, .awake) catch {};
            continue;
        };
        defer report.deinit(allocator);

        prompt.blank();
        prompt.item("reconciled", try std.fmt.allocPrint(allocator, "{s} · pushed {d}, pulled {d}", .{
            @tagName(report.reconcile_transport),
            report.reconcile.pushed,
            report.reconcile.pulled,
        }));
        prompt.item("live", try std.fmt.allocPrint(allocator, "{s} · {d} device(s) online · {d} op(s) received", .{
            if (report.went_live) @tagName(report.live_transport) else "not held",
            report.online,
            report.received,
        }));
        if (!report.went_live) {
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "stayed offline: {d} device(s) online, below the --live-above {d} threshold",
                .{ report.online, args.live_above },
            ));
        }
        if (report.reconcile.push_error) |pe| prompt.warn(pe);
        if (report.reconcile.pull_error) |pe| prompt.warn(pe);
        if (!args.follow) break;

        // A round that never went live returned the moment the reconcile
        // finished, so without this the loop would re-reconcile as fast as the
        // network allows — a quiet room would cost more traffic than a busy
        // one. Wait out the poll interval instead; a live round already spent
        // that time holding the socket.
        if (!report.went_live) {
            // In one-second slices, because ctrl-c sets a flag rather than
            // cancelling a sleep: a single 25 s wait would make a stop look
            // like a hang.
            const quiet_ms: u64 = if (args.wait_ms > 0) args.wait_ms else 25_000;
            var waited: u64 = 0;
            while (waited < quiet_ms and !shutdown_requested.load(.seq_cst)) : (waited += 1000) {
                io.sleep(.{ .nanoseconds = std.time.ns_per_s }, .awake) catch break;
            }
        }
    }
    if (shutdown_requested.load(.seq_cst)) prompt.ok("stopped cleanly");
    return 0;
}

// ─────────────────────── consumer groups ───────────────────────

fn cmdConsume(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    if (args.rest.len < 1 or args.group.len == 0) {
        prompt.err("hkm sync consume needs an endpoint and a group: hkm sync consume <host:port> --group billing");
        prompt.hintLine("a group is a named, durable read position stored in the realm; the log is held until it commits.");
        return 1;
    }
    const endpoint = sync.Endpoint.parse(args.rest[0]);
    var client = connectCli(allocator, io, endpoint, args) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not reach {f} ({t})", .{ endpoint, e }));
        connectFailureHint();
        return 1;
    };
    defer client.close();

    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        // Anonymous on purpose: a pipeline reads the realm, it is not a
        // replica of it, and a registered device would hold the horizon down
        // on top of the group's own offset.
        _ = client.hello(arena.allocator(), .zero, args.name, args.token, "") catch |e| {
            prompt.err(try std.fmt.allocPrint(allocator, "the server refused the handshake ({t})", .{e}));
            if (client.last_error.len > 0) prompt.hintLine(client.last_error);
            return 1;
        };
    }

    installShutdownHandler();
    var delivered: usize = 0;
    var from = args.from orelse 0;
    var first = true;

    while (!shutdown_requested.load(.seq_cst)) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const ar = arena.allocator();

        const page = client.consume(ar, .{
            .group = args.group,
            .from = from,
            .resume_committed = first and args.from == null,
            .limit = args.limit,
            .wait_ms = if (args.follow) 25_000 else args.wait_ms,
            .partition = args.partition,
            .deep = true,
        }) catch |e| {
            prompt.err(try std.fmt.allocPrint(allocator, "consume failed ({t})", .{e}));
            if (client.last_error.len > 0) prompt.hintLine(client.last_error);
            return 1;
        };
        first = false;

        for (page.ops) |o| {
            var line: std.ArrayList(u8) = .empty;
            try sync.appendOpJson(ar, &line, o);
            prompt.raw(line.items);
            delivered += 1;
        }

        if (page.ops.len > 0) {
            // Committed AFTER the records have been written out, never
            // before: a commit is a promise that the work is done, and a
            // commit that runs first turns a crash into silent data loss.
            _ = client.commit(ar, args.group, page.next_offset) catch |e| {
                prompt.err(try std.fmt.allocPrint(allocator, "commit failed ({t}) — these records will be delivered again", .{e}));
                return 1;
            };
            from = page.next_offset;
        }

        if (!args.follow and !page.more) {
            prompt.blank();
            prompt.item("group", args.group);
            prompt.item("delivered", try std.fmt.allocPrint(allocator, "{d} record(s)", .{delivered}));
            prompt.item("committed", try std.fmt.allocPrint(allocator, "offset {d}, {d} behind", .{
                page.next_offset,
                page.lag,
            }));
            return 0;
        }
    }
    prompt.ok("stopped cleanly");
    return 0;
}

fn cmdConsumers(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    var store = openStore(allocator, io, args, true) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    if (store.consumers.items.len == 0) {
        prompt.muted("no consumer group has ever read this realm");
        prompt.hint("create one by reading", "hkm sync consume <host:port> --group billing");
        return 0;
    }
    prompt.intro(try std.fmt.allocPrint(allocator, "{d} consumer group(s)", .{store.consumers.items.len}));
    const end = store.log.lastSeq();
    for (store.consumers.items) |c| {
        const lag = end -| c.offset;
        prompt.item(c.name, try std.fmt.allocPrint(allocator, "offset {d} of {d} · {d} behind{s}", .{
            c.offset,
            end,
            lag,
            if (c.retired) " · retired" else "",
        }));
    }
    prompt.blank();
    prompt.item("prune horizon", try std.fmt.allocPrint(allocator, "{d}", .{store.pruneHorizon()}));
    prompt.muted("compaction will not reclaim past the slowest live group — that is the point of them");
    return 0;
}

fn cmdRetire(allocator: std.mem.Allocator, io: Io, args: Args) !u8 {
    const name = if (args.rest.len > 0) args.rest[0] else args.group;
    if (name.len == 0) {
        prompt.err("hkm sync retire needs a group: hkm sync retire billing");
        return 1;
    }
    var store = openStore(allocator, io, args, false) catch |e|
        return reportOpenFailure(allocator, args, e);
    defer store.close();

    const before = store.pruneHorizon();
    const retired = store.retireConsumer(name) catch |e| {
        prompt.err(try std.fmt.allocPrint(allocator, "could not retire {s} ({t})", .{ name, e }));
        return 1;
    };
    if (!retired) {
        prompt.muted(try std.fmt.allocPrint(allocator, "{s} is not holding anything", .{name}));
        return 0;
    }
    prompt.ok(try std.fmt.allocPrint(allocator, "{s} no longer holds the log", .{name}));
    prompt.item("prune horizon", try std.fmt.allocPrint(allocator, "{d} → {d}", .{ before, store.pruneHorizon() }));
    prompt.muted("the record of where it stopped is kept; reading with that name again revives it");
    return 0;
}

fn printHelp() void {
    prompt.intro("hkm sync — device synchronisation with a lossless history");

    prompt.section("Realms");
    prompt.item("hkm sync init [--name N]", "create a realm (a synchronising data set)");
    prompt.item("hkm sync clone <endpoint>", "create a realm that replicates a server's");
    prompt.item("hkm sync serve [--listen a]", "serve this realm over TCP and/or a unix socket");
    prompt.blank();

    prompt.section("Writing");
    prompt.item("hkm sync set <c> <d> <path> <v>", "last-write-wins field; v is JSON or a bare word");
    prompt.item("hkm sync inc <c> <d> <path> <n>", "add to a counter — never loses a concurrent add");
    prompt.item("hkm sync add <c> <d> <path> <m>", "add a set member");
    prompt.item("hkm sync rm  <c> <d> <path> <m>", "remove a set member");
    prompt.item("hkm sync del <c> <d> [path]", "delete a field, or the document with no path");
    prompt.blank();

    prompt.section("Reading");
    prompt.item("hkm sync get <c> <d>", "the merged document, as JSON");
    prompt.item("hkm sync ls [collection]", "collections, or a collection's documents");
    prompt.item("hkm sync log [--since N]", "the op history (--json for one op per line)");
    prompt.item("hkm sync stat", "ops, size, cursor, devices, prune horizon");
    prompt.item("hkm sync devices", "every device and how far it has acknowledged");
    prompt.item("hkm sync forget <device>", "drop a dead device's hold on compaction");
    prompt.blank();

    prompt.section("Rooms and project groups");
    prompt.item("hkm sync group create <g>", "declare a group — one organisation or tenant");
    prompt.item("hkm sync project create <g.p>", "declare a project inside a group");
    prompt.item("hkm sync room create <g.p.r>", "declare a room — one live collaboration space");
    prompt.item("hkm sync group|project|room ls", "what the directory declares");
    prompt.item("hkm sync rooms", "scopes that actually hold data");
    prompt.item("hkm sync members <scope>", "every device that may enter, and how");
    prompt.item("hkm sync grant <scope> <dev>", "let a device in (--role owner|editor|viewer)");
    prompt.item("hkm sync revoke <scope> <dev>", "take it away (the grant stays in the history)");
    prompt.blank();

    prompt.section("Syncing");
    prompt.item("hkm sync now <endpoint>", "push then pull — a full two-way sync");
    prompt.item("hkm sync push <endpoint>", "send our ops only");
    prompt.item("hkm sync pull <endpoint>", "receive their ops only");
    prompt.item("hkm sync watch <endpoint>", "reconcile over HTTP, then stay live over a WebSocket");
    prompt.item("hkm sync who <endpoint>", "which devices are connected, and on what transport");
    prompt.blank();

    prompt.section("Durable streams (consumer groups)");
    prompt.item("hkm sync consume <ep> --group g", "read the log at a named group's own pace");
    prompt.item("hkm sync consumers", "every group, its offset and how far behind it is");
    prompt.item("hkm sync retire <group>", "release a dead group's hold on compaction");
    prompt.blank();

    prompt.section("Device credentials");
    prompt.item("hkm sync cred ls", "every credential, its scope and what is left of it");
    prompt.item("hkm sync cred issue <id>", "mint one secret for one device");
    prompt.item("hkm sync cred rotate <id>", "a NEW secret for the same credential — use after a leak");
    prompt.item("hkm sync cred renew <id>", "push the expiry out, same secret");
    prompt.item("hkm sync cred revoke <id>", "lock it out now, on a running server");
    prompt.blank();

    prompt.section("Encryption at rest");
    prompt.item("hkm sync key new <file>", "generate a 256-bit key file, mode 0600");
    prompt.item("hkm sync key show", "is this realm encrypted, and does my key open it");
    prompt.item("hkm sync key set", "encrypt a cleartext realm in place");
    prompt.item("hkm sync key rotate", "re-encrypt under a new key");
    prompt.item("hkm sync key clear --yes", "remove encryption at rest");
    prompt.muted("the OPLOG is encrypted, which is every document, value, name and membership.");
    prompt.muted("realm.json, devices.json, peers.json, consumers.json and creds.json stay legible:");
    prompt.muted("cursors, labels, addresses and hashes — no document content, no usable secret.");
    prompt.blank();

    prompt.section("Maintenance");
    prompt.item("hkm sync verify", "re-check every checksum and the hash chain");
    prompt.item("hkm sync verify --repair", "truncate a damaged log to its good prefix (loses the tail)");
    prompt.item("hkm sync compact", "rewrite the log, keeping every op");
    prompt.item("hkm sync compact --prune", "...and drop ops no document still needs");
    prompt.item("hkm sync backup <dir>", "copy the realm to a new directory, with the server still running");
    prompt.blank();

    prompt.section("Options");
    prompt.item("--dir PATH", "the realm directory (default: var/sync/default)");
    prompt.item("--token SECRET", "shared secret for serve/clone/push/pull/now");
    prompt.item("--name LABEL", "how this device appears in the peer's device list");
    prompt.item("--scope PATH", "group.project.room — the scope to read or write");
    prompt.item("--room PATH", "the same field, spelled for a room");
    prompt.item("--partition NAME", "the same field, its original name");
    prompt.item("--group-scope PATH", "the same field again, for a whole project group");
    prompt.item("--device <id>", "cred issue: bind the credential to one device id");
    prompt.item("--listen HOST:PORT", "serve: TCP address (default 127.0.0.1:9777)");
    prompt.item("--socket PATH", "serve: also listen on a unix socket");
    prompt.item("--no-http", "serve: refuse the HTTP bridge, leaving line + WebSocket");
    prompt.item("--require-membership", "serve: a device must be in the room's member list");
    prompt.item("--insecure-cleartext", "serve: allow a non-loopback port with no TLS in front of it");
    prompt.item("--origin URL", "serve: allow this browser origin (repeatable; none by default)");
    prompt.item("--idle SECONDS", "serve: drop a connection that has said nothing for this long");
    prompt.item("--partition-token p:SECRET", "serve: a token granting ONE scope subtree (repeatable)");
    prompt.item("--tls-self-signed", "client: accept a self-signed server certificate");
    prompt.item("--tls-insecure", "client: encrypt but verify nothing (development only)");
    prompt.item("--tls-ca <file>", "client: trust this PEM of authorities instead of the system store");
    prompt.item("--read-only", "cred issue: the credential may read but never write");
    prompt.item("--expires-in 30d", "cred issue/renew: s, m, h, d or w; a bare number means days");
    prompt.item("--never-expires", "cred issue/renew: no expiry (the default for issue)");
    prompt.item("--may-forward", "cred issue: may write ops attributed to OTHER devices (relays)");
    prompt.item("--key-file <file>", "the realm's encryption key, 64 hex characters");
    prompt.item("--passphrase-env VAR", "derive the key from the passphrase in that variable");
    prompt.item("--passphrase-file <f>", "derive it from the passphrase in that file");
    prompt.item("--new-key-file <file>", "key rotate: the key to move TO");
    prompt.item("--new-passphrase-env VAR", "key rotate: the passphrase to move TO");
    prompt.item("--new-passphrase-file <f>", "key rotate: read that passphrase from a file");
    prompt.item("--max-log-mb <n>", "ceiling on the oplog, which is also its memory cost");
    prompt.item("--group NAME", "consume: the consumer group");
    prompt.item("--from N", "consume: replay from this offset instead of resuming");
    prompt.item("--follow", "consume/watch: keep going instead of one pass");
    prompt.item("--wait MS", "consume: how long the server may hold a page open; watch: the quiet period");
    prompt.item("--live-above N", "watch: hold a socket only when N devices are online");
    prompt.item("--role ROLE", "grant: owner, editor or viewer");
    prompt.item("--since N / --limit N", "log: window over the op history");
    prompt.item("--keep DAYS", "compact: retention floor (default 7, 0 to reclaim all)");
    prompt.item("--json", "log: machine-readable output");
    prompt.blank();

    prompt.section("Environment");
    prompt.item("HKM_SYNC_DIR", "default realm directory");
    prompt.item("HKM_SYNC_TOKEN", "default shared secret");
    prompt.item("HKM_SYNC_KEY_FILE", "default --key-file, so a server names it once");
    prompt.item("HKM_SYNC_PASSPHRASE", "the passphrase itself — read from the environment, never from argv");

    prompt.blank();
    prompt.section("Transports");
    prompt.item("http", "POST /sync, GET /healthz — reconciling, and hostile proxies");
    prompt.item("websocket", "the live channel: browsers, phones, anything behind a proxy");
    prompt.item("line", "newline JSON on the socket: unix sockets, server to server");
    prompt.muted("all three on one port; a client picks HTTP to catch up and a WebSocket to stay live");

    prompt.outro("endpoints: host:port, unix:/path, or /path");
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "a duration is parsed, and a nonsense one is refused" {
    const minute: u64 = 60 * 1000;
    const hour = 60 * minute;
    const day = 24 * hour;

    try testing.expectEqual(@as(?u64, 45 * 1000), parseDuration("45s"));
    try testing.expectEqual(@as(?u64, 90 * minute), parseDuration("90m"));
    try testing.expectEqual(@as(?u64, 12 * hour), parseDuration("12h"));
    try testing.expectEqual(@as(?u64, 30 * day), parseDuration("30d"));
    try testing.expectEqual(@as(?u64, 3 * 7 * day), parseDuration("3w"));
    // A bare number means days, because that is what an operator typing
    // `--expires-in 30` means.
    try testing.expectEqual(@as(?u64, 30 * day), parseDuration("30"));
    try testing.expectEqual(@as(?u64, 0), parseDuration("0d"));

    for ([_][]const u8{ "", "d", "30x", "abc", "-5d", "3.5d", "30 d" }) |bad| {
        try testing.expectEqual(@as(?u64, null), parseDuration(bad));
    }
    // A duration big enough to overflow is a typo, not a very long contract,
    // and must not wrap round into a date in the past.
    try testing.expectEqual(@as(?u64, null), parseDuration("99999999999999999999d"));
    try testing.expectEqual(@as(?u64, null), parseDuration("18446744073709551615d"));
}

test "time remaining rounds to the nearest unit, not down" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const minute: u64 = 60 * 1000;
    const hour = 60 * minute;
    const day = 24 * hour;

    // THE CASE THAT MATTERED: issued `--expires-in 7d`, listed a second
    // later. Truncating printed "6d left", which reads as an off-by-one.
    try testing.expectEqualStrings("7d left", formatLeft(a, 7 * day - 1000));
    try testing.expectEqualStrings("30d left", formatLeft(a, 30 * day));
    try testing.expectEqualStrings("2d left", formatLeft(a, 36 * hour + 1));
    try testing.expectEqualStrings("12h left", formatLeft(a, 12 * hour));
    // Over an hour, the unit is hours — so 90 minutes reads as 2h, which
    // overstates by half an hour. That is the documented tolerance: this
    // field answers "is this about to stop working", not "to the minute".
    try testing.expectEqualStrings("2h left", formatLeft(a, 90 * minute));
    try testing.expectEqualStrings("45m left", formatLeft(a, 45 * minute));
    try testing.expectEqualStrings("45s left", formatLeft(a, 45 * 1000));
    try testing.expectEqualStrings("0s left", formatLeft(a, 0));
}

test "the key flags are mutually exclusive, and the passphrase never comes from argv" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();

    // Nothing named: a cleartext realm, which is what every existing
    // invocation of this tool is.
    try testing.expect(!(try resolveSecret(a, io, &env, .{})).given());

    // Two named at once is refused rather than resolved by precedence: a realm
    // written under the wrong one of two keys is a realm nobody can open, and
    // nothing would say so until the next restart.
    try testing.expectError(error.AmbiguousKey, resolveSecret(a, io, &env, .{
        .key_file = "a.key",
        .passphrase_env = "SOME_VAR",
    }));
    try testing.expectError(error.AmbiguousKey, resolveSecret(a, io, &env, .{
        .passphrase_env = "SOME_VAR",
        .passphrase_file = "a.txt",
    }));

    // A variable that is not set, and one that is empty, are both refused —
    // an empty passphrase would otherwise derive a perfectly usable key that
    // anybody could reproduce.
    try testing.expectError(error.PassphraseEnvMissing, resolveSecret(a, io, &env, .{
        .passphrase_env = "NOT_SET_ANYWHERE",
    }));
    try env.put("EMPTY_ONE", "");
    try testing.expectError(error.PassphraseEnvMissing, resolveSecret(a, io, &env, .{
        .passphrase_env = "EMPTY_ONE",
    }));

    try env.put("REAL_ONE", "a long and unguessable phrase");
    const got = try resolveSecret(a, io, &env, .{ .passphrase_env = "REAL_ONE" });
    try testing.expectEqualStrings("a long and unguessable phrase", got.passphrase);

    // And there is no flag that takes a passphrase VALUE, because it would be
    // in the shell history and in `ps` for every user on the machine.
    const parsed = try parseArgs(a, &env, &.{ "--passphrase", "hunter2" });
    try testing.expectEqualStrings("--passphrase", parsed.bad_flag.?);
}

test "HKM_SYNC_PASSPHRASE names itself rather than being copied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("HKM_SYNC_PASSPHRASE", "from the environment");

    const args = try parseArgs(a, &env, &.{});
    // The VARIABLE NAME, so the value is read back out of the environment at
    // resolve time and never travels as an argument.
    try testing.expectEqualStrings("HKM_SYNC_PASSPHRASE", args.passphrase_env.?);
    try testing.expect(args.key_file == null);

    // An explicit flag wins over the environment.
    const with_file = try parseArgs(a, &env, &.{ "--key-file", "/etc/hkm/realm.key" });
    try testing.expectEqualStrings("/etc/hkm/realm.key", with_file.key_file.?);
}

test "expiry and forwarding flags are parsed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();

    const args = try parseArgs(a, &env, &.{
        "issue", "tablet", "--expires-in", "30d", "--may-forward", "--read-only",
    });
    try testing.expectEqual(@as(?u64, 30 * 24 * 60 * 60 * 1000), args.expires_in_ms);
    try testing.expect(args.may_forward);
    try testing.expect(args.read_only);
    try testing.expectEqual(@as(usize, 2), args.rest.len);

    // `--never-expires` is zero, which is distinguishable from "not given".
    const forever = try parseArgs(a, &env, &.{ "renew", "tablet", "--never-expires" });
    try testing.expectEqual(@as(?u64, 0), forever.expires_in_ms);
    const unset = try parseArgs(a, &env, &.{ "renew", "tablet" });
    try testing.expectEqual(@as(?u64, null), unset.expires_in_ms);

    // A bad VALUE is reported as a bad value, not as an unknown option.
    const bad = try parseArgs(a, &env, &.{ "issue", "t", "--expires-in", "30x" });
    try testing.expect(bad.bad_flag == null);
    try testing.expect(bad.bad_value != null);
}

test "flags are parsed off the tail, positionals are kept in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();

    const args = try parseArgs(a, &env, &.{
        "patients", "p1", "name", "Ada", "--dir", "/tmp/r", "--token", "s", "--limit", "7", "--prune", "--json",
    });
    try testing.expectEqualStrings("/tmp/r", args.dir);
    try testing.expectEqualStrings("s", args.token);
    try testing.expectEqual(@as(usize, 7), args.limit);
    try testing.expect(args.prune);
    try testing.expect(args.json);
    try testing.expectEqual(@as(usize, 4), args.rest.len);
    try testing.expectEqualStrings("patients", args.rest[0]);
    try testing.expectEqualStrings("Ada", args.rest[3]);
}

test "the environment supplies defaults and flags override them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("HKM_SYNC_DIR", "/from/env");
    try env.put("HKM_SYNC_TOKEN", "env-token");

    const defaults = try parseArgs(a, &env, &.{});
    try testing.expectEqualStrings("/from/env", defaults.dir);
    try testing.expectEqualStrings("env-token", defaults.token);

    const overridden = try parseArgs(a, &env, &.{ "--dir", "/from/flag" });
    try testing.expectEqualStrings("/from/flag", overridden.dir);
    // ...and what was not overridden still comes from the environment.
    try testing.expectEqualStrings("env-token", overridden.token);
}

test "with no realm directory given, the default is a project-local path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    const args = try parseArgs(a, &env, &.{});
    try testing.expectEqualStrings(default_dir, args.dir);
    try testing.expectEqualStrings("", args.token);
}

test "a flag at the end without its value does not consume a positional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    // `--dir` with nothing after it: the default survives and nothing is eaten.
    const args = try parseArgs(a, &env, &.{ "c", "d", "--dir" });
    try testing.expectEqualStrings(default_dir, args.dir);
    try testing.expectEqual(@as(usize, 2), args.rest.len);
}
