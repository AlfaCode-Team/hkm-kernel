//! `hkm list` — show every project registered in the kernel registry.
//!
//!   hkm list          # list registered projects (name, path, domains)
//!   hkm ls            # alias
//!   hkm list --json   # the same, as data — for scripts and CI

const std = @import("std");
const registry = @import("../lib/registry.zig");
const prompt = @import("../lib/prompt.zig");
const util = @import("../lib/util.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var as_json = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--json")) as_json = true;
    }

    const jsonPath = (try registry.resolvePath(allocator, io, env)) orelse {
        if (as_json) {
            // A machine reading this needs a document either way: a bare error
            // on stderr and an empty stdout is indistinguishable from "no
            // projects", and the caller cannot tell which it got.
            std.Io.File.stdout().writeStreamingAll(io, "{ \"registry\": null, \"projects\": [] }\n") catch {};
            return 1;
        }
        prompt.err("Kernel registry not found. Set PSP_PROJECTS_DIR or HKM_KERNEL_HOME.");
        return 1;
    };

    const entries = try registry.list(allocator, io, jsonPath);

    if (as_json) {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(allocator, "{\n  \"registry\": ");
        try util.appendJsonString(allocator, &buf, jsonPath);
        try buf.appendSlice(allocator, ",\n  \"projects\": [");
        for (entries, 0..) |e, i| {
            if (i > 0) try buf.appendSlice(allocator, ",");
            try buf.appendSlice(allocator, "\n    { \"name\": ");
            try util.appendJsonString(allocator, &buf, e.name);
            try buf.appendSlice(allocator, ", \"version\": ");
            try util.appendJsonString(allocator, &buf, e.version);
            try buf.appendSlice(allocator, ", \"path\": ");
            try util.appendJsonString(allocator, &buf, e.path);
            try buf.appendSlice(allocator, ", \"domains\": [");
            for (e.domains, 0..) |d, di| {
                if (di > 0) try buf.appendSlice(allocator, ", ");
                try util.appendJsonString(allocator, &buf, d);
            }
            try buf.appendSlice(allocator, "] }");
        }
        try buf.appendSlice(allocator, "\n  ]\n}\n");
        std.Io.File.stdout().writeStreamingAll(io, buf.items) catch {};
        return 0;
    }

    prompt.intro("hkm projects");
    if (entries.len == 0) {
        prompt.muted("No projects registered yet.");
        prompt.note("Scaffold one with:  hkm new <path>");
        prompt.outro(try std.fmt.allocPrint(allocator, "registry: {s}", .{jsonPath}));
        return 0;
    }

    for (entries) |e| {
        prompt.item(e.name, e.path);
        if (e.domains.len > 0) {
            prompt.muted(try std.fmt.allocPrint(allocator, "    {s}", .{try util.joinList(allocator, e.domains)}));
        }
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} project(s)  ·  {s}", .{ entries.len, jsonPath }));
    return 0;
}
