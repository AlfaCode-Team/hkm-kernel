//! `hkm completions <shell>` — print a completion script for bash, zsh or fish.
//!
//! Printed rather than installed: where a completion file belongs differs by
//! shell, by OS and by how the shell was installed, and a command that writes
//! into a directory it had to guess is a command that silently does nothing on
//! half the machines it runs on. The output goes to stdout so the caller
//! decides where it lands, and `--install-hint` prints the line for their shell.
//!
//! The verb list is generated from one table shared by all three scripts, so a
//! new command is added in one place and cannot be completed for bash while
//! missing from zsh.

const std = @import("std");
const prompt = @import("../lib/prompt.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

/// Every top-level verb, with the one-line description zsh and fish show.
/// Kept beside `main.zig`'s dispatch deliberately: a verb that dispatches and
/// is not here simply will not be suggested, which is a far better failure than
/// suggesting a verb that does not exist.
pub const Verb = struct { name: []const u8, help: []const u8 };

pub const verbs = [_]Verb{
    .{ .name = "new", .help = "scaffold a new PhpServicePlatform project" },
    .{ .name = "install", .help = "register a project, restore var/userdata/plugins" },
    .{ .name = "run", .help = "run a project locally" },
    .{ .name = "cli", .help = "run a project's console" },
    .{ .name = "worker", .help = "run a project's queue worker" },
    .{ .name = "service", .help = "run that worker as a systemd/launchd service" },
    .{ .name = "sync", .help = "device synchronisation" },
    .{ .name = "list", .help = "list registered projects" },
    .{ .name = "discover", .help = "find projects on disk and register them" },
    .{ .name = "plugins", .help = "analyse and manage a project's plugins" },
    .{ .name = "env", .help = "audit a project's .env" },
    .{ .name = "module", .help = "scaffold a first-party kernel package" },
    .{ .name = "ui", .help = "federate plugin UIs and build surfaces" },
    .{ .name = "ppkg", .help = "native package manager" },
    .{ .name = "update", .help = "refresh a project's registry entry" },
    .{ .name = "upgrade", .help = "update your hkm install" },
    .{ .name = "uninstall", .help = "remove every hkm install" },
    .{ .name = "doctor", .help = "diagnose the local environment" },
    .{ .name = "version", .help = "show the kernel version" },
    .{ .name = "completions", .help = "print a shell completion script" },
    .{ .name = "help", .help = "show the command list" },
};

/// Sub-commands worth completing, for the verbs that have a fixed set of them.
const Sub = struct { verb: []const u8, words: []const u8 };

const subs = [_]Sub{
    .{ .verb = "sync", .words = "init clone serve set inc add rm del get ls log stat devices verify compact forget push pull now watch group project room rooms members grant revoke who consume consumers retire cred backup key help" },
    .{ .verb = "plugins", .words = "list verify recover enable disable update upgrade create delete install uninstall versions outdated lock prune domains store" },
    .{ .verb = "ui", .words = "init sync list link unlink clean build" },
    .{ .verb = "env", .words = "audit dedupe group" },
    .{ .verb = "module", .words = "create delete" },
    .{ .verb = "service", .words = "install start stop status uninstall" },
    .{ .verb = "run", .words = "serve swoole cli worker" },
};

fn subsFor(verb: []const u8) ?[]const u8 {
    for (subs) |s| {
        if (std.mem.eql(u8, s.verb, verb)) return s.words;
    }
    return null;
}

/// A string safe inside shell SINGLE quotes.
///
/// Two of these descriptions contain an apostrophe ("a project's console"), and
/// a single quote inside single quotes ends the string: the generated zsh file
/// failed to parse with "unmatched '" and the completion simply did not load.
/// Nothing in the generator could notice — it is valid Zig producing invalid
/// zsh — so the escaping happens here and the tests parse what comes out.
fn quoted(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (ch == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.items;
}

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    _ = env;
    const shell = if (args.len > 2) args[2] else "";

    if (shell.len == 0 or std.mem.eql(u8, shell, "--help") or std.mem.eql(u8, shell, "-h")) {
        usage();
        return if (shell.len == 0) 1 else 0;
    }

    var buf: std.ArrayList(u8) = .empty;
    if (std.mem.eql(u8, shell, "bash")) {
        try bash(allocator, &buf);
    } else if (std.mem.eql(u8, shell, "zsh")) {
        try zsh(allocator, &buf);
    } else if (std.mem.eql(u8, shell, "fish")) {
        try fish(allocator, &buf);
    } else {
        prompt.err(try std.fmt.allocPrint(allocator, "no completions for '{s}'", .{shell}));
        prompt.hint("supported", "bash · zsh · fish");
        return 1;
    }

    std.Io.File.stdout().writeStreamingAll(io, buf.items) catch {};
    return 0;
}

fn usage() void {
    prompt.intro("hkm completions");
    prompt.blank();
    prompt.item("hkm completions bash", "print the bash script");
    prompt.item("hkm completions zsh", "print the zsh script");
    prompt.item("hkm completions fish", "print the fish script");
    prompt.blank();
    prompt.section("Install");
    prompt.item("bash", "hkm completions bash > /etc/bash_completion.d/hkm   (or source it from ~/.bashrc)");
    prompt.item("zsh", "hkm completions zsh > \"${fpath[1]}/_hkm\"   then: compinit");
    prompt.item("fish", "hkm completions fish > ~/.config/fish/completions/hkm.fish");
    prompt.blank();
    prompt.muted("printed, never installed: where these belong differs by shell, OS and install method.");
}

fn verbList(allocator: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (verbs, 0..) |v, i| {
        if (i > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, v.name);
    }
    return out.items;
}

fn bash(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, "# hkm bash completion — generated by `hkm completions bash`\n");
    try out.appendSlice(allocator, "_hkm() {\n  local cur prev verbs\n");
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "  verbs=\"{s}\"\n", .{try verbList(allocator)}));
    try out.appendSlice(allocator,
        \\  cur="${COMP_WORDS[COMP_CWORD]}"
        \\  prev="${COMP_WORDS[COMP_CWORD-1]}"
        \\  if [ "$COMP_CWORD" -eq 1 ]; then
        \\    COMPREPLY=( $(compgen -W "$verbs" -- "$cur") )
        \\    return
        \\  fi
        \\  case "${COMP_WORDS[1]}" in
        \\
    );
    for (subs) |s| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            "    {s}) [ \"$COMP_CWORD\" -eq 2 ] && COMPREPLY=( $(compgen -W \"{s}\" -- \"$cur\") ) && return ;;\n",
            .{ s.verb, s.words },
        ));
    }
    try out.appendSlice(allocator,
        \\  esac
        \\  # Everything else takes a path or a registered project name.
        \\  COMPREPLY=( $(compgen -d -- "$cur") )
        \\}
        \\complete -F _hkm hkm
        \\
    );
}

fn zsh(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, "#compdef hkm\n# generated by `hkm completions zsh`\n\n_hkm() {\n");
    try out.appendSlice(allocator, "  local -a verbs\n  verbs=(\n");
    for (verbs) |v| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            "    '{s}:{s}'\n",
            .{ v.name, try quoted(allocator, v.help) },
        ));
    }
    try out.appendSlice(allocator,
        \\  )
        \\  if (( CURRENT == 2 )); then
        \\    _describe -t commands 'hkm command' verbs
        \\    return
        \\  fi
        \\  case "${words[2]}" in
        \\
    );
    for (subs) |s| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            "    {s}) (( CURRENT == 3 )) && _values 'subcommand' {s} && return ;;\n",
            .{ s.verb, s.words },
        ));
    }
    try out.appendSlice(allocator,
        \\  esac
        \\  _files -/
        \\}
        \\_hkm "$@"
        \\
    );
}

fn fish(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, "# hkm fish completion — generated by `hkm completions fish`\n");
    try out.appendSlice(allocator, "complete -c hkm -f\n");
    for (verbs) |v| {
        try out.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            "complete -c hkm -n '__fish_use_subcommand' -a '{s}' -d '{s}'\n",
            .{ v.name, try quoted(allocator, v.help) },
        ));
    }
    for (subs) |s| {
        var it = std.mem.tokenizeScalar(u8, s.words, ' ');
        while (it.next()) |word| {
            try out.appendSlice(allocator, try std.fmt.allocPrint(
                allocator,
                "complete -c hkm -n '__fish_seen_subcommand_from {s}' -a '{s}'\n",
                .{ s.verb, word },
            ));
        }
    }
}

const testing = std.testing;

test "every completion script names every verb" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    for ([_]*const fn (std.mem.Allocator, *std.ArrayList(u8)) anyerror!void{ bash, zsh, fish }) |gen| {
        var buf: std.ArrayList(u8) = .empty;
        try gen(alloc, &buf);
        for (verbs) |v| {
            try testing.expect(std.mem.indexOf(u8, buf.items, v.name) != null);
        }
    }
}

test "a verb with sub-commands offers them in every shell" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    // `ui build` is the case that matters: it is the verb most recently added,
    // and a completion table that drifts from the dispatch is how a new verb
    // stays invisible for a year.
    for ([_]*const fn (std.mem.Allocator, *std.ArrayList(u8)) anyerror!void{ bash, zsh, fish }) |gen| {
        var buf: std.ArrayList(u8) = .empty;
        try gen(alloc, &buf);
        try testing.expect(std.mem.indexOf(u8, buf.items, "build") != null);
    }
}

test "an apostrophe in a description cannot end a shell string" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();

    // zsh and fish both single-quote these, so "a project's console" closed the
    // string and the file would not parse — zsh said "unmatched '" and loaded
    // no completions at all. Nothing in Zig can see that: it is valid Zig
    // emitting invalid zsh.
    var saw_apostrophe = false;
    for (verbs) |v| {
        if (std.mem.indexOfScalar(u8, v.help, '\'') != null) saw_apostrophe = true;
    }
    try testing.expect(saw_apostrophe); // the hazard is still in the table

    for ([_]*const fn (std.mem.Allocator, *std.ArrayList(u8)) anyerror!void{ zsh, fish }) |gen| {
        var buf: std.ArrayList(u8) = .empty;
        try gen(alloc, &buf);
        // Every line must END outside a single-quoted string. Scanned the way
        // a shell scans it: inside single quotes nothing escapes, and OUTSIDE
        // them a backslash quotes the next character — which is exactly what
        // makes '\'' legal and a bare ' not.
        var lines = std.mem.splitScalar(u8, buf.items, '\n');
        while (lines.next()) |line| {
            var in_quote = false;
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                const ch = line[i];
                if (in_quote) {
                    if (ch == '\'') in_quote = false;
                } else if (ch == '\\') {
                    i += 1; // the backslash takes the next character with it
                } else if (ch == '\'') {
                    in_quote = true;
                }
            }
            try testing.expect(!in_quote);
        }
    }
}

test "subsFor answers only for verbs that have a fixed set" {
    try testing.expect(subsFor("sync") != null);
    try testing.expect(subsFor("ui") != null);
    try testing.expect(subsFor("doctor") == null);
}
