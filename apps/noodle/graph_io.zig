//! apps/noodle: the DynGraph node/edge topology — its stable identity, its on-disk entry layout,
//! and the canonical topology export.
//!
//! `project_io.zig` owns the project file and writes the NODE/EDGE chunks itself; this module owns
//! what goes *in* them (`NodeEntry` / `EdgeEntry`) plus `NodeId` and the stable topology export
//! that a harness digest and a netsync peer compare against.
//!
//! **ModuleKind ordinals**: `NodeEntry.kind` is persisted as the enum ordinal, so new ModuleKind values must be
//! appended only at the end of the enum. Reordering, removing, or renaming existing tags is forbidden. How a reader
//! treats an ordinal it lacks is `project_io.zig`'s contract.
//!
//! **Scope**: covers only raw nodes (`DynGraph.add/removeModule/connect/disconnect`).
//! Macro (DrumMachine/BassMachine) folding (`group.Ledger`) and the master output (`DynGraph.setOutput`) are not
//! described here; the project file carries them in its own LEDG and GENR chunks (`project_io.zig`).
//!
//! **Avoiding circular imports**: does not import `App`/`Handle`/`Vec2f` (concrete types from apps/noodle/main.zig and
//! canvas.zig). Depends only on `modular` (the single source for `ModuleKind`) (since main.zig already directly imports it
//! as a "flowing lib, app_direct_ok", this file is self-contained with the same dependency it uses).
//!
//! Hot-path declaration: everything here runs **only on events** (a save, a load, a digest, a netsync snapshot).
//! Never touches the RT path (`DynGraph.processBlock`).

const std = @import("std");
const modular = @import("modular");

pub const Handle = u16;
pub const ModuleKind = modular.ModuleKind;

/// Stable node reference. Separate from the runtime `DynGraph.Handle`.
/// `0 = invalid`, monotonically increasing with no reuse (same shape as pixie's `LayerId`).
pub const NodeId = enum(u64) {
    invalid = 0,
    _,

    pub fn raw(self: NodeId) u64 {
        return @intFromEnum(self);
    }

    pub fn fromRaw(v: u64) NodeId {
        return @enumFromInt(v);
    }
};

/// Node for stable export (equality / digest; does not carry the runtime handle).
pub const StableNode = struct {
    id: NodeId,
    kind: ModuleKind,
    x: f32,
    y: f32,
};

/// Edge for stable export (NodeId-based; sort key is src_id, src_out, dst_id, dst_in).
pub const StableEdge = struct {
    src_id: NodeId,
    src_out: u8,
    dst_id: NodeId,
    dst_in: u8,
};

pub const StableGraph = struct {
    nodes: []StableNode,
    edges: []StableEdge,
    output_id: ?NodeId = null,

    pub fn deinit(self: *StableGraph, gpa: std.mem.Allocator) void {
        gpa.free(self.nodes);
        gpa.free(self.edges);
    }
};

fn lessStableNode(ctx: void, a: StableNode, b: StableNode) bool {
    _ = ctx;
    return a.id.raw() < b.id.raw();
}

fn lessStableEdge(ctx: void, a: StableEdge, b: StableEdge) bool {
    _ = ctx;
    if (a.src_id.raw() != b.src_id.raw()) return a.src_id.raw() < b.src_id.raw();
    if (a.src_out != b.src_out) return a.src_out < b.src_out;
    if (a.dst_id.raw() != b.dst_id.raw()) return a.dst_id.raw() < b.dst_id.raw();
    return a.dst_in < b.dst_in;
}

/// Returns a canonical export with nodes/edges sorted by ascending NodeId and edge key (caller frees).
/// Skips active-equivalent entries where `handle_to_id[h]` is null (assumes the caller passes only allocated entries).
pub fn canonicalizeStableGraph(
    gpa: std.mem.Allocator,
    nodes: []const StableNode,
    edges: []const StableEdge,
    output_id: ?NodeId,
) !StableGraph {
    const n_out = try gpa.dupe(StableNode, nodes);
    errdefer gpa.free(n_out);
    const e_out = try gpa.dupe(StableEdge, edges);
    errdefer gpa.free(e_out);
    std.mem.sort(StableNode, n_out, {}, lessStableNode);
    std.mem.sort(StableEdge, e_out, {}, lessStableEdge);
    return .{ .nodes = n_out, .edges = e_out, .output_id = output_id };
}

/// Deterministically assigns NodeId by NodeEntry appearance order, for a graph that arrives
/// without stored ids (the startup patch).
/// The returned ids[i] correspond to nodes[i]. next = max+1 (1 if empty).
pub fn assignFallbackNodeIds(nodes: []const NodeEntry, ids_out: []NodeId) u64 {
    std.debug.assert(ids_out.len >= nodes.len);
    var next: u64 = 1;
    for (nodes, 0..) |_, i| {
        ids_out[i] = NodeId.fromRaw(next);
        next += 1;
    }
    return next;
}

/// Stable topology JSON (shared body for digest / snapshot).
/// Format: `{"nodes":[{"id":N,"kind":"...","x":..,"y":..},...],"edges":[[sid,so,did,di],...],"output":OID}`
/// `nodes`/`edges` must already be sorted by the caller.
pub fn appendStableTopologyJson(
    list: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    nodes: []const StableNode,
    edges: []const StableEdge,
    output_id: u64,
) !void {
    try list.appendSlice(gpa, "{\"nodes\":[");
    for (nodes, 0..) |n, i| {
        if (i != 0) try list.append(gpa, ',');
        var tmp: [128]u8 = undefined;
        const piece = try std.fmt.bufPrint(&tmp, "{{\"id\":{d},\"kind\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1}}}", .{
            n.id.raw(), @tagName(n.kind), n.x, n.y,
        });
        try list.appendSlice(gpa, piece);
    }
    try list.appendSlice(gpa, "],\"edges\":[");
    for (edges, 0..) |e, i| {
        if (i != 0) try list.append(gpa, ',');
        var tmp: [64]u8 = undefined;
        const piece = try std.fmt.bufPrint(&tmp, "[{d},{d},{d},{d}]", .{
            e.src_id.raw(), e.src_out, e.dst_id.raw(), e.dst_in,
        });
        try list.appendSlice(gpa, piece);
    }
    var tail: [48]u8 = undefined;
    const t = try std.fmt.bufPrint(&tail, "],\"output\":{d}}}", .{output_id});
    try list.appendSlice(gpa, t);
}

/// Fixed-buffer version (for digest). If it doesn't fit, truncated=true (partial write).
pub fn formatStableTopologyInto(
    buf: []u8,
    nodes: []const StableNode,
    edges: []const StableEdge,
    output_id: u64,
) struct { len: usize, truncated: bool } {
    var off: usize = 0;
    var truncated = false;
    const head = std.fmt.bufPrint(buf[off..], "{{\"nodes\":[", .{}) catch return .{ .len = 0, .truncated = true };
    off += head.len;
    for (nodes, 0..) |n, i| {
        const sep: []const u8 = if (i == 0) "" else ",";
        const piece = std.fmt.bufPrint(buf[off..], "{s}{{\"id\":{d},\"kind\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1}}}", .{
            sep, n.id.raw(), @tagName(n.kind), n.x, n.y,
        }) catch {
            truncated = true;
            break;
        };
        off += piece.len;
    }
    if (!truncated) {
        const mid = std.fmt.bufPrint(buf[off..], "],\"edges\":[", .{}) catch {
            return .{ .len = off, .truncated = true };
        };
        off += mid.len;
        for (edges, 0..) |e, i| {
            const sep: []const u8 = if (i == 0) "" else ",";
            const piece = std.fmt.bufPrint(buf[off..], "{s}[{d},{d},{d},{d}]", .{
                sep, e.src_id.raw(), e.src_out, e.dst_id.raw(), e.dst_in,
            }) catch {
                truncated = true;
                break;
            };
            off += piece.len;
        }
    }
    if (!truncated) {
        const tail = std.fmt.bufPrint(buf[off..], "],\"output\":{d}}}", .{output_id}) catch {
            return .{ .len = off, .truncated = true };
        };
        off += tail.len;
    }
    return .{ .len = off, .truncated = truncated };
}

// NODE payload layout (little-endian, fixed 11B): handle u16 | kind u8(ModuleKind ordinal) | x f32 | y f32
const NODE_SIZE: usize = 11;
// EDGE payload layout (fixed 6B): src_handle u16 | src_out u8 | dst_handle u16 | dst_in u8
const EDGE_SIZE: usize = 6;

pub const NodeEntry = struct { handle: Handle, kind: ModuleKind, x: f32, y: f32 };
pub const EdgeEntry = struct { src_handle: Handle, src_out: u8, dst_handle: Handle, dst_in: u8 };

// ============================ tests ============================

const testing = std.testing;

test "stable export: matches on a NodeId basis even when runtime handles differ" {
    const gpa = testing.allocator;
    // Same topology, different runtime handles
    const a_nodes = [_]StableNode{
        .{ .id = NodeId.fromRaw(2), .kind = .vcf, .x = 100, .y = 0 },
        .{ .id = NodeId.fromRaw(1), .kind = .vco, .x = 0, .y = 0 },
    };
    const a_edges = [_]StableEdge{
        .{ .src_id = NodeId.fromRaw(1), .src_out = 0, .dst_id = NodeId.fromRaw(2), .dst_in = 0 },
    };
    const b_nodes = [_]StableNode{
        .{ .id = NodeId.fromRaw(1), .kind = .vco, .x = 0, .y = 0 },
        .{ .id = NodeId.fromRaw(2), .kind = .vcf, .x = 100, .y = 0 },
    };
    const b_edges = [_]StableEdge{
        .{ .src_id = NodeId.fromRaw(1), .src_out = 0, .dst_id = NodeId.fromRaw(2), .dst_in = 0 },
    };
    var ga = try canonicalizeStableGraph(gpa, &a_nodes, &a_edges, NodeId.fromRaw(2));
    defer ga.deinit(gpa);
    var gb = try canonicalizeStableGraph(gpa, &b_nodes, &b_edges, NodeId.fromRaw(2));
    defer gb.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), ga.nodes.len);
    try testing.expectEqual(ga.nodes[0].id, gb.nodes[0].id);
    try testing.expectEqual(ga.nodes[1].id, gb.nodes[1].id);
    try testing.expectEqual(ga.edges[0], gb.edges[0]);
    try testing.expectEqual(ga.output_id, gb.output_id);
}

test "stable export: canonical match even with differing input order / fallback numbering" {
    const gpa = testing.allocator;
    const edges_a = [_]StableEdge{
        .{ .src_id = NodeId.fromRaw(2), .src_out = 0, .dst_id = NodeId.fromRaw(3), .dst_in = 1 },
        .{ .src_id = NodeId.fromRaw(1), .src_out = 0, .dst_id = NodeId.fromRaw(2), .dst_in = 0 },
    };
    const edges_b = [_]StableEdge{
        .{ .src_id = NodeId.fromRaw(1), .src_out = 0, .dst_id = NodeId.fromRaw(2), .dst_in = 0 },
        .{ .src_id = NodeId.fromRaw(2), .src_out = 0, .dst_id = NodeId.fromRaw(3), .dst_in = 1 },
    };
    var ga = try canonicalizeStableGraph(gpa, &.{}, &edges_a, null);
    defer ga.deinit(gpa);
    var gb = try canonicalizeStableGraph(gpa, &.{}, &edges_b, null);
    defer gb.deinit(gpa);
    try testing.expectEqualSlices(StableEdge, ga.edges, gb.edges);

    const legacy = [_]NodeEntry{
        .{ .handle = 7, .kind = .vco, .x = 0, .y = 0 },
        .{ .handle = 3, .kind = .output, .x = 1, .y = 1 },
    };
    var ids: [2]NodeId = undefined;
    const next = assignFallbackNodeIds(&legacy, &ids);
    try testing.expectEqual(@as(u64, 1), ids[0].raw());
    try testing.expectEqual(@as(u64, 2), ids[1].raw());
    try testing.expectEqual(@as(u64, 3), next);
}

test "stable topology JSON: ascending id order, kind/x/y, output, trunc" {
    const gpa = testing.allocator;
    const nodes = [_]StableNode{
        .{ .id = NodeId.fromRaw(1), .kind = .vco, .x = 10, .y = 20 },
        .{ .id = NodeId.fromRaw(2), .kind = .output, .x = 100, .y = 0 },
    };
    const edges = [_]StableEdge{
        .{ .src_id = NodeId.fromRaw(1), .src_out = 0, .dst_id = NodeId.fromRaw(2), .dst_in = 0 },
    };
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try appendStableTopologyJson(&list, gpa, &nodes, &edges, 2);
    const full = list.items;
    try testing.expect(std.mem.indexOf(u8, full, "\"id\":1") != null);
    try testing.expect(std.mem.indexOf(u8, full, "\"kind\":\"vco\"") != null);
    try testing.expect(std.mem.indexOf(u8, full, "\"x\":10.0") != null);
    try testing.expect(std.mem.indexOf(u8, full, "[1,0,2,0]") != null);
    try testing.expect(std.mem.endsWith(u8, full, "\"output\":2}"));
    // Does not include camera/fb
    try testing.expect(std.mem.indexOf(u8, full, "camera") == null);
    try testing.expect(std.mem.indexOf(u8, full, "fb") == null);

    // Small buffer → truncated
    var tiny: [32]u8 = undefined;
    const fmt = formatStableTopologyInto(&tiny, &nodes, &edges, 2);
    try testing.expect(fmt.truncated);

    // Sufficiently large buffer → not truncated, bit-identical to the ArrayList version
    var big: [512]u8 = undefined;
    const fmt2 = formatStableTopologyInto(&big, &nodes, &edges, 2);
    try testing.expect(!fmt2.truncated);
    try testing.expectEqualStrings(full, big[0..fmt2.len]);
}

test "stable topology snapshot-sized: JSON stays complete even with many nodes (no trunc)" {
    const gpa = testing.allocator;
    var nodes: [30]StableNode = undefined;
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        nodes[i] = .{
            .id = NodeId.fromRaw(@intCast(i + 1)),
            .kind = .vco,
            .x = @floatFromInt(i),
            .y = 0,
        };
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try appendStableTopologyJson(&list, gpa, &nodes, &.{}, 1);
    try testing.expect(list.items.len > 1024); // Complete even at sizes beyond the digest cap
    try testing.expect(list.items[0] == '{');
    try testing.expect(list.items[list.items.len - 1] == '}');
    try testing.expect(std.mem.indexOf(u8, list.items, "\"id\":30") != null);
    try testing.expect(std.mem.indexOf(u8, list.items, " trunc=") == null);
}
