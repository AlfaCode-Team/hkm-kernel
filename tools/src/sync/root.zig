//! hkmsync — device synchronisation with a lossless history.
//!
//! The one import the rest of the tool needs. Everything below is re-exported
//! from here so a caller never reaches into a file directly, and so the file
//! layout can change without touching the command surface.
//!
//! THE SHAPE OF THE THING
//!
//!     ids.zig    device ids, the name grammar
//!     scope.zig  the group.project.room hierarchy
//!     hlc.zig    hybrid logical clocks — the ordering spine
//!     value.zig  leaf values, binary and JSON
//!     op.zig     the op and its binary record
//!     vault.zig  keys, and bytes sealed with them
//!     log.zig    the append-only, checksummed, hash-chained file
//!     crdt.zig   the merge — ops in, one document out
//!     store.zig  a realm on disk: log + identity + device cursors
//!     directory.zig  groups, projects, rooms and membership — as documents
//!     proto.zig  the line protocol
//!     ws.zig     WebSocket framing, for browsers and mobile runtimes
//!     http.zig   the HTTP/1.1 bridge, for reconciling and for hostile proxies
//!     server.zig the daemon
//!     client.zig the client half, and `syncOnce`
//!
//! WHAT IT IS FOR, SAID ONCE
//!
//! Firebase and Atlas Device Sync both solve "my phone was offline" by keeping
//! a local cache with a queue in front of it, resolving conflicts on arrival
//! with last-write-wins, and discarding the loser. That works until two people
//! edit one record, or until an increment is applied twice, or until somebody
//! asks what the value was before — and then there is nothing to look at,
//! because the losing write was never stored anywhere.
//!
//! This engine keeps every op forever (until an operator prunes, with every
//! device's acknowledgement and a retention window as guards), merges by rules
//! that are commutative where it matters — counters add, sets union, add beats
//! a concurrent remove — and orders the rest by a clock that cannot be dragged
//! forward by a device with a broken one. The history is checksummed per
//! record and hash-chained across records, so "has this been edited" is a
//! question with an answer. It is one static binary, one directory per realm,
//! no service to sign up for, and the protocol is a line of JSON.

const std = @import("std");

pub const ids = @import("ids.zig");
pub const scope = @import("scope.zig");
pub const hlc = @import("hlc.zig");
pub const value = @import("value.zig");
pub const op = @import("op.zig");
pub const log = @import("log.zig");
pub const crdt = @import("crdt.zig");
pub const store = @import("store.zig");
pub const directory = @import("directory.zig");
pub const proto = @import("proto.zig");
pub const ws = @import("ws.zig");
pub const http = @import("http.zig");
pub const vault = @import("vault.zig");
pub const tls = @import("tls.zig");
pub const creds = @import("creds.zig");
pub const server = @import("server.zig");
pub const client = @import("client.zig");

// The names a command actually types.
pub const DeviceId = ids.DeviceId;
pub const Hlc = hlc.Hlc;
pub const Value = value.Value;
pub const Op = op.Op;
pub const Kind = op.Kind;
pub const Log = log.Log;
pub const Filter = log.Filter;
pub const PartitionToken = server.PartitionToken;
pub const repairTruncate = log.repairTruncate;
pub const inspectLog = log.inspect;
pub const LogInfo = log.Info;
pub const oplog_file = store.oplog_file;
pub const DocState = crdt.DocState;
pub const Store = store.Store;
pub const Server = server.Server;
pub const Level = server.Level;
pub const Client = client.Client;
pub const Endpoint = client.Endpoint;
pub const SyncReport = client.SyncReport;
pub const syncOnce = client.syncOnce;
pub const nowMs = server.nowMs;
pub const max_batch = proto.max_batch;
pub const appendOpJson = proto.appendOpJson;
pub const valueFromText = value.fromJsonText;
pub const renderJson = crdt.renderJson;

test {
    // The aggregator for the engine's own suite. Zig analyses a file only when
    // something references it, so a module listed but never touched
    // contributes no tests at all — see src/tests.zig for the same trap and
    // the same fix.
    _ = ids;
    _ = scope;
    _ = hlc;
    _ = value;
    _ = op;
    _ = log;
    _ = crdt;
    _ = store;
    _ = directory;
    _ = proto;
    _ = ws;
    _ = http;
    _ = vault;
    _ = tls;
    _ = creds;
    _ = server;
    _ = client;

    // Referenced for their tests ONLY, not re-exported above.
    //
    // These eight were reachable from no aggregator, so their 187 test blocks
    // never ran: `zig build test` reported a green suite that had not compiled
    // them. ci/check-test-manifest.sh did not catch it either, because it
    // treats a directory as covered once its root.zig is named in
    // src/tests.zig, and nothing checked that this file names its neighbours.
    //
    // capi.zig is the one that mattered most: its "every exported function in
    // this file is declared in the header" test reads include/hkmsync.h and is
    // the only thing keeping the C ABI and its implementation in step.
    //
    // Imported here rather than re-exported, because capi.zig carries `export
    // fn` symbols that have no business in every binary that imports this file.
    _ = @import("blob.zig");
    _ = @import("capi.zig");
    _ = @import("cloud.zig");
    _ = @import("discovery.zig");
    _ = @import("edge.zig");
    _ = @import("notify.zig");
    _ = @import("query.zig");
    _ = @import("seq.zig");
}
