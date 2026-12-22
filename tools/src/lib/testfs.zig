//! A temporary directory tree for tests, with an `Io` to reach it.
//!
//! The commands that write to a user's disk — `plugins`, `install`, `new`,
//! `ui` — were the least tested code in this tool, and the reason was
//! mechanical rather than philosophical: a pure function is three lines to
//! test and anything touching the filesystem needed thirty of scaffolding
//! first. This is that scaffolding, written once.
//!
//! Every tree is created under the system temp directory with a random suffix,
//! so tests can run in parallel, and removed on `deinit` whether the test
//! passed or not.

const std = @import("std");

const Io = std.Io;
const Dir = std.Io.Dir;

pub const Tree = struct {
    /// An ARENA, on purpose: every path and every file body a test reads comes
    /// out of here and is freed in one call. A harness whose helpers each
    /// return something the test must remember to free is a harness that turns
    /// every filesystem test into a leak check of itself.
    arena: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []const u8,

    pub fn create(backing: std.mem.Allocator, tag: []const u8) !Tree {
        const arena = try backing.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(backing);
        const allocator = arena.allocator();

        const threaded = try backing.create(Io.Threaded);
        threaded.* = .init(backing, .{});
        const io = threaded.io();

        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(allocator, "/tmp/hkm-testfs-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, root);
        return .{
            .arena = arena,
            .allocator = allocator,
            .threaded = threaded,
            .io = io,
            .root = root,
        };
    }

    /// An absolute path inside the tree. Does not create anything.
    pub fn path(self: Tree, rel: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.root, rel });
    }

    pub fn mkdir(self: Tree, rel: []const u8) ![]const u8 {
        const p = try self.path(rel);
        try Dir.cwd().createDirPath(self.io, p);
        return p;
    }

    /// Write a file, creating every directory above it.
    pub fn write(self: Tree, rel: []const u8, contents: []const u8) ![]const u8 {
        const p = try self.path(rel);
        if (std.fs.path.dirname(p)) |parent| try Dir.cwd().createDirPath(self.io, parent);
        const file = try Dir.cwd().createFile(self.io, p, .{});
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, contents);
        return p;
    }

    pub fn read(self: Tree, rel: []const u8) ![]const u8 {
        const p = try self.path(rel);
        return Dir.cwd().readFileAlloc(self.io, p, self.allocator, .limited(4 * 1024 * 1024));
    }

    pub fn exists(self: Tree, rel: []const u8) bool {
        const p = self.path(rel) catch return false;
        _ = Dir.cwd().statFile(self.io, p, .{}) catch return false;
        return true;
    }

    /// Move a file's mtime forward, for the tests that ask "is this output
    /// older than its source". Sleeping instead would make the suite slower
    /// than everything else in it put together.
    pub fn touch(self: Tree, rel: []const u8) !void {
        const p = try self.path(rel);
        const file = try Dir.cwd().openFile(self.io, p, .{ .mode = .read_write });
        defer file.close(self.io);
        try file.setTimestampsNow(self.io);
    }

    /// Stamp `rel` a clear interval AHEAD of whatever was written before it.
    ///
    /// `touch` is not enough when a test then asserts one file is strictly
    /// newer than another. std says why, on `setTimestampsNow`: "the
    /// granularity that ultimately is stored depends on the combination of
    /// operating system and file system". Two files written microseconds
    /// apart can land on one stored mtime, and `a < b` is then false. APFS
    /// keeps them apart and ext4 in CI did not, which is how such a test can
    /// pass on a maintainer's Mac for as long as it likes.
    ///
    /// Takes the file's own mtime as the base — it was just written, so that
    /// is close enough to now — and adds `seconds`, which needs no clock.
    pub fn touchAhead(self: Tree, rel: []const u8, seconds: i96) !void {
        const p = try self.path(rel);
        const st = try Dir.cwd().statFile(self.io, p, .{});
        const when: Io.Timestamp = .{
            .nanoseconds = st.mtime.nanoseconds + seconds * std.time.ns_per_s,
        };
        const file = try Dir.cwd().openFile(self.io, p, .{ .mode = .read_write });
        defer file.close(self.io);
        try file.setTimestamps(self.io, .{
            .access_timestamp = .{ .new = when },
            .modify_timestamp = .{ .new = when },
        });
    }

    pub fn deinit(self: *Tree) void {
        // The tree on disk goes first: `root` lives in the arena.
        removeTree(self.io, self.root);
        self.threaded.deinit();
        const backing = self.arena.child_allocator;
        backing.destroy(self.threaded);
        self.arena.deinit();
        backing.destroy(self.arena);
    }
};

fn removeTree(io: Io, p: []const u8) void {
    var d = Dir.cwd().openDir(io, p, .{ .iterate = true }) catch return;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const child = std.fmt.bufPrint(&buf, "{s}/{s}", .{ p, e.name }) catch continue;
        if (e.kind == .directory) {
            removeTree(io, child);
        } else {
            d.deleteFile(io, e.name) catch {};
        }
    }
    d.close(io);
    Dir.cwd().deleteDir(io, p) catch {};
}

const testing = std.testing;

test "a tree writes, reads and removes itself" {
    const a = testing.allocator;
    var t = try Tree.create(a, "selftest");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}", .{t.root});

    _ = try t.write("a/b/c.txt", "hello");
    try testing.expect(t.exists("a/b/c.txt"));
    try testing.expectEqualStrings("hello", try t.read("a/b/c.txt"));

    t.deinit();

    // The whole tree is gone, nested files included — a test that leaves
    // directories behind in /tmp is a test that eventually fills a disk.
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try testing.expect(Dir.cwd().statFile(io, root, .{}) == error.FileNotFound);
}
