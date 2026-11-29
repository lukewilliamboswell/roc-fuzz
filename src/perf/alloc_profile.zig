//! Exact allocation profile: every application allocation, reallocation and
//! free while `active`, attributed to its call stack.
//!
//! `roc_alloc`, `roc_realloc` and `roc_dealloc` call these hooks only for
//! application (non-bookkeeping) blocks and only while `active`, after the
//! host's own counters and observation engine are updated, so they never
//! change what those see. All profiler memory comes from the C allocator.
//!
//! Live bytes at the workload's peak use a lazy snapshot: each stack keeps its
//! live bytes plus the value it had at the latest peak, tagged with the peak's
//! epoch. A new global peak only increments the epoch, and a stack copies its
//! live bytes into its snapshot the first time it changes in a newer epoch,
//! so each event costs O(1) and the snapshot is exact.

const std = @import("std");
const capture = @import("capture.zig");
const sampler = @import("sampler.zig");
const unwind = @import("unwind.zig");
const builtin = @import("builtin");

pub var active: bool = false;

/// When set, stacks come from the unwind tables (synchronously, on the live
/// stack) instead of the frame-pointer chain; see `unwind.zig`.
pub var unwinder: ?*unwind.Unwinder = null;

/// A block freed before this many later allocations is short-lived.
pub const short_lived_window = 8;

pub const PerStack = struct {
    allocs: u64 = 0,
    bytes: u64 = 0,
    moved: u64 = 0,
    short_lived: u64 = 0,
    live: u64 = 0,
    snapshot: u64 = 0,
    snapshot_epoch: u64 = 0,
};

const Block = struct { stack: u32, sequence: u64, len: usize };

pub const Totals = struct {
    allocs: u64 = 0,
    reallocs: u64 = 0,
    frees: u64 = 0,
    bytes: u64 = 0,
    moved: u64 = 0,
    short_lived: u64 = 0,
    incomplete_stacks: u64 = 0,
    untracked_frees: u64 = 0,
    failed: bool = false,
};

var gpa: std.mem.Allocator = undefined;
var stacks: *capture.RawStacks = undefined;
var per_stack: std.ArrayList(PerStack) = .empty;
var blocks: std.AutoHashMapUnmanaged(usize, Block) = .empty;
var sequence: u64 = 0;
var live_total: u64 = 0;
var peak_total: u64 = 0;
var epoch: u64 = 0;
pub var totals: Totals = .{};

/// Per-input figures, reset by `beginInput`.
pub var input_peak: u64 = 0;
pub var input_moved: u64 = 0;
var input_base: u64 = 0;

pub fn init(allocator: std.mem.Allocator, raw: *capture.RawStacks) void {
    gpa = allocator;
    stacks = raw;
    per_stack.clearRetainingCapacity();
    blocks.clearRetainingCapacity();
    sequence = 0;
    live_total = 0;
    peak_total = 0;
    epoch = 0;
    totals = .{};
    input_peak = 0;
    input_moved = 0;
    input_base = 0;
}

/// Live-bytes-only mode for cost measurement (the serve command's search):
/// while `light` and `active`, hooks track each block's length and the
/// per-input peak (`input_peak`) without walking or interning stacks.
pub var light: bool = false;
var light_blocks: std.AutoHashMapUnmanaged(usize, usize) = .empty;

pub fn beginLight(allocator: std.mem.Allocator) void {
    gpa = allocator;
    light_blocks.clearRetainingCapacity();
    live_total = 0;
    beginInput();
}

fn lightAlloc(ptr: usize, len: usize) void {
    light_blocks.put(gpa, ptr, len) catch return;
    live_total += len;
    input_peak = @max(input_peak, live_total -| input_base);
}

fn lightFree(ptr: usize) void {
    const entry = light_blocks.fetchRemove(ptr) orelse return;
    live_total -|= entry.value;
}

pub fn beginInput() void {
    input_base = live_total;
    input_peak = 0;
    input_moved = 0;
}

pub fn peakBytes() u64 {
    return peak_total;
}

pub fn stackCount() usize {
    return per_stack.items.len;
}

pub fn stackAt(index: usize) PerStack {
    return per_stack.items[index];
}

/// The stack's live bytes at the moment of the workload's peak.
pub fn liveAtPeak(index: usize) u64 {
    const s = per_stack.items[index];
    return if (s.snapshot_epoch == epoch) s.snapshot else s.live;
}

fn touch(s: *PerStack) void {
    if (s.snapshot_epoch != epoch) {
        s.snapshot = s.live;
        s.snapshot_epoch = epoch;
    }
}

/// The stack of the hook's caller: the walk starts in this function, whose
/// own record returns into the hook, so that first entry is dropped and the
/// leaf is the host allocator entry point (`roc_alloc` and friends).
noinline fn stackId() ?u32 {
    var buffer: [2 + sampler.max_frames]usize = undefined;
    // Outside the Roc call (the host building the input list) there is no
    // boundary to walk to: use the synthetic empty stack.
    if (!@atomicLoad(bool, &sampler.in_roc, .acquire)) {
        buffer[0] = 0;
        return intern(buffer[0..1]);
    }
    const fp = @frameAddress();
    const result: capture.Walk = if (unwinder) |walker| tables: {
        const sp = switch (builtin.cpu.arch) {
            .aarch64 => asm volatile ("mov %[r], sp"
                : [r] "=r" (-> usize),
            ),
            .x86_64 => asm volatile ("movq %%rsp, %[r]"
                : [r] "=r" (-> usize),
            ),
            else => unreachable,
        };
        const pc = switch (builtin.cpu.arch) {
            .aarch64 => asm volatile ("adr %[r], ."
                : [r] "=r" (-> usize),
            ),
            .x86_64 => asm volatile ("leaq (%%rip), %[r]"
                : [r] "=r" (-> usize),
            ),
            else => unreachable,
        };
        const r = walker.unwind(.{ .pc = pc, .sp = sp, .fp = fp, .lr = 0 }, .live(sp, capture.boundary_fp), .exact, buffer[1..]);
        break :tables .{ .len = r.len, .complete = r.complete };
    } else capture.walk(fp, fp, capture.boundary_fp, buffer[1..]);
    if (!result.complete) totals.incomplete_stacks += 1;
    if (result.len < 1) return null;
    // Skip the record that returns into the hook; buffer[1] becomes the key's
    // leaf marker word (0: no exact pc, only return addresses).
    buffer[1] = 0;
    return intern(buffer[1 .. 1 + result.len]);
}

fn intern(key: []const usize) ?u32 {
    const id = stacks.intern(key) catch return fail();
    while (per_stack.items.len <= id) per_stack.append(gpa, .{}) catch return fail();
    return id;
}

fn fail() ?u32 {
    totals.failed = true;
    return null;
}

fn addLive(id: u32, len: usize) void {
    const s = &per_stack.items[id];
    touch(s);
    s.live += len;
    live_total += len;
    if (live_total > peak_total) {
        peak_total = live_total;
        epoch += 1;
    }
    input_peak = @max(input_peak, live_total -| input_base);
}

fn removeLive(block: Block) void {
    const s = &per_stack.items[block.stack];
    touch(s);
    s.live -|= block.len;
    live_total -|= block.len;
}

/// Inlined so `stackId` is always called directly from a hook.
inline fn record(ptr: usize, len: usize) void {
    const id = stackId() orelse return;
    const s = &per_stack.items[id];
    s.allocs += 1;
    s.bytes += len;
    totals.allocs += 1;
    totals.bytes += len;
    sequence += 1;
    blocks.put(gpa, ptr, .{ .stack = id, .sequence = sequence, .len = len }) catch {
        totals.failed = true;
        return;
    };
    addLive(id, len);
}

pub noinline fn onAlloc(ptr: *anyopaque, len: usize) void {
    if (light) return lightAlloc(@intFromPtr(ptr), len);
    record(@intFromPtr(ptr), len);
}

/// A reallocation ends the old block without counting it short-lived (it was
/// resized, not freed) and starts a new block owned by the realloc's stack.
///
/// Like the observation engine, the new block counts as live before the old
/// one is released, since both exist while the bytes are copied; a peak can
/// therefore fall inside a reallocation.
pub noinline fn onRealloc(old_ptr: *anyopaque, new_ptr: *anyopaque, old_len: usize, new_len: usize) void {
    if (light) {
        // Like the full mode: the new block is live before the old is freed.
        lightAlloc(@intFromPtr(new_ptr), new_len);
        lightFree(@intFromPtr(old_ptr));
        return;
    }
    defer if (blocks.fetchRemove(@intFromPtr(old_ptr))) |entry| removeLive(entry.value);
    const id = stackId() orelse return;
    const moved = @min(old_len, new_len);
    const s = &per_stack.items[id];
    s.allocs += 1;
    s.bytes += new_len;
    s.moved += moved;
    totals.allocs += 1;
    totals.reallocs += 1;
    totals.bytes += new_len;
    totals.moved += moved;
    input_moved += moved;
    sequence += 1;
    blocks.put(gpa, @intFromPtr(new_ptr), .{ .stack = id, .sequence = sequence, .len = new_len }) catch {
        totals.failed = true;
        return;
    };
    addLive(id, new_len);
}

pub noinline fn onFree(ptr: *anyopaque) void {
    if (light) return lightFree(@intFromPtr(ptr));
    totals.frees += 1;
    const entry = blocks.fetchRemove(@intFromPtr(ptr)) orelse {
        totals.untracked_frees += 1;
        return;
    };
    removeLive(entry.value);
    if (sequence - entry.value.sequence < short_lived_window) {
        per_stack.items[entry.value.stack].short_lived += 1;
        totals.short_lived += 1;
    }
}
