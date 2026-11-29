//! Table-driven stack unwinder for code without frame-pointer chains.
//!
//! Roc's non-`--fuzz` builds save x29/x30 but never point x29 at the saved
//! record, so the frame-pointer walk in `capture.zig` stops after one frame.
//! This unwinder recovers every frame from the image's own unwind tables
//! instead, reading stack memory only through a `Memory` window: a copy taken
//! by the SIGPROF handler (unwound offline, after the pass) or the live stack
//! of the current thread (the allocation hooks, which unwind synchronously).
//!
//! Rules, in order of preference:
//!
//! - an interrupted leaf (a signal sample) whose pc is in an epilogue is
//!   emulated forward to its `ret`, and one in a prologue is emulated from the
//!   function start (`emulateEpilogue`, `emulatePrologue`); Roc's CFI is only
//!   exact at call sites, so these cover the instructions it does not;
//! - otherwise the Mach-O compact unwind entry (`__TEXT,__unwind_info`) for
//!   the pc: FRAME (x29 record), FRAMELESS (fixed sp adjustment, return
//!   address in x30) or DWARF, which names an FDE in `__TEXT,__eh_frame`
//!   evaluated with `std.debug.Dwarf.Unwind` (Roc functions are all DWARF);
//! - outside the main image (libsystem), the prologue emulation from the
//!   symbol start for a leaf, else a frame-record step.
//!
//! Linux x86-64 uses ELF `.eh_frame` CFI directly, including the rules for
//! rsp-relative frames that omit rbp.

const std = @import("std");
const builtin = @import("builtin");
const capture = @import("capture.zig");
const Dwarf = std.debug.Dwarf;

const native_arch = builtin.cpu.arch;
const native_os = builtin.os.tag;

/// Registers needed for the supported CFA rules. Only arm64 uses lr.
pub const Regs = struct { pc: usize, sp: usize, fp: usize, lr: usize };
const dwarf_fp = if (native_arch == .x86_64) 6 else 29;
const dwarf_sp = if (native_arch == .x86_64) 7 else 31;

/// Stack memory the unwinder may read: `words` holds the bytes at `base`.
/// A read outside the window fails the unwind instead of faulting.
pub const Memory = struct {
    base: usize,
    words: []const usize,

    pub fn read(m: Memory, address: usize) ?usize {
        if (address < m.base or address & 7 != 0) return null;
        const index = (address - m.base) / 8;
        if (index >= m.words.len) return null;
        return m.words[index];
    }

    /// The live stack of the calling thread between `sp` and `top`.
    pub fn live(sp: usize, top: usize) Memory {
        if (top <= sp) return .{ .base = sp, .words = &.{} };
        const ptr: [*]const usize = @ptrFromInt(sp);
        return .{ .base = sp, .words = ptr[0 .. (top - sp) / 8] };
    }
};

/// Where a register of the caller is found, relative to the CFA.
pub const Loc = union(enum) { same, at: i32, unavailable };

/// How to find the caller's frame at one pc. On arm64 the CFA is the
/// caller's sp.
pub const Rule = struct {
    cfa_fp: bool,
    cfa_off: i32,
    ra: Loc,
    fp: Loc,

    pub const frame_record: Rule = .{ .cfa_fp = true, .cfa_off = 16, .ra = .{ .at = -8 }, .fp = .{ .at = -16 } };
};

pub const Source = enum { epilogue, prologue, compact_frame, compact_frameless, dwarf, frame_record_guess };

pub const Stats = struct {
    frames: u64 = 0,
    by_source: [@typeInfo(Source).@"enum".field_names.len]u64 = @splat(0),
    rule_misses: u64 = 0,
    read_failures: u64 = 0,
    bad_sp: u64 = 0,
    depth_limit: u64 = 0,
    zero_pc: u64 = 0,
    past_boundary: u64 = 0,
};

/// How the pc of a frame was obtained.
pub const FrameKind = enum {
    /// The exact pc of an interrupted thread: any instruction, including
    /// prologues and epilogues.
    interrupted,
    /// The exact pc of a frame that is executing normally (the unwinder's
    /// own caller): a point where the function's CFI is valid.
    exact,
    /// A return address: the call is at `pc - 1`.
    return_address,
};

pub const Result = struct {
    /// Return addresses written to `out`.
    len: usize,
    complete: bool,
    /// Frames walked but not kept: the stack was deeper than `out`, which
    /// then holds its innermost and outermost frames with this many left
    /// out between them.
    elided: usize = 0,
};

/// The most frames one unwind walks before it gives up: a sample of a
/// deeper stack costs too long in the signal handler (about 240 us at 32000
/// frames), and is counted as stopped short.
pub const max_walk = 8192;

/// Signal safety: once `init` has run, `unwind` allocates nothing, takes no
/// lock and reads stack memory only through its `Memory` window, so the
/// SIGPROF handler unwinds the live stack with it. Rules come from a table
/// `init` builds (every row of every FDE) and a fixed-size cache. The one
/// call outside the async-signal-safe list is `dladdr`, for the function
/// start of a pc outside the executable (libsystem); each such pc is looked
/// up once and cached. dyld's lock is recursive and the profiled thread does
/// not run dyld code inside a measured call, so the call cannot deadlock.
pub const Unwinder = struct {
    gpa: std.mem.Allocator,
    image: *const capture.Image,
    /// Bounds of the host function that calls into Roc: the walk stops at a
    /// return address inside it.
    boundary_fn: [2]usize,
    unwind_info: []const u8 = &.{},
    eh: ?Dwarf.Unwind = null,
    vm: Dwarf.Unwind.VirtualMachine = .{},
    /// Every row of every FDE in `__eh_frame` as a rule, by runtime start pc.
    rows: []const TableRow = &.{},
    /// Lookup pc -> rule, filled on first use; a power of two in length.
    cache: []CacheSlot = &.{},
    /// pc outside the executable -> start of its function (0: unknown).
    foreign: []ForeignSlot = &.{},
    stats: Stats = .{},

    pub const CachedRule = struct { rule: Rule, source: Source };
    /// `miss`: an FDE covers the pc but its row is not one the unwinder
    /// uses; `gap`: no FDE covers it (the row after an FDE's end).
    pub const TableRow = struct { start: usize, rule: Rule, kind: enum { rule, miss, gap } };
    const CacheSlot = struct { key: usize = 0, rule: Rule = Rule.frame_record, source: Source = .dwarf, found: bool = false };
    const ForeignSlot = struct { key: usize = 0, start: usize = 0 };
    const cache_slots = 1 << 15;
    const foreign_slots = 1 << 12;
    const probes = 8;

    pub fn init(gpa: std.mem.Allocator, image: *const capture.Image, boundary_fn: [2]usize) Unwinder {
        var self: Unwinder = .{ .gpa = gpa, .image = image, .boundary_fn = boundary_fn };
        const bytes: []const u8 = switch (native_os) {
            .macos => blk: {
                if (image.header == 0) return self;
                const header: *const anyopaque = @ptrFromInt(image.header);
                var size: c_ulong = 0;
                if (getsectiondata(header, "__TEXT", "__unwind_info", &size)) |ptr| self.unwind_info = ptr[0..size];
                const ptr = getsectiondata(header, "__TEXT", "__eh_frame", &size) orelse return self;
                break :blk ptr[0..size];
            },
            .linux => image.eh_frame,
            else => return self,
        };
        if (bytes.len != 0) {
            var eh: Dwarf.Unwind = .initSection(.eh_frame, @intFromPtr(bytes.ptr) - image.slide, bytes);
            if (eh.prepare(gpa, @sizeOf(usize), .little, true, native_os == .macos)) |_| {
                self.eh = eh;
            } else |_| eh.deinit(gpa);
        }
        self.rows = self.buildRows() catch &.{};
        self.cache = gpa.alloc(CacheSlot, cache_slots) catch &.{};
        @memset(self.cache, .{});
        self.foreign = gpa.alloc(ForeignSlot, foreign_slots) catch &.{};
        @memset(self.foreign, .{});
        return self;
    }

    pub fn deinit(self: *Unwinder) void {
        if (self.eh) |*eh| eh.deinit(self.gpa);
        self.vm.deinit(self.gpa);
        self.gpa.free(self.rows);
        self.gpa.free(self.cache);
        self.gpa.free(self.foreign);
    }

    /// Whether this unwinder can be used: tables were found and the lookup
    /// structures were allocated.
    pub fn hasTables(self: *const Unwinder) bool {
        return (self.unwind_info.len > 0 or self.rows.len > 0) and self.cache.len > 0 and self.foreign.len > 0;
    }

    /// Unwind from `start`, writing return addresses innermost first and
    /// stopping before the first return address inside the boundary
    /// function. `complete` means that address was reached. A stack deeper
    /// than `out` keeps its innermost `out.len / 2` frames and its outermost
    /// rest, so the root stays known; `elided` counts the frames between.
    pub fn unwind(self: *Unwinder, start: Regs, mem: Memory, first: FrameKind, out: []usize) Result {
        var regs = start;
        var kind = first;
        var n: usize = 0;
        while (true) {
            const next = self.step(regs, mem, kind) orelse return finish(out, n, false);
            if (next.pc == 0) {
                self.stats.zero_pc += 1;
                return finish(out, n, false);
            }
            if (next.pc - 1 >= self.boundary_fn[0] and next.pc - 1 < self.boundary_fn[1]) return finish(out, n, true);
            // The caller's frame lies above the callee's; only a frameless
            // leaf leaves sp unchanged.
            if (next.sp < regs.sp or (next.sp == regs.sp and kind != .interrupted)) {
                self.stats.bad_sp += 1;
                return finish(out, n, false);
            }
            if (next.sp > mem.base + mem.words.len * 8 + 16) {
                self.stats.past_boundary += 1;
                return finish(out, n, false);
            }
            if (n == max_walk or out.len < 2) {
                self.stats.depth_limit += 1;
                return finish(out, n, false);
            }
            if (n < out.len) {
                out[n] = next.pc;
            } else {
                const inner = out.len / 2;
                out[inner + (n - inner) % (out.len - inner)] = next.pc;
            }
            n += 1;
            self.stats.frames += 1;
            regs = next;
            kind = .return_address;
        }
    }

    fn finish(out: []usize, walked: usize, complete: bool) Result {
        if (walked <= out.len) return .{ .len = walked, .complete = complete };
        const inner = out.len / 2;
        std.mem.rotate(usize, out[inner..], (walked - inner) % (out.len - inner));
        return .{ .len = out.len, .complete = complete, .elided = walked - out.len };
    }

    fn step(self: *Unwinder, regs: Regs, mem: Memory, kind: FrameKind) ?Regs {
        if (native_arch == .aarch64 and kind == .interrupted) {
            const bounds = self.functionOf(regs.pc);
            if (emulateEpilogue(regs, mem, bounds)) |next| {
                self.count(.epilogue);
                return next;
            }
            if (bounds) |b| {
                if (emulatePrologue(b[0], regs.pc, .up_to_pc)) |p| {
                    self.count(.prologue);
                    return apply(p.rule, regs, mem, &self.stats);
                }
            }
        }
        const lookup = if (kind == .return_address) regs.pc - 1 else regs.pc;
        if (self.ruleAt(lookup)) |cached| {
            self.count(cached.source);
            return apply(cached.rule, regs, mem, &self.stats);
        }
        // arm64 only below: the emulators and the frame-record guess. On
        // x86-64 every frame needs CFI (ELF .eh_frame).
        if (native_arch != .aarch64) {
            self.stats.rule_misses += 1;
            return null;
        }
        // A leaf without a rule (shared-library code, or a function of the
        // executable built without unwind tables) is described by its
        // prologue when that builds no frame record.
        if (kind == .interrupted) if (self.functionOf(regs.pc)) |b| {
            if (emulatePrologue(b[0], regs.pc, .whole)) |p| if (!p.sets_fp) {
                self.count(.prologue);
                return apply(p.rule, regs, mem, &self.stats);
            };
        };
        // Shared libraries keep frame records, and so does code of the
        // executable that the tables do not describe at all.
        if (!self.image.contains(lookup) or !self.describes(lookup)) {
            self.count(.frame_record_guess);
            return apply(Rule.frame_record, regs, mem, &self.stats);
        }
        self.stats.rule_misses += 1;
        return null;
    }

    /// Whether the unwind tables have an entry for the function around `pc`
    /// at all; a miss inside a described function is a real failure.
    fn describes(self: *const Unwinder, pc: usize) bool {
        if (compactEncoding(self.unwind_info, pc - self.image.header) != null) return true;
        return self.rowIndex(pc) != null;
    }

    fn count(self: *Unwinder, source: Source) void {
        self.stats.by_source[@backingInt(source)] += 1;
    }

    /// The bounds of the function containing `pc`; outside the executable,
    /// from `dladdr` once per pc (see the note on signal safety above).
    pub fn functionOf(self: *Unwinder, pc: usize) ?[2]usize {
        // ELF frame descriptions give the bounds of unnamed functions too.
        if (native_os == .linux) return if (self.image.contains(pc)) self.fdeBounds(pc) else null;
        if (self.image.contains(pc) or self.foreign.len == 0) return self.image.functionOf(pc);
        if (pc == 0) return null;
        const mask = self.foreign.len - 1;
        var i = slotOf(pc, mask);
        var probe: usize = 0;
        while (probe < probes) : (probe += 1) {
            const slot = &self.foreign[i];
            if (slot.key == pc) return if (slot.start == 0) null else .{ slot.start, pc + 4096 };
            if (slot.key == 0) break;
            i = (i + 1) & mask;
        }
        const bounds = self.image.functionOf(pc);
        self.foreign[i] = .{ .key = pc, .start = if (bounds) |b| b[0] else 0 };
        return bounds;
    }

    inline fn slotOf(pc: usize, mask: usize) usize {
        const h = (@as(u64, pc) >> 2) *% 0x9E37_79B9_7F4A_7C15;
        return @as(usize, @truncate(h >> 32)) & mask;
    }

    /// How many functions with DWARF CFI save x30 without a frame record
    /// (CFA on sp at the middle of the function). A frame-pointer walk skips
    /// a caller at each such frame; zero means it is exact at call sites.
    pub fn functionsWithoutFrameRecords(self: *Unwinder) usize {
        if (native_arch != .aarch64) return 0;
        const eh = &(self.eh orelse return 0);
        const lookup = eh.lookup orelse return 0;
        const fdes = switch (lookup) {
            .sorted_fdes => |f| f,
            else => return 0,
        };
        var violations: usize = 0;
        for (fdes) |entry| {
            const cie, const fde = eh.getFde(entry.fde_offset, .little) catch continue;
            if (fde.pc_range < 8) continue;
            const middle = (fde.pc_begin + fde.pc_range / 2) & ~@as(u64, 3);
            self.vm.reset();
            const row = self.vm.runTo(self.gpa, middle, cie, &fde, @sizeOf(usize), .little) catch continue;
            const on_sp = switch (row.cfa) {
                .reg_off => |ro| ro.register == 31,
                else => false,
            };
            if (!on_sp) continue;
            for (self.vm.rowColumns(&row)) |col| {
                if (col.register == 30 and col.rule == .offset) {
                    violations += 1;
                    break;
                }
            }
        }
        return violations;
    }

    /// The rule at `pc` from the image's unwind tables, through the cache.
    pub fn ruleAt(self: *Unwinder, pc: usize) ?CachedRule {
        if (self.cache.len == 0) return self.computeRule(pc);
        const mask = self.cache.len - 1;
        var i = slotOf(pc, mask);
        const home = i;
        var free: ?usize = null;
        var probe: usize = 0;
        while (probe < probes) : (probe += 1) {
            const slot = &self.cache[i];
            if (slot.key == pc) return if (slot.found) .{ .rule = slot.rule, .source = slot.source } else null;
            if (slot.key == 0) {
                free = i;
                break;
            }
            i = (i + 1) & mask;
        }
        const computed = self.computeRule(pc);
        self.cache[free orelse home] = if (computed) |c| .{ .key = pc, .rule = c.rule, .source = c.source, .found = true } else .{ .key = pc };
        return computed;
    }

    fn computeRule(self: *const Unwinder, pc: usize) ?CachedRule {
        if (!self.image.contains(pc)) return null;
        if (native_os == .macos) if (compactEncoding(self.unwind_info, pc - self.image.header)) |encoding| {
            switch (encoding & mode_mask) {
                mode_frame => return .{ .rule = Rule.frame_record, .source = .compact_frame },
                mode_frameless => {
                    const size: i32 = @intCast(((encoding >> 12) & 0xfff) * 16);
                    return .{ .rule = .{ .cfa_fp = false, .cfa_off = size, .ra = .same, .fp = .same }, .source = .compact_frameless };
                },
                else => {},
            }
        };
        const index = self.rowIndex(pc) orelse return null;
        const row = self.rows[index];
        return if (row.kind == .rule) .{ .rule = row.rule, .source = .dwarf } else null;
    }

    /// The table row whose range holds `pc`, if an FDE covers it.
    fn rowIndex(self: *const Unwinder, pc: usize) ?usize {
        const rows = self.rows;
        if (rows.len == 0 or pc < rows[0].start) return null;
        var lo: usize = 0;
        var hi: usize = rows.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (rows[mid].start <= pc) lo = mid else hi = mid;
        }
        return if (rows[lo].kind != .gap) lo else null;
    }

    /// The range of the FDE that covers `pc`.
    pub fn fdeBounds(self: *const Unwinder, pc: usize) ?[2]usize {
        var i = self.rowIndex(pc) orelse return null;
        var lo = i;
        while (lo > 0 and self.rows[lo - 1].kind != .gap and self.rows[lo - 1].start < self.rows[lo].start) lo -= 1;
        while (i + 1 < self.rows.len and self.rows[i + 1].kind != .gap) i += 1;
        if (i + 1 >= self.rows.len) return null;
        return .{ self.rows[lo].start, self.rows[i + 1].start };
    }

    /// Evaluate every FDE once, recording the rule of each of its rows.
    /// Roc's CFI has a handful of rows per function.
    fn buildRows(self: *Unwinder) ![]const TableRow {
        const eh = &(self.eh orelse return &.{});
        const lookup = eh.lookup orelse return &.{};
        const fdes = switch (lookup) {
            .sorted_fdes => |f| f,
            else => return &.{},
        };
        var rows: std.ArrayList(TableRow) = .empty;
        errdefer rows.deinit(self.gpa);
        for (fdes) |entry| {
            const cie, const fde = eh.getFde(entry.fde_offset, .little) catch continue;
            if (fde.pc_range == 0) continue;
            const begin: usize = @intCast(fde.pc_begin + self.image.slide);
            const end: usize = begin + @as(usize, @intCast(fde.pc_range));
            var reader: std.Io.Reader = .fixed(fde.instructions);
            var offset: u64 = 0;
            var last: ?TableRow = null;
            while (true) {
                if (offset < fde.pc_range) {
                    const pc = begin + @as(usize, @intCast(offset));
                    const rule = self.dwarfRule(pc, entry.fde_offset);
                    // An FDE row the unwinder cannot use is a miss, not a gap.
                    const row: TableRow = .{ .start = pc, .rule = rule orelse Rule.frame_record, .kind = if (rule != null) .rule else .miss };
                    if (last == null or !sameRow(last.?, row)) {
                        try rows.append(self.gpa, row);
                        last = row;
                    }
                }
                const advanced = nextAdvance(&reader, cie.code_alignment_factor) orelse break;
                offset += advanced;
            }
            try rows.append(self.gpa, .{ .start = end, .rule = Rule.frame_record, .kind = .gap });
        }
        // At equal starts a gap row sorts first, so the row that begins the
        // next FDE wins the lookup.
        std.mem.sort(TableRow, rows.items, {}, struct {
            fn less(_: void, a: TableRow, b: TableRow) bool {
                if (a.start != b.start) return a.start < b.start;
                return a.kind == .gap and b.kind != .gap;
            }
        }.less);
        return rows.toOwnedSlice(self.gpa);
    }

    fn sameRow(a: TableRow, b: TableRow) bool {
        return a.kind == b.kind and std.meta.eql(a.rule, b.rule);
    }

    /// Skip CFA instructions up to and including the next location advance;
    /// its size in bytes, or null at the end of the program.
    fn nextAdvance(reader: *std.Io.Reader, code_alignment: u32) ?u64 {
        const Instruction = Dwarf.Unwind.VirtualMachine.Instruction;
        while (reader.seek < reader.buffer.len) {
            const insn = Instruction.read(reader, @sizeOf(usize), .little) catch return null;
            switch (insn) {
                .advance_loc => |delta| return @as(u64, delta) * code_alignment,
                // An absolute location: rare, and the evaluator rejects it.
                .set_loc => return null,
                .register => |r| switch (r.rule) {
                    .expr, .val_expr => |len| reader.discardAll(len) catch return null,
                    else => {},
                },
                .def_cfa_expr => |len| reader.discardAll(len) catch return null,
                else => {},
            }
        }
        return null;
    }

    fn dwarfRule(self: *Unwinder, pc: usize, fde_offset: usize) ?Rule {
        const eh = &(self.eh orelse return null);
        const cie, const fde = eh.getFde(fde_offset, .little) catch return null;
        const vaddr = pc - self.image.slide;
        if (vaddr < fde.pc_begin or vaddr >= fde.pc_begin + fde.pc_range) return null;
        self.vm.reset();
        const row = self.vm.runTo(self.gpa, vaddr, cie, &fde, @sizeOf(usize), .little) catch return null;
        const ra_register = cie.return_address_register;
        var rule: Rule = .{
            .cfa_fp = false,
            .cfa_off = 0,
            .ra = if (native_arch == .x86_64) .unavailable else .same,
            .fp = .same,
        };
        switch (row.cfa) {
            .reg_off => |ro| {
                rule.cfa_fp = switch (ro.register) {
                    dwarf_fp => true,
                    dwarf_sp => false,
                    else => return null,
                };
                rule.cfa_off = std.math.cast(i32, ro.offset) orelse return null;
            },
            else => return null,
        }
        for (self.vm.rowColumns(&row)) |col| {
            if (col.register != ra_register and col.register != dwarf_fp) continue;
            const loc: Loc = switch (col.rule) {
                .default, .same_value => if (native_arch == .x86_64 and col.register == ra_register) .unavailable else .same,
                .offset => |off| .{ .at = std.math.cast(i32, off) orelse return null },
                .undefined => .unavailable,
                else => return null,
            };
            if (col.register == ra_register) rule.ra = loc;
            if (col.register == dwarf_fp) rule.fp = loc;
        }
        return if (rule.ra == .unavailable) null else rule;
    }
};

fn apply(rule: Rule, regs: Regs, mem: Memory, stats: *Stats) ?Regs {
    if (rule.cfa_fp and regs.fp == 0) return null;
    const base = if (rule.cfa_fp) regs.fp else regs.sp;
    const cfa = offsetBy(base, rule.cfa_off);
    const ra = switch (rule.ra) {
        .same => regs.lr,
        .unavailable => return null,
        .at => |off| mem.read(offsetBy(cfa, off)) orelse {
            stats.read_failures += 1;
            return null;
        },
    };
    const fp = switch (rule.fp) {
        .same => regs.fp,
        .unavailable => 0,
        .at => |off| mem.read(offsetBy(cfa, off)) orelse {
            stats.read_failures += 1;
            return null;
        },
    };
    const pc = stripPointerAuth(ra);
    return .{ .pc = pc, .sp = cfa, .fp = fp, .lr = pc };
}

inline fn offsetBy(base: usize, off: i64) usize {
    return if (off >= 0) base +% @as(usize, @intCast(off)) else base -% @as(usize, @intCast(-off));
}

inline fn stripPointerAuth(address: usize) usize {
    return if (native_arch == .aarch64) address & 0x0000_FFFF_FFFF_FFFF else address;
}

// ---------------------------------------------------------------------------
// Mach-O compact unwind.

extern "c" fn getsectiondata(mhp: *const anyopaque, segname: [*:0]const u8, sectname: [*:0]const u8, size: *c_ulong) ?[*]u8;

const mode_mask: u32 = 0x0F00_0000;
const mode_frameless: u32 = 0x0200_0000;
const mode_dwarf: u32 = 0x0300_0000;
const mode_frame: u32 = 0x0400_0000;

fn readU32(bytes: []const u8, offset: usize) ?u32 {
    if (offset + 4 > bytes.len) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readU16(bytes: []const u8, offset: usize) ?u16 {
    if (offset + 2 > bytes.len) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

/// The compact unwind encoding of the function containing `offset` (bytes
/// from the start of `__TEXT`); null when none or 0. The layout is
/// `<mach-o/compact_unwind_encoding.h>`: a first-level index of pages, each
/// regular (offset, encoding pairs) or compressed (24-bit offset + 8-bit
/// encoding index into the common or page-local encodings).
pub fn compactEncoding(info: []const u8, offset: usize) ?u32 {
    if (info.len < 28) return null;
    const common_offset = readU32(info, 4) orelse return null;
    const common_count = readU32(info, 8) orelse return null;
    const index_offset = readU32(info, 20) orelse return null;
    const index_count = readU32(info, 24) orelse return null;
    if (index_count == 0) return null;
    // First level: entries of 12 bytes (function offset, page offset, lsda).
    var lo: usize = 0;
    var hi: usize = index_count;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        const f = readU32(info, index_offset + mid * 12) orelse return null;
        if (offset < f) hi = mid else lo = mid;
    }
    const first_fn = readU32(info, index_offset + lo * 12) orelse return null;
    if (offset < first_fn) return null;
    const page = readU32(info, index_offset + lo * 12 + 4) orelse return null;
    if (page == 0) return null;
    const kind = readU32(info, page) orelse return null;
    const encoding: u32 = switch (kind) {
        2 => regular: {
            const entries = readU16(info, page + 4) orelse return null;
            const count = readU16(info, page + 6) orelse return null;
            if (count == 0) return null;
            var a: usize = 0;
            var b: usize = count;
            while (b - a > 1) {
                const mid = a + (b - a) / 2;
                const f = readU32(info, page + entries + mid * 8) orelse return null;
                if (offset < f) b = mid else a = mid;
            }
            break :regular readU32(info, page + entries + a * 8 + 4) orelse return null;
        },
        3 => compressed: {
            const entries = readU16(info, page + 4) orelse return null;
            const count = readU16(info, page + 6) orelse return null;
            const local_offset = readU16(info, page + 8) orelse return null;
            const local_count = readU16(info, page + 10) orelse return null;
            if (count == 0) return null;
            var a: usize = 0;
            var b: usize = count;
            while (b - a > 1) {
                const mid = a + (b - a) / 2;
                const e = readU32(info, page + entries + mid * 4) orelse return null;
                if (offset < first_fn + (e & 0x00FF_FFFF)) b = mid else a = mid;
            }
            const e = readU32(info, page + entries + a * 4) orelse return null;
            const index = e >> 24;
            if (index < common_count) break :compressed readU32(info, common_offset + index * 4) orelse return null;
            const local = index - common_count;
            if (local >= local_count) return null;
            break :compressed readU32(info, page + local_offset + local * 4) orelse return null;
        },
        else => return null,
    };
    return if (encoding == 0) null else encoding;
}

// ---------------------------------------------------------------------------
// arm64 prologue and epilogue emulation.

inline fn instructionAt(address: usize) u32 {
    return @as(*align(1) const u32, @ptrFromInt(address)).*;
}

inline fn imm7(insn: u32, scale: i64) i64 {
    return @as(i64, @as(i7, @bitCast(@as(u7, @truncate(insn >> 15))))) * scale;
}

inline fn imm9(insn: u32) i64 {
    return @as(i9, @bitCast(@as(u9, @truncate(insn >> 12))));
}

inline fn addImm(insn: u32) i64 {
    const imm12: i64 = (insn >> 10) & 0xfff;
    return if (insn & (1 << 22) != 0) imm12 << 12 else imm12;
}

fn isHint(insn: u32) bool {
    // nop, pac*/aut* sp forms, bti, and the rest of the hint space
    return insn & 0xFFFF_F01F == 0xD503_201F;
}

/// Whether the function starting at `start` sets x29 before `pc` (within
/// its first 32 instructions).
pub fn setsFramePointer(start: usize, pc: usize) bool {
    var address = start;
    var k: usize = 0;
    while (address < pc and k < 32) : ({
        address += 4;
        k += 1;
    }) {
        if (instructionAt(address) & 0xFFC0_03FF == 0x9100_03FD) return true;
    }
    return false;
}

pub const Prologue = struct { rule: Rule, sets_fp: bool };

pub const PrologueScope = enum {
    /// The rule at `pc`, which must still be inside the prologue.
    up_to_pc,
    /// The rule after the whole prologue (for a pc in the body of a
    /// function without unwind tables).
    whole,
};

/// Emulate the function's prologue from `start`: register saves relative
/// to sp, sp decrements and frame-pointer setup. With `.up_to_pc` the
/// result is the rule at `pc` and null when a body instruction comes before
/// `pc` (the unwind tables are exact from there).
pub fn emulatePrologue(start: usize, pc: usize, scope: PrologueScope) ?Prologue {
    if (native_arch != .aarch64) return null;
    var sp_off: i64 = 0; // sp relative to the CFA (sp at entry)
    var ra: Loc = .same;
    var fp: Loc = .same;
    var sets_fp = false;
    var address = start;
    var k: usize = 0;
    while (scope == .whole or address < pc) : ({
        address += 4;
        k += 1;
    }) {
        if (k == 48) return null;
        const insn = instructionAt(address);
        const rt: u32 = insn & 31;
        const rn: u32 = (insn >> 5) & 31;
        const rt2: u32 = (insn >> 10) & 31;
        const op = insn & 0xFFC0_0000;
        if (isHint(insn)) continue;
        if (rn == 31 and (op == 0xA980_0000 or op == 0xA900_0000)) {
            // stp Xt, Xt2, [sp, #imm]{!}
            const base = sp_off + imm7(insn, 8);
            if (op == 0xA980_0000) sp_off = base;
            if (rt == 30) ra = .{ .at = @intCast(base) };
            if (rt2 == 30) ra = .{ .at = @intCast(base + 8) };
            if (rt == 29) fp = .{ .at = @intCast(base) };
            if (rt2 == 29) fp = .{ .at = @intCast(base + 8) };
        } else if (rn == 31 and (op == 0x6D80_0000 or op == 0x6D00_0000)) {
            // stp Dt, Dt2, [sp, #imm]{!}
            if (op == 0x6D80_0000) sp_off += imm7(insn, 8);
        } else if (rn == 31 and insn & 0xFFE0_0C00 == 0xF800_0C00) {
            // str Xt, [sp, #imm]!
            sp_off += imm9(insn);
            if (rt == 30) ra = .{ .at = @intCast(sp_off) };
            if (rt == 29) fp = .{ .at = @intCast(sp_off) };
        } else if (rn == 31 and insn & 0xFFC0_0000 == 0xF900_0000) {
            // str Xt, [sp, #uimm]
            const at = sp_off + @as(i64, (insn >> 10) & 0xfff) * 8;
            if (rt == 30) ra = .{ .at = @intCast(at) };
            if (rt == 29) fp = .{ .at = @intCast(at) };
        } else if (insn & 0xFF80_03FF == 0xD100_03FF) {
            // sub sp, sp, #imm
            sp_off -= addImm(insn);
        } else if (insn & 0xFFC0_03FF == 0x9100_03FD) {
            // add x29, sp, #imm: x29 is now this frame's; the sp rule stays exact
            sets_fp = true;
        } else if (scope == .whole) break else return null;
    }
    return .{ .rule = .{ .cfa_fp = false, .cfa_off = @intCast(-sp_off), .ra = ra, .fp = fp }, .sets_fp = sets_fp };
}

/// Emulate straight-line code from `regs.pc` to the function's return (or
/// tail call), tracking sp, x29 and x30 exactly. Null when anything other
/// than the recognised instructions comes first, or a read leaves `mem`.
pub fn emulateEpilogue(regs: Regs, mem: Memory, bounds: ?[2]usize) ?Regs {
    if (native_arch != .aarch64) return null;
    var sp = regs.sp;
    var fp = regs.fp;
    var lr = regs.lr;
    var address = regs.pc;
    var k: usize = 0;
    while (k < 24) : ({
        address += 4;
        k += 1;
    }) {
        const insn = instructionAt(address);
        const rt: u32 = insn & 31;
        const rn: u32 = (insn >> 5) & 31;
        const rt2: u32 = (insn >> 10) & 31;
        const op = insn & 0xFFC0_0000;
        if (insn & 0xFFFF_FC1F == 0xD65F_0000) {
            // ret Xn
            if (rn != 30) return null;
            return .{ .pc = stripPointerAuth(lr), .sp = sp, .fp = fp, .lr = lr };
        }
        if (insn & 0xFC00_0000 == 0x1400_0000) {
            // b: follow a jump inside the function; one leaving it is a
            // tail call, which returns to x30
            const fn_bounds = bounds orelse return null;
            const delta = @as(i64, @as(i26, @bitCast(@as(u26, @truncate(insn))))) * 4;
            const target = offsetBy(address, delta);
            if (target >= fn_bounds[0] and target < fn_bounds[1]) {
                address = target -% 4;
                continue;
            }
            return .{ .pc = stripPointerAuth(lr), .sp = sp, .fp = fp, .lr = lr };
        }
        if (isHint(insn) or insn == 0xD65F_0BFF or insn == 0xD65F_0FFF) {
            // retaa/retab end the function too
            if (insn == 0xD65F_0BFF or insn == 0xD65F_0FFF) return .{ .pc = stripPointerAuth(lr), .sp = sp, .fp = fp, .lr = lr };
            continue;
        }
        if (rn == 31 and (op == 0xA940_0000 or op == 0xA8C0_0000 or op == 0xA9C0_0000)) {
            // ldp Xt, Xt2, [sp, #imm] / [sp], #imm / [sp, #imm]!
            const off = imm7(insn, 8);
            const at = if (op == 0xA8C0_0000) sp else offsetBy(sp, off);
            if (rt == 29 or rt2 == 29 or rt == 30 or rt2 == 30) {
                const v1 = mem.read(at) orelse return null;
                const v2 = mem.read(at + 8) orelse return null;
                if (rt == 29) fp = v1;
                if (rt == 30) lr = v1;
                if (rt2 == 29) fp = v2;
                if (rt2 == 30) lr = v2;
            }
            if (op != 0xA940_0000) sp = offsetBy(sp, off);
            continue;
        }
        if (rn == 31 and (op == 0x6D40_0000 or op == 0x6CC0_0000 or op == 0x6DC0_0000)) {
            // ldp Dt, Dt2 relative to sp
            if (op != 0x6D40_0000) sp = offsetBy(sp, imm7(insn, 8));
            continue;
        }
        if (rn == 31 and insn & 0xFFC0_0000 == 0xF940_0000) {
            // ldr Xt, [sp, #uimm]
            const at = sp + @as(usize, (insn >> 10) & 0xfff) * 8;
            if (rt == 29) fp = mem.read(at) orelse return null;
            if (rt == 30) lr = mem.read(at) orelse return null;
            continue;
        }
        if (rn == 31 and insn & 0xFFE0_0C00 == 0xF840_0400) {
            // ldr Xt, [sp], #imm
            if (rt == 29) fp = mem.read(sp) orelse return null;
            if (rt == 30) lr = mem.read(sp) orelse return null;
            sp = offsetBy(sp, imm9(insn));
            continue;
        }
        if (insn & 0xFF80_03FF == 0x9100_03FF) {
            // add sp, sp, #imm
            sp +%= @intCast(addImm(insn));
            continue;
        }
        if (insn & 0xFF80_03FF == 0x9100_03BF) {
            // add sp, x29, #imm (mov sp, x29)
            sp = fp +% @as(usize, @intCast(addImm(insn)));
            continue;
        }
        if (insn & 0xFF80_03FF == 0xD100_03BF) {
            // sub sp, x29, #imm
            sp = fp -% @as(usize, @intCast(addImm(insn)));
            continue;
        }
        if (neutral(insn)) continue;
        return null;
    }
    return null;
}

/// Instructions that write neither sp, x29 nor x30 and do not branch,
/// common next to an epilogue.
fn neutral(insn: u32) bool {
    const rd = insn & 31;
    const rn = (insn >> 5) & 31;
    const writes_reserved = rd == 29 or rd == 30;
    // mov Xd, Xm (orr Xd, xzr, Xm) and other logical/add/sub shifted-register:
    // Rd 31 is the zero register here.
    if (insn & 0x1F00_0000 == 0x0A00_0000 or insn & 0x1F20_0000 == 0x0B00_0000) return !writes_reserved;
    // movz/movn/movk
    if (insn & 0x1F80_0000 == 0x1280_0000) return !writes_reserved;
    // add/sub immediate: Rd 31 is sp
    if (insn & 0x1F00_0000 == 0x1100_0000) return !writes_reserved and rd != 31;
    // ldr/str with an unsigned offset (no writeback): only a GPR load into
    // x29/x30 matters
    if (insn & 0x3B00_0000 == 0x3900_0000) {
        const simd = (insn >> 26) & 1 == 1;
        const is_store = (insn >> 22) & 3 == 0;
        return simd or is_store or !writes_reserved;
    }
    // ldp/stp with a signed offset (no writeback); sp-based loads of x29/x30
    // were handled by the caller
    if (insn & 0x3B80_0000 == 0x2900_0000) {
        const rt2 = (insn >> 10) & 31;
        const is_load = insn & 0x0040_0000 != 0;
        const simd = (insn >> 26) & 1 == 1;
        _ = rn;
        return simd or !is_load or !(writes_reserved or rt2 == 29 or rt2 == 30);
    }
    // csel/csinc family
    if (insn & 0x1FE0_0000 == 0x1A80_0000) return !writes_reserved;
    return false;
}

const test_stp_fp_lr_pre16: u32 = 0xA9BF_7BFD; // stp x29, x30, [sp, #-16]!
const test_sub_sp_32: u32 = 0xD100_83FF; // sub sp, sp, #0x20
const test_add_sp_32: u32 = 0x9100_83FF; // add sp, sp, #0x20
const test_mov_x0_x1: u32 = 0xAA01_03E0; // mov x0, x1
const test_ldp_fp_lr_post16: u32 = 0xA8C1_7BFD; // ldp x29, x30, [sp], #16
const test_ret: u32 = 0xD65F_03C0;
const test_bl: u32 = 0x9400_0000;

test "prologue emulation tracks sp and the x29/x30 slots up to the body" {
    if (native_arch != .aarch64) return error.SkipZigTest;
    const code = [_]u32{ test_stp_fp_lr_pre16, test_sub_sp_32, test_mov_x0_x1, test_ret };
    const start = @intFromPtr(&code);
    const at_entry = emulatePrologue(start, start, .up_to_pc).?;
    try std.testing.expectEqual(@as(i32, 0), at_entry.rule.cfa_off);
    try std.testing.expect(at_entry.rule.ra == .same);
    const in_body_start = emulatePrologue(start, start + 8, .up_to_pc).?;
    try std.testing.expectEqual(@as(i32, 48), in_body_start.rule.cfa_off);
    try std.testing.expectEqual(Loc{ .at = -8 }, in_body_start.rule.ra);
    try std.testing.expectEqual(Loc{ .at = -16 }, in_body_start.rule.fp);
    try std.testing.expectEqual(@as(?Prologue, null), emulatePrologue(start, start + 12, .up_to_pc));
    try std.testing.expectEqual(@as(i32, 48), emulatePrologue(start, start + 12, .whole).?.rule.cfa_off);
}

test "epilogue emulation runs straight-line code to ret" {
    if (native_arch != .aarch64) return error.SkipZigTest;
    const code = [_]u32{ test_add_sp_32, test_ldp_fp_lr_post16, test_ret };
    var stack = [_]usize{ 0, 0, 0, 0, 0xF00D0, 0x1234560, 0 };
    const base = @intFromPtr(&stack);
    const mem: Memory = .{ .base = base, .words = &stack };
    const next = emulateEpilogue(.{ .pc = @intFromPtr(&code), .sp = base, .fp = 1, .lr = 2 }, mem, null).?;
    try std.testing.expectEqual(@as(usize, 0x1234560), next.pc);
    try std.testing.expectEqual(@as(usize, 0xF00D0), next.fp);
    try std.testing.expectEqual(base + 48, next.sp);
    const call = [_]u32{ test_bl, test_ret };
    try std.testing.expectEqual(@as(?Regs, null), emulateEpilogue(.{ .pc = @intFromPtr(&call), .sp = base, .fp = 1, .lr = 2 }, mem, null));
}

test "compact encoding lookup handles an empty section" {
    try std.testing.expectEqual(@as(?u32, null), compactEncoding(&.{}, 0));
}

test "a deep stack keeps its innermost and outermost frames" {
    var out: [8]usize = undefined;
    // Walk 20 frames numbered 1..20 into 8 slots the way `unwind` does.
    for (0..20) |n| {
        if (n < out.len) out[n] = n + 1 else out[4 + (n - 4) % 4] = n + 1;
    }
    const r = Unwinder.finish(&out, 20, true);
    try std.testing.expectEqual(@as(usize, 8), r.len);
    try std.testing.expectEqual(@as(usize, 12), r.elided);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3, 4, 17, 18, 19, 20 }, &out);
    var short: [8]usize = undefined;
    try std.testing.expectEqual(Result{ .len = 3, .complete = false }, Unwinder.finish(&short, 3, false));
}

var test_unwinder: *Unwinder = undefined;
var test_out: []usize = &.{};

noinline fn testBoundary(depth: usize) Result {
    capture.boundary_fp = @frameAddress();
    const r = testRecurse(depth);
    std.mem.doNotOptimizeAway(&r);
    return r;
}

noinline fn testRecurse(depth: usize) Result {
    if (depth == 0) return testLeaf();
    const r = testRecurse(depth - 1);
    std.mem.doNotOptimizeAway(&r);
    return r;
}

noinline fn testLeaf() Result {
    if (native_arch != .aarch64) return .{ .len = 0, .complete = false };
    const sp = asm volatile ("mov %[r], sp"
        : [r] "=r" (-> usize),
    );
    const pc = asm volatile ("adr %[r], ."
        : [r] "=r" (-> usize),
    );
    return test_unwinder.unwind(.{ .pc = pc, .sp = sp, .fp = @frameAddress(), .lr = 0 }, .live(sp, capture.boundary_fp + 16), .exact, test_out);
}

test "the unwinder walks the live stack to the boundary" {
    if (native_arch != .aarch64 or native_os != .macos) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var image = try capture.loadImage(gpa);
    defer gpa.free(image.function_starts);
    var u = Unwinder.init(gpa, &image, .{ 0, 0 });
    defer u.deinit();
    if (!u.hasTables()) return error.SkipZigTest;
    // A test binary may lack function starts: bound testBoundary by its FDE.
    u.boundary_fn = u.fdeBounds(@intFromPtr(&testBoundary)) orelse return error.SkipZigTest;
    test_unwinder = &u;
    const saved = capture.boundary_fp;
    defer capture.boundary_fp = saved;
    var out: [16]usize = undefined;
    test_out = &out;
    // One return address per recursion, testLeaf's included.
    const shallow = testBoundary(3);
    try std.testing.expect(shallow.complete);
    try std.testing.expectEqual(@as(usize, 4), shallow.len);
    const deep = testBoundary(40);
    try std.testing.expect(deep.complete);
    try std.testing.expectEqual(@as(usize, 16), deep.len);
    try std.testing.expectEqual(@as(usize, 41 - 16), deep.elided);
    // The outermost kept frame returns into the outermost recursion.
    try std.testing.expectEqual(image.functionOf(@intFromPtr(&testRecurse)).?[0], image.functionOf(out[15] - 1).?[0]);
}

test "Linux ELF CFI recovers callers from the stack without a frame pointer" {
    if (native_os != .linux or native_arch != .x86_64) return error.SkipZigTest;
    const image = try capture.loadImage(std.testing.allocator);
    var unwinder = Unwinder.init(std.testing.allocator, &image, .{ 0, 0 });
    defer unwinder.deinit();

    const leaf = @intFromPtr(&elfTestLeaf);
    const caller = @intFromPtr(&elfTestCaller);
    unwinder.boundary_fn = unwinder.functionOf(@intFromPtr(&elfTestBoundary)) orelse return error.MissingBoundaryCfi;
    const stack = [_]usize{ caller + 1, unwinder.boundary_fn[0] + 1 };
    const sp = @intFromPtr(&stack);
    var returns: [4]usize = undefined;
    const result = unwinder.unwind(.{ .pc = leaf, .sp = sp, .fp = 0, .lr = 0 }, .{ .base = sp, .words = &stack }, .interrupted, &returns);
    try std.testing.expect(result.complete);
    try std.testing.expectEqualSlices(usize, stack[0..1], returns[0..result.len]);
}

noinline fn elfTestLeaf() void {
    std.mem.doNotOptimizeAway(@as(u8, 1));
}

noinline fn elfTestCaller() void {
    std.mem.doNotOptimizeAway(@as(u8, 2));
}

noinline fn elfTestBoundary() void {
    std.mem.doNotOptimizeAway(@as(u8, 3));
}
