//! Self-symbolizer for roc-star profiles.
//!
//! Maps code addresses to Roc source frames using the DWARF that
//! `roc build --debug` embeds in the executable, including the full chain of
//! inlined calls, and falls back to the object file's symbol table for code
//! outside Roc compile units (Roc builtins runtime, refcount helpers, the host,
//! libFuzzer).
//!
//! Layout:
//! - `ObjectFile` (Mach-O / ELF) finds the DWARF sections, code sections and
//!   function symbols. Nothing outside it knows the container format.
//! - `DwarfIndex` parses DWARF 4 (and the DWARF 5 forms that are cheap) from
//!   those byte slices and builds sorted range indexes once at open time.
//! - `Symbolizer` combines both and applies the load slide.
//!
//! std.debug.Dwarf is not used: in Zig 0.17.1 it resolves only the innermost
//! function name (it ignores `resolve_inline_callers`), finds it by a linear
//! backwards scan per lookup, does not expose DW_AT_call_line, and its macOS
//! self-info path looks for DWARF in .o files / dSYM bundles rather than in the
//! executable's own `__DWARF` segment.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Kind = enum { roc, platform, builtin, runtime, host, unknown };

pub const Frame = struct {
    /// Readable function name; never empty.
    name: []const u8,
    /// Roc module name, or "" outside Roc code.
    module: []const u8,
    /// Line inside `name` for this pc / call site; 0 = unknown.
    line: u32,
    kind: Kind,
    /// True if this frame was inlined into the next (outer) one.
    inlined: bool,
};

pub const max_frames_per_pc = 64;

pub const Function = struct { name: []const u8, module: []const u8, decl_line: u32, low_pc: usize, high_pc: usize };
pub const LineRow = struct { pc: usize, module: []const u8, line: u32 };

/// Modules that belong to the roc-star platform rather than the user's app.
pub const platform_modules = [_][]const u8{
    "Fuzz",     "Star",     "Target",        "Arbitrary", "Binary", "Blast",  "Circuit",
    "Engine",   "Bench",    "Model",         "Solve",     "Term",   "solver", "main",
    "RupCheck", "SolveDsl", "SymbolicModel", "Telemetry", "Health",
};

const none: u32 = std.math.maxInt(u32);

pub const Symbolizer = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator.State,
    /// Runtime address minus file address. 0 for `openPath`.
    slide: usize,
    file_bytes: []u8,
    syms: []const SymEntry,
    dwarf: DwarfIndex,
    /// Slid copies of the tables returned by `functions` / `lineRows`.
    functions_slid: []const Function,
    rows_slid: []const LineRow,
    /// Names generated at resolve time for addresses nothing knows ("0x...").
    hex_names: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    /// Open an executable file; addresses passed later are file (unslid) addresses.
    pub fn openPath(gpa: Allocator, path: []const u8) !Symbolizer {
        return openWithSlide(gpa, path, 0);
    }

    /// Open the running executable; addresses passed later are runtime PCs.
    pub fn openSelf(gpa: Allocator) !Symbolizer {
        var path_buf: [4096]u8 = undefined;
        const path = try selfExePath(&path_buf);
        const bytes = try readWholeFile(gpa, path);
        errdefer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const obj = try ObjectFile.parse(arena.allocator(), bytes);
        const slide = try selfSlide(&obj);
        return finishOpen(gpa, &arena, bytes, obj, slide);
    }

    fn openWithSlide(gpa: Allocator, path: []const u8, slide: usize) !Symbolizer {
        const bytes = try readWholeFile(gpa, path);
        errdefer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const obj = try ObjectFile.parse(arena.allocator(), bytes);
        return finishOpen(gpa, &arena, bytes, obj, slide);
    }

    fn finishOpen(gpa: Allocator, arena: *std.heap.ArenaAllocator, bytes: []u8, obj: ObjectFile, slide: usize) !Symbolizer {
        const a = arena.allocator();
        // Broken or unsupported DWARF degrades to symbol-table-only symbolization.
        const dwarf = DwarfIndex.build(a, obj.dwarf) catch DwarfIndex{};

        const funcs = try a.alloc(Function, dwarf.functions.len);
        for (dwarf.functions, funcs) |f, *out| {
            out.* = f;
            out.low_pc +%= slide;
            out.high_pc +%= slide;
        }
        var rows: std.ArrayList(LineRow) = .empty;
        try rows.ensureTotalCapacity(a, dwarf.rows.len);
        for (dwarf.rows, 0..) |r, i| {
            if (r.end_sequence) continue;
            // Keep only the last row at an address; it is the one that applies.
            if (i + 1 < dwarf.rows.len and dwarf.rows[i + 1].addr == r.addr and !dwarf.rows[i + 1].end_sequence) continue;
            rows.appendAssumeCapacity(.{ .pc = @as(usize, @intCast(r.addr)) +% slide, .module = r.module, .line = r.line });
        }
        return .{
            .gpa = gpa,
            .arena_state = arena.state,
            .slide = slide,
            .file_bytes = bytes,
            .syms = obj.syms,
            .dwarf = dwarf,
            .functions_slid = funcs,
            .rows_slid = rows.items,
        };
    }

    pub fn deinit(self: *Symbolizer) void {
        self.hex_names.deinit(self.gpa);
        self.arena_state.promote(self.gpa).deinit();
        self.gpa.free(self.file_bytes);
        self.* = undefined;
    }

    /// False => Roc frames come back as kind .unknown / hex.
    pub fn hasDebugInfo(self: *const Symbolizer) bool {
        return self.dwarf.cu_ranges.len != 0;
    }

    /// pc inside a Roc compile unit range.
    pub fn isRoc(self: *const Symbolizer, pc: usize) bool {
        return self.dwarf.inRocCu(pc -% self.slide);
    }

    /// Innermost frame first, including the inlined chain. `pc` for a return
    /// address should be passed as (return_address - 1) by the caller.
    pub fn resolve(self: *Symbolizer, pc: usize, out: *[max_frames_per_pc]Frame) []Frame {
        const addr: u64 = pc -% self.slide;
        if (self.dwarf.inRocCu(addr)) {
            const n = self.dwarf.resolve(addr, out);
            if (n > 0) return out[0..n];
        }
        if (findSym(self.syms, addr)) |s| {
            // Without debug info, unnamed code may be Roc's as well as the
            // host's: give its address instead.
            if (!self.hasDebugInfo() and std.mem.startsWith(u8, s.name, "<host code")) {
                out[0] = .{ .name = self.hexName(addr), .module = "", .line = 0, .kind = .unknown, .inlined = false };
                return out[0..1];
            }
            out[0] = .{ .name = s.name, .module = "", .line = 0, .kind = s.kind, .inlined = false };
            return out[0..1];
        }
        out[0] = .{ .name = self.hexName(addr), .module = "", .line = 0, .kind = .unknown, .inlined = false };
        return out[0..1];
    }

    /// Every Roc function with an out-of-line body, sorted by low_pc: for
    /// coverage and "never called" reports. Functions that exist only inlined
    /// are not listed; they appear as inlined frames from `resolve`.
    pub fn functions(self: *const Symbolizer) []const Function {
        return self.functions_slid;
    }

    /// The `DW_AT_decl_line` of the function displayed as `name` in
    /// `module`, whether it has an out-of-line body or exists only inlined;
    /// 0 when the debug info gives none.
    pub fn declLine(self: *const Symbolizer, name: []const u8, module: []const u8) u32 {
        for (self.dwarf.funcs) |f| {
            if (f.decl_line != 0 and std.mem.eql(u8, f.display, name) and std.mem.eql(u8, f.module, module)) return f.decl_line;
        }
        return 0;
    }

    /// The module whose file declares the function named `name`, when that
    /// is not `module`: the debug entry names code of `module` after a
    /// function of another file (merged identical procedures, or code
    /// inlined without an inline record). "" when there is none.
    /// Seen in roc-parser: `skip_ws_and_comments`, declared in JsonValue,
    /// over lines of Parser.
    pub fn declaredElsewhere(self: *const Symbolizer, name: []const u8, module: []const u8) []const u8 {
        var other: []const u8 = "";
        for (self.dwarf.funcs) |f| {
            if (f.anonymous or f.module.len == 0 or !std.mem.eql(u8, f.display, name)) continue;
            if (std.mem.eql(u8, f.module, module)) return "";
            other = f.module;
        }
        // Builtin code is inlined into every module without a record, and
        // a module's code into a builtin it calls: neither is shared code.
        if (std.mem.eql(u8, other, "Builtin") or std.mem.eql(u8, module, "Builtin")) return "";
        return other;
    }

    /// Line-table rows for Roc code, sorted by address (for line coverage).
    /// A row covers [pc, next row's pc); rows with line 0 mark compiler
    /// generated code with no source line.
    pub fn lineRows(self: *const Symbolizer) []const LineRow {
        return self.rows_slid;
    }

    /// Not in the contract: linkage names (`roc__p<hash>`) of the chain at `pc`,
    /// innermost first. Used by the verification tool to compare with atos.
    pub fn linkageChain(self: *const Symbolizer, pc: usize, out: *[max_frames_per_pc][]const u8) [][]const u8 {
        return self.dwarf.linkageChain(pc -% self.slide, out);
    }

    fn hexName(self: *Symbolizer, addr: u64) []const u8 {
        const key: usize = @intCast(addr);
        if (self.hex_names.get(key)) |n| return n;
        var arena = self.arena_state.promote(self.gpa);
        defer self.arena_state = arena.state;
        const name = std.fmt.allocPrint(arena.allocator(), "0x{x}", .{addr}) catch return "<unknown>";
        self.hex_names.put(self.gpa, key, name) catch {};
        return name;
    }
};

// ---------------------------------------------------------------------------
// Files and the running image

fn readWholeFile(gpa: Allocator, path: []const u8) ![]u8 {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.FileNotFound;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end < 0) return error.ReadFailed;
    if (std.c.lseek(fd, 0, std.c.SEEK.SET) != 0) return error.ReadFailed;
    const size: usize = @intCast(end);
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    var done: usize = 0;
    while (done < size) {
        const n = std.c.read(fd, buf.ptr + done, size - done);
        if (n <= 0) return error.ReadFailed;
        done += @intCast(n);
    }
    return buf;
}

fn selfExePath(buf: *[4096]u8) ![]const u8 {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => {
            var size: u32 = buf.len;
            if (std.c._NSGetExecutablePath(buf, &size) != 0) return error.NameTooLong;
            return std.mem.sliceTo(buf, 0);
        },
        .linux => {
            const n = std.c.readlink("/proc/self/exe", buf, buf.len);
            if (n <= 0 or n >= buf.len) return error.FileNotFound;
            return buf[0..@intCast(n)];
        },
        else => return error.Unsupported,
    }
}

/// Runtime address of the image minus its file (link-time) address.
fn selfSlide(obj: *const ObjectFile) !usize {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => {
            // The image that contains this code is the executable (the host is
            // linked statically), which avoids assuming dyld image index 0.
            const header = std.c._dyld_get_image_header_containing_address(@ptrCast(&selfSlide)) orelse
                return error.ImageNotFound;
            return @intFromPtr(header) -% @as(usize, @intCast(obj.base_vmaddr));
        },
        .linux => {
            const Ctx = struct {
                bias: usize = 0,
                found: bool = false,
                fn cb(info: *std.c.dl_phdr_info, size: usize, data: ?*anyopaque) callconv(.c) c_int {
                    _ = size;
                    const ctx: *@This() = @ptrCast(@alignCast(data.?));
                    // The first entry is the main program.
                    ctx.bias = @intCast(info.addr);
                    ctx.found = true;
                    return 1;
                }
            };
            var ctx: Ctx = .{};
            _ = std.c.dl_iterate_phdr(Ctx.cb, &ctx);
            if (!ctx.found) return error.ImageNotFound;
            return ctx.bias;
        },
        else => return error.Unsupported,
    }
}

// ---------------------------------------------------------------------------
// Byte reader

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn atEnd(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }
    fn byte(r: *Reader) !u8 {
        if (r.pos >= r.buf.len) return error.EndOfStream;
        r.pos += 1;
        return r.buf[r.pos - 1];
    }
    fn int(r: *Reader, comptime T: type) !T {
        const n = @sizeOf(T);
        if (r.pos + n > r.buf.len) return error.EndOfStream;
        const v = std.mem.readInt(T, r.buf[r.pos..][0..n], .little);
        r.pos += n;
        return v;
    }
    fn uleb(r: *Reader) !u64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            if (shift < 64) result |= @as(u64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 == 0) return result;
        }
    }
    fn sleb(r: *Reader) !i64 {
        var result: i64 = 0;
        var shift: u32 = 0;
        var b: u8 = 0;
        while (true) {
            b = try r.byte();
            if (shift < 64) result |= @as(i64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 == 0) break;
        }
        if (shift < 64 and (b & 0x40) != 0) result |= @as(i64, -1) << @intCast(shift);
        return result;
    }
    fn cstr(r: *Reader) ![]const u8 {
        const end = std.mem.findScalarPos(u8, r.buf, r.pos, 0) orelse return error.EndOfStream;
        const s = r.buf[r.pos..end];
        r.pos = end + 1;
        return s;
    }
    fn skip(r: *Reader, n: u64) !void {
        if (n > r.buf.len - r.pos) return error.EndOfStream;
        r.pos += @intCast(n);
    }
    fn offset(r: *Reader, is64: bool) !u64 {
        return if (is64) try r.int(u64) else try r.int(u32);
    }
    fn address(r: *Reader, size: u8) !u64 {
        return switch (size) {
            8 => try r.int(u64),
            4 => try r.int(u32),
            2 => try r.int(u16),
            else => error.InvalidDebugInfo,
        };
    }
    /// Reads an initial length; returns (length, is64).
    fn unitLength(r: *Reader) !struct { u64, bool } {
        const l32 = try r.int(u32);
        if (l32 == 0xffffffff) return .{ try r.int(u64), true };
        if (l32 >= 0xfffffff0) return error.InvalidDebugInfo;
        return .{ l32, false };
    }
};

fn cstrAt(buf: []const u8, off: u64) []const u8 {
    if (off >= buf.len) return "";
    const start: usize = @intCast(off);
    const end = std.mem.findScalarPos(u8, buf, start, 0) orelse buf.len;
    return buf[start..end];
}

// ---------------------------------------------------------------------------
// Object files (Mach-O, ELF)

const DwarfSections = struct {
    info: []const u8 = &.{},
    abbrev: []const u8 = &.{},
    str: []const u8 = &.{},
    line: []const u8 = &.{},
    ranges: []const u8 = &.{},
    // DWARF 5
    str_offsets: []const u8 = &.{},
    addr: []const u8 = &.{},
    rnglists: []const u8 = &.{},
    line_str: []const u8 = &.{},
};

const SymEntry = struct {
    start: u64,
    end: u64,
    name: []const u8,
    kind: Kind,
};

const ObjectFile = struct {
    dwarf: DwarfSections = .{},
    /// Function entries sorted by start, non-overlapping.
    syms: []const SymEntry = &.{},
    /// Link-time address of the first byte of the file's mapped image header.
    base_vmaddr: u64 = 0,

    fn parse(a: Allocator, bytes: []const u8) !ObjectFile {
        if (bytes.len < 8) return error.UnknownFileFormat;
        const magic = std.mem.readInt(u32, bytes[0..4], .little);
        if (magic == 0xfeedfacf) return parseMachO(a, bytes);
        if (std.mem.readInt(u32, bytes[0..4], .big) == 0xcafebabe) return parseFat(a, bytes);
        if (std.mem.eql(u8, bytes[0..4], "\x7fELF")) return parseElf(a, bytes);
        return error.UnknownFileFormat;
    }
};

const RawSym = struct { addr: u64, size: u64, name: []const u8, ext: bool };
const CodeRange = struct { lo: u64, hi: u64 };

/// Builds non-overlapping function entries from symbols (with optional sizes),
/// extra known function starts (Mach-O LC_FUNCTION_STARTS) and code ranges.
/// A function start without a symbol (code built without symbols; the
/// roc-star host keeps its own) gets a generated name instead of being
/// silently attributed to the preceding symbol.
fn buildSymEntries(a: Allocator, raw: []RawSym, extra_starts: []const u64, code: []const CodeRange) ![]const SymEntry {
    std.mem.sort(RawSym, raw, {}, struct {
        fn lt(_: void, x: RawSym, y: RawSym) bool {
            if (x.addr != y.addr) return x.addr < y.addr;
            if (x.ext != y.ext) return x.ext; // prefer external names for aliases
            return x.size > y.size;
        }
    }.lt);
    var starts: std.ArrayList(u64) = .empty;
    for (raw) |s| try starts.append(a, s.addr);
    try starts.appendSlice(a, extra_starts);
    std.mem.sort(u64, starts.items, {}, std.sort.asc(u64));

    var out: std.ArrayList(SymEntry) = .empty;
    var ri: usize = 0;
    var prev_name: []const u8 = "";
    var prev_kind: Kind = .host;
    var i: usize = 0;
    while (i < starts.items.len) : (i += 1) {
        const start = starts.items[i];
        if (i > 0 and starts.items[i - 1] == start) continue;
        const cr = codeRangeOf(code, start) orelse continue;
        var next = cr.hi;
        var j = i + 1;
        while (j < starts.items.len) : (j += 1) {
            if (starts.items[j] != start) {
                next = @min(next, starts.items[j]);
                break;
            }
        }
        while (ri < raw.len and raw[ri].addr < start) ri += 1;
        if (ri < raw.len and raw[ri].addr == start) {
            const s = raw[ri];
            const name = try demangle(a, s.name);
            const kind = classifySymbol(name);
            // An ELF symbol with a size ends there; the gap until the next
            // start is unnamed code.
            const end = if (s.size != 0) @min(next, start + s.size) else next;
            try out.append(a, .{ .start = start, .end = end, .name = name, .kind = kind });
            prev_name = name;
            prev_kind = kind;
            if (end < next) {
                try out.append(a, .{
                    .start = end,
                    .end = next,
                    .name = try std.fmt.allocPrint(a, "<host code after {s}: no symbol>", .{prev_name}),
                    .kind = prev_kind,
                });
            }
        } else {
            const name = if (prev_name.len != 0)
                try std.fmt.allocPrint(a, "<host code after {s}: no symbol>", .{prev_name})
            else
                try std.fmt.allocPrint(a, "<unnamed 0x{x}>", .{start});
            try out.append(a, .{ .start = start, .end = next, .name = name, .kind = prev_kind });
        }
    }
    return out.items;
}

fn codeRangeOf(code: []const CodeRange, addr: u64) ?CodeRange {
    for (code) |c| if (addr >= c.lo and addr < c.hi) return c;
    return null;
}

fn findSym(syms: []const SymEntry, addr: u64) ?*const SymEntry {
    var lo: usize = 0;
    var hi: usize = syms.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (syms[mid].start <= addr) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return null;
    const s = &syms[lo - 1];
    return if (addr < s.end) s else null;
}

fn parseFat(a: Allocator, bytes: []const u8) !ObjectFile {
    const want: u32 = switch (builtin.cpu.arch) {
        .aarch64 => 0x0100000c,
        .x86_64 => 0x01000007,
        else => 0,
    };
    const n = std.mem.readInt(u32, bytes[4..8], .big);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const off = 8 + i * 20;
        if (off + 20 > bytes.len) break;
        const cpu = std.mem.readInt(u32, bytes[off..][0..4], .big);
        if (cpu != want) continue;
        const o = std.mem.readInt(u32, bytes[off + 8 ..][0..4], .big);
        const s = std.mem.readInt(u32, bytes[off + 12 ..][0..4], .big);
        if (@as(u64, o) + s > bytes.len) return error.InvalidObjectFile;
        return parseMachO(a, bytes[o..][0..s]);
    }
    return error.UnsupportedArchitecture;
}

fn fixedName(raw: *const [16]u8) []const u8 {
    return std.mem.sliceTo(raw, 0);
}

fn parseMachO(a: Allocator, bytes: []const u8) !ObjectFile {
    var obj: ObjectFile = .{};
    if (bytes.len < 32) return error.InvalidObjectFile;
    const ncmds = std.mem.readInt(u32, bytes[16..20], .little);
    var code: std.ArrayList(CodeRange) = .empty;
    // n_sect is 1-based across all sections in load-command order.
    var sect_is_code: std.ArrayList(bool) = .empty;
    try sect_is_code.append(a, false);
    var symtab: ?[4]u32 = null;
    var fstarts: ?[2]u32 = null;
    var text_vmaddr: u64 = 0;

    var off: usize = 32;
    var c: u32 = 0;
    while (c < ncmds) : (c += 1) {
        if (off + 8 > bytes.len) return error.InvalidObjectFile;
        const cmd = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const size = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (size < 8 or off + size > bytes.len) return error.InvalidObjectFile;
        const lc = bytes[off..][0..size];
        switch (cmd) {
            0x19 => { // LC_SEGMENT_64
                if (lc.len < 72) return error.InvalidObjectFile;
                const segname = fixedName(lc[8..24]);
                const vmaddr = std.mem.readInt(u64, lc[24..32], .little);
                const fileoff = std.mem.readInt(u64, lc[40..48], .little);
                const filesize = std.mem.readInt(u64, lc[48..56], .little);
                if (fileoff == 0 and filesize != 0) obj.base_vmaddr = vmaddr;
                if (std.mem.eql(u8, segname, "__TEXT")) text_vmaddr = vmaddr;
                const nsects = std.mem.readInt(u32, lc[64..68], .little);
                var s: usize = 0;
                while (s < nsects) : (s += 1) {
                    const so = 72 + s * 80;
                    if (so + 80 > lc.len) return error.InvalidObjectFile;
                    const sect = lc[so..][0..80];
                    const sectname = fixedName(sect[0..16]);
                    const addr = std.mem.readInt(u64, sect[32..40], .little);
                    const ssize = std.mem.readInt(u64, sect[40..48], .little);
                    const foff = std.mem.readInt(u32, sect[48..52], .little);
                    const flags = std.mem.readInt(u32, sect[64..68], .little);
                    const is_code = (flags & 0x80000000) != 0 or (flags & 0x00000400) != 0; // S_ATTR_PURE_INSTRUCTIONS / SOME_INSTRUCTIONS
                    try sect_is_code.append(a, is_code);
                    if (is_code) try code.append(a, .{ .lo = addr, .hi = addr + ssize });
                    if (std.mem.eql(u8, segname, "__DWARF")) {
                        if (@as(u64, foff) + ssize > bytes.len) return error.InvalidObjectFile;
                        const data = bytes[foff..][0..@intCast(ssize)];
                        const d = &obj.dwarf;
                        if (std.mem.eql(u8, sectname, "__debug_info")) d.info = data //
                        else if (std.mem.eql(u8, sectname, "__debug_abbrev")) d.abbrev = data //
                        else if (std.mem.eql(u8, sectname, "__debug_str")) d.str = data //
                        else if (std.mem.eql(u8, sectname, "__debug_line")) d.line = data //
                        else if (std.mem.eql(u8, sectname, "__debug_ranges")) d.ranges = data //
                        else if (std.mem.eql(u8, sectname, "__debug_str_offs")) d.str_offsets = data //
                        else if (std.mem.eql(u8, sectname, "__debug_addr")) d.addr = data //
                        else if (std.mem.eql(u8, sectname, "__debug_rnglists")) d.rnglists = data //
                        else if (std.mem.eql(u8, sectname, "__debug_line_str")) d.line_str = data;
                    }
                }
            },
            0x2 => { // LC_SYMTAB
                if (lc.len < 24) return error.InvalidObjectFile;
                symtab = .{
                    std.mem.readInt(u32, lc[8..12], .little),
                    std.mem.readInt(u32, lc[12..16], .little),
                    std.mem.readInt(u32, lc[16..20], .little),
                    std.mem.readInt(u32, lc[20..24], .little),
                };
            },
            0x26 => { // LC_FUNCTION_STARTS
                if (lc.len < 16) return error.InvalidObjectFile;
                fstarts = .{ std.mem.readInt(u32, lc[8..12], .little), std.mem.readInt(u32, lc[12..16], .little) };
            },
            else => {},
        }
        off += size;
    }

    var raw: std.ArrayList(RawSym) = .empty;
    if (symtab) |st| {
        const symoff = st[0];
        const nsyms = st[1];
        const stroff = st[2];
        const strsize = st[3];
        if (@as(u64, symoff) + @as(u64, nsyms) * 16 > bytes.len or @as(u64, stroff) + strsize > bytes.len)
            return error.InvalidObjectFile;
        const strtab = bytes[stroff..][0..strsize];
        var k: usize = 0;
        while (k < nsyms) : (k += 1) {
            const e = bytes[symoff + k * 16 ..][0..16];
            const n_strx = std.mem.readInt(u32, e[0..4], .little);
            const n_type = e[4];
            const n_sect = e[5];
            const n_value = std.mem.readInt(u64, e[8..16], .little);
            if (n_type & 0xe0 != 0) continue; // stab
            if (n_type & 0x0e != 0x0e) continue; // not N_SECT
            if (n_sect >= sect_is_code.items.len or !sect_is_code.items[n_sect]) continue;
            var name = cstrAt(strtab, n_strx);
            if (name.len == 0) continue;
            if (std.mem.startsWith(u8, name, "ltmp") or std.mem.startsWith(u8, name, "l_")) continue;
            if (name[0] == '_') name = name[1..];
            try raw.append(a, .{ .addr = n_value, .size = 0, .name = name, .ext = (n_type & 0x01) != 0 });
        }
    }
    var extra: std.ArrayList(u64) = .empty;
    if (fstarts) |fs| {
        if (@as(u64, fs[0]) + fs[1] > bytes.len) return error.InvalidObjectFile;
        var r: Reader = .{ .buf = bytes[fs[0]..][0..fs[1]] };
        var addr = text_vmaddr;
        while (!r.atEnd()) {
            const delta = r.uleb() catch break;
            if (delta == 0) break;
            addr += delta;
            try extra.append(a, addr);
        }
    }
    obj.syms = try buildSymEntries(a, raw.items, extra.items, code.items);
    return obj;
}

fn parseElf(a: Allocator, bytes: []const u8) !ObjectFile {
    var obj: ObjectFile = .{};
    if (bytes.len < 64 or bytes[4] != 2 or bytes[5] != 1) return error.UnsupportedElf; // 64-bit LE only
    const shoff = std.mem.readInt(u64, bytes[0x28..0x30], .little);
    const shentsize = std.mem.readInt(u16, bytes[0x3a..0x3c], .little);
    const shnum = std.mem.readInt(u16, bytes[0x3c..0x3e], .little);
    const shstrndx = std.mem.readInt(u16, bytes[0x3e..0x40], .little);
    const phoff = std.mem.readInt(u64, bytes[0x20..0x28], .little);
    const phentsize = std.mem.readInt(u16, bytes[0x36..0x38], .little);
    const phnum = std.mem.readInt(u16, bytes[0x38..0x3a], .little);
    if (shentsize < 64 or shoff + @as(u64, shnum) * shentsize > bytes.len or shstrndx >= shnum)
        return error.InvalidObjectFile;

    // Lowest PT_LOAD vaddr; dl_iterate_phdr reports the bias relative to the
    // link-time addresses, so selfSlide does not need it, but keep it for info.
    var p: usize = 0;
    var lowest: u64 = std.math.maxInt(u64);
    while (p < phnum) : (p += 1) {
        const po = phoff + p * phentsize;
        if (po + 56 > bytes.len) break;
        if (std.mem.readInt(u32, bytes[po..][0..4], .little) == 1)
            lowest = @min(lowest, std.mem.readInt(u64, bytes[po + 16 ..][0..8], .little));
    }
    obj.base_vmaddr = if (lowest == std.math.maxInt(u64)) 0 else lowest;

    const Sh = struct { name: u32, type: u32, flags: u64, addr: u64, offset: u64, size: u64, link: u32 };
    const shdr = struct {
        fn get(b: []const u8, so: u64, es: u16, i: usize) Sh {
            const h = b[@intCast(so + i * es)..][0..64];
            return .{
                .name = std.mem.readInt(u32, h[0..4], .little),
                .type = std.mem.readInt(u32, h[4..8], .little),
                .flags = std.mem.readInt(u64, h[8..16], .little),
                .addr = std.mem.readInt(u64, h[16..24], .little),
                .offset = std.mem.readInt(u64, h[24..32], .little),
                .size = std.mem.readInt(u64, h[32..40], .little),
                .link = std.mem.readInt(u32, h[40..44], .little),
            };
        }
    }.get;
    const strsh = shdr(bytes, shoff, shentsize, shstrndx);
    if (strsh.offset + strsh.size > bytes.len) return error.InvalidObjectFile;
    const shstr = bytes[@intCast(strsh.offset)..][0..@intCast(strsh.size)];

    var code: std.ArrayList(CodeRange) = .empty;
    var symtab_i: ?usize = null;
    var dynsym_i: ?usize = null;
    var i: usize = 0;
    while (i < shnum) : (i += 1) {
        const h = shdr(bytes, shoff, shentsize, i);
        const name = cstrAt(shstr, h.name);
        if (h.flags & 0x4 != 0 and h.flags & 0x2 != 0) try code.append(a, .{ .lo = h.addr, .hi = h.addr + h.size }); // SHF_ALLOC|SHF_EXECINSTR
        if (h.type == 2) symtab_i = i;
        if (h.type == 11) dynsym_i = i;
        if (h.type == 8) continue; // SHT_NOBITS
        if (h.flags & 0x800 != 0) continue; // SHF_COMPRESSED: not supported, treat as missing
        if (h.offset + h.size > bytes.len) continue;
        const data = bytes[@intCast(h.offset)..][0..@intCast(h.size)];
        const d = &obj.dwarf;
        if (std.mem.eql(u8, name, ".debug_info")) d.info = data //
        else if (std.mem.eql(u8, name, ".debug_abbrev")) d.abbrev = data //
        else if (std.mem.eql(u8, name, ".debug_str")) d.str = data //
        else if (std.mem.eql(u8, name, ".debug_line")) d.line = data //
        else if (std.mem.eql(u8, name, ".debug_ranges")) d.ranges = data //
        else if (std.mem.eql(u8, name, ".debug_str_offsets")) d.str_offsets = data //
        else if (std.mem.eql(u8, name, ".debug_addr")) d.addr = data //
        else if (std.mem.eql(u8, name, ".debug_rnglists")) d.rnglists = data //
        else if (std.mem.eql(u8, name, ".debug_line_str")) d.line_str = data;
    }

    var raw: std.ArrayList(RawSym) = .empty;
    if (symtab_i orelse dynsym_i) |si| {
        const h = shdr(bytes, shoff, shentsize, si);
        const sh_str = shdr(bytes, shoff, shentsize, h.link);
        if (h.offset + h.size <= bytes.len and sh_str.offset + sh_str.size <= bytes.len) {
            const strtab = bytes[@intCast(sh_str.offset)..][0..@intCast(sh_str.size)];
            const n = h.size / 24;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                const e = bytes[@intCast(h.offset + k * 24)..][0..24];
                const st_name = std.mem.readInt(u32, e[0..4], .little);
                const info = e[4];
                const shndx = std.mem.readInt(u16, e[6..8], .little);
                const value = std.mem.readInt(u64, e[8..16], .little);
                const size = std.mem.readInt(u64, e[16..24], .little);
                if (info & 0xf != 2 or shndx == 0) continue; // STT_FUNC, defined
                const name = cstrAt(strtab, st_name);
                if (name.len == 0) continue;
                try raw.append(a, .{ .addr = value, .size = size, .name = name, .ext = (info >> 4) != 0 });
            }
        }
    }
    obj.syms = try buildSymEntries(a, raw.items, &.{}, code.items);
    return obj;
}

// ---------------------------------------------------------------------------
// Symbol names

/// Lightweight Itanium demangling of nested names (`_ZN...E`, `_ZL..`, `_Z..`)
/// to `a::b::c`, dropping template and parameter lists. Returns `name`
/// unchanged when it is not a mangled C++ name or cannot be parsed.
fn demangle(a: Allocator, name: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, name, "_Z")) return name;
    var r: Reader = .{ .buf = name, .pos = 2 };
    var out: std.ArrayList(u8) = .empty;
    const ok = demangleName(a, &r, &out) catch false;
    if (!ok or out.items.len == 0) return name;
    return out.items;
}

fn demangleName(a: Allocator, r: *Reader, out: *std.ArrayList(u8)) !bool {
    if (r.atEnd()) return false;
    var c = r.buf[r.pos];
    if (c == 'L') { // internal linkage
        r.pos += 1;
        if (r.atEnd()) return false;
        c = r.buf[r.pos];
    }
    if (c == 'Z') { // local entity: Z <function encoding> E <entity>; name the enclosing function
        r.pos += 1;
        return demangleName(a, r, out);
    }
    if (c == 'S' and r.pos + 1 < r.buf.len and r.buf[r.pos + 1] == 't') { // St <unqualified-name>
        r.pos += 2;
        try appendComponent(a, out, "std");
        if (!r.atEnd() and std.ascii.isDigit(r.buf[r.pos])) try appendComponent(a, out, try sourceName(r));
        return true;
    }
    if (c == 'N') {
        r.pos += 1;
        while (!r.atEnd() and (r.buf[r.pos] == 'K' or r.buf[r.pos] == 'V' or r.buf[r.pos] == 'r')) r.pos += 1;
        var last: []const u8 = "";
        var after_template = false;
        while (!r.atEnd()) {
            c = r.buf[r.pos];
            // Template skipping is approximate: after one, anything that is not
            // clearly another component ends the name. The components read so
            // far are what a profile frame needs.
            if (after_template and !(c == 'E' or c == 'C' or c == 'D' or c == 'B' or std.ascii.isDigit(c)))
                return out.items.len != 0;
            after_template = false;
            if (c == 'E') {
                r.pos += 1;
                return true;
            } else if (c == 'I') {
                skipTemplateArgs(r) catch return out.items.len != 0;
                after_template = true;
            } else if (c == 'L') {
                r.pos += 1; // internal linkage marker inside a nested name
            } else if (c == 'S' and r.pos + 1 < r.buf.len and r.buf[r.pos + 1] == 't') {
                r.pos += 2;
                try appendComponent(a, out, "std");
                last = "std";
            } else if (c == 'S') {
                // substitution S_, S0_ ...: the referenced prefix is not tracked
                r.pos += 1;
                skipSeqId(r);
                try appendComponent(a, out, "?");
            } else if (c == 'B') { // ABI tag such as B8ne210100
                r.pos += 1;
                _ = try sourceName(r);
            } else if (c == 'C' and r.pos + 1 < r.buf.len) {
                r.pos += 2;
                try appendComponent(a, out, last);
            } else if (c == 'D' and r.pos + 1 < r.buf.len) {
                r.pos += 2;
                const dtor = try std.fmt.allocPrint(a, "~{s}", .{last});
                try appendComponent(a, out, dtor);
            } else if (std.ascii.isDigit(c)) {
                last = try sourceName(r);
                try appendComponent(a, out, if (std.mem.eql(u8, last, "_GLOBAL__N_1")) "(anonymous namespace)" else last);
            } else if (std.ascii.isLower(c) and r.pos + 1 < r.buf.len) {
                // operator name such as "cl", "eq", "ix"
                const op = r.buf[r.pos..][0..2];
                r.pos += 2;
                const opname = try std.fmt.allocPrint(a, "operator{s}", .{op});
                try appendComponent(a, out, opname);
            } else return out.items.len != 0;
        }
        return out.items.len != 0;
    }
    if (std.ascii.isDigit(c)) {
        try appendComponent(a, out, try sourceName(r));
        return true;
    }
    return false;
}

fn sourceName(r: *Reader) ![]const u8 {
    var len: usize = 0;
    while (!r.atEnd() and std.ascii.isDigit(r.buf[r.pos])) : (r.pos += 1) len = len * 10 + (r.buf[r.pos] - '0');
    if (len == 0 or r.pos + len > r.buf.len) return error.InvalidName;
    const s = r.buf[r.pos..][0..len];
    r.pos += len;
    return s;
}

fn skipTemplateArgs(r: *Reader) !void {
    // Balanced skip over I...E; nested N/I/X/J openers close with E. Length
    // prefixed names are skipped whole so their letters are not misread;
    // substitutions (S_, S0_, St), template parameters (T_, T0_) and literals
    // (Li0E) carry digits that are not lengths.
    var depth: usize = 0;
    while (!r.atEnd()) {
        const c = r.buf[r.pos];
        if (std.ascii.isDigit(c)) {
            _ = try sourceName(r);
            continue;
        }
        r.pos += 1;
        switch (c) {
            'I', 'N', 'X', 'J', 'F', 'Z' => depth += 1,
            'E' => {
                if (depth == 0) return error.InvalidName;
                depth -= 1;
                if (depth == 0) return;
            },
            'S', 'T' => skipSeqId(r),
            'L' => {
                // literal: L <type> <value> E, or L_Z <encoding> E (give up on the latter)
                if (!r.atEnd() and r.buf[r.pos] == '_') return error.InvalidName;
                const e = std.mem.findScalarPos(u8, r.buf, r.pos, 'E') orelse return error.InvalidName;
                r.pos = e + 1;
            },
            'B' => _ = try sourceName(r), // ABI tag
            else => {},
        }
    }
    return error.InvalidName;
}

/// After 'S' or 'T': skips `[0-9A-Z]*_` or a single lowercase letter (St, Sa, ...).
fn skipSeqId(r: *Reader) void {
    if (r.atEnd()) return;
    if (std.ascii.isLower(r.buf[r.pos])) {
        r.pos += 1;
        return;
    }
    while (!r.atEnd() and (std.ascii.isDigit(r.buf[r.pos]) or std.ascii.isUpper(r.buf[r.pos]))) r.pos += 1;
    if (!r.atEnd() and r.buf[r.pos] == '_') r.pos += 1;
}

fn appendComponent(a: Allocator, out: *std.ArrayList(u8), comp: []const u8) !void {
    if (out.items.len != 0) try out.appendSlice(a, "::");
    try out.appendSlice(a, comp);
}

/// Classifies a (demangled, leading-underscore-stripped) symbol name outside
/// Roc compile units.
pub fn classifySymbol(name: []const u8) Kind {
    const host_prefixes = [_][]const u8{
        "roc_alloc", "roc_realloc",    "roc_dealloc",     "roc_dbg",               "roc_expect_failed", "roc_crashed",
        "roc_star_", "LLVMFuzzer",     "fuzzer::",        "std::",                 "__sanitizer",       "__libfuzzer",
        "sancov.",   "__cxa",          "__cxx",           "__gxx",                 "__clang",           "_GLOBAL__",
        "operator",  "__dynamic_cast", "__abort_message", "(anonymous namespace)",
    };
    const host_exact = [_][]const u8{
        "main", "malloc", "free", "realloc", "calloc", "posix_memalign", "aligned_alloc", "memalign",
    };
    const runtime_prefixes = [_][]const u8{
        "roc_llvm_rc_", "roc_builtins", "roc_cold_shim", "roc_runtime_error", "roc__",
        "mem",          "str",          "bzero",         "__",
    };
    // Host Zig source files (src/*.zig) produce dotted names like `main.foo`.
    const host_zig_files = [_][]const u8{
        "main",            "goals",            "observation", "quality_runner", "allocation_bookkeeping",
        "c_malloc",        "roc_platform_abi", "capture",     "sampler",        "alloc_profile",
        "profile_command", "model",            "report",      "symbols",
    };
    for (host_exact) |h| if (std.mem.eql(u8, name, h)) return .host;
    for (host_prefixes) |h| if (std.mem.startsWith(u8, name, h)) return .host;
    if (std.mem.startsWith(u8, name, "roc__")) return .unknown; // a Roc function seen without DWARF
    if (std.mem.findScalar(u8, name, '.')) |dot| {
        const first = name[0..dot];
        for (host_zig_files) |h| if (std.mem.eql(u8, first, h)) return .host;
        return .runtime; // Zig-compiled Roc builtins: list., str., utils., dev_wrappers., ...
    }
    for (runtime_prefixes) |h| if (std.mem.startsWith(u8, name, h)) return .runtime;
    // libm-style helpers linked from compiler-rt for Roc numeric builtins.
    const math = [_][]const u8{ "sqrt", "sqrtf", "floor", "floorf", "ceil", "ceilf", "trunc", "truncf", "fmod", "fmodf", "log", "logl", "roundf128", "exp", "pow", "sin", "cos" };
    for (math) |m| if (std.mem.eql(u8, name, m)) return .runtime;
    return .host;
}

/// The platform's `main.roc` and an app file named `main.roc` are both
/// module `main` in debug info, so a `main` frame is the platform's only when
/// it is one of these functions, an exported `roc_star_` wrapper, or a
/// closure on one of their lines. The test below keeps the lists in step
/// with platform/main.roc.
pub const platform_main_functions = [_][]const u8{
    "build_for_host",         "target_count_for_host",   "selected",               "name_for_host",
    "example_count_for_host", "example_for_host",        "goals_for_host",         "run_for_host!",
    "show_for_host",          "kind_for_host",           "mutant_count_for_host",  "mutant_name_for_host",
    "mutant_target_for_host", "mutant_seconds_for_host", "paired_target_for_host", "budgets_for_host",
    "plan_for_host",          "bench_floor_for_host!",
};
pub const platform_main_lines = [_]u32{ 79, 82, 85, 88, 91, 94, 97, 100, 103, 106, 109, 112, 115, 118, 121, 124, 127, 130 };

/// The kind of a frame of `module` named `name`; see `platform_main_functions`.
pub fn kindForFrame(module: []const u8, name: []const u8) Kind {
    if (!std.mem.eql(u8, module, "main")) return kindForModule(module);
    return if (isPlatformMain(name)) .platform else .roc;
}

pub fn isPlatformMain(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "roc_star_")) return true;
    const bare = if (std.mem.startsWith(u8, name, "main.")) name[5..] else name;
    for (platform_main_functions) |f| if (std.mem.eql(u8, bare, f)) return true;
    // A closure: `main:LINE#N`.
    if (std.mem.startsWith(u8, name, "main:")) {
        const end = std.mem.indexOfScalar(u8, name, '#') orelse name.len;
        const line = std.fmt.parseInt(u32, name[5..end], 10) catch return false;
        for (platform_main_lines) |l| if (l == line) return true;
    }
    return false;
}

test "platform main functions match platform/main.roc" {
    const a = std.testing.allocator;
    const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "platform/main.roc", a, .limited(1 << 20)) catch return error.SkipZigTest;
    defer a.free(text);
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        number += 1;
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '#') continue;
        const eq = std.mem.indexOf(u8, line, " = ") orelse continue;
        const name = line[0..eq];
        if (std.mem.indexOfAny(u8, name, " :") != null) continue;
        try std.testing.expect(isPlatformMain(name));
        var on_line = false;
        for (platform_main_lines) |l| on_line = on_line or l == number;
        try std.testing.expect(on_line);
        found += 1;
    }
    try std.testing.expectEqual(platform_main_functions.len, found);
    try std.testing.expectEqual(platform_main_lines.len, found);
    try std.testing.expect(isPlatformMain("main:100#2"));
    try std.testing.expect(!isPlatformMain("main:18#1"));
    try std.testing.expect(!isPlatformMain("push"));
    try std.testing.expectEqual(Kind.roc, kindForFrame("main", "push"));
    try std.testing.expectEqual(Kind.platform, kindForFrame("Fuzz", "push"));
}

pub fn kindForModule(module: []const u8) Kind {
    if (std.mem.eql(u8, module, "Builtin")) return .builtin;
    if (std.mem.eql(u8, module, "<roc-generated>")) return .runtime;
    for (platform_modules) |m| if (std.mem.eql(u8, module, m)) return .platform;
    return .roc;
}

/// "./Fuzz" -> "Fuzz"; "/abs/path/Fuzz.roc" -> "Fuzz".
fn moduleFromFileName(name: []const u8) []const u8 {
    var s = name;
    if (std.mem.findScalarLast(u8, s, '/')) |i| s = s[i + 1 ..];
    if (std.mem.endsWith(u8, s, ".roc")) s = s[0 .. s.len - 4];
    return s;
}

fn isHashName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "roc__p") and name.len > 6;
}

// ---------------------------------------------------------------------------
// DWARF

const DW = struct {
    const TAG_compile_unit = 0x11;
    const TAG_inlined_subroutine = 0x1d;
    const TAG_subprogram = 0x2e;

    const AT_name = 0x03;
    const AT_stmt_list = 0x10;
    const AT_low_pc = 0x11;
    const AT_high_pc = 0x12;
    const AT_producer = 0x25;
    const AT_abstract_origin = 0x31;
    const AT_decl_file = 0x3a;
    const AT_decl_line = 0x3b;
    const AT_specification = 0x47;
    const AT_ranges = 0x55;
    const AT_call_file = 0x58;
    const AT_call_line = 0x59;
    const AT_linkage_name = 0x6e;
    const AT_MIPS_linkage_name = 0x2007;
    const AT_str_offsets_base = 0x72;
    const AT_addr_base = 0x73;
    const AT_rnglists_base = 0x74;
};

const AbbrevAttr = struct { at: u64, form: u64, implicit: i64 };
const Abbrev = struct { tag: u64, children: bool, attrs: []const AbbrevAttr };

const ValKind = enum { none, uint, sint, addr, addrx, str, strp, line_strp, strx, ref, sec_offset, rnglistx, block, flag };
const Val = struct {
    kind: ValKind = .none,
    u: u64 = 0,
    s: []const u8 = "",
};

const Cu = struct {
    offset: u64, // of the unit header in .debug_info
    end: u64,
    version: u16,
    is64: bool,
    addr_size: u8,
    low_pc: u64 = 0,
    str_offsets_base: u64 = 8,
    addr_base: u64 = 8,
    rnglists_base: u64 = 0,
    /// Module names by file index (DWARF 4: index 0 unused).
    files: []const []const u8 = &.{},
};

/// Abstract function info, keyed by DIE offset.
const RawSub = struct {
    cu: u32,
    name: []const u8 = "",
    linkage: []const u8 = "",
    decl_file: u32 = 0,
    decl_line: u32 = 0,
    has_decl_file: bool = false,
    origin: u64 = std.math.maxInt(u64),
};

const ResolvedFunc = struct {
    display: []const u8,
    linkage: []const u8,
    module: []const u8,
    decl_line: u32,
    /// Hash-only name with no declaration file: named later from the line
    /// rows where it is the innermost frame.
    anonymous: bool = false,
};

const Node = struct {
    func: u32, // index into DwarfIndex.funcs
    parent: u32, // node index or `none`
    call_module: []const u8,
    call_line: u32,
    inlined: bool,
};

const Row = struct {
    addr: u64,
    line: u32,
    module: []const u8,
    end_sequence: bool,
    seq: u32,
};

const PcRange = struct { lo: u64, hi: u64 };

const DwarfIndex = struct {
    funcs: []const ResolvedFunc = &.{},
    nodes: []const Node = &.{},
    /// Partition of Roc code: segment i covers [seg_start[i], seg_start[i+1])
    /// and maps to the innermost node `seg_node[i]` (or `none`).
    seg_start: []const u64 = &.{},
    seg_node: []const u32 = &.{},
    /// Sorted line rows (all Roc CUs).
    rows: []const Row = &.{},
    /// Sorted, merged Roc CU address ranges.
    cu_ranges: []const PcRange = &.{},
    functions: []const Function = &.{},

    fn inRocCu(d: *const DwarfIndex, addr: u64) bool {
        var lo: usize = 0;
        var hi: usize = d.cu_ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (d.cu_ranges[mid].lo <= addr) lo = mid + 1 else hi = mid;
        }
        return lo > 0 and addr < d.cu_ranges[lo - 1].hi;
    }

    fn nodeAt(d: *const DwarfIndex, addr: u64) u32 {
        var lo: usize = 0;
        var hi: usize = d.seg_start.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (d.seg_start[mid] <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return none;
        return d.seg_node[lo - 1];
    }

    fn rowAt(d: *const DwarfIndex, addr: u64) ?*const Row {
        var lo: usize = 0;
        var hi: usize = d.rows.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (d.rows[mid].addr <= addr) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const r = &d.rows[lo - 1];
        return if (r.end_sequence) null else r;
    }

    fn resolve(d: *const DwarfIndex, addr: u64, out: *[max_frames_per_pc]Frame) usize {
        var loc_module: []const u8 = "";
        var loc_line: u32 = 0;
        if (d.rowAt(addr)) |r| {
            loc_module = r.module;
            loc_line = r.line;
        }
        var n = d.nodeAt(addr);
        var i: usize = 0;
        if (n == none) {
            // Roc CU code outside any subprogram DIE.
            out[0] = .{ .name = "<roc code>", .module = loc_module, .line = loc_line, .kind = kindForFrame(loc_module, ""), .inlined = false };
            return 1;
        }
        while (n != none and i < max_frames_per_pc) : (i += 1) {
            const node = d.nodes[n];
            const f = d.funcs[node.func];
            const module = if (loc_module.len != 0) loc_module else f.module;
            out[i] = .{ .name = f.display, .module = module, .line = loc_line, .kind = kindForFrame(module, f.display), .inlined = node.inlined };
            loc_module = node.call_module;
            loc_line = node.call_line;
            n = node.parent;
        }
        return i;
    }

    fn linkageChain(d: *const DwarfIndex, addr: u64, out: *[max_frames_per_pc][]const u8) [][]const u8 {
        if (!d.inRocCu(addr)) return out[0..0];
        var n = d.nodeAt(addr);
        var i: usize = 0;
        while (n != none and i < max_frames_per_pc) : (i += 1) {
            out[i] = d.funcs[d.nodes[n].func].linkage;
            n = d.nodes[n].parent;
        }
        return out[0..i];
    }

    fn build(a: Allocator, sec: DwarfSections) !DwarfIndex {
        if (sec.info.len == 0 or sec.abbrev.len == 0) return .{};
        var b: Builder = .{ .a = a, .sec = sec };
        try b.run();
        return b.finish();
    }
};

const RawNode = struct {
    die: u64, // DIE to resolve the function from (self for concrete, origin for inlined)
    cu: u32,
    parent: u32,
    depth: u16,
    call_file: u32,
    call_line: u32,
    inlined: bool,
};
const RawRange = struct { lo: u64, hi: u64, node: u32, depth: u16 };

const Builder = struct {
    a: Allocator,
    sec: DwarfSections,
    cus: std.ArrayList(Cu) = .empty,
    subs: std.AutoHashMapUnmanaged(u64, RawSub) = .empty,
    raw_nodes: std.ArrayList(RawNode) = .empty,
    ranges: std.ArrayList(RawRange) = .empty,
    cu_ranges: std.ArrayList(PcRange) = .empty,
    rows: std.ArrayList(Row) = .empty,
    abbrev_cache: std.AutoHashMapUnmanaged(u64, std.AutoHashMapUnmanaged(u64, Abbrev)) = .empty,

    fn run(b: *Builder) !void {
        var r: Reader = .{ .buf = b.sec.info };
        while (r.pos + 4 <= r.buf.len) {
            const unit_off = r.pos;
            const len, const is64 = try r.unitLength();
            const body = r.pos;
            const end = body + len;
            if (len == 0 or end > r.buf.len) break;
            const version = try r.int(u16);
            var addr_size: u8 = 8;
            var abbrev_off: u64 = 0;
            var ok = true;
            if (version >= 2 and version <= 4) {
                abbrev_off = try r.offset(is64);
                addr_size = try r.byte();
            } else if (version == 5) {
                const ut = try r.byte();
                addr_size = try r.byte();
                abbrev_off = try r.offset(is64);
                if (ut == 0x04 or ut == 0x05) try r.skip(8) // skeleton / split_compile: dwo_id
                else if (ut != 0x01) ok = false; // type and partial units: skip
            } else ok = false;
            if (ok) b.unit(&r, unit_off, end, version, is64, addr_size, abbrev_off) catch {};
            r.pos = @intCast(end);
        }
    }

    fn abbrevTable(b: *Builder, off: u64) !*std.AutoHashMapUnmanaged(u64, Abbrev) {
        const gop = try b.abbrev_cache.getOrPut(b.a, off);
        if (gop.found_existing) return gop.value_ptr;
        gop.value_ptr.* = .empty;
        var r: Reader = .{ .buf = b.sec.abbrev, .pos = @intCast(off) };
        while (true) {
            const code = try r.uleb();
            if (code == 0) break;
            const tag = try r.uleb();
            const children = (try r.byte()) != 0;
            var attrs: std.ArrayList(AbbrevAttr) = .empty;
            while (true) {
                const at = try r.uleb();
                const form = try r.uleb();
                if (at == 0 and form == 0) break;
                const implicit: i64 = if (form == 0x21) try r.sleb() else 0;
                try attrs.append(b.a, .{ .at = at, .form = form, .implicit = implicit });
            }
            try gop.value_ptr.put(b.a, code, .{ .tag = tag, .children = children, .attrs = attrs.items });
        }
        return gop.value_ptr;
    }

    fn readVal(_: *const Builder, r: *Reader, form_in: u64, implicit: i64, cu: *const Cu) !Val {
        var form = form_in;
        if (form == 0x16) form = try r.uleb(); // indirect
        return switch (form) {
            0x01 => .{ .kind = .addr, .u = try r.address(cu.addr_size) },
            0x0b => .{ .kind = .uint, .u = try r.byte() },
            0x05 => .{ .kind = .uint, .u = try r.int(u16) },
            0x06 => .{ .kind = .uint, .u = try r.int(u32) },
            0x07 => .{ .kind = .uint, .u = try r.int(u64) },
            0x1e => blk: {
                try r.skip(16);
                break :blk .{};
            },
            0x0d => .{ .kind = .sint, .u = @bitCast(try r.sleb()) },
            0x0f => .{ .kind = .uint, .u = try r.uleb() },
            0x21 => .{ .kind = .sint, .u = @bitCast(implicit) },
            0x08 => .{ .kind = .str, .s = try r.cstr() },
            0x0e => .{ .kind = .strp, .u = try r.offset(cu.is64) },
            0x1f => .{ .kind = .line_strp, .u = try r.offset(cu.is64) },
            0x1a, 0x1f02 => .{ .kind = .strx, .u = try r.uleb() },
            0x25 => .{ .kind = .strx, .u = try r.byte() },
            0x26 => .{ .kind = .strx, .u = try r.int(u16) },
            0x27 => blk: {
                const lo = try r.int(u16);
                const hi = try r.byte();
                break :blk .{ .kind = .strx, .u = lo | (@as(u64, hi) << 16) };
            },
            0x28 => .{ .kind = .strx, .u = try r.int(u32) },
            0x1b, 0x1f01 => .{ .kind = .addrx, .u = try r.uleb() },
            0x29 => .{ .kind = .addrx, .u = try r.byte() },
            0x2a => .{ .kind = .addrx, .u = try r.int(u16) },
            0x2b => blk: {
                const lo = try r.int(u16);
                const hi = try r.byte();
                break :blk .{ .kind = .addrx, .u = lo | (@as(u64, hi) << 16) };
            },
            0x2c => .{ .kind = .addrx, .u = try r.int(u32) },
            0x0c => .{ .kind = .flag, .u = try r.byte() },
            0x19 => .{ .kind = .flag, .u = 1 },
            0x11 => .{ .kind = .ref, .u = cu.offset + try r.byte() },
            0x12 => .{ .kind = .ref, .u = cu.offset + try r.int(u16) },
            0x13 => .{ .kind = .ref, .u = cu.offset + try r.int(u32) },
            0x14 => .{ .kind = .ref, .u = cu.offset + try r.int(u64) },
            0x15 => .{ .kind = .ref, .u = cu.offset + try r.uleb() },
            0x10 => .{ .kind = .ref, .u = if (cu.version <= 2) try r.address(cu.addr_size) else try r.offset(cu.is64) },
            0x20 => blk: {
                try r.skip(8);
                break :blk .{};
            },
            0x1c => blk: {
                try r.skip(4);
                break :blk .{};
            },
            0x24 => blk: {
                try r.skip(8);
                break :blk .{};
            },
            0x1d, 0x1f20, 0x1f21 => blk: {
                _ = try r.offset(cu.is64);
                break :blk .{};
            },
            0x17 => .{ .kind = .sec_offset, .u = try r.offset(cu.is64) },
            0x22 => blk: {
                _ = try r.uleb();
                break :blk .{};
            },
            0x23 => .{ .kind = .rnglistx, .u = try r.uleb() },
            0x18, 0x09 => blk: {
                const n = try r.uleb();
                const s = r.buf[r.pos..][0..@min(n, r.buf.len - r.pos)];
                try r.skip(n);
                break :blk .{ .kind = .block, .s = s };
            },
            0x0a => blk: {
                const n = try r.byte();
                try r.skip(n);
                break :blk .{ .kind = .block };
            },
            0x03 => blk: {
                const n = try r.int(u16);
                try r.skip(n);
                break :blk .{ .kind = .block };
            },
            0x04 => blk: {
                const n = try r.int(u32);
                try r.skip(n);
                break :blk .{ .kind = .block };
            },
            else => error.InvalidDebugInfo,
        };
    }

    fn str(b: *const Builder, v: Val, cu: *const Cu) []const u8 {
        return switch (v.kind) {
            .str => v.s,
            .strp => cstrAt(b.sec.str, v.u),
            .line_strp => cstrAt(b.sec.line_str, v.u),
            .strx => blk: {
                const esz: u64 = if (cu.is64) 8 else 4;
                const off = cu.str_offsets_base + v.u * esz;
                if (off + esz > b.sec.str_offsets.len) break :blk "";
                const o = if (cu.is64)
                    std.mem.readInt(u64, b.sec.str_offsets[@intCast(off)..][0..8], .little)
                else
                    std.mem.readInt(u32, b.sec.str_offsets[@intCast(off)..][0..4], .little);
                break :blk cstrAt(b.sec.str, o);
            },
            else => "",
        };
    }

    fn addrOf(b: *const Builder, v: Val, cu: *const Cu) ?u64 {
        return switch (v.kind) {
            .addr => v.u,
            .addrx => blk: {
                const off = cu.addr_base + v.u * cu.addr_size;
                if (off + cu.addr_size > b.sec.addr.len) break :blk null;
                var r: Reader = .{ .buf = b.sec.addr, .pos = @intCast(off) };
                break :blk r.address(cu.addr_size) catch null;
            },
            else => null,
        };
    }

    /// Appends the DIE's PC ranges (from low/high pc or DW_AT_ranges).
    fn dieRanges(b: *Builder, cu: *const Cu, low: ?Val, high: ?Val, ranges: ?Val, out: *std.ArrayList(PcRange)) !void {
        out.clearRetainingCapacity();
        if (low) |lv| {
            if (b.addrOf(lv, cu)) |lo| {
                if (high) |hv| {
                    const hi: u64 = switch (hv.kind) {
                        .addr, .addrx => b.addrOf(hv, cu) orelse return,
                        .uint, .sint => lo +% hv.u,
                        else => return,
                    };
                    if (hi > lo) try out.append(b.a, .{ .lo = lo, .hi = hi });
                    return;
                }
            }
        }
        const rv = ranges orelse return;
        if (cu.version < 5) {
            if (rv.kind != .sec_offset and rv.kind != .uint) return;
            var r: Reader = .{ .buf = b.sec.ranges, .pos = @intCast(@min(rv.u, b.sec.ranges.len)) };
            var base = cu.low_pc;
            const max: u64 = if (cu.addr_size == 8) std.math.maxInt(u64) else std.math.maxInt(u32);
            while (true) {
                const s = r.address(cu.addr_size) catch return;
                const e = r.address(cu.addr_size) catch return;
                if (s == 0 and e == 0) return;
                if (s == max) {
                    base = e;
                    continue;
                }
                if (e > s) try out.append(b.a, .{ .lo = base +% s, .hi = base +% e });
            }
        }
        // DWARF 5 range lists.
        var off: u64 = rv.u;
        if (rv.kind == .rnglistx) {
            const esz: u64 = if (cu.is64) 8 else 4;
            const p = cu.rnglists_base + rv.u * esz;
            if (p + esz > b.sec.rnglists.len) return;
            var rr: Reader = .{ .buf = b.sec.rnglists, .pos = @intCast(p) };
            off = cu.rnglists_base + (rr.offset(cu.is64) catch return);
        } else if (rv.kind != .sec_offset) return;
        var r: Reader = .{ .buf = b.sec.rnglists, .pos = @intCast(@min(off, b.sec.rnglists.len)) };
        var base = cu.low_pc;
        while (true) {
            const kind = r.byte() catch return;
            switch (kind) {
                0 => return,
                1 => base = b.addrOf(.{ .kind = .addrx, .u = r.uleb() catch return }, cu) orelse return,
                2 => {
                    const s = b.addrOf(.{ .kind = .addrx, .u = r.uleb() catch return }, cu) orelse return;
                    const e = b.addrOf(.{ .kind = .addrx, .u = r.uleb() catch return }, cu) orelse return;
                    if (e > s) try out.append(b.a, .{ .lo = s, .hi = e });
                },
                3 => {
                    const s = b.addrOf(.{ .kind = .addrx, .u = r.uleb() catch return }, cu) orelse return;
                    const l = r.uleb() catch return;
                    if (l > 0) try out.append(b.a, .{ .lo = s, .hi = s + l });
                },
                4 => {
                    const s = r.uleb() catch return;
                    const e = r.uleb() catch return;
                    if (e > s) try out.append(b.a, .{ .lo = base + s, .hi = base + e });
                },
                5 => base = r.address(cu.addr_size) catch return,
                6 => {
                    const s = r.address(cu.addr_size) catch return;
                    const e = r.address(cu.addr_size) catch return;
                    if (e > s) try out.append(b.a, .{ .lo = s, .hi = e });
                },
                7 => {
                    const s = r.address(cu.addr_size) catch return;
                    const l = r.uleb() catch return;
                    if (l > 0) try out.append(b.a, .{ .lo = s, .hi = s + l });
                },
                else => return,
            }
        }
    }

    fn unit(b: *Builder, r: *Reader, unit_off: u64, end: u64, version: u16, is64: bool, addr_size: u8, abbrev_off: u64) !void {
        const table = try b.abbrevTable(abbrev_off);
        var cu: Cu = .{ .offset = unit_off, .end = end, .version = version, .is64 = is64, .addr_size = addr_size };
        const cu_index: u32 = @intCast(b.cus.items.len);

        var stack: [512]u32 = undefined; // innermost node per open DIE level
        var stack_len: usize = 0;
        var depth_nodes: u16 = 0;
        var node_depth_stack: [512]u16 = undefined;
        var tmp_ranges: std.ArrayList(PcRange) = .empty;
        var first = true;

        while (r.pos < end) {
            const die_off: u64 = r.pos;
            const code = try r.uleb();
            if (code == 0) {
                if (stack_len > 0) stack_len -= 1;
                continue;
            }
            const ab = table.get(code) orelse return error.InvalidDebugInfo;

            var name: ?Val = null;
            var linkage: ?Val = null;
            var low: ?Val = null;
            var high: ?Val = null;
            var ranges: ?Val = null;
            var origin: ?Val = null;
            var decl_file: ?Val = null;
            var decl_line: ?Val = null;
            var call_file: ?Val = null;
            var call_line: ?Val = null;
            var producer: ?Val = null;
            var stmt_list: ?Val = null;
            for (ab.attrs) |at| {
                const v = try b.readVal(r, at.form, at.implicit, &cu);
                switch (at.at) {
                    DW.AT_name => name = v,
                    DW.AT_linkage_name, DW.AT_MIPS_linkage_name => linkage = v,
                    DW.AT_low_pc => low = v,
                    DW.AT_high_pc => high = v,
                    DW.AT_ranges => ranges = v,
                    DW.AT_abstract_origin, DW.AT_specification => origin = v,
                    DW.AT_decl_file => decl_file = v,
                    DW.AT_decl_line => decl_line = v,
                    DW.AT_call_file => call_file = v,
                    DW.AT_call_line => call_line = v,
                    DW.AT_producer => producer = v,
                    DW.AT_stmt_list => stmt_list = v,
                    DW.AT_str_offsets_base => cu.str_offsets_base = v.u,
                    DW.AT_addr_base => cu.addr_base = v.u,
                    DW.AT_rnglists_base => cu.rnglists_base = v.u,
                    else => {},
                }
            }

            var this_node: u32 = if (stack_len > 0) stack[stack_len - 1] else none;
            var this_depth: u16 = if (stack_len > 0) node_depth_stack[stack_len - 1] else 0;

            if (first) {
                first = false;
                if (ab.tag != DW.TAG_compile_unit) return; // not a compile unit we index
                const prod = if (producer) |p| b.str(p, &cu) else "";
                if (!std.mem.startsWith(u8, prod, "roc")) return; // only Roc compile units
                if (low) |lv| cu.low_pc = b.addrOf(lv, &cu) orelse 0;
                try b.dieRanges(&cu, low, high, ranges, &tmp_ranges);
                try b.cu_ranges.appendSlice(b.a, tmp_ranges.items);
                if (stmt_list) |sl| cu.files = try b.lineProgram(sl.u, &cu);
            } else if (ab.tag == DW.TAG_subprogram or ab.tag == DW.TAG_inlined_subroutine) {
                const inlined = ab.tag == DW.TAG_inlined_subroutine;
                if (!inlined) {
                    try b.subs.put(b.a, die_off, .{
                        .cu = cu_index,
                        .name = if (name) |v| b.str(v, &cu) else "",
                        .linkage = if (linkage) |v| b.str(v, &cu) else "",
                        .decl_file = if (decl_file) |v| @truncate(v.u) else 0,
                        .has_decl_file = decl_file != null,
                        .decl_line = if (decl_line) |v| @truncate(v.u) else 0,
                        .origin = if (origin) |v| (if (v.kind == .ref) v.u else std.math.maxInt(u64)) else std.math.maxInt(u64),
                    });
                }
                try b.dieRanges(&cu, low, high, ranges, &tmp_ranges);
                if (tmp_ranges.items.len != 0) {
                    const resolve_from: u64 = if (inlined)
                        (if (origin) |v| v.u else die_off)
                    else
                        die_off;
                    const idx: u32 = @intCast(b.raw_nodes.items.len);
                    const depth: u16 = if (this_node == none) 0 else this_depth + 1;
                    try b.raw_nodes.append(b.a, .{
                        .die = resolve_from,
                        .cu = cu_index,
                        .parent = this_node,
                        .depth = depth,
                        .call_file = if (call_file) |v| @truncate(v.u) else 0,
                        .call_line = if (call_line) |v| @truncate(v.u) else 0,
                        .inlined = inlined,
                    });
                    for (tmp_ranges.items) |pr| try b.ranges.append(b.a, .{ .lo = pr.lo, .hi = pr.hi, .node = idx, .depth = depth });
                    this_node = idx;
                    this_depth = depth;
                }
            }
            if (ab.children) {
                if (stack_len >= stack.len) return error.InvalidDebugInfo;
                stack[stack_len] = this_node;
                node_depth_stack[stack_len] = this_depth;
                stack_len += 1;
            }
        }
        _ = &depth_nodes;
        try b.cus.append(b.a, cu);
    }

    /// Parses one line program (DWARF 2-5) and appends its rows; returns the
    /// module name for each file index.
    fn lineProgram(b: *Builder, off: u64, cu: *const Cu) ![]const []const u8 {
        if (off >= b.sec.line.len) return &.{};
        var r: Reader = .{ .buf = b.sec.line, .pos = @intCast(off) };
        const len, const is64 = try r.unitLength();
        const end = r.pos + len;
        if (end > r.buf.len) return error.InvalidDebugInfo;
        const version = try r.int(u16);
        if (version < 2 or version > 5) return &.{};
        var addr_size = cu.addr_size;
        if (version == 5) {
            addr_size = try r.byte();
            _ = try r.byte(); // segment selector size
        }
        const header_len = try r.offset(is64);
        const prog_start = r.pos + header_len;
        const min_inst = try r.byte();
        if (version >= 4) _ = try r.byte(); // max ops per inst (VLIW only)
        const default_is_stmt = (try r.byte()) != 0;
        _ = default_is_stmt;
        const line_base: i8 = @bitCast(try r.byte());
        const line_range = try r.byte();
        const opcode_base = try r.byte();
        if (line_range == 0 or opcode_base == 0) return error.InvalidDebugInfo;
        const std_lens = r.buf[r.pos..][0 .. opcode_base - 1];
        try r.skip(opcode_base - 1);

        var files: std.ArrayList([]const u8) = .empty;
        if (version < 5) {
            while (true) { // include directories
                const s = try r.cstr();
                if (s.len == 0) break;
            }
            try files.append(b.a, ""); // index 0 is unused before DWARF 5
            while (true) {
                const s = try r.cstr();
                if (s.len == 0) break;
                _ = try r.uleb();
                _ = try r.uleb();
                _ = try r.uleb();
                try files.append(b.a, moduleFromFileName(s));
            }
        } else {
            // Directory and file entry formats.
            const dfmt_count = try r.byte();
            var dfmt: [16][2]u64 = undefined;
            if (dfmt_count > dfmt.len) return error.InvalidDebugInfo;
            for (0..dfmt_count) |k| dfmt[k] = .{ try r.uleb(), try r.uleb() };
            const ndirs = try r.uleb();
            const lcu: Cu = .{ .offset = 0, .end = 0, .version = 5, .is64 = is64, .addr_size = addr_size, .str_offsets_base = cu.str_offsets_base };
            for (0..ndirs) |_| for (dfmt[0..dfmt_count]) |f| {
                _ = try b.readVal(&r, f[1], 0, &lcu);
            };
            const ffmt_count = try r.byte();
            var ffmt: [16][2]u64 = undefined;
            if (ffmt_count > ffmt.len) return error.InvalidDebugInfo;
            for (0..ffmt_count) |k| ffmt[k] = .{ try r.uleb(), try r.uleb() };
            const nfiles = try r.uleb();
            for (0..nfiles) |_| {
                var fname: []const u8 = "";
                for (ffmt[0..ffmt_count]) |f| {
                    const v = try b.readVal(&r, f[1], 0, &lcu);
                    if (f[0] == 1) fname = b.str(v, &lcu); // DW_LNCT_path
                }
                try files.append(b.a, moduleFromFileName(fname));
            }
        }

        r.pos = @intCast(prog_start);
        const seq_base: u32 = @intCast(b.rows.items.len);
        var seq: u32 = seq_base;
        var addr: u64 = 0;
        var file: u64 = 1;
        var line: i64 = 1;
        const fileName = struct {
            fn get(fs: []const []const u8, i: u64) []const u8 {
                return if (i < fs.len) fs[@intCast(i)] else "";
            }
        }.get;
        while (r.pos < end) {
            const op = try r.byte();
            if (op >= opcode_base) {
                const adj = op - opcode_base;
                addr += @as(u64, adj / line_range) * min_inst;
                line += line_base + @as(i64, adj % line_range);
                try b.rows.append(b.a, .{ .addr = addr, .line = @intCast(@max(line, 0)), .module = fileName(files.items, file), .end_sequence = false, .seq = seq });
            } else switch (op) {
                0 => {
                    const n = try r.uleb();
                    const sub_start = r.pos;
                    if (n == 0) continue;
                    const sub = try r.byte();
                    switch (sub) {
                        1 => {
                            try b.rows.append(b.a, .{ .addr = addr, .line = @intCast(@max(line, 0)), .module = fileName(files.items, file), .end_sequence = true, .seq = seq });
                            seq += 1;
                            addr = 0;
                            file = 1;
                            line = 1;
                        },
                        2 => addr = try r.address(addr_size),
                        else => {},
                    }
                    r.pos = sub_start;
                    try r.skip(n);
                },
                1 => try b.rows.append(b.a, .{ .addr = addr, .line = @intCast(@max(line, 0)), .module = fileName(files.items, file), .end_sequence = false, .seq = seq }),
                2 => addr += (try r.uleb()) * min_inst,
                3 => line += try r.sleb(),
                4 => file = try r.uleb(),
                5 => _ = try r.uleb(),
                6, 7, 10, 11 => {},
                8 => addr += @as(u64, (255 - opcode_base) / line_range) * min_inst,
                9 => addr += try r.int(u16),
                12 => _ = try r.uleb(),
                else => for (0..std_lens[op - 1]) |_| {
                    _ = try r.uleb();
                },
            }
        }
        return files.items;
    }

    fn resolveFunc(b: *Builder, die: u64) ResolvedFunc {
        var name: []const u8 = "";
        var linkage: []const u8 = "";
        var module: []const u8 = "";
        var decl_line: u32 = 0;
        var off = die;
        var hops: usize = 0;
        while (hops < 8) : (hops += 1) {
            const s = b.subs.get(off) orelse break;
            if (name.len == 0) name = s.name;
            if (linkage.len == 0) linkage = s.linkage;
            if (module.len == 0 and s.has_decl_file) {
                const files = b.cus.items[s.cu].files;
                if (s.decl_file < files.len) module = files[s.decl_file];
            }
            if (decl_line == 0) decl_line = s.decl_line;
            if (s.origin == std.math.maxInt(u64)) break;
            off = s.origin;
        }
        if (name.len == 0) name = linkage;
        if (module.len == 0) module = modulePrefix(name);
        var display = name;
        if (display.len == 0) display = "<anonymous roc function>";
        const anonymous = isHashName(display) and module.len == 0;
        if (isHashName(display)) {
            const hash = display[6..@min(display.len, 12)];
            display = if (module.len != 0 and decl_line != 0)
                std.fmt.allocPrint(b.a, "{s}:{d}#{s}", .{ module, decl_line, hash }) catch display
            else if (module.len != 0)
                std.fmt.allocPrint(b.a, "{s}#{s}", .{ module, hash }) catch display
            else
                display;
        }
        return .{ .display = display, .linkage = if (linkage.len != 0) linkage else name, .module = module, .decl_line = decl_line, .anonymous = anonymous };
    }

    /// Closures are named `Module:LINE#HASH` after their linkage name, whose
    /// hash changes with every build. Give them `#1`, `#2`... instead, in
    /// order of linkage name among those with the same `Module:LINE`, so a
    /// closure keeps its name across builds when its line does.
    fn stableClosureNames(a: Allocator, funcs: []ResolvedFunc) !void {
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (funcs, 0..) |f, i| {
            const at = std.mem.lastIndexOfScalar(u8, f.display, '#') orelse continue;
            if (at == 0) continue;
            const e = try groups.getOrPut(a, f.display[0..at]);
            if (!e.found_existing) e.value_ptr.* = .empty;
            try e.value_ptr.append(a, i);
        }
        for (groups.keys(), groups.values()) |prefix, members| {
            std.mem.sort(usize, members.items, funcs, struct {
                fn less(fs: []ResolvedFunc, x: usize, y: usize) bool {
                    return std.mem.order(u8, fs[x].linkage, fs[y].linkage) == .lt;
                }
            }.less);
            for (members.items, 1..) |i, ordinal| funcs[i].display = try std.fmt.allocPrint(a, "{s}#{d}", .{ prefix, ordinal });
        }
    }

    fn finish(b: *Builder) !DwarfIndex {
        const a = b.a;
        // Resolve functions, deduplicated by the DIE they were resolved from.
        var func_by_die: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        var funcs: std.ArrayList(ResolvedFunc) = .empty;
        const nodes = try a.alloc(Node, b.raw_nodes.items.len);
        for (b.raw_nodes.items, nodes) |rn, *n| {
            const gop = try func_by_die.getOrPut(a, rn.die);
            if (!gop.found_existing) {
                gop.value_ptr.* = @intCast(funcs.items.len);
                try funcs.append(a, b.resolveFunc(rn.die));
            }
            const files = b.cus.items[@min(rn.cu, b.cus.items.len -| 1)].files;
            n.* = .{
                .func = gop.value_ptr.*,
                .parent = rn.parent,
                .call_module = if (rn.call_file < files.len) files[rn.call_file] else "",
                .call_line = rn.call_line,
                .inlined = rn.inlined,
            };
        }

        // Line rows: by address; at equal addresses an end_sequence comes
        // first so the row that starts the next sequence wins; otherwise keep
        // program order (the last row at an address is the one that applies).
        std.mem.sort(Row, b.rows.items, {}, struct {
            fn lt(_: void, x: Row, y: Row) bool {
                if (x.addr != y.addr) return x.addr < y.addr;
                if (x.end_sequence != y.end_sequence) return x.end_sequence;
                return x.seq < y.seq;
            }
        }.lt);
        // std.mem.sort is stable (block sort), so rows within a sequence keep order.

        // Paint ranges onto elementary segments, shallowest first, so each
        // segment ends up mapped to its innermost node.
        var bounds: std.ArrayList(u64) = .empty;
        for (b.ranges.items) |rg| {
            try bounds.append(a, rg.lo);
            try bounds.append(a, rg.hi);
        }
        std.mem.sort(u64, bounds.items, {}, std.sort.asc(u64));
        var m: usize = 0;
        for (bounds.items) |x| {
            if (m == 0 or bounds.items[m - 1] != x) {
                bounds.items[m] = x;
                m += 1;
            }
        }
        const bnd = bounds.items[0..m];
        const paint = try a.alloc(u32, m);
        @memset(paint, none);
        std.mem.sort(RawRange, b.ranges.items, {}, struct {
            fn lt(_: void, x: RawRange, y: RawRange) bool {
                return x.depth < y.depth;
            }
        }.lt);
        for (b.ranges.items) |rg| {
            var i = lowerBound(bnd, rg.lo);
            while (i < m and bnd[i] < rg.hi) : (i += 1) paint[i] = rg.node;
        }
        // Name hash-only functions that lack a declaration file after the
        // module and first line of their own code: "Fuzz:~443#b3bd50" ("~":
        // the line is inferred). Evidence: the line row at each segment where
        // the function is innermost, and the call sites of functions inlined
        // into it (call_file/call_line lie in the caller's body). The row at
        // the function's entry is its own code, so its module wins; else the
        // module with the most evidence. Code inlined without an inline
        // record carries its own module's rows, and a closure of
        // BenchSolver that inlines Solver code would otherwise be named after
        // Solver. "<roc-generated>" and line 0 only count when nothing else
        // exists.
        const Evidence = struct { count: u32 = 0, min_line: u32 = 0 };
        const EvKey = struct { func: u32, module: usize, len: usize };
        var evidence: std.AutoHashMapUnmanaged(EvKey, Evidence) = .empty;
        const addEvidence = struct {
            fn add(gpa: Allocator, ev: *std.AutoHashMapUnmanaged(EvKey, Evidence), fs: []const ResolvedFunc, fi: u32, module: []const u8, line: u32, entry: bool) !void {
                if (!fs[fi].anonymous or module.len == 0) return;
                const gop = try ev.getOrPut(gpa, .{ .func = fi, .module = @intFromPtr(module.ptr), .len = module.len });
                if (!gop.found_existing) gop.value_ptr.* = .{};
                const weight: u32 = if (std.mem.eql(u8, module, "<roc-generated>")) 1 else if (line == 0) 2 else if (entry) 1 << 30 else 1000;
                gop.value_ptr.count += weight;
                if (line != 0 and (gop.value_ptr.min_line == 0 or line < gop.value_ptr.min_line)) gop.value_ptr.min_line = line;
            }
        }.add;
        {
            var tmp: DwarfIndex = .{ .rows = b.rows.items };
            const entered = try a.alloc(bool, funcs.items.len);
            @memset(entered, false);
            for (bnd, paint) |x, pn| {
                if (pn == none) continue;
                const row = tmp.rowAt(x) orelse continue;
                const fi = nodes[pn].func;
                // The lowest address of a function not inlined: its entry.
                const entry = !nodes[pn].inlined and !entered[fi];
                if (!nodes[pn].inlined) entered[fi] = true;
                try addEvidence(a, &evidence, funcs.items, fi, row.module, row.line, entry);
            }
            for (nodes) |n| {
                if (n.parent == none or !n.inlined) continue;
                try addEvidence(a, &evidence, funcs.items, nodes[n.parent].func, n.call_module, n.call_line, false);
            }
            tmp = .{};
        }
        const best = try a.alloc(?struct { module: []const u8, line: u32, count: u32 }, funcs.items.len);
        @memset(best, null);
        var ev_it = evidence.iterator();
        while (ev_it.next()) |e| {
            const k = e.key_ptr.*;
            const module = @as([*]const u8, @ptrFromInt(k.module))[0..k.len];
            if (best[k.func] == null or e.value_ptr.count > best[k.func].?.count)
                best[k.func] = .{ .module = module, .line = e.value_ptr.min_line, .count = e.value_ptr.count };
        }
        for (funcs.items, best) |*f, bst| {
            const got = bst orelse continue;
            const hash = f.linkage[6..@min(f.linkage.len, 12)];
            f.module = got.module;
            f.display = if (got.line != 0)
                try std.fmt.allocPrint(a, "{s}:~{d}#{s}", .{ got.module, got.line, hash })
            else
                try std.fmt.allocPrint(a, "{s}#{s}", .{ got.module, hash });
        }

        try stableClosureNames(a, funcs.items);

        var seg_start: std.ArrayList(u64) = .empty;
        var seg_node: std.ArrayList(u32) = .empty;
        for (bnd, paint) |x, p| {
            if (seg_node.items.len != 0 and seg_node.items[seg_node.items.len - 1] == p) continue;
            try seg_start.append(a, x);
            try seg_node.append(a, p);
        }

        // CU ranges, merged.
        std.mem.sort(PcRange, b.cu_ranges.items, {}, struct {
            fn lt(_: void, x: PcRange, y: PcRange) bool {
                return x.lo < y.lo;
            }
        }.lt);
        var merged: std.ArrayList(PcRange) = .empty;
        for (b.cu_ranges.items) |cr| {
            if (merged.items.len != 0 and cr.lo <= merged.items[merged.items.len - 1].hi) {
                const last = &merged.items[merged.items.len - 1];
                last.hi = @max(last.hi, cr.hi);
            } else try merged.append(a, cr);
        }

        // Out-of-line functions.
        var fn_lo = try a.alloc(u64, nodes.len);
        var fn_hi = try a.alloc(u64, nodes.len);
        @memset(fn_lo, std.math.maxInt(u64));
        @memset(fn_hi, 0);
        for (b.ranges.items) |rg| {
            fn_lo[rg.node] = @min(fn_lo[rg.node], rg.lo);
            fn_hi[rg.node] = @max(fn_hi[rg.node], rg.hi);
        }
        var functions: std.ArrayList(Function) = .empty;
        for (nodes, 0..) |n, i| {
            if (n.inlined) continue;
            const f = funcs.items[n.func];
            try functions.append(a, .{ .name = f.display, .module = f.module, .decl_line = f.decl_line, .low_pc = @intCast(fn_lo[i]), .high_pc = @intCast(fn_hi[i]) });
        }
        std.mem.sort(Function, functions.items, {}, struct {
            fn lt(_: void, x: Function, y: Function) bool {
                return x.low_pc < y.low_pc;
            }
        }.lt);

        return .{
            .funcs = funcs.items,
            .nodes = nodes,
            .seg_start = seg_start.items,
            .seg_node = seg_node.items,
            .rows = b.rows.items,
            .cu_ranges = merged.items,
            .functions = functions.items,
        };
    }
};

fn lowerBound(xs: []const u64, v: u64) usize {
    var lo: usize = 0;
    var hi: usize = xs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (xs[mid] < v) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// "Builtin.List.append" -> "Builtin"; "Fuzz.u64" -> "Fuzz"; "test!" -> "".
fn modulePrefix(name: []const u8) []const u8 {
    const dot = std.mem.findScalar(u8, name, '.') orelse return "";
    if (dot == 0 or !std.ascii.isUpper(name[0])) return "";
    return name[0..dot];
}

// ---------------------------------------------------------------------------
// Tests

test "uleb and sleb" {
    var r: Reader = .{ .buf = &.{ 0xe5, 0x8e, 0x26, 0x7f, 0x80, 0x7f } };
    try std.testing.expectEqual(@as(u64, 624485), try r.uleb());
    try std.testing.expectEqual(@as(i64, -1), try r.sleb());
    try std.testing.expectEqual(@as(i64, -128), try r.sleb());
}

test "demangle nested names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("fuzzer::Fuzzer::RunOne", try demangle(a, "_ZN6fuzzer6Fuzzer6RunOneEPKhmbPNS_9InputInfoEbPb"));
    try std.testing.expectEqualStrings("std::__1::vector::push_back", try demangle(a, "_ZNSt3__16vectorIhNS_9allocatorIhEEE9push_backERKh"));
    try std.testing.expectEqualStrings("fuzzer::Fuzzer::~Fuzzer", try demangle(a, "_ZN6fuzzer6FuzzerD2Ev"));
    try std.testing.expectEqualStrings("main", try demangle(a, "main"));
    try std.testing.expectEqualStrings("std::__1::utf8_to_utf16_length", try demangle(a, "_ZNSt3__1L20utf8_to_utf16_lengthEPKhS1_mmNS_12codecvt_modeE"));
    try std.testing.expectEqualStrings("std::__1::thread::thread", try demangle(a, "_ZNSt3__16threadC2B8ne210100IRFvPN6fuzzer6FuzzerEmEJRS4_RmETnNS_9enable_ifIXntsr7is_sameIu14__remove_cvrefIT_ES0_EE5valueEiE4typeELi0EEEOSA_DpOT0_"));
    try std.testing.expectEqualStrings("(anonymous namespace)::itanium_demangle::AbstractManglingParser::parseEncoding", try demangle(a, "_ZN12_GLOBAL__N_116itanium_demangle22AbstractManglingParserINS0_14ManglingParserINS_16DefaultAllocatorEEES3_E13parseEncodingEb"));
}

test "classify symbols" {
    try std.testing.expectEqual(Kind.host, classifySymbol("roc_alloc"));
    try std.testing.expectEqual(Kind.host, classifySymbol("LLVMFuzzerTestOneInput"));
    try std.testing.expectEqual(Kind.host, classifySymbol("fuzzer::Fuzzer::RunOne"));
    try std.testing.expectEqual(Kind.runtime, classifySymbol("roc_llvm_rc_decref_41"));
    try std.testing.expectEqual(Kind.runtime, classifySymbol("list.RocList.reallocate"));
    try std.testing.expectEqual(Kind.runtime, classifySymbol("memcpy"));
    try std.testing.expectEqual(Kind.host, classifySymbol("main.someHostFn"));
}

test "module kinds" {
    try std.testing.expectEqual(Kind.builtin, kindForModule("Builtin"));
    try std.testing.expectEqual(Kind.platform, kindForModule("Fuzz"));
    try std.testing.expectEqual(Kind.platform, kindForModule("Star"));
    try std.testing.expectEqual(Kind.roc, kindForModule("jsonRoundTrip"));
    try std.testing.expectEqualStrings("Fuzz", moduleFromFileName("./Fuzz"));
    try std.testing.expectEqualStrings("Fuzz", moduleFromFileName("/a/b/Fuzz.roc"));
    try std.testing.expectEqualStrings("Builtin", modulePrefix("Builtin.List.append"));
    try std.testing.expectEqualStrings("", modulePrefix("test!"));
}

test "openSelf resolves its own code through the symbol table" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var s = try Symbolizer.openSelf(std.testing.allocator);
    defer s.deinit();
    var frames: [max_frames_per_pc]Frame = undefined;
    const got = s.resolve(@intFromPtr(&selfTestAnchor), &frames);
    try std.testing.expect(got.len == 1);
    // Test binaries keep symbols; the name must mention the anchor.
    try std.testing.expect(std.mem.find(u8, got[0].name, "selfTestAnchor") != null);
}

noinline fn selfTestAnchor() callconv(.c) void {
    std.mem.doNotOptimizeAway(@as(u32, 1));
}
