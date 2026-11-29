//! Stack capture primitives for the profiler: the host boundary, the
//! frame-pointer walk, the main image's function starts, the frameless-leaf
//! heuristic, and the sanitizer-coverage sections Roc's `--fuzz` build emits.
//!
//! The walk is async-signal-safe: it only reads stack memory between the
//! interrupted stack pointer and the host boundary frame, which is mapped
//! stack of the same thread. Everything else here runs outside a signal.

const std = @import("std");
const builtin = @import("builtin");

const native_os = builtin.os.tag;
const native_arch = builtin.cpu.arch;

/// The frame address of the host function that calls into Roc. Every Roc
/// frame record lies below it; the record whose saved frame pointer equals it
/// belongs to Roc's entry point, so the walk stops there.
pub var boundary_fp: usize = 0;

pub const max_depth = 256;

pub const Walk = struct {
    len: usize,
    /// The chain reached the boundary rather than a broken or foreign record.
    complete: bool,
};

/// Collect the return address of every frame record from `fp_start` up to,
/// but not including, the boundary function. Innermost first.
pub fn walk(fp_start: usize, sp_floor: usize, boundary: usize, out: []usize) Walk {
    var fp = fp_start;
    var n: usize = 0;
    while (true) {
        if (fp == boundary) return .{ .len = n, .complete = true };
        if (fp < sp_floor or fp > boundary or fp & 7 != 0) return .{ .len = n, .complete = false };
        if (n == out.len) return .{ .len = n, .complete = false };
        const record: *const [2]usize = @ptrFromInt(fp);
        const next = record[0];
        const ret = record[1];
        if (next == boundary) return .{ .len = n, .complete = true };
        if (next <= fp) return .{ .len = n, .complete = false };
        out[n] = stripPointerAuth(ret);
        n += 1;
        fp = next;
    }
}

inline fn stripPointerAuth(address: usize) usize {
    // arm64 (not arm64e) processes do not sign return addresses; keep the
    // hook so arm64e or PAC-enabled Linux can clear the high bits later.
    return address;
}

// ---------------------------------------------------------------------------
// Main image: slide, text range and function starts.

extern "c" fn _dyld_get_image_header(image_index: u32) ?*const anyopaque;
extern "c" fn _dyld_get_image_vmaddr_slide(image_index: u32) isize;
extern "c" fn getsectiondata(mhp: *const anyopaque, segname: [*:0]const u8, sectname: [*:0]const u8, size: *c_ulong) ?[*]u8;

const DlInfo = extern struct {
    fname: ?[*:0]const u8,
    fbase: ?*anyopaque,
    sname: ?[*:0]const u8,
    saddr: ?*anyopaque,
};
extern "c" fn dladdr(address: *const anyopaque, info: *DlInfo) c_int;

pub const Image = struct {
    /// Runtime address of the Mach-O header.
    header: usize = 0,
    slide: usize = 0,
    text_start: usize = 0,
    text_end: usize = 0,
    /// Runtime bytes of the ELF executable's mapped unwind section.
    eh_frame: []const u8 = &.{},
    /// Runtime addresses of every function the static linker recorded,
    /// sorted, with `text_end` appended as the final bound. Roc functions
    /// have no symbols but do appear here.
    function_starts: []const usize = &.{},

    pub fn contains(self: *const Image, pc: usize) bool {
        return pc >= self.text_start and pc < self.text_end;
    }

    /// The bounds of the function containing `pc`, from the function starts
    /// for the main image or the nearest symbol for a shared library.
    pub fn functionOf(self: *const Image, pc: usize) ?[2]usize {
        if (self.contains(pc) and self.function_starts.len >= 2) {
            const starts = self.function_starts;
            var lo: usize = 0;
            var hi: usize = starts.len - 1;
            if (pc < starts[0]) return null;
            while (hi - lo > 1) {
                const mid = lo + (hi - lo) / 2;
                if (starts[mid] <= pc) lo = mid else hi = mid;
            }
            return .{ starts[lo], starts[hi] };
        }
        if (pc == 0) return null;
        var info: DlInfo = undefined;
        if (dladdr(@ptrFromInt(pc), &info) == 0) return null;
        const start = @intFromPtr(info.saddr orelse return null);
        if (start > pc) return null;
        return .{ start, pc + 4096 };
    }
};

/// The exported symbol containing `pc`, if any (not async-signal-safe).
pub fn symbolName(pc: usize) ?[]const u8 {
    if (native_os != .macos and native_os != .linux) return null;
    var info: DlInfo = undefined;
    if (pc == 0 or dladdr(@ptrFromInt(pc), &info) == 0) return null;
    return std.mem.span(info.sname orelse return null);
}

const LoadCommand = extern struct { cmd: u32, cmdsize: u32 };
const Segment64 = extern struct {
    cmd: u32,
    cmdsize: u32,
    segname: [16]u8,
    vmaddr: u64,
    vmsize: u64,
    fileoff: u64,
    filesize: u64,
    maxprot: i32,
    initprot: i32,
    nsects: u32,
    flags: u32,
};
const Section64 = extern struct {
    sectname: [16]u8,
    segname: [16]u8,
    addr: u64,
    size: u64,
    offset: u32,
    @"align": u32,
    reloff: u32,
    nreloc: u32,
    flags: u32,
    reserved1: u32,
    reserved2: u32,
    reserved3: u32,
};
const LinkeditData = extern struct { cmd: u32, cmdsize: u32, dataoff: u32, datasize: u32 };
const lc_segment_64 = 0x19;
const lc_function_starts = 0x26;

fn nameIs(field: [16]u8, name: []const u8) bool {
    const len = std.mem.indexOfScalar(u8, &field, 0) orelse field.len;
    return std.mem.eql(u8, field[0..len], name);
}

/// Describe the running executable. ELF section names come from the file;
/// the unwind table itself is already mapped.
pub fn loadImage(gpa: std.mem.Allocator) !Image {
    if (native_os == .linux) return loadElfImage();
    if (native_os != .macos) return .{};
    const header_ptr = _dyld_get_image_header(0) orelse return error.NoMainImage;
    const slide: usize = @bitCast(_dyld_get_image_vmaddr_slide(0));
    const header_addr = @intFromPtr(header_ptr);
    const ncmds = @as(*const u32, @ptrFromInt(header_addr + 16)).*;
    var offset: usize = header_addr + 32;
    var text_vmaddr: u64 = 0;
    var linkedit: ?Segment64 = null;
    var starts_cmd: ?LinkeditData = null;
    var text_start: usize = 0;
    var text_end: usize = 0;
    for (0..ncmds) |_| {
        const command: *align(1) const LoadCommand = @ptrFromInt(offset);
        if (command.cmd == lc_segment_64) {
            const segment: *align(1) const Segment64 = @ptrFromInt(offset);
            if (nameIs(segment.segname, "__TEXT")) {
                text_vmaddr = segment.vmaddr;
                const sections: [*]align(1) const Section64 = @ptrFromInt(offset + @sizeOf(Segment64));
                for (sections[0..segment.nsects]) |section| {
                    if (nameIs(section.sectname, "__text")) {
                        text_start = @intCast(section.addr + slide);
                        text_end = @intCast(section.addr + section.size + slide);
                    }
                }
            } else if (nameIs(segment.segname, "__LINKEDIT")) linkedit = segment.*;
        } else if (command.cmd == lc_function_starts) {
            starts_cmd = @as(*align(1) const LinkeditData, @ptrFromInt(offset)).*;
        }
        offset += command.cmdsize;
    }
    var starts: std.ArrayList(usize) = .empty;
    if (starts_cmd != null and linkedit != null) {
        const data_addr: usize = @intCast(linkedit.?.vmaddr + slide + starts_cmd.?.dataoff - linkedit.?.fileoff);
        const bytes: [*]const u8 = @ptrFromInt(data_addr);
        var address: usize = @intCast(text_vmaddr + slide);
        var index: usize = 0;
        while (index < starts_cmd.?.datasize) {
            var value: usize = 0;
            var shift: u6 = 0;
            while (true) {
                const byte = bytes[index];
                index += 1;
                value |= @as(usize, byte & 0x7f) << shift;
                if (byte < 0x80) break;
                shift +%= 7;
            }
            if (value == 0) break;
            address += value;
            try starts.append(gpa, address);
        }
    }
    try starts.append(gpa, text_end);
    return .{ .header = header_addr, .slide = slide, .text_start = text_start, .text_end = text_end, .function_starts = try starts.toOwnedSlice(gpa) };
}

fn loadElfImage() !Image {
    const Section = struct {
        addr: usize = 0,
        size: usize = 0,
        image: Image = .{},

        fn inspect(info: *std.c.dl_phdr_info, _: usize, data: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.image.slide = info.addr;
            for (info.phdr[0..info.phnum]) |ph| {
                if (ph.type != .LOAD) continue;
                if (ph.flags.X) {
                    const start = info.addr + ph.vaddr;
                    self.image.text_start = if (self.image.text_end == 0) start else @min(self.image.text_start, start);
                    self.image.text_end = @max(self.image.text_end, start + ph.memsz);
                }
                if (self.size != 0 and ph.flags.R and self.addr >= ph.vaddr and
                    self.addr - ph.vaddr <= ph.filesz and self.size <= ph.filesz - (self.addr - ph.vaddr))
                {
                    const ptr: [*]const u8 = @ptrFromInt(info.addr + self.addr);
                    self.image.eh_frame = ptr[0..self.size];
                }
            }
            return 1; // The executable is the first entry, including for static PIE.
        }
    };

    const fd = std.c.open("/proc/self/exe", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return error.CannotOpenExecutable;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end <= 0) return error.CannotReadExecutable;
    const len: usize = @intCast(end);
    const mapping = std.c.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (mapping == std.c.MAP_FAILED) return error.CannotMapExecutable;
    defer _ = std.c.munmap(@ptrCast(@alignCast(mapping)), len);
    const bytes = @as([*]const u8, @ptrCast(mapping))[0..len];
    var reader: std.Io.Reader = .fixed(bytes);
    const elf = try std.elf.Header.read(&reader);
    var sections = elf.iterateSectionHeadersBuffer(bytes);
    if (elf.shstrndx >= elf.shnum) return error.InvalidSectionNames;
    sections.index = elf.shstrndx;
    const names_header = (try sections.next()).?;
    if (names_header.sh_offset > len or names_header.sh_size > len - names_header.sh_offset) return error.InvalidSectionNames;
    const names = bytes[names_header.sh_offset..][0..names_header.sh_size];
    sections.index = 0;
    var section: Section = .{};
    while (try sections.next()) |sh| {
        if (sh.sh_name >= names.len or !std.mem.eql(u8, std.mem.sliceTo(names[sh.sh_name..], 0), ".eh_frame")) continue;
        section.addr = sh.sh_addr;
        section.size = sh.sh_size;
        break;
    }
    _ = std.c.dl_iterate_phdr(Section.inspect, &section);
    return section.image;
}

// ---------------------------------------------------------------------------
// Frameless leaves.

inline fn instructionAt(address: usize) u32 {
    return @as(*align(1) const u32, @ptrFromInt(address)).*;
}

fn isSetFramePointer(insn: u32) bool {
    // add x29, sp, #imm (mov x29, sp is #0)
    return insn & 0xFFC003FF == 0x910003FD;
}

fn isRestoreFrameRecord(insn: u32) bool {
    // ldp x29, x30, [sp...] in signed-offset, post- or pre-index form
    const op = insn & 0xFFC00000;
    return insn & 0x7FFF == 0x7BFD and (op == 0xA9400000 or op == 0xA8C00000 or op == 0xA9C00000);
}

fn isRet(insn: u32) bool {
    return insn & 0xFFFFFC1F == 0xD65F0000;
}

fn isBranch(insn: u32) bool {
    return insn & 0xFC000000 == 0x14000000 or // b
        insn & 0xFC000000 == 0x94000000 or // bl
        insn & 0xFE9FFC1F == 0xD61F0000 or // br/blr
        insn & 0xFF000010 == 0x54000000 or // b.cond
        insn & 0x7E000000 == 0x34000000 or // cbz/cbnz
        insn & 0x7E000000 == 0x36000000; // tbz/tbnz
}

/// Whether the link register at an interrupted `pc` holds the return address
/// of the function containing `pc`, so a frame-pointer walk would skip that
/// function's caller. True for a function that never builds a frame record
/// (a frameless leaf), for a pc still inside the prologue before x29 is set,
/// and for a pc in the epilogue after the record was restored. arm64 only.
pub fn linkRegisterIsCaller(image: *const Image, pc: usize, lr: usize, chain0: ?usize) bool {
    if (native_arch != .aarch64) return false;
    if (lr == 0 or lr & 3 != 0) return false;
    if (chain0) |first| if (first == lr) return false;
    const bounds = image.functionOf(pc) orelse return false;
    if (lr >= bounds[0] and lr < bounds[1]) return false;
    const start = bounds[0];
    // Prologue: is x29 set by an instruction before pc?
    var address = start;
    var framed = false;
    var limit: usize = 0;
    while (address < pc and limit < 32) : ({
        address += 4;
        limit += 1;
    }) {
        if (isSetFramePointer(instructionAt(address))) {
            framed = true;
            break;
        }
    }
    // pc is at or before the frame set-up, or the function sets none up in
    // its first 32 instructions: either way x29 is still the caller's.
    if (!framed) return true;
    // Epilogue: ldp x29, x30 before pc with only straight-line code to a ret.
    var back: usize = 1;
    while (back <= 6 and pc >= start + 4 * back) : (back += 1) {
        const insn = instructionAt(pc - 4 * back);
        if (isRestoreFrameRecord(insn)) {
            var forward: usize = 0;
            while (forward < 8) : (forward += 1) {
                const next = instructionAt(pc + 4 * forward);
                if (isRet(next) or next & 0xFC000000 == 0x14000000) return true;
                if (isBranch(next)) return false;
            }
            return false;
        }
        if (isBranch(insn) or isRet(insn)) return false;
    }
    return false;
}

/// For a function that saves x30 on the stack without building a frame
/// record that x29 points at (Roc's `roc_llvm_rc_*` refcount helpers are
/// compiled this way), recover the saved return address from a copy of the
/// stack words at `sp`. Simulates the prologue's stack-pointer adjustments
/// up to `pc`; null when the function sets x29, has not saved x30 yet, or
/// the slot lies outside the copied words. arm64 only.
pub fn savedReturnAddress(image: *const Image, pc: usize, sp: usize, stack: []const usize) ?usize {
    const p = prologueAt(image, pc) orelse return null;
    const s = p.slot orelse return null;
    // `stack` starts at `sp`; the caller may pass an sp above the real one.
    const index = @divExact(s - p.sp_off, 8);
    _ = sp;
    if (index < 0 or index >= stack.len) return null;
    const value = stack[@intCast(index)];
    return if (value == 0 or value & 3 != 0) null else stripPointerAuth(value);
}

pub const Prologue = struct {
    /// sp at pc relative to sp at the function's entry (<= 0).
    sp_off: i64,
    /// x30's save slot relative to sp at entry, once stored.
    slot: ?i64,
};

/// Simulate the stack-pointer adjustments of the function containing `pc`
/// from its entry up to `pc`. Null when the function sets x29 (the frame
/// record chain covers it) or its bounds are unknown.
pub fn prologueAt(image: *const Image, pc: usize) ?Prologue {
    if (native_arch != .aarch64) return null;
    const bounds = image.functionOf(pc) orelse return null;
    var sp_off: i64 = 0; // current sp relative to sp at entry
    var slot: ?i64 = null; // x30's slot relative to sp at entry
    var address = bounds[0];
    var count: usize = 0;
    while (address < pc and count < 16) : ({
        address += 4;
        count += 1;
    }) {
        const insn = instructionAt(address);
        if (isSetFramePointer(insn)) return null;
        const rt: u32 = insn & 31;
        const rn: u32 = (insn >> 5) & 31;
        const rt2: u32 = (insn >> 10) & 31;
        const op = insn & 0xFFC00000;
        if ((op == 0xA9800000 or op == 0xA9000000) and rn == 31) {
            // stp Xt, Xt2, [sp, #imm]{!}
            const imm7: i64 = @as(i7, @truncate(@as(i32, @bitCast((insn >> 15) & 0x7f)))) * 8;
            var base = sp_off + imm7;
            if (op == 0xA9800000) sp_off = base else base = sp_off + imm7;
            if (rt2 == 30) slot = base + 8;
            if (rt == 30) slot = base;
        } else if (insn & 0xFFE00C00 == 0xF8000C00 and rn == 31) {
            // str Xt, [sp, #imm]!
            const imm9: i64 = @as(i9, @truncate(@as(i32, @bitCast((insn >> 12) & 0x1ff))));
            sp_off += imm9;
            if (rt == 30) slot = sp_off;
        } else if (insn & 0xFF8003FF == 0xD10003FF) {
            // sub sp, sp, #imm{, lsl #12}
            const imm12: i64 = (insn >> 10) & 0xfff;
            sp_off -= if (insn & (1 << 22) != 0) imm12 << 12 else imm12;
        } else if (isRestoreFrameRecord(insn) or isRet(insn) or isBranch(insn)) break;
    }
    return .{ .sp_off = sp_off, .slot = slot };
}

// ---------------------------------------------------------------------------
// Sanitizer coverage.

pub const PcEntry = extern struct { pc: usize, flags: usize };

pub const Sancov = struct {
    counters: []u8 = &.{},
    pcs: []const PcEntry = &.{},
};

pub fn sancov() Sancov {
    switch (native_os) {
        .macos => {
            const header = _dyld_get_image_header(0) orelse return .{};
            var counters_size: c_ulong = 0;
            var pcs_size: c_ulong = 0;
            const counters = getsectiondata(header, "__DATA", "__sancov_cntrs", &counters_size);
            const pcs = getsectiondata(header, "__DATA", "__sancov_pcs", &pcs_size);
            var result: Sancov = .{};
            if (counters) |ptr| result.counters = ptr[0..counters_size];
            if (pcs) |ptr| {
                const entries: [*]const PcEntry = @ptrCast(@alignCast(ptr));
                result.pcs = entries[0 .. pcs_size / @sizeOf(PcEntry)];
            }
            return result;
        },
        .linux => {
            const start_c = @extern(?[*]u8, .{ .name = "__start___sancov_cntrs", .linkage = .weak });
            const stop_c = @extern(?[*]u8, .{ .name = "__stop___sancov_cntrs", .linkage = .weak });
            const start_p = @extern(?[*]const PcEntry, .{ .name = "__start___sancov_pcs", .linkage = .weak });
            const stop_p = @extern(?[*]const PcEntry, .{ .name = "__stop___sancov_pcs", .linkage = .weak });
            var result: Sancov = .{};
            if (start_c != null and stop_c != null) result.counters = start_c.?[0 .. @intFromPtr(stop_c.?) - @intFromPtr(start_c.?)];
            if (start_p != null and stop_p != null) result.pcs = start_p.?[0 .. (@intFromPtr(stop_p.?) - @intFromPtr(start_p.?)) / @sizeOf(PcEntry)];
            return result;
        },
        else => return .{},
    }
}

/// Roc's stack-depth instrumentation stores the lowest x29 it has seen at a
/// function entry here (src/macos_sancov.c on macOS, libFuzzer on Linux).
extern threadlocal var __sancov_lowest_stack: usize;

pub fn resetLowestStack() void {
    __sancov_lowest_stack = std.math.maxInt(usize);
}

pub fn lowestStack() usize {
    return __sancov_lowest_stack;
}

// ---------------------------------------------------------------------------
// Raw stacks: the walk's output, interned before symbolization.

pub const RawStacks = struct {
    /// Each key is `[leaf_or_0, return addresses...]`: a nonzero first word is
    /// an exact interrupted pc, the rest are return addresses innermost first.
    keys: std.ArrayList([]const usize) = .empty,
    map: std.HashMapUnmanaged([]const usize, u32, Context, 80) = .empty,
    arena: std.heap.ArenaAllocator,

    const Context = struct {
        pub fn hash(_: Context, key: []const usize) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
        }
        pub fn eql(_: Context, a: []const usize, b: []const usize) bool {
            return std.mem.eql(usize, a, b);
        }
    };

    pub fn init(gpa: std.mem.Allocator) RawStacks {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn intern(self: *RawStacks, key: []const usize) !u32 {
        const gpa = self.arena.child_allocator;
        const entry = try self.map.getOrPut(gpa, key);
        if (!entry.found_existing) {
            const owned = try self.arena.allocator().dupe(usize, key);
            entry.key_ptr.* = owned;
            entry.value_ptr.* = @intCast(self.keys.items.len);
            try self.keys.append(gpa, owned);
        }
        return entry.value_ptr.*;
    }
};
