//! PerIdStateStore capacity / LRU trim measurement.
//! Even when generating 100 unique IDs/frame × 300 frames = 30,000 unique IDs,
//! assert entry count converges under the default caps (max_entries=4096, trim_to=3072).
//!
//! Hot-path note: a 300-frame measurement-only loop. Does not affect RT / normal GUI paths.

const std = @import("std");
const gui = @import("gui");
const testing = std.testing;

const W: u32 = 1024;
const H: u32 = 768;
const IDS_PER_FRAME: usize = 100;
const FRAMES: usize = 300;
const MAX_ENTRIES: usize = gui.PerIdStateStore.default_max_entries; // 4096
const TRIM_TO: usize = gui.PerIdStateStore.default_trim_to; // 3072

/// Zig 0.16 has no CountingAllocator, so this is a thin wrapper that tracks the live byte count.
const CountingAllocator = struct {
    parent: std.mem.Allocator,
    live_bytes: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live_bytes += len;
        return p;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            const d = new_len - memory.len;
            self.live_bytes += d;
        } else {
            self.live_bytes -= memory.len - new_len;
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            const d = new_len - memory.len;
            self.live_bytes += d;
        } else {
            self.live_bytes -= memory.len - new_len;
        }
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.live_bytes -= memory.len;
    }
};

fn runLeakScenario(counter: *CountingAllocator) !struct {
    entries_frame_1: usize,
    entries_frame_300: usize,
    entries_final: usize,
    max_observed: usize,
    animation_entries_frame_1: usize,
    animation_entries_frame_300: usize,
    animation_entries_final: usize,
    animation_max_observed: usize,
    live_after_deinit: usize,
} {
    const a = counter.allocator();
    var ctx = gui.Context.init(a, gui.default_font);
    // deinit later for live-after-deinit measurement

    var entries_frame_1: usize = 0;
    var entries_frame_300: usize = 0;
    var max_observed: usize = 0;
    var animation_entries_frame_1: usize = 0;
    var animation_entries_frame_300: usize = 0;
    var animation_entries_final: usize = 0;
    var animation_max_observed: usize = 0;
    ctx.style.animation.enabled = true;

    var frame: usize = 0;
    while (frame < FRAMES) : (frame += 1) {
        ctx.beginFrame(W, H);
        var i: usize = 0;
        while (i < IDS_PER_FRAME) : (i += 1) {
            // IDs never repeat across frames
            const id: gui.Id = @as(gui.Id, @intCast(frame * IDS_PER_FRAME + i + 1));
            // Touch PerIdStateStore (text/selectable path) and layout id path
            _ = ctx.perIdState(id);
            // Use the same ID for a button-like color resolution so animation state is lazy but
            // exercised through the public Context path.
            ctx.state.hot_id = id;
            _ = ctx.resolveButtonColors(id, ctx.style.bg, false, false, false);
            var lab: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&lab, "w{d}", .{i}) catch "w";
            const owned = ctx.allocator().dupe(u8, s) catch s;
            _ = ctx.selectableLabelId(id, owned, .{});
        }
        ctx.endFrame();
        const n = ctx.per_id_state.map.count();
        var animation_n: usize = 0;
        var values = ctx.per_id_state.map.valueIterator();
        while (values.next()) |entry| {
            if (entry.state.animation != null) animation_n += 1;
        }
        if (n > max_observed) max_observed = n;
        if (animation_n > animation_max_observed) animation_max_observed = animation_n;
        if (frame == 0) entries_frame_1 = n;
        if (frame == FRAMES - 1) entries_frame_300 = n;
        if (frame == 0) animation_entries_frame_1 = animation_n;
        if (frame == FRAMES - 1) animation_entries_frame_300 = animation_n;
    }

    const entries_final = ctx.per_id_state.map.count();
    var values = ctx.per_id_state.map.valueIterator();
    while (values.next()) |entry| {
        if (entry.state.animation != null) animation_entries_final += 1;
    }

    ctx.deinit();
    const live_after_deinit = counter.live_bytes;

    return .{
        .entries_frame_1 = entries_frame_1,
        .entries_frame_300 = entries_frame_300,
        .entries_final = entries_final,
        .max_observed = max_observed,
        .animation_entries_frame_1 = animation_entries_frame_1,
        .animation_entries_frame_300 = animation_entries_frame_300,
        .animation_entries_final = animation_entries_final,
        .animation_max_observed = animation_max_observed,
        .live_after_deinit = live_after_deinit,
    };
}

test "gui leak: 100 unique IDs/frame x 300 frames stays within PerIdStateStore cap" {
    var parent_da: std.heap.DebugAllocator(.{}) = .init;
    defer _ = parent_da.deinit();
    var counter: CountingAllocator = .{ .parent = parent_da.allocator() };

    const r = try runLeakScenario(&counter);

    // 30,000 unique IDs still leave endFrame entry count <= max_entries.
    // trim fires only when count > max_entries and reduces to trim_to, so
    // final is not fixed at 3072; it settles near [trim_to, max_entries].
    try testing.expectEqual(@as(usize, IDS_PER_FRAME), r.entries_frame_1);
    try testing.expect(r.entries_frame_300 <= MAX_ENTRIES);
    try testing.expect(r.entries_final <= MAX_ENTRIES);
    try testing.expect(r.max_observed <= MAX_ENTRIES);
    try testing.expectEqual(@as(usize, IDS_PER_FRAME), r.animation_entries_frame_1);
    try testing.expect(r.animation_entries_frame_300 <= MAX_ENTRIES);
    try testing.expect(r.animation_entries_final <= MAX_ENTRIES);
    try testing.expect(r.animation_max_observed <= MAX_ENTRIES);
    // Must not regress to the old uncapped behaviour (30000).
    try testing.expect(r.entries_final <= TRIM_TO + IDS_PER_FRAME * 12);
    try testing.expect(r.entries_final < IDS_PER_FRAME * FRAMES / 2);
    try testing.expect(r.animation_entries_final < IDS_PER_FRAME * FRAMES / 2);

    // Everything the Context allocated through its gpa is released by deinit.
    try testing.expectEqual(@as(usize, 0), r.live_after_deinit);
}
