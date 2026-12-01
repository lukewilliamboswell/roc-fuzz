// Keep the test root in src so the report server can import the shared host and database modules.
test {
    _ = @import("perf/bench_serve.zig");
    _ = @import("perf/bench_stats.zig");
    _ = @import("perf/counters.zig");
    _ = @import("perf/report.zig");
    _ = @import("perf/suite_serve.zig");
    _ = @import("report_db.zig");
    _ = @import("suite_ingest.zig");
}
