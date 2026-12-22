//! A convergent ordered sequence — the type behind lists and text.
//!
//! WHY POSITIONS ARE REFERENCES
//! ----------------------------
//! The obvious ordered CRDT gives each element a number between its neighbours
//! (fractional indices). Two devices that insert between the same pair of
//! neighbours offline pick the same number and tie-break it, and every further
//! insert in that gap halves the spacing: the numbers grow with the edit
//! history, not with the document. Here a position is a reference to an
//! element that already exists, and an element's identity never changes, so
//! nothing has to be renumbered and nothing degrades with editing.
//!
//! WHY FUGUE AND NOT RGA
//! ---------------------
//! Each element is inserted with a LEFT origin (the element it was typed after)
//! and a RIGHT origin (the element that followed it at the moment of typing).
//! Both are existing element ids, so this is still positional-by-reference.
//!
//! Plain RGA keeps only the left origin. A run typed FORWARD ("a" after x, "b"
//! after "a") nests into a chain, and two devices' runs stay contiguous. A run
//! typed BACKWARD (each character typed in front of the last, the cursor never
//! moving) gives every character the same left origin, so each becomes a
//! sibling. Siblings are ordered by id, so two devices that each typed "ab"
//! backwards in front of the same "R" fold as "cadbR": both runs are broken
//! up. That is from a scratch simulation of RGA (about twenty lines, stamps in
//! typing order) run before this file was written; the tests pin the backward
//! case down against the real implementation.
//!
//! Fugue keeps the right origin and uses it to choose where an element hangs
//! in the tree, so a backward run nests under itself (each new character is the
//! left child of the one typed before it) and each device's subtree stays
//! contiguous. The cost is one extra reference per element. That is the one
//! deviation from the bare `insert-after(element)` signature: `left` is the
//! insert-after reference, `right` is what makes the non-interleaving hold.
//!
//! THE PLACEMENT RULE
//! ------------------
//! Let L and R be the origins of x. At creation they were adjacent in document
//! order (tombstones included). In any binary tree, two adjacent in-order nodes
//! satisfy exactly one of:
//!
//!   * R is the leftmost node of L's right subtree   -> R is a DESCENDANT of L.
//!     Place x as R's LEFT child.
//!   * L has no right subtree; R is the nearest ancestor that has L in its left
//!     subtree                                        -> R is an ANCESTOR of L.
//!     Place x as L's RIGHT child.
//!
//! Parent pointers never change once set, so "is R a descendant of L" is the
//! same answer on every replica, whatever else each one has received. That is
//! why the placement is a function of the op alone, and why two replicas that
//! hold the same ops build the same tree.
//!
//! Siblings on one side are kept in id order. Any total order works for
//! convergence; the id is unique and known to every replica, where an HLC alone
//! can tie.
//!
//! WHAT A FOLD REQUIRES
//! --------------------
//! An element's origins were visible to its author before it was created, so
//! their HLCs are smaller (the author's clock observed them). Folding in merge
//! order therefore applies every origin before anything that names it, and the
//! fold is one pass. If an origin is absent — a partial log, an op that arrived
//! ahead of its dependency — the op is SKIPPED and counted in `unresolved`. A
//! guessed position would differ from the one other replicas compute, and the
//! documents would stay different after sync. Skipping converges as soon as the
//! missing op arrives and the fold is run again over the full set.
//!
//! DELETION
//! --------
//! A delete marks the element deleted and leaves it in the tree. The position
//! stays, so an insert whose origin is that element still lands next to it: a
//! user who typed after a character while another device deleted it is not
//! silently dropped. Two deletes of one element are the same tombstone.
//!
//! TEXT
//! ----
//! A text sequence is a sequence whose elements are single UTF-8 code points.
//! `renderText`, `indexAtByte` and `indexAtLineCol` convert between the sequence
//! and the positions an editor speaks. Byte offsets are UTF-8 byte offsets; a
//! line/column pair counts code points within the line, lines split on `\n`
//! only, and the column is NOT the UTF-16 column a language server uses.
//!
//! GRAPHEMES ARE NOT HANDLED. The unit is a code point, so a user-perceived
//! character can be split. What breaks, concretely:
//!   * an emoji with a skin tone (U+1F44D U+1F3FD) is two elements; a cursor can
//!     land between them, and a delete of the base leaves the modifier behind;
//!   * a base letter and a combining mark (e U+0301) are two elements; a
//!     concurrent insert can go between them, so the mark is no longer on the
//!     letter it was typed on;
//!   * a ZWJ family emoji is several elements joined by U+200D;
//!   * a flag is two regional indicators.
//! The fix is a grapheme-aware position type layered on this one; the sequence
//! itself converges either way.
//!
//! MEMORY
//! ------
//! Measured on a 10,000-element forward-typed list (scratch copy, not in the
//! suite). Per element, live: a `Node` of 64 bytes; an id-index slot of 21
//! bytes (16-byte key, 4-byte index, one control byte), of which the table held
//! 16,384 slots for 10,000 elements, so 34 bytes per element. At the capacities
//! the containers actually reserve, the node array is 90 bytes per element. The
//! value's bytes are one arena allocation each on top of that. Every fold builds
//! all of this, so it is paid on every document read.
//! During the fold only, the caller holds one `Item` per op (112 bytes each,
//! measured). The merge fold in crdt.zig holds a full `Op` per op, which is
//! larger because it carries four slices. `rawOrder` allocates a u32 per
//! element plus a task stack of up to two 8-byte tasks per element; both go back
//! to the caller's allocator when the walk returns.
//!
//! Each insert walks its right origin's ancestors to answer "is R a descendant
//! of L". That walk is O(depth). A backward run of n characters is a chain of
//! depth n, so a mid-document edit inside such a run costs O(n). Typing at the
//! head, or after the last element, never walks.

const std = @import("std");
const hlc = @import("hlc.zig");
const ids = @import("ids.zig");
const value_mod = @import("value.zig");

const Hlc = hlc.Hlc;
const DeviceId = ids.DeviceId;
const Value = value_mod.Value;

/// An element's identity: the op id that created it, `(device, dev_seq)`.
pub const Id = struct {
    device: DeviceId,
    seq: u64,

    pub fn eql(a: Id, b: Id) bool {
        return a.device.eql(b.device) and a.seq == b.seq;
    }

    pub fn order(a: Id, b: Id) std.math.Order {
        switch (a.device.order(b.device)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
        if (a.seq == b.seq) return .eq;
        return if (a.seq < b.seq) .lt else .gt;
    }
};

/// What a sequence op does. Mirrors the fields of `op.Op` this module needs;
/// the adapter from a real op lives in the fold (see the integration notes).
pub const Item = struct {
    device: DeviceId,
    dev_seq: u64,
    hlc: Hlc,
    body: Body,

    pub const Body = union(enum) {
        /// A new element. `left` and `right` are null at the sequence's ends.
        insert: Insert,
        /// Tombstone for the element with this id.
        delete: Id,
    };

    pub const Insert = struct {
        left: ?Id,
        right: ?Id,
        value: Value,
    };

    /// The op's id, which for an insert is also the element's id.
    pub fn id(self: Item) Id {
        return .{ .device = self.device, .seq = self.dev_seq };
    }

    /// The same total order as `op.Op.mergeOrder`: HLC, device, then sequence.
    pub fn mergeOrder(a: Item, b: Item) std.math.Order {
        switch (a.hlc.order(b.hlc)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
        switch (a.device.order(b.device)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
        if (a.dev_seq == b.dev_seq) return .eq;
        return if (a.dev_seq < b.dev_seq) .lt else .gt;
    }
};

/// Where an insert goes, as the positions an editor speaks.
pub const Origins = struct {
    left: ?Id,
    right: ?Id,
};

/// One visible element: its identity and its value.
pub const Entry = struct {
    id: Id,
    value: Value,
};

/// Index of the virtual head. It holds no element and is never emitted.
const root: u32 = 0;
/// "No node" in the sibling and child links.
const nil: u32 = std.math.maxInt(u32);

/// One element of the tree. 64 bytes; see the MEMORY section.
pub const Node = struct {
    id: Id,
    value: Value,
    parent: u32,
    /// Head of the left-children list, largest id first.
    first_left: u32 = nil,
    /// Head of the right-children list, largest id first.
    first_right: u32 = nil,
    /// Next sibling on the same side of the same parent.
    next_sibling: u32 = nil,
    is_left_child: bool = false,
    deleted: bool = false,
};

/// A materialised sequence. Backed by an arena, like `crdt.DocState`: nothing
/// is freed element by element.
pub const Sequence = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    index: std.AutoHashMapUnmanaged(Id, u32) = .empty,
    /// Elements not tombstoned. Kept, not recounted, so `len` is O(1).
    visible: usize = 0,
    /// Ops skipped because an origin or a delete target was not present.
    unresolved: usize = 0,

    /// An empty sequence. `arena` must outlive it.
    pub fn init(arena: std.mem.Allocator) !Sequence {
        var s: Sequence = .{ .arena = arena };
        try s.nodes.append(arena, .{ .id = .{ .device = .zero, .seq = 0 }, .value = .null, .parent = root });
        return s;
    }

    /// Visible element count.
    pub fn len(self: *const Sequence) usize {
        return self.visible;
    }

    /// Apply one op. Call in merge order: `fromItems` does that for you.
    /// Applying an insert whose id is already present is a no-op, so a
    /// redelivered op does not create a second element.
    pub fn apply(self: *Sequence, item: Item) !void {
        switch (item.body) {
            .insert => |ins| try self.insert(item.id(), ins),
            .delete => |target| self.delete(target),
        }
    }

    fn insert(self: *Sequence, id: Id, ins: Item.Insert) !void {
        if (self.index.contains(id)) return;

        const left: u32 = if (ins.left) |l| (self.index.get(l) orelse return self.skip()) else root;
        const right: ?u32 = if (ins.right) |r| (self.index.get(r) orelse return self.skip()) else null;

        // The placement rule from the header. With no right origin the element
        // is the last child of its left origin.
        var parent: u32 = left;
        var as_left = false;
        if (right) |r| {
            // The head has the whole document as its right subtree, so any
            // right origin is its descendant: short-circuit the walk.
            if (left == root or self.isInSubtree(r, left)) {
                parent = r;
                as_left = true;
            }
        }

        const idx: u32 = std.math.cast(u32, self.nodes.items.len) orelse return error.SequenceTooLong;
        // Duped into the arena: the op's bytes belong to the log buffer, which
        // the caller may release once the fold returns.
        try self.nodes.append(self.arena, .{
            .id = id,
            .value = try ins.value.dupe(self.arena),
            .parent = parent,
            .is_left_child = as_left,
        });
        try self.index.put(self.arena, id, idx);
        self.link(parent, idx, as_left);
        self.visible += 1;
    }

    fn delete(self: *Sequence, target: Id) void {
        const idx = self.index.get(target) orelse return self.skip();
        const node = &self.nodes.items[idx];
        if (!node.deleted) {
            node.deleted = true;
            self.visible -= 1;
        }
    }

    fn skip(self: *Sequence) void {
        self.unresolved += 1;
    }

    /// True when `ancestor` lies on the path from `node` up to the head.
    fn isInSubtree(self: *const Sequence, node: u32, ancestor: u32) bool {
        var n = node;
        while (n != root) {
            n = self.nodes.items[n].parent;
            if (n == ancestor) return true;
        }
        return false;
    }

    /// Insert `child` into its parent's sibling list, keeping the list sorted
    /// largest id first. The traversal pushes the list in that order and the
    /// stack pops it back out smallest first.
    fn link(self: *Sequence, parent: u32, child: u32, left_side: bool) void {
        const child_id = self.nodes.items[child].id;
        var prev: u32 = nil;
        var cur: u32 = if (left_side) self.nodes.items[parent].first_left else self.nodes.items[parent].first_right;
        while (cur != nil and self.nodes.items[cur].id.order(child_id) == .gt) {
            prev = cur;
            cur = self.nodes.items[cur].next_sibling;
        }
        self.nodes.items[child].next_sibling = cur;
        if (prev != nil) {
            self.nodes.items[prev].next_sibling = child;
        } else if (left_side) {
            self.nodes.items[parent].first_left = child;
        } else {
            self.nodes.items[parent].first_right = child;
        }
    }

    /// Every node in document order, tombstones included. Origins are taken
    /// from this order: a tombstone is still a place an element can go.
    ///
    /// Iterative on purpose. A backward run is a chain as deep as the run, and
    /// a recursive walk would overflow the stack on a long paste.
    pub fn rawOrder(self: *const Sequence, allocator: std.mem.Allocator) ![]u32 {
        const Task = struct { node: u32, emit: bool };
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(allocator);
        var stack: std.ArrayList(Task) = .empty;
        defer stack.deinit(allocator);

        try stack.append(allocator, .{ .node = root, .emit = false });
        while (stack.pop()) |t| {
            if (t.emit) {
                try out.append(allocator, t.node);
                continue;
            }
            const n = self.nodes.items[t.node];
            // Pushed last, popped first: the left group, in ascending id.
            // Pushed first, popped last: the right group. The node itself sits
            // between them.
            var r = n.first_right;
            while (r != nil) : (r = self.nodes.items[r].next_sibling) {
                try stack.append(allocator, .{ .node = r, .emit = false });
            }
            if (t.node != root) try stack.append(allocator, .{ .node = t.node, .emit = true });
            var l = n.first_left;
            while (l != nil) : (l = self.nodes.items[l].next_sibling) {
                try stack.append(allocator, .{ .node = l, .emit = false });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Node indices of visible elements, in document order.
    fn visibleOrder(self: *const Sequence, allocator: std.mem.Allocator) ![]u32 {
        const raw = try self.rawOrder(allocator);
        defer allocator.free(raw);
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(allocator);
        for (raw) |i| {
            if (!self.nodes.items[i].deleted) try out.append(allocator, i);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Visible elements in document order. The caller frees the slice.
    pub fn entries(self: *const Sequence, allocator: std.mem.Allocator) ![]Entry {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        const out = try allocator.alloc(Entry, vis.len);
        for (vis, 0..) |i, k| out[k] = .{ .id = self.nodes.items[i].id, .value = self.nodes.items[i].value };
        return out;
    }

    /// The id of the visible element at `index`.
    pub fn idAt(self: *const Sequence, allocator: std.mem.Allocator, index: usize) !Id {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        if (index >= vis.len) return error.OutOfRange;
        return self.nodes.items[vis[index]].id;
    }

    /// The origins for inserting a new element before the visible element at
    /// `index` (`index == len` appends). Taken from the raw order, so an
    /// insert placed here lands exactly where the author saw it.
    pub fn originsAt(self: *const Sequence, allocator: std.mem.Allocator, index: usize) !Origins {
        const raw = try self.rawOrder(allocator);
        defer allocator.free(raw);
        if (index == 0) {
            // Before the first visible element: the left origin is the head,
            // and the right origin is the first raw node, tombstone or not.
            return .{
                .left = null,
                .right = if (raw.len > 0) self.nodes.items[raw[0]].id else null,
            };
        }
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        if (index > vis.len) return error.OutOfRange;

        const left_node = vis[index - 1];
        var pos: usize = 0;
        while (raw[pos] != left_node) pos += 1;
        return .{
            .left = self.nodes.items[left_node].id,
            .right = if (pos + 1 < raw.len) self.nodes.items[raw[pos + 1]].id else null,
        };
    }

    /// Visible-element index whose first byte is at `offset` (UTF-8 bytes).
    /// `offset` equal to the text length returns the element count, which is
    /// the index an append inserts at.
    pub fn indexAtByte(self: *const Sequence, allocator: std.mem.Allocator, offset: usize) !usize {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        var pos: usize = 0;
        for (vis, 0..) |i, k| {
            if (pos == offset) return k;
            // The offset fell inside the element before this one.
            if (pos > offset) return error.NotOnBoundary;
            pos += (try textOf(self.nodes.items[i].value)).len;
        }
        if (pos == offset) return vis.len;
        if (offset > pos) return error.OutOfRange;
        return error.NotOnBoundary;
    }

    /// Visible-element index at a 0-based (line, column). A column counts code
    /// points within its line; the position just before a `\n` is column
    /// `line length`, and the position after it is `(line + 1, 0)`.
    pub fn indexAtLineCol(self: *const Sequence, allocator: std.mem.Allocator, line: usize, col: usize) !usize {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        var cur_line: usize = 0;
        var cur_col: usize = 0;
        for (vis, 0..) |i, k| {
            if (cur_line == line and cur_col == col) return k;
            // Past the target: it can never match from here on.
            if (cur_line > line or (cur_line == line and cur_col > col)) return error.OutOfRange;
            const s = try textOf(self.nodes.items[i].value);
            if (std.mem.eql(u8, s, "\n")) {
                cur_line += 1;
                cur_col = 0;
            } else {
                cur_col += 1;
            }
        }
        if (cur_line == line and cur_col == col) return vis.len;
        return error.OutOfRange;
    }

    /// Render a text sequence. Every element must be exactly one code point;
    /// a list value in a text sequence is refused rather than concatenated.
    pub fn renderText(self: *const Sequence, allocator: std.mem.Allocator) ![]u8 {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (vis) |i| try out.appendSlice(allocator, try textOf(self.nodes.items[i].value));
        return out.toOwnedSlice(allocator);
    }

    /// Render a list sequence as a JSON array of its visible values.
    pub fn appendJson(self: *const Sequence, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const vis = try self.visibleOrder(allocator);
        defer allocator.free(vis);
        try out.append(allocator, '[');
        for (vis, 0..) |i, k| {
            if (k != 0) try out.append(allocator, ',');
            try self.nodes.items[i].value.appendJson(allocator, out);
        }
        try out.append(allocator, ']');
    }
};

/// The value of a text element. Anything but a single code point is refused:
/// a text sequence holding a number is a caller bug, and concatenating it as
/// bytes would produce something no reader can parse back.
fn textOf(v: Value) error{NotText}![]const u8 {
    return switch (v) {
        .string => |s| if (isCodePoint(s)) s else error.NotText,
        else => error.NotText,
    };
}

/// True when `s` is exactly one valid UTF-8 code point.
pub fn isCodePoint(s: []const u8) bool {
    if (s.len == 0 or s.len > 4) return false;
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    return (std.unicode.utf8CountCodepoints(s) catch 0) == 1;
}

/// Build a sequence from items in any order. Sorts `items` in place; the caller
/// owns that slice and may pass a copy.
pub fn fromItems(arena: std.mem.Allocator, items: []Item) !Sequence {
    std.mem.sort(Item, items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return a.mergeOrder(b) == .lt;
        }
    }.lt);
    var s = try Sequence.init(arena);
    for (items) |it| try s.apply(it);
    return s;
}

// ───────────────────────── payload codec ─────────────────────────
//
// The engine's op carries one value. A sequence op carries its references in
// that value: an insert is `.bytes` holding the origins and the element; a
// delete is `.bytes` holding the target id. The header is fixed-width, so a
// reader can check its length in one comparison, the same reason the op header
// is fixed.
//
// Null origins are written as zeroes and REJECTED if non-zero. The encoding is
// canonical: two encodings of one op are byte-identical, which matters because
// deduplication compares bytes.

/// Bytes before the element's own encoding: flags, left id, right id, tag.
pub const insert_header_len: usize = 1 + 16 + 16 + 1;
/// Bytes of a delete payload: one id.
pub const delete_payload_len: usize = 16;

pub const DecodeError = error{MalformedSequencePayload} || value_mod.DecodeError;

/// Append an insert payload. The element's value is written after the header,
/// with its own tag, so it decodes with the same `Value.decode` the log uses.
pub fn encodeInsert(allocator: std.mem.Allocator, ins: Item.Insert, out: *std.ArrayList(u8)) !void {
    var h: [insert_header_len]u8 = @splat(0);
    var flags: u8 = 0;
    if (ins.left) |l| {
        flags |= 1;
        writeId(h[1..17], l);
    }
    if (ins.right) |r| {
        flags |= 2;
        writeId(h[17..33], r);
    }
    h[0] = flags;
    h[33] = @backingInt(ins.value.tag());
    try out.appendSlice(allocator, &h);
    try ins.value.encodeInto(allocator, out);
}

/// Decode an insert payload. The value BORROWS `buf`, the way `Op.decode`
/// does; `Sequence.apply` duplicates it.
pub fn decodeInsert(buf: []const u8) DecodeError!Item.Insert {
    if (buf.len < insert_header_len) return error.MalformedSequencePayload;
    const flags = buf[0];
    if ((flags & ~@as(u8, 3)) != 0) return error.MalformedSequencePayload;
    const left: ?Id = if ((flags & 1) != 0) readId(buf[1..17]) else blk: {
        if (!isZero(buf[1..17])) return error.MalformedSequencePayload;
        break :blk null;
    };
    const right: ?Id = if ((flags & 2) != 0) readId(buf[17..33]) else blk: {
        if (!isZero(buf[17..33])) return error.MalformedSequencePayload;
        break :blk null;
    };
    const tag = try value_mod.Tag.fromByte(buf[33]);
    return .{
        .left = left,
        .right = right,
        .value = try Value.decode(tag, buf[insert_header_len..]),
    };
}

/// Append a delete payload.
pub fn encodeDelete(allocator: std.mem.Allocator, target: Id, out: *std.ArrayList(u8)) !void {
    var b: [delete_payload_len]u8 = undefined;
    writeId(&b, target);
    try out.appendSlice(allocator, &b);
}

/// Decode a delete payload. Exactly sixteen bytes: a longer one is a different
/// record, not a delete with trailing junk.
pub fn decodeDelete(buf: []const u8) DecodeError!Id {
    if (buf.len != delete_payload_len) return error.MalformedSequencePayload;
    return readId(buf);
}

fn writeId(out: []u8, id: Id) void {
    std.mem.writeInt(u64, out[0..8], id.device.raw, .little);
    std.mem.writeInt(u64, out[8..16], id.seq, .little);
}

fn readId(buf: []const u8) Id {
    return .{
        .device = .{ .raw = std.mem.readInt(u64, buf[0..8], .little) },
        .seq = std.mem.readInt(u64, buf[8..16], .little),
    };
}

fn isZero(buf: []const u8) bool {
    for (buf) |b| if (b != 0) return false;
    return true;
}

// ───────────────────────────── tests ─────────────────────────────
//
// The convergence claim is tested the way crdt.zig tests it: the same ops are
// folded in many orders and must give one answer. The non-interleaving claim is
// tested with two devices typing runs at one position offline, in both
// directions, because that is the case plain RGA gets wrong.

const testing = std.testing;

fn dev(raw: u64) DeviceId {
    return .{ .raw = raw };
}

/// Type `chars` as one run from `device`. Forward: each character goes after
/// the previous one. Backward: each character goes in front of the previous
/// one, so the cursor stays at the run's left edge. The run's ids are
/// `(device, first_seq + k)`, and each op gets its own clock tick.
fn typeRun(
    out: *std.ArrayList(Item),
    a: std.mem.Allocator,
    clock: *hlc.Clock,
    device: DeviceId,
    first_seq: u64,
    wall: u64,
    left: ?Id,
    right: ?Id,
    chars: []const []const u8,
    backward: bool,
) !void {
    const n = chars.len;
    var prev: ?Id = null;
    for (0..n) |k| {
        const idx = if (backward) n - 1 - k else k;
        const this: Id = .{ .device = device, .seq = first_seq + k };
        const l: ?Id = if (backward) left else (if (k == 0) left else prev);
        const r: ?Id = if (backward) (if (k == 0) right else prev) else right;
        try out.append(a, .{
            .device = device,
            .dev_seq = first_seq + k,
            .hlc = clock.tick(wall + k),
            .body = .{ .insert = .{ .left = l, .right = r, .value = .{ .string = chars[idx] } } },
        });
        prev = this;
    }
}

/// Split UTF-8 text into one slice per code point.
fn codePoints(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();
    while (it.nextCodepointSlice()) |s| try out.append(a, s);
    return out.toOwnedSlice(a);
}

/// The two results an interleaving-free merge may produce for two runs at one
/// position: `pre` + run A + run B + `post`, or with the runs swapped.
fn expectTwoRuns(a: std.mem.Allocator, got: []const u8, pre: []const u8, ra: []const u8, rb: []const u8, post: []const u8) !void {
    const ab = try std.mem.concat(a, u8, &.{ pre, ra, rb, post });
    defer a.free(ab);
    const ba = try std.mem.concat(a, u8, &.{ pre, rb, ra, post });
    defer a.free(ba);
    if (std.mem.eql(u8, got, ab) or std.mem.eql(u8, got, ba)) return;
    std.debug.print("\nexpected {s} or {s}, got {s}\n", .{ ab, ba, got });
    return error.TestExpectedEqual;
}

const base_x: []const []const u8 = &.{"x"};
const base_y: []const []const u8 = &.{"y"};

/// Base document "xy", typed forward by device 1 at wall 100. Returns the
/// items and the ids of `x` and `y`.
fn baseXY(a: std.mem.Allocator, items: *std.ArrayList(Item)) !struct { x: Id, y: Id } {
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(items, a, &c, dev(1), 1, 100, null, null, &.{ "x", "y" }, false);
    return .{ .x = .{ .device = dev(1), .seq = 1 }, .y = .{ .device = dev(1), .seq = 2 } };
}

test "an insert payload round-trips and keeps absent origins absent" {
    const a = testing.allocator;
    const ins: Item.Insert = .{
        .left = null,
        .right = .{ .device = dev(5), .seq = 9 },
        .value = .{ .string = "é" },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try encodeInsert(a, ins, &buf);

    const back = try decodeInsert(buf.items);
    try testing.expectEqual(@as(?Id, null), back.left);
    try testing.expect(back.right.?.device.eql(dev(5)));
    try testing.expectEqual(@as(u64, 9), back.right.?.seq);
    try testing.expectEqualStrings("é", back.value.string);

    // A null origin with a non-zero id is a different byte string for the same
    // meaning. Refusing it keeps the encoding canonical.
    var forged = try a.dupe(u8, buf.items);
    defer a.free(forged);
    forged[0] = 0;
    try testing.expectError(error.MalformedSequencePayload, decodeInsert(forged));
    try testing.expectError(error.MalformedSequencePayload, decodeInsert(buf.items[0 .. insert_header_len - 1]));
}

test "a delete payload round-trips and refuses any other length" {
    const a = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try encodeDelete(a, .{ .device = dev(0xabc), .seq = 77 }, &buf);
    const back = try decodeDelete(buf.items);
    try testing.expect(back.device.eql(dev(0xabc)));
    try testing.expectEqual(@as(u64, 77), back.seq);
    try testing.expectError(error.MalformedSequencePayload, decodeDelete(buf.items[0..15]));
    try buf.append(a, 0x78);
    try testing.expectError(error.MalformedSequencePayload, decodeDelete(buf.items));
}

test "two offline runs typed forward at one position do not interleave" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    const ids_xy = try baseXY(a, &items);
    const base_len = items.items.len;

    // Both devices saw the base (their clocks observe it) and type between x
    // and y. Each run's first character has the same origins.
    var ca = hlc.Clock.init(hlc.default_max_drift_ms);
    var cb = hlc.Clock.init(hlc.default_max_drift_ms);
    for (items.items[0..base_len]) |it| {
        _ = try ca.observe(it.hlc, 150);
        _ = try cb.observe(it.hlc, 150);
    }
    try typeRun(&items, a, &ca, dev(2), 1, 200, ids_xy.x, ids_xy.y, &.{ "a", "b", "c", "d", "e" }, false);
    try typeRun(&items, a, &cb, dev(3), 1, 200, ids_xy.x, ids_xy.y, &.{ "F", "G", "H", "I", "J", "K", "L" }, false);

    const fwd = try arena.dupe(Item, items.items);
    var seq1 = try fromItems(arena, fwd);
    try testing.expectEqual(@as(usize, 0), seq1.unresolved);
    const got1 = try seq1.renderText(arena);
    try expectTwoRuns(arena, got1, "x", "abcde", "FGHIJKL", "y");

    // The reverse input order gives the same answer: the fold sorts first.
    std.mem.reverse(Item, items.items);
    var seq2 = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqualStrings(got1, try seq2.renderText(arena));
}

test "two offline runs typed backward at one position do not interleave" {
    // The case plain RGA gets wrong: every character of each run has the same
    // left origin, so without a right origin the runs become siblings.
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    const ids_xy = try baseXY(a, &items);
    const base_len = items.items.len;

    var ca = hlc.Clock.init(hlc.default_max_drift_ms);
    var cb = hlc.Clock.init(hlc.default_max_drift_ms);
    for (items.items[0..base_len]) |it| {
        _ = try ca.observe(it.hlc, 150);
        _ = try cb.observe(it.hlc, 150);
    }
    try typeRun(&items, a, &ca, dev(2), 1, 200, ids_xy.x, ids_xy.y, &.{ "a", "b", "c", "d", "e" }, true);
    try typeRun(&items, a, &cb, dev(3), 1, 200, ids_xy.x, ids_xy.y, &.{ "F", "G", "H", "I", "J", "K", "L" }, true);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);
    try expectTwoRuns(arena, try seq.renderText(arena), "x", "abcde", "FGHIJKL", "y");
}

test "two offline runs typed backward at the head do not interleave" {
    // The head is the left origin of a run with no left neighbour: that path
    // never walks the tree, so it is worth its own test.
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c0 = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c0, dev(1), 1, 100, null, null, base_y, false);
    const y: Id = .{ .device = dev(1), .seq = 1 };
    const base_len = items.items.len;

    var ca = hlc.Clock.init(hlc.default_max_drift_ms);
    var cb = hlc.Clock.init(hlc.default_max_drift_ms);
    for (items.items[0..base_len]) |it| {
        _ = try ca.observe(it.hlc, 150);
        _ = try cb.observe(it.hlc, 150);
    }
    try typeRun(&items, a, &ca, dev(2), 1, 200, null, y, &.{ "a", "b", "c", "d" }, true);
    try typeRun(&items, a, &cb, dev(3), 1, 200, null, y, &.{ "W", "X", "Y", "Z" }, true);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);
    const got = try seq.renderText(arena);
    try expectTwoRuns(arena, got, "", "abcd", "WXYZ", "y");
}

test "an insert after a deleted element still lands" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c1 = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c1, dev(1), 1, 100, null, null, &.{ "a", "b", "c" }, false);
    const b_id: Id = .{ .device = dev(1), .seq = 2 };
    const c_id: Id = .{ .device = dev(1), .seq = 3 };
    const base_len = items.items.len;

    // Device 2 deletes b. Device 3 has not seen that and types X after b.
    var c2 = hlc.Clock.init(hlc.default_max_drift_ms);
    var c3 = hlc.Clock.init(hlc.default_max_drift_ms);
    for (items.items[0..base_len]) |it| {
        _ = try c2.observe(it.hlc, 150);
        _ = try c3.observe(it.hlc, 150);
    }
    try items.append(a, .{ .device = dev(2), .dev_seq = 1, .hlc = c2.tick(200), .body = .{ .delete = b_id } });
    try typeRun(&items, a, &c3, dev(3), 1, 210, b_id, c_id, &.{"X"}, false);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);
    try testing.expectEqualStrings("aXc", try seq.renderText(arena));
    // b is still in the tree as a tombstone: four elements exist, three show.
    try testing.expectEqual(@as(usize, 4), seq.nodes.items.len - 1);
    try testing.expectEqual(@as(usize, 3), seq.len());
}

test "a duplicated op is applied once" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    _ = try baseXY(a, &items);
    const copy = try a.dupe(Item, items.items);
    defer a.free(copy);
    try items.appendSlice(a, copy);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);
    try testing.expectEqual(@as(usize, 2), seq.len());
    try testing.expectEqualStrings("xy", try seq.renderText(arena));
}

test "an op whose origin has not arrived is held back and counted" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    const ghost: Id = .{ .device = dev(9), .seq = 9 };
    try typeRun(&items, a, &c, dev(1), 1, 100, ghost, null, &.{"e"}, false);
    try typeRun(&items, a, &c, dev(1), 2, 200, .{ .device = dev(1), .seq = 1 }, null, &.{"f"}, false);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    // e names a missing origin; f names e, which was therefore never applied.
    try testing.expectEqual(@as(usize, 2), seq.unresolved);
    try testing.expectEqual(@as(usize, 0), seq.len());
}

test "a run of twenty thousand folds without recursion" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const letters = "abcdefghijklmnopqrstuvwxyz";
    const n: usize = 20_000;
    var chars: std.ArrayList([]const u8) = .empty;
    defer chars.deinit(a);
    for (0..n) |i| try chars.append(a, letters[i % letters.len ..][0..1]);

    // Backward: every character is the left child of the one before it, so
    // the tree is one chain n deep. The raw-order walk must not recurse.
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c, dev(1), 1, 100, null, null, chars.items, true);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);
    const got = try seq.renderText(arena);
    try testing.expectEqual(n, got.len);
    try testing.expectEqualStrings(try std.mem.concat(arena, u8, chars.items), got);
}

test "text renders code points, not bytes, and addresses them by byte offset" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // h é l l o _ 世 界 👍 🏽 : ten code points, twenty-one bytes.
    const text = "héllo 世界👍🏽";
    const cps = try codePoints(a, text);
    defer a.free(cps);
    try testing.expectEqual(@as(usize, 10), cps.len);

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c, dev(1), 1, 100, null, null, cps, false);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 10), seq.len());
    try testing.expectEqualStrings(text, try seq.renderText(arena));

    try testing.expectEqual(@as(usize, 6), try seq.indexAtByte(arena, 7)); // 世
    try testing.expectEqual(@as(usize, 8), try seq.indexAtByte(arena, 13)); // 👍
    try testing.expectEqual(@as(usize, 10), try seq.indexAtByte(arena, 21)); // end
    try testing.expectError(error.NotOnBoundary, seq.indexAtByte(arena, 8)); // inside 世
    try testing.expectError(error.OutOfRange, seq.indexAtByte(arena, 22));
}

test "a line and column address code points and reset after a newline" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // a b \n c é \n d  — indices 0..6.
    const cps = try codePoints(a, "ab\ncé\nd");
    defer a.free(cps);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c, dev(1), 1, 100, null, null, cps, false);
    var seq = try fromItems(arena, try arena.dupe(Item, items.items));

    try testing.expectEqual(@as(usize, 0), try seq.indexAtLineCol(arena, 0, 0));
    try testing.expectEqual(@as(usize, 2), try seq.indexAtLineCol(arena, 0, 2)); // before \n
    try testing.expectEqual(@as(usize, 3), try seq.indexAtLineCol(arena, 1, 0));
    try testing.expectEqual(@as(usize, 5), try seq.indexAtLineCol(arena, 1, 2)); // before \n
    try testing.expectEqual(@as(usize, 6), try seq.indexAtLineCol(arena, 2, 0));
    try testing.expectEqual(@as(usize, 7), try seq.indexAtLineCol(arena, 2, 1)); // end
    try testing.expectError(error.OutOfRange, seq.indexAtLineCol(arena, 0, 3));
    try testing.expectError(error.OutOfRange, seq.indexAtLineCol(arena, 5, 0));

    // The origins for an insert before 'é' carry the element before it.
    const o = try seq.originsAt(arena, 4);
    try testing.expect(o.left.?.seq == 4); // 'c' is seq 4 (index 3)
}

test "text refuses an element that is not one code point" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try typeRun(&items, a, &c, dev(1), 1, 100, null, null, &.{"ab"}, false);
    try items.append(a, .{ .device = dev(1), .dev_seq = 9, .hlc = c.tick(200), .body = .{ .insert = .{
        .left = null,
        .right = null,
        .value = .{ .int = 7 },
    } } });

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectError(error.NotText, seq.renderText(arena));
}

test "every replica folds the same random history to the same text, in any order" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EC0_DE01);
    const rnd = prng.random();

    const alphabet = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p" };
    const n_devices = 4;
    const devices = [n_devices]DeviceId{ dev(0x11), dev(0x22), dev(0x33), dev(0x44) };
    var clocks: [n_devices]hlc.Clock = undefined;
    for (&clocks) |*c| c.* = hlc.Clock.init(hlc.default_max_drift_ms);
    var next_seq = [n_devices]u64{ 1, 1, 1, 1 };
    var known: [n_devices]std.ArrayList(Item) = .{ .empty, .empty, .empty, .empty };
    var seen: [n_devices]std.AutoHashMapUnmanaged(Id, void) = .{ .empty, .empty, .empty, .empty };
    var pool: std.ArrayList(Item) = .empty;
    defer {
        for (&known) |*k| k.deinit(a);
        for (&seen) |*s| s.deinit(a);
        pool.deinit(a);
    }

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Concurrent edits from four devices, with sync exchanges in between. A
    // device's clock observes every item it receives, so an op it authors is
    // later than every op it has seen: the causal property the fold relies on.
    for (0..400) |step| {
        const d = rnd.uintLessThan(usize, n_devices);
        const wall: u64 = 1000 + @as(u64, step) * 4;

        if (rnd.uintLessThan(u32, 6) == 0) {
            const e = (d + 1 + rnd.uintLessThan(usize, n_devices - 1)) % n_devices;
            for (known[e].items) |it| {
                const got = try seen[d].getOrPut(a, it.id());
                if (got.found_existing) continue;
                _ = try clocks[d].observe(it.hlc, wall);
                try known[d].append(a, it);
            }
            continue;
        }

        // The device's own view, folded from what it has.
        const view_items = try arena.dupe(Item, known[d].items);
        const view = try fromItems(arena, view_items);
        try testing.expectEqual(@as(usize, 0), view.unresolved);

        const vis = view.len();
        const dseq = next_seq[d];
        next_seq[d] += 1;
        const item: Item = if (vis == 0 or rnd.uintLessThan(u32, 3) != 0) blk: {
            const at = rnd.uintAtMost(usize, vis);
            const o = try view.originsAt(arena, at);
            break :blk .{
                .device = devices[d],
                .dev_seq = dseq,
                .hlc = clocks[d].tick(wall),
                .body = .{ .insert = .{
                    .left = o.left,
                    .right = o.right,
                    .value = .{ .string = alphabet[rnd.uintLessThan(usize, alphabet.len)] },
                } },
            };
        } else blk: {
            const target = try view.idAt(arena, rnd.uintLessThan(usize, vis));
            break :blk .{
                .device = devices[d],
                .dev_seq = dseq,
                .hlc = clocks[d].tick(wall),
                .body = .{ .delete = target },
            };
        };
        try pool.append(a, item);
        try known[d].append(a, item);
        try seen[d].put(a, item.id(), {});
    }

    // Full sync: every device gets everything.
    for (0..n_devices) |d| {
        for (pool.items) |it| {
            const got = try seen[d].getOrPut(a, it.id());
            if (got.found_existing) continue;
            _ = try clocks[d].observe(it.hlc, 10_000);
            try known[d].append(a, it);
        }
    }

    // The history must exercise deletes too, or the test proves less than it says.
    var n_deletes: usize = 0;
    for (pool.items) |it| {
        if (it.body == .delete) n_deletes += 1;
    }
    try testing.expect(n_deletes > 0 and n_deletes < pool.items.len);

    const expected = blk: {
        var s = try fromItems(arena, try arena.dupe(Item, pool.items));
        try testing.expectEqual(@as(usize, 0), s.unresolved);
        break :blk try s.renderText(arena);
    };
    try testing.expect(expected.len > 0);

    // Every device, having the same ops, renders the same text.
    for (0..n_devices) |d| {
        var s = try fromItems(arena, try arena.dupe(Item, known[d].items));
        try testing.expectEqualStrings(expected, try s.renderText(arena));
    }

    // The same pool folded in shuffled orders: one answer, every time.
    var shuffler = std.Random.DefaultPrng.init(0xFACADE);
    for (0..40) |_| {
        const copy = try arena.dupe(Item, pool.items);
        shuffler.random().shuffle(Item, copy);
        var s = try fromItems(arena, copy);
        try testing.expectEqual(@as(usize, 0), s.unresolved);
        try testing.expectEqualStrings(expected, try s.renderText(arena));
    }
}

test "every element lands strictly between its own origins in document order" {
    // The placement safety property, checked on a history with concurrent runs
    // in both directions and with deletes in the mix: an insert never escapes
    // the gap its author saw, whatever else has been placed in that gap.
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    const ids_xy = try baseXY(a, &items);
    var ca = hlc.Clock.init(hlc.default_max_drift_ms);
    var cb = hlc.Clock.init(hlc.default_max_drift_ms);
    for (items.items) |it| {
        _ = try ca.observe(it.hlc, 150);
        _ = try cb.observe(it.hlc, 150);
    }
    try typeRun(&items, a, &ca, dev(2), 1, 200, ids_xy.x, ids_xy.y, &.{ "a", "b", "c" }, false);
    try typeRun(&items, a, &cb, dev(3), 1, 200, ids_xy.x, ids_xy.y, &.{ "D", "E", "F" }, true);
    try typeRun(&items, a, &cb, dev(3), 4, 300, .{ .device = dev(3), .seq = 1 }, ids_xy.y, &.{ "g", "h" }, true);

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    try testing.expectEqual(@as(usize, 0), seq.unresolved);

    const raw = try seq.rawOrder(arena);
    var pos = std.AutoHashMapUnmanaged(Id, usize).empty;
    for (raw, 0..) |node, p| try pos.put(arena, seq.nodes.items[node].id, p);
    for (items.items) |it| {
        if (it.body != .insert) continue;
        const ins = it.body.insert;
        const me = pos.get(it.id()).?;
        if (ins.left) |l| try testing.expect(pos.get(l).? < me);
        if (ins.right) |r| try testing.expect(me < pos.get(r).?);
    }
}

test "the element record stays within one cache line" {
    try testing.expect(@sizeOf(Node) <= 64);
}

test "a list renders as a JSON array of its visible values" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(a);
    var c = hlc.Clock.init(hlc.default_max_drift_ms);
    try items.append(a, .{ .device = dev(1), .dev_seq = 1, .hlc = c.tick(100), .body = .{ .insert = .{ .left = null, .right = null, .value = .{ .int = 1 } } } });
    try items.append(a, .{ .device = dev(1), .dev_seq = 2, .hlc = c.tick(101), .body = .{ .insert = .{ .left = .{ .device = dev(1), .seq = 1 }, .right = null, .value = .{ .string = "two" } } } });
    try items.append(a, .{ .device = dev(1), .dev_seq = 3, .hlc = c.tick(102), .body = .{ .delete = .{ .device = dev(1), .seq = 1 } } });

    var seq = try fromItems(arena, try arena.dupe(Item, items.items));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try seq.appendJson(a, &out);
    try testing.expectEqualStrings("[\"two\"]", out.items);
}
