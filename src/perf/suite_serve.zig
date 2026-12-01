//! Read-only endpoints over one suite database snapshot per request.

const std = @import("std");
const db = @import("../report_db.zig");
const serve = @import("serve.zig");

const Query = struct { key: []const u8, statement: [:0]const u8, requires_table: ?[]const u8 = null };
const eql = std.mem.eql;
const gpa = std.heap.c_allocator;
const profile_command = @import("profile_command.zig");
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

fn scoped(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT * FROM " ++ table ++ " WHERE target_id=?1 ORDER BY " ++ order };
}

fn forCases(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT detail.* FROM " ++ table ++ " AS detail JOIN bench_cases USING(case_id) WHERE target_id=?1 ORDER BY " ++ order };
}

fn forClaims(comptime key: []const u8, comptime table: []const u8, comptime order: []const u8) Query {
    return .{ .key = key, .statement = "SELECT detail.* FROM " ++ table ++ " AS detail JOIN solve_claims USING(claim_id) WHERE target_id=?1 ORDER BY " ++ order };
}

fn glyph(comptime key: []const u8, comptime select: []const u8, comptime order: []const u8) Query {
    return .{
        .key = key,
        .statement = "WITH points AS (" ++ select ++ "), ordered AS (" ++
            " SELECT *,row_number() OVER (PARTITION BY target_id ORDER BY " ++ order ++ ") AS pos," ++
            " count(*) OVER (PARTITION BY target_id) AS total FROM points)" ++
            " SELECT * FROM ordered WHERE pos=1 OR pos=total OR pos%max(1,(total+30)/31)=0 ORDER BY target_id,pos",
    };
}

const run_metadata: Query = .{ .key = "run_meta", .statement = "SELECT * FROM run_meta WHERE id=1" };
const navigation: Query = .{ .key = "navigation", .statement = "SELECT target_id,name,kind FROM targets ORDER BY seq_order" };

const overview = [_]Query{
    run_metadata,
    .{ .key = "targets", .statement = "SELECT * FROM targets ORDER BY seq_order" },
    .{ .key = "notes", .statement = "SELECT * FROM notes ORDER BY note_id" },
    .{ .key = "evidence_links", .statement = "SELECT * FROM evidence_links ORDER BY link_id" },
    .{ .key = "coverage", .statement = "SELECT module_hint,kind,count(*) AS targets FROM targets WHERE module_hint IS NOT NULL GROUP BY module_hint,kind ORDER BY module_hint,kind" },
    glyph("bench_points", "SELECT b.target_id,b.case_id,b.case_index,b.x_value,m.metric,m.median FROM bench_cases b JOIN bench_case_metrics m USING(case_id) JOIN run_meta r ON m.metric=r.headline_metric WHERE b.probe_seq=0 AND b.in_fit=1", "case_index,case_id"),
    glyph("fuzz_points", "SELECT target_id,tick_idx,elapsed_ms,accepted,goals_reached FROM fuzz_progress_ticks", "tick_idx"),
    glyph("model_points", "SELECT target_id,depth,new_states FROM model_depth_frontier", "depth"),
    glyph("profile_points", "SELECT target_id,input_id,byte_len,ns_median FROM profile_inputs", "byte_len,input_id"),
    glyph("solve_points", "SELECT target_id,claim_id,conflicts,conflict_budget FROM solve_claims", "claim_id"),
};

const bench = [_]Query{
    scoped("cases", "bench_cases", "case_index,probe_seq,case_id"),
    forCases("params", "bench_case_params", "case_id,param_name"),
    forCases("metrics", "bench_case_metrics", "case_id,metric"),
    scoped("growth", "bench_growth_fits", "fit_id"),
    .{ .key = "functions", .statement = "SELECT g.*,f.name,f.module,f.line,f.kind FROM bench_function_growth g JOIN frames f USING(frame_id) WHERE g.target_id=?1 ORDER BY g.series,g.share_largest DESC,g.frame_id" },
    .{ .key = "alloc_sites", .statement = "SELECT a.*,f.name,f.module,f.line,f.kind FROM bench_alloc_sites a LEFT JOIN frames f USING(frame_id) WHERE a.target_id=?1 ORDER BY a.site_id" },
    .{ .key = "function_cases", .statement = "SELECT w.* FROM bench_function_case_weights w JOIN bench_cases USING(case_id) WHERE target_id=?1 ORDER BY case_index,series,frame_id", .requires_table = "bench_function_case_weights" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT frame_id FROM bench_function_growth WHERE target_id=?1 UNION SELECT frame_id FROM bench_alloc_sites WHERE target_id=?1) ORDER BY frame_id" },
    .{ .key = "sources", .statement = "SELECT source_id,module,path,mtime_mismatch FROM source_files WHERE module IN (SELECT f.module FROM bench_function_growth g JOIN frames f USING(frame_id) WHERE g.target_id=?1 UNION SELECT f.module FROM bench_alloc_sites g JOIN frames f USING(frame_id) WHERE g.target_id=?1) ORDER BY path" },
};
const fuzz = [_]Query{
    scoped("progress", "fuzz_progress_ticks", "tick_idx"),
    scoped("examples", "fuzz_examples", "example_id"),
    scoped("regions", "fuzz_regions", "region_id"),
    scoped("goals", "fuzz_goals", "goal_id"),
    scoped("trace_events", "fuzz_trace_events", "scope_kind,example_id,seq"),
    scoped("trace_rules", "fuzz_trace_rules", "rule_id"),
    scoped("findings", "fuzz_findings", "finding_id"),
    scoped("frontier", "fuzz_worst_frontier", "metric,size_class_bytes"),
};
const model = [_]Query{
    scoped("run", "model_runs", "target_id"),
    scoped("frontier", "model_depth_frontier", "depth"),
    scoped("rules", "model_rules", "rule_id"),
    scoped("events", "model_events", "event_name"),
    scoped("traces", "model_trace_steps", "trace_id,step_idx"),
    scoped("edges", "model_abstract_edges", "edge_id"),
    .{ .key = "companion", .statement = "SELECT t.*,f.mode,f.outside_rejects,f.trace_len_p50,f.trace_len_max FROM targets t" ++
        " JOIN model_runs m ON t.target_id=m.paired_target_id LEFT JOIN model_runs f ON f.target_id=t.target_id WHERE m.target_id=?1" },
    .{ .key = "companion_histogram", .statement = "SELECT h.minimum,CASE WHEN h.minimum<64 THEN h.minimum ELSE h.minimum+(1 << (CAST(log2(h.minimum) AS INTEGER)-3))-1 END AS maximum,h.inputs AS count FROM model_trace_histogram h JOIN model_runs m ON m.paired_target_id=h.target_id WHERE m.target_id=?1 ORDER BY minimum", .requires_table = "model_trace_histogram" },
    .{ .key = "companion_goals", .statement = "SELECT g.* FROM fuzz_goals g JOIN model_runs m ON m.paired_target_id=g.target_id WHERE m.target_id=?1 ORDER BY name" },
};
const solve = [_]Query{
    scoped("claims", "solve_claims", "claim_id"),
    forClaims("variables", "solve_variables", "claim_id,solution_index,var_order"),
    forClaims("blast_ops", "solve_blast_ops", "claim_id,clauses_added DESC,op_name,width_bits"),
    forClaims("eval_nodes", "solve_eval_nodes", "claim_id,solution_index,node_id"),
};
const profile = [_]Query{
    scoped("inputs", "profile_inputs", "input_id"),
    scoped("weights", "profile_weights", "series,stack_id"),
    scoped("lines", "profile_coverage_lines", "source_id,line"),
    scoped("functions", "profile_coverage_functions", "frame_id"),
    .{ .key = "sources", .statement = "SELECT source_id,path,module,mtime_mismatch FROM source_files WHERE source_id IN (SELECT source_id FROM profile_coverage_lines WHERE target_id=?1) ORDER BY path" },
    .{ .key = "stacks", .statement = "SELECT * FROM stacks WHERE stack_id IN (SELECT stack_id FROM profile_weights WHERE target_id=?1) ORDER BY stack_id" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT p.frame_id FROM profile_coverage_functions p WHERE p.target_id=?1 UNION SELECT j.value FROM profile_weights p JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j WHERE p.target_id=?1) ORDER BY frame_id" },
};

const profile_probe = [_]Query{
    .{ .key = "inputs", .statement = "SELECT * FROM profile_inputs WHERE target_id=?1 AND probe_seq=?2 ORDER BY input_id" },
    .{ .key = "weights", .statement = "SELECT * FROM profile_weights WHERE target_id=?1 AND probe_seq=?2 ORDER BY series,stack_id" },
    .{ .key = "lines", .statement = "SELECT * FROM profile_coverage_lines WHERE target_id=?1 AND probe_seq=?2 ORDER BY source_id,line" },
    .{ .key = "functions", .statement = "SELECT * FROM profile_coverage_functions WHERE target_id=?1 AND probe_seq=?2 ORDER BY frame_id" },
    .{ .key = "sources", .statement = "SELECT source_id,path,module,mtime_mismatch FROM source_files WHERE source_id IN (SELECT source_id FROM profile_coverage_lines WHERE target_id=?1 AND probe_seq=?2) ORDER BY path" },
    .{ .key = "stacks", .statement = "SELECT * FROM stacks WHERE stack_id IN (SELECT stack_id FROM profile_weights WHERE target_id=?1 AND probe_seq=?2) ORDER BY stack_id" },
    .{ .key = "frames", .statement = "SELECT * FROM frames WHERE frame_id IN (SELECT p.frame_id FROM profile_coverage_functions p WHERE p.target_id=?1 AND p.probe_seq=?2 UNION SELECT j.value FROM profile_weights p JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j WHERE p.target_id=?1 AND p.probe_seq=?2) ORDER BY frame_id" },
};
const probe_rows = Query{ .key = "probes", .statement = "SELECT * FROM probes WHERE target_id=?1 ORDER BY probe_id DESC", .requires_table = "probes" };

const runs = [_]Query{
    .{
        .key = "runs",
        .statement =
        \\WITH RECURSIVE last(n) AS (
        \\ SELECT max(run_idx) FROM bench_run_samples WHERE case_id=?2
        \\), chosen(run_idx, final_idx, stride) AS (
        \\ SELECT 0,n,max(1,(n+1998)/1999) FROM last WHERE n IS NOT NULL
        \\ UNION ALL SELECT min(run_idx+stride,final_idx),final_idx,stride FROM chosen WHERE run_idx<final_idx
        \\)
        \\SELECT r.run_idx,r.ns,r.instructions,r.cycles,1.0*r.instructions/nullif(r.cycles,0) AS ipc,
        \\ 1.0*r.cycles/nullif(r.ns,0) AS effective_ghz
        \\FROM chosen CROSS JOIN bench_run_samples r ON r.case_id=?2 AND r.run_idx=chosen.run_idx
        \\ WHERE EXISTS (SELECT 1 FROM bench_cases c WHERE c.case_id=?2 AND c.target_id=?1) ORDER BY r.run_idx
        ,
    },
    .{
        .key = "histogram",
        .statement =
        \\WITH limits(lo,hi) AS (
        \\ SELECT min(s.ns),max(s.ns) FROM bench_run_samples s
        \\ JOIN bench_cases c USING(case_id) WHERE c.target_id=?1 AND s.case_id=?2
        \\), buckets(bin,n) AS (
        \\ SELECT coalesce(min(11,CAST(12.0*(s.ns-lo)/nullif(hi-lo,0) AS INTEGER)),0),count(*)
        \\ FROM bench_run_samples s CROSS JOIN limits WHERE s.case_id=?2 AND lo IS NOT NULL GROUP BY 1
        \\)
        \\SELECT bin,lo+bin*(hi-lo)/12.0 AS lo,lo+(bin+1)*(hi-lo)/12.0 AS hi,n AS count
        \\FROM buckets CROSS JOIN limits ORDER BY bin
        ,
    },
};

const flame_cte =
    \\WITH w AS (
    \\ SELECT w.stack_id, sum(CASE WHEN w.case_id=?2 THEN w.weight ELSE 0 END) AS a,
    \\ sum(CASE WHEN w.case_id=?3 THEN w.weight ELSE 0 END) AS b
    \\ FROM bench_profile_weights w JOIN bench_cases c USING(case_id)
    \\ WHERE c.target_id=?1 AND w.case_id IN (?2,?3) AND w.series=?4 GROUP BY w.stack_id
    \\), totals AS (SELECT sum(a) a,sum(b) b FROM w), shares AS (
    \\ SELECT stack_id,w.a AS weight,w.b AS diff_weight,
    \\ coalesce(1.0*w.a/nullif(totals.a,0),0) AS share_a,
    \\ coalesce(1.0*w.b/nullif(totals.b,0),0) AS share_b FROM w CROSS JOIN totals
    \\)
;
const flame = [_]Query{
    .{ .key = "weights", .statement = flame_cte ++ " SELECT *,CASE WHEN ?3>0 THEN 100*(share_b-share_a) END AS delta_pp FROM shares ORDER BY stack_id" },
    .{ .key = "stacks", .statement = flame_cte ++ " SELECT s.* FROM stacks s JOIN w USING(stack_id) ORDER BY stack_id" },
    .{ .key = "frames", .statement = flame_cte ++ " SELECT * FROM frames WHERE frame_id IN (SELECT j.value FROM w JOIN stacks s USING(stack_id) JOIN json_each(s.frame_ids_json) j) ORDER BY frame_id" },
};

const witness = [_]Query{.{
    .key = "witness",
    .statement = "SELECT witness_id,sha256,byte_len,shown_text,lower(hex(substr(raw_bytes,1,256))) AS hex_preview FROM witnesses WHERE witness_id=?1",
}};
const source = [_]Query{.{ .key = "source", .statement = "SELECT * FROM source_files WHERE source_id=?1" }};
const target = scoped("target", "targets", "target_id");
const notes = scoped("notes", "notes", "note_id");
const target_lookup = "SELECT kind FROM targets WHERE target_id=?1";

const max_query_bytes = 8 * 1024 * 1024;
const max_read_rows = 200_000;
const max_sql_rows = 5000;

fn valueJson(j: *std.json.Stringify, value: db.Value) !void {
    switch (value) {
        .null_value => try j.write(null),
        .integer => |v| try j.write(v),
        .real => |v| if (std.math.isFinite(v)) try j.write(v) else try j.write(null),
        .text => |v| if (std.unicode.utf8ValidateSlice(v)) try j.write(v) else try j.write(null),
        .blob => |v| {
            var hex: [512]u8 = undefined;
            const n = @min(v.len, hex.len / 2);
            for (v[0..n], 0..) |byte, i| {
                hex[i * 2] = "0123456789abcdef"[byte >> 4];
                hex[i * 2 + 1] = "0123456789abcdef"[byte & 15];
            }
            try j.write(.{ .blob_bytes = v.len, .hex_preview = hex[0 .. n * 2] });
        },
    }
}

const Params = struct { target_id: i64 = 0, case_id: i64 = 0, diff_case: i64 = 0, series: ?[]const u8 = null, report_name: ?[]const u8 = null };

fn queryRows(database: db.Database, out: *std.Io.Writer.Allocating, j: *std.json.Stringify, query: Query, params: Params, count: u8) !usize {
    if (query.requires_table) |table| {
        const check = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?");
        defer check.finalize();
        try check.bindText(1, table);
        if (try check.step() != .row) {
            try j.objectField(query.key);
            try j.beginArray();
            try j.endArray();
            return 0;
        }
    }
    var statement = try database.prepare(query.statement);
    defer statement.finalize();
    if (count >= 1) try statement.bindInt(1, params.target_id);
    if (count >= 2) try statement.bindInt(2, params.case_id);
    if (count >= 3) try statement.bindInt(3, params.diff_case);
    if (count >= 4) try statement.bindText(4, params.series orelse "cpu");
    try j.objectField(query.key);
    try j.beginArray();
    const columns = statement.columns();
    var rows: usize = 0;
    while (try statement.step() == .row) : (rows += 1) {
        if (rows >= max_read_rows or out.written().len > max_query_bytes) return error.ResultTooLarge;
        try j.beginObject();
        for (0..columns) |column| {
            try j.objectField(statement.columnName(column));
            try valueJson(j, statement.column(column));
        }
        try j.endObject();
    }
    try j.endArray();
    if (out.written().len > max_query_bytes) return error.ResultTooLarge;
    return rows;
}

fn slice(arena: std.mem.Allocator, database: db.Database, queries: []const Query, params: Params, count: u8, include_target: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    if (params.report_name) |name| {
        try j.objectField("report_file");
        try j.write([_]struct { name: []const u8 }{.{ .name = name }});
    }
    if (include_target) {
        _ = try queryRows(database, &out, &j, run_metadata, .{}, 0);
        _ = try queryRows(database, &out, &j, navigation, .{}, 0);
        _ = try queryRows(database, &out, &j, target, params, 1);
        _ = try queryRows(database, &out, &j, notes, params, 1);
    }
    for (queries) |query| {
        const rows = try queryRows(database, &out, &j, query, params, count);
        if (rows == 0 and (eql(u8, query.key, "witness") or eql(u8, query.key, "source"))) return error.NotFound;
    }
    try j.endObject();
    return out.written();
}

fn userQuery(arena: std.mem.Allocator, database: db.Database, body: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const input = if (std.mem.startsWith(u8, trimmed, "{"))
        (std.json.parseFromSlice(struct { sql: []const u8 }, arena, trimmed, .{}) catch return error.BadSqlRequest).value.sql
    else
        trimmed;
    if (input.len == 0 or std.mem.indexOfScalar(u8, input, 0) != null) return error.BadSqlRequest;
    const sql = try arena.dupeSentinel(u8, input, 0);
    const start = serve.nowNs();
    var statement = try database.prepareUserQuery(sql);
    defer statement.finalize();
    var out: std.Io.Writer.Allocating = .init(arena);
    var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("columns");
    try j.beginArray();
    const columns = statement.columns();
    for (0..columns) |column| try j.write(statement.columnName(column));
    try j.endArray();
    try j.objectField("rows");
    try j.beginArray();
    var rows: usize = 0;
    var truncated = false;
    while (try statement.step() == .row) : (rows += 1) {
        if (rows >= max_sql_rows or out.written().len > max_query_bytes) {
            truncated = true;
            break;
        }
        try j.beginArray();
        for (0..columns) |column| try valueJson(&j, statement.column(column));
        try j.endArray();
    }
    try j.endArray();
    try j.objectField("truncated");
    try j.write(truncated);
    try j.objectField("elapsed_ms");
    try j.write((serve.nowNs() -| start) / std.time.ns_per_ms);
    try j.endObject();
    return out.written();
}

fn isDiscipline(kind: []const u8, discipline: []const u8) bool {
    if (eql(u8, discipline, "bench")) return eql(u8, kind, "bench_workload") or eql(u8, kind, "bench_scenario");
    if (eql(u8, discipline, "model")) return eql(u8, kind, "model_explore");
    return eql(u8, kind, discipline);
}

fn targetMatches(database: db.Database, target_id: i64, discipline: []const u8) !bool {
    var statement = try database.prepare(target_lookup);
    defer statement.finalize();
    try statement.bindInt(1, target_id);
    if (try statement.step() != .row) return false;
    return switch (statement.column(0)) {
        .text => |kind| isDiscipline(kind, discipline),
        else => false,
    };
}

fn rawWitness(arena: std.mem.Allocator, database: db.Database, witness_id: i64) !serve.Response {
    var statement = try database.prepare("SELECT raw_bytes FROM witnesses WHERE witness_id=?1");
    defer statement.finalize();
    try statement.bindInt(1, witness_id);
    if (try statement.step() != .row) return error.NotFound;
    const bytes = switch (statement.column(0)) {
        .blob => |value| value,
        else => return error.InvalidWitness,
    };
    return .{
        .content_type = "application/octet-stream",
        .extra_headers = "Content-Disposition: attachment\r\n",
        .body = try arena.dupe(u8, bytes),
    };
}

fn caseBelongs(database: db.Database, target_id: i64, case_id: i64) !bool {
    var statement = try database.prepare("SELECT 1 FROM bench_cases WHERE target_id=?1 AND case_id=?2");
    defer statement.finalize();
    try statement.bindInt(1, target_id);
    try statement.bindInt(2, case_id);
    return try statement.step() == .row;
}

fn parseId(raw: []const u8) ?i64 {
    if (raw.len == 0) return null;
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    const id = std.fmt.parseInt(i64, raw, 10) catch return null;
    return if (id > 0) id else null;
}

fn read(arena: std.mem.Allocator, database: db.Database, api: []const u8, req: serve.Request, report_name: []const u8) !serve.Response {
    if (eql(u8, api, "suite")) return .{ .body = try slice(arena, database, &overview, .{ .report_name = report_name }, 0, false) };
    var path = std.mem.splitScalar(u8, api, '/');
    const discipline = path.next() orelse return error.NotFound;
    const id = parseId(path.next() orelse return error.NotFound) orelse return error.BadId;
    const suffix = path.next() orelse "";
    if (path.next() != null) return error.NotFound;
    var params: Params = .{ .target_id = id };
    if (eql(u8, discipline, "witness")) {
        if (eql(u8, suffix, "raw")) return rawWitness(arena, database, id);
        if (suffix.len != 0) return error.NotFound;
        return .{ .body = try slice(arena, database, &witness, params, 1, false) };
    }
    if (eql(u8, discipline, "source") and suffix.len == 0) return .{ .body = try slice(arena, database, &source, params, 1, false) };
    if (!try targetMatches(database, id, discipline)) return error.NotFound;
    if (eql(u8, discipline, "bench") and suffix.len > 0) {
        params.case_id = parseId(serve.queryParam(arena, req.query, "case") orelse "") orelse return error.BadId;
        if (!try caseBelongs(database, id, params.case_id)) return error.NotFound;
        if (eql(u8, suffix, "runs")) return .{ .body = try slice(arena, database, &runs, params, 2, false) };
        if (!eql(u8, suffix, "flame")) return error.NotFound;
        params.series = serve.queryParam(arena, req.query, "series") orelse "cpu";
        if (serve.queryParam(arena, req.query, "diff_case")) |diff| {
            params.diff_case = parseId(diff) orelse return error.BadId;
            if (!try caseBelongs(database, id, params.diff_case)) return error.NotFound;
        }
        return .{ .body = try slice(arena, database, &flame, params, 4, false) };
    }
    if (suffix.len > 0) return error.NotFound;
    params.report_name = report_name;
    if (eql(u8, discipline, "profile") and try tableExists(database, "probes")) {
        if (serve.queryParam(arena, req.query, "probe")) |value| params.case_id = parseId(value) orelse return error.BadId;
        return .{ .body = try slice(arena, database, &profile_probe, params, 2, true) };
    }
    const queries: []const Query = if (eql(u8, discipline, "bench")) &bench else if (eql(u8, discipline, "fuzz")) &fuzz else if (eql(u8, discipline, "model")) &model else if (eql(u8, discipline, "solve")) &solve else if (eql(u8, discipline, "profile")) &profile else return error.NotFound;
    return .{ .body = try slice(arena, database, queries, params, 1, true) };
}

fn tableExists(database: db.Database, table: []const u8) !bool {
    const check = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?");
    defer check.finalize();
    try check.bindText(1, table);
    return try check.step() == .row;
}

fn runFinished(database: db.Database) !bool {
    const stmt = try database.prepare("SELECT 1 FROM run_meta WHERE id=1 AND finished_at_utc IS NOT NULL");
    defer stmt.finalize();
    return try stmt.step() == .row;
}

const ProbeRequest = struct { target_id: i64, sizes: ?[]const u64 = null, witness_ids: ?[]const i64 = null };
const CancelRequest = struct { id: i64 };

const State = struct {
    path: [:0]const u8,
    executable: ?[]const u8 = null,
    job: serve.Job = .{},
    probe_id: i64 = 0,
    probe_target: i64 = 0,
    scratch: ?[]const u8 = null,

    fn start(self: *State, arena: std.mem.Allocator, database: db.Database, api: []const u8, body: []const u8) !serve.Response {
        const executable = self.executable orelse return error.ArchiveOnly;
        if (self.probe_id != 0 or !try runFinished(database)) return error.Busy;
        const req = std.json.parseFromSliceLeaky(ProbeRequest, arena, body, .{}) catch return error.BadProbe;
        const is_profile = eql(u8, api, "profile");
        if (req.target_id <= 0 or !try targetMatches(database, req.target_id, if (is_profile) "profile" else "bench")) return error.NotFound;
        if (is_profile and req.sizes != null or !is_profile and req.witness_ids != null) return error.BadProbe;
        const sequence = blk: {
            const stmt = try database.prepare("SELECT coalesce(max(probe_id),0)+1 FROM probes");
            defer stmt.finalize();
            if (try stmt.step() != .row) return error.BadProbe;
            break :blk stmt.column(0).integer;
        };
        var temp = "/tmp/roc-star-probe-XXXXXX".*;
        const scratch = std.mem.span(mkdtemp(&temp) orelse return error.CannotCreateProbeDirectory);
        errdefer std.Io.Dir.cwd().deleteTree(profile_command.io(), scratch) catch {};
        const stored_scratch = try gpa.dupe(u8, scratch);
        errdefer gpa.free(stored_scratch);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ executable, "__suite_probe", self.path, try std.fmt.allocPrint(arena, "{d}", .{req.target_id}), try std.fmt.allocPrint(arena, "{d}", .{sequence}), stored_scratch });
        if (is_profile) {
            const ids = req.witness_ids orelse return error.BadProbe;
            if (ids.len == 0 or ids.len > 64) return error.BadProbe;
            const valid = try database.prepare("SELECT 1 FROM profile_inputs WHERE target_id=?1 AND witness_id=?2 LIMIT 1");
            defer valid.finalize();
            for (ids) |id| {
                if (id < 1) return error.BadProbe;
                try valid.bindInt(1, req.target_id);
                try valid.bindInt(2, id);
                if (try valid.step() != .row) return error.NotFound;
                try valid.reset();
                try argv.append(arena, try std.fmt.allocPrint(arena, "{d}", .{id}));
            }
        } else if (req.sizes) |sizes| {
            if (sizes.len == 0 or sizes.len > 64) return error.BadProbe;
            const workload = try database.prepare("SELECT 1 FROM targets WHERE target_id=? AND kind='bench_workload'");
            defer workload.finalize();
            try workload.bindInt(1, req.target_id);
            if (try workload.step() != .row) return error.BadProbe;
            var words: std.ArrayList(u8) = .empty;
            for (sizes, 0..) |size, i| {
                if (size == 0) return error.BadProbe;
                try words.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", size });
            }
            try argv.append(arena, words.items);
        }
        try self.job.exec(arena, argv.items, &.{});
        self.job.deadline_ns = self.job.started_ns + 30 * 60 * std.time.ns_per_s;
        self.probe_id = sequence;
        self.probe_target = req.target_id;
        self.scratch = stored_scratch;
        return .{ .status = 202, .body = serve.writeJson(arena, .{ .probe_id = sequence, .status = "running" }) };
    }

    fn cancel(self: *State, arena: std.mem.Allocator, body: []const u8) !serve.Response {
        if (self.executable == null) return error.ArchiveOnly;
        const req = std.json.parseFromSliceLeaky(CancelRequest, arena, body, .{}) catch return error.BadProbe;
        if (!self.job.running() or req.id != self.probe_id) return error.NotFound;
        self.job.cancel();
        return .{ .status = 202, .body = serve.writeJson(arena, .{ .probe_id = self.probe_id, .status = "cancelled" }) };
    }

    fn list(self: *State, arena: std.mem.Allocator, database: db.Database, req: serve.Request) !serve.Response {
        const enabled = self.executable != null;
        const ready = try runFinished(database);
        const target_id = parseId(serve.queryParam(arena, req.query, "target") orelse "") orelse return error.BadId;
        var out: std.Io.Writer.Allocating = .init(arena);
        var j: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try j.beginObject();
        try j.objectField("live");
        try j.write(.{.{ .enabled = @as(u8, @intFromBool(enabled)), .busy = @as(u8, @intFromBool(enabled and (!ready or self.job.running()))) }});
        _ = try queryRows(database, &out, &j, probe_rows, .{ .target_id = target_id }, 1);
        try j.endObject();
        return .{ .body = out.written() };
    }

    fn probeError(arena: std.mem.Allocator, err: anyerror) serve.Response {
        return switch (err) {
            error.ArchiveOnly => serve.errorJson(arena, 409, "Open the report with TARGET suite --serve to run new measurements."),
            error.Busy => serve.errorJson(arena, 409, "Wait for the current suite or probe to finish."),
            error.BadProbe, error.BadId => serve.errorJson(arena, 400, "Supply a target ID and valid probe inputs."),
            error.NotFound => serve.errorJson(arena, 404, "No matching target, witness or probe."),
            else => serve.errorJson(arena, 500, "Could not run the suite probe."),
        };
    }

    fn handle(ctx: *anyopaque, arena: std.mem.Allocator, api: []const u8, req: serve.Request) serve.Response {
        const self: *State = @ptrCast(@alignCast(ctx));
        const sql = eql(u8, api, "sql");
        const start_probe = eql(u8, api, "bench/runs") or (eql(u8, api, "profile") and req.isPost());
        const cancel_probe = eql(u8, api, "bench/cancel");
        if ((sql or start_probe or cancel_probe) and !req.isPost()) return serve.methodNotAllowed(arena, "POST");
        if (cancel_probe) return self.cancel(arena, req.body) catch |err| probeError(arena, err);
        if (!sql and !start_probe and !req.isGet()) return serve.methodNotAllowed(arena, "GET, HEAD");
        const database = db.Database.openReadOnly(self.path) catch return serve.errorJson(arena, 503, "The suite database is unavailable.");
        defer database.close();
        if (start_probe) return self.start(arena, database, api, req.body) catch |err| probeError(arena, err);
        if (eql(u8, api, "probes")) return self.list(arena, database, req) catch |err| probeError(arena, err);
        if (sql) {
            const body = userQuery(arena, database, req.body) catch |err| return serve.errorJson(arena, 400, switch (err) {
                error.BadSqlRequest => "Enter one read-only SQL query.",
                error.InvalidQuery => "Submit one read-only SELECT without parameters.",
                error.QueryTimeout => "Query exceeded the two-second limit.",
                else => if (arena.dupe(u8, database.message())) |message| message else |_| "SQL query failed.",
            });
            return .{ .body = body };
        }
        database.exec("BEGIN") catch return serve.errorJson(arena, 503, "Could not read the suite snapshot.");
        defer database.exec("ROLLBACK") catch {};
        return read(arena, database, api, req, std.fs.path.basename(self.path)) catch |err| switch (err) {
            error.NotFound => serve.errorJson(arena, 404, "No matching suite data."),
            error.BadId => serve.errorJson(arena, 400, "Supply a positive numeric ID."),
            error.ResultTooLarge => serve.errorJson(arena, 413, "This slice is too large. Use a narrower SQL query."),
            else => serve.errorJson(arena, 500, "Could not read the suite data."),
        };
    }

    fn later(_: *anyopaque, _: std.mem.Allocator, _: u32) ?serve.Response {
        return null;
    }
    fn tick(ctx: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.probe_id == 0) return;
        self.job.poll(gpa);
        if (!self.job.finished()) return;
        self.complete() catch return;
        self.job.deinit(gpa);
        self.probe_id = 0;
        if (self.scratch) |folder| {
            std.Io.Dir.cwd().deleteTree(profile_command.io(), folder) catch {};
            gpa.free(folder);
            self.scratch = null;
        }
    }

    fn complete(self: *State) !void {
        if (self.job.succeeded()) return;
        // The job and its descendants are gone. Recover a cancellation or
        // abrupt failure while preserving any complete cases it committed.
        const database = try db.Database.openProbeWriter(self.path);
        defer database.close();
        var message: [128]u8 = undefined;
        try database.run(
            \\INSERT INTO probes(probe_id,target_id,status,started_at_utc,finished_at_utc,summary)
            \\VALUES (?1,?2,?3,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now'),?4)
            \\ON CONFLICT(probe_id) DO UPDATE SET status=excluded.status,finished_at_utc=excluded.finished_at_utc,summary=excluded.summary
            \\WHERE probes.status='running'
        , .{ self.probe_id, self.probe_target, if (self.job.cancelled) "cancelled" else "error", self.job.outcome(&message) });
        try database.finish();
    }

    fn fds(ctx: *anyopaque, out: *std.ArrayList(c_int), allocator: std.mem.Allocator) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.job.addFds(out, allocator);
    }

    fn shutdown(ctx: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.job.cancel();
        const deadline = serve.nowNs() + std.time.ns_per_s;
        while (self.probe_id != 0 and serve.nowNs() < deadline) {
            tick(ctx);
            if (self.probe_id != 0) _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
        }
    }
};

pub fn run(path: []const u8, executable: ?[]const u8, options: serve.Options) noreturn {
    const z_path = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch std.c._exit(2);
    const database = db.Database.openReadOnly(z_path) catch {
        serve.print("roc-star: cannot open suite database {s}\n", .{path});
        std.c._exit(2);
    };
    database.close();
    var state: State = .{ .path = z_path, .executable = executable };
    serve.run(.{
        .ctx = &state,
        .handle = State.handle,
        .later = State.later,
        .tick = State.tick,
        .fds = State.fds,
        .shutdown = State.shutdown,
        .what = path,
        .initial_route = "/suite",
    }, options);
}

test "suite endpoints read independent slices and preserve raw witnesses" {
    const arena = std.heap.page_allocator;
    // Use a fresh writeable test DB and read through the same snapshot setup
    // as the HTTP handler. This exercises route SQL against the built schema.
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try std.fmt.allocPrintSentinel(arena, ".zig-cache/tmp/{s}/report.sqlite", .{dir.sub_path}, 0);
    defer arena.free(path);
    const writer = try db.Database.create(path);
    defer writer.close();
    try writer.exec(
        \\INSERT INTO targets(target_id,seq_order,name,kind,status) VALUES
        \\  (1,1,'solve','solve','verified'), (2,2,'model','model_explore','verified'),
        \\  (3,3,'fuzz','fuzz','verified'), (4,4,'bench','bench_workload','verified'),
        \\  (5,5,'profile','profile','verified');
    );
    try writer.exec(
        \\INSERT INTO bench_cases(case_id,target_id,case_index,label,runs,warmup_runs,wall_ns,cpu_runs,cpu_wall_ns,start_offset_ms)
        \\ VALUES(1,4,0,'small',1,0,10,1,10,0),(2,4,1,'large',1,0,20,1,20,0);
        \\INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles) VALUES (1,0,10,40,20);
        \\INSERT INTO frames(frame_id,name,module,line,kind) VALUES (1,'test','Main',1,'roc');
        \\INSERT INTO stacks(stack_id,depth,frame_ids_json) VALUES (1,1,'[1]');
        \\INSERT INTO bench_profile_weights(case_id,series,stack_id,weight) VALUES (1,'cpu',1,10),(2,'cpu',1,20);
        \\INSERT INTO source_files(source_id,module,path,sha256,content) VALUES (1,'Main','Main.roc','test-sha','hello');
    );
    try writer.exec(
        \\INSERT INTO model_runs(target_id,mode,verdict,extent,paired_target_id)
        \\ VALUES (2,'bfs_search','Holds','Exhausted',3),(3,'walk_fuzz','passed','Fuzzing',NULL);
        \\INSERT INTO model_trace_histogram(target_id,minimum,inputs) VALUES (3,63,3),(3,64,5);
    );
    const id = try writer.storeWitness(&.{ 'r', 0, 255 }, "an input");
    const witness_path = try std.fmt.allocPrint(arena, "witness/{d}", .{id});
    defer arena.free(witness_path);
    const raw_path = try std.fmt.allocPrint(arena, "{s}/raw", .{witness_path});
    defer arena.free(raw_path);
    var state: State = .{ .path = path };
    var reply_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer reply_arena.deinit();
    const reply = reply_arena.allocator();
    const get: serve.Request = .{ .method = "GET", .path = "", .target = "", .query = "", .keep_alive = true };
    for ([_][]const u8{ "suite", "solve/1", "model/2", "fuzz/3", "bench/4", "profile/5", witness_path }) |api| {
        const response = State.handle(&state, reply, api, get);
        try std.testing.expectEqual(@as(u16, 200), response.status);
        const parsed = try std.json.parseFromSlice(std.json.Value, reply, response.body, .{});
        try std.testing.expect(parsed.value.object.count() > 0);
    }
    const model_body = State.handle(&state, reply, "model/2", get);
    try std.testing.expectEqual(@as(u16, 200), model_body.status);
    const model_read = try std.json.parseFromSlice(std.json.Value, reply, model_body.body, .{});
    const navigation_rows = model_read.value.object.get("navigation").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), navigation_rows.len);
    try std.testing.expectEqualStrings("profile", navigation_rows[4].object.get("kind").?.string);
    const file_rows = model_read.value.object.get("report_file").?.array.items;
    try std.testing.expectEqualStrings("report.sqlite", file_rows[0].object.get("name").?.string);
    const model_bins = model_read.value.object.get("companion_histogram").?.array.items;
    try std.testing.expectEqual(@as(i64, 63), model_bins[0].object.get("maximum").?.integer);
    try std.testing.expectEqual(@as(i64, 71), model_bins[1].object.get("maximum").?.integer);
    try std.testing.expectEqual(@as(i64, 5), model_bins[1].object.get("count").?.integer);
    var flame_req = get;
    flame_req.query = "case=1&series=cpu&diff_case=2";
    const diff = State.handle(&state, reply, "bench/4/flame", flame_req);
    try std.testing.expectEqual(@as(u16, 200), diff.status);
    try std.testing.expect(std.mem.indexOf(u8, diff.body, "\"delta_pp\":0") != null);
    // Exercise the indexed display path separately from exact histogram
    // counts with more rows than a browser needs to draw.
    try writer.exec(
        \\WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<3999)
        \\INSERT INTO bench_run_samples(case_id,run_idx,ns,instructions,cycles)
        \\SELECT 1,i,10+(i%12),40,20 FROM n
    );
    var runs_req = get;
    runs_req.query = "case=1";
    const samples = State.handle(&state, reply, "bench/4/runs", runs_req);
    try std.testing.expectEqual(@as(u16, 200), samples.status);
    try std.testing.expect(std.mem.indexOf(u8, samples.body, "\"ipc\":2") != null);
    const run_read = try std.json.parseFromSlice(std.json.Value, reply, samples.body, .{});
    const display = run_read.value.object.get("runs").?.array.items;
    try std.testing.expect(display.len <= 2000);
    try std.testing.expectEqual(@as(i64, 3999), display[display.len - 1].object.get("run_idx").?.integer);
    var count: i64 = 0;
    for (run_read.value.object.get("histogram").?.array.items) |bin| count += bin.object.get("count").?.integer;
    try std.testing.expectEqual(@as(i64, 4000), count);
    try std.testing.expectEqual(@as(u16, 200), State.handle(&state, reply, "source/1", get).status);
    try std.testing.expectEqualSlices(u8, &.{ 'r', 0, 255 }, State.handle(&state, reply, raw_path, get).body);
    try std.testing.expectEqual(@as(u16, 404), State.handle(&state, reply, "bench/1", get).status);
    try std.testing.expectEqual(@as(u16, 405), State.handle(&state, reply, "sql", get).status);

    var sql = get;
    sql.method = "POST";
    sql.body = "SELECT count(*) AS n FROM targets";
    const result = State.handle(&state, reply, "sql", sql);
    if (result.status != 200) std.debug.print("SQL response: {s}n", .{result.body});

    try std.testing.expectEqual(@as(u16, 200), result.status);
    const decoded = try std.json.parseFromSlice(std.json.Value, reply, result.body, .{});
    try std.testing.expectEqual(@as(i64, 5), decoded.value.object.get("rows").?.array.items[0].array.items[0].integer);
    sql.body = "DELETE FROM targets";
    try std.testing.expectEqual(@as(u16, 400), State.handle(&state, reply, "sql", sql).status);
}
