-- roc-star-db/1, one suite execution per database.
CREATE TABLE run_meta (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    schema_version TEXT NOT NULL CHECK (schema_version = 'roc-star-db/1'),
    started_at_utc TEXT NOT NULL,
    finished_at_utc TEXT,
    status TEXT NOT NULL,
    command TEXT NOT NULL,
    git_rev TEXT,
    git_branch TEXT,
    git_dirty INTEGER,
    roc_version TEXT,
    platform_release TEXT,
    platform_sha256 TEXT,
    executable TEXT,
    binary_sha256 TEXT,
    debug_info INTEGER,
    instrumented INTEGER,
    -- Host Environment
    os TEXT NOT NULL,
    os_version TEXT,
    arch TEXT NOT NULL,
    abi TEXT NOT NULL,
    cpu_model TEXT,
    physical_cores INTEGER,
    logical_cores INTEGER,
    p_cores INTEGER,
    e_cores INTEGER,
    ram_bytes INTEGER,
    page_size INTEGER,
    virtualized INTEGER,
    -- Measurement Contract
    headline_metric TEXT NOT NULL,
    counter_backend TEXT NOT NULL,
    counter_scope TEXT NOT NULL,
    counter_verified INTEGER NOT NULL DEFAULT 0,
    counter_overhead_insns REAL,
    instruction_jitter REAL,
    clock_source TEXT,
    clock_tick_ns REAL,
    large_blocks_enabled INTEGER,
    realloc_always_copies INTEGER NOT NULL DEFAULT 1,
    floor_insns REAL,
    floor_cycles REAL,
    floor_ns REAL,
    floor_insns_mad REAL,
    floor_tolerance REAL
);

CREATE TABLE targets (
    target_id INTEGER PRIMARY KEY,
    seq_order INTEGER NOT NULL UNIQUE CHECK (seq_order >= 1),
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('solve', 'model_explore', 'fuzz', 'bench_workload', 'bench_scenario', 'profile')),
    module_hint TEXT,
    status TEXT NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'running', 'verified', 'passed_bounded', 'improved', 'inconclusive', 'finding', 'error')),
    trust_level TEXT CHECK (trust_level IN ('full', 'caveat', 'degraded')),
    summary_line TEXT,
    started_ms INTEGER,
    duration_ms INTEGER,
    config_json TEXT,
    validity_json TEXT
);

CREATE TABLE probes (
    probe_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    status TEXT NOT NULL CHECK (status IN ('running','verified','inconclusive','finding','error','cancelled')),
    started_at_utc TEXT NOT NULL,
    finished_at_utc TEXT,
    summary TEXT
);
CREATE INDEX probes_target ON probes(target_id, probe_id);

CREATE TABLE notes (
    note_id INTEGER PRIMARY KEY,
    target_id INTEGER REFERENCES targets(target_id),
    severity TEXT NOT NULL, -- info | caveat | warning | error
    code TEXT NOT NULL,
    message TEXT NOT NULL
);

CREATE TABLE frames (
    frame_id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    module TEXT NOT NULL,
    line INTEGER NOT NULL,
    kind TEXT NOT NULL,
    inlined INTEGER NOT NULL DEFAULT 0,
    UNIQUE (name, module, line, kind, inlined)
);

CREATE TABLE stacks (
    stack_id INTEGER PRIMARY KEY,
    depth INTEGER NOT NULL,
    frame_ids_json TEXT NOT NULL UNIQUE
);

CREATE TABLE source_files (
    source_id INTEGER PRIMARY KEY,
    module TEXT NOT NULL,
    path TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    mtime_mismatch INTEGER NOT NULL DEFAULT 0,
    content TEXT NOT NULL,
    UNIQUE (module, path, sha256)
);

CREATE TABLE witnesses (
    witness_id INTEGER PRIMARY KEY,
    sha256 TEXT NOT NULL UNIQUE,
    byte_len INTEGER NOT NULL,
    raw_bytes BLOB NOT NULL,
    shown_text TEXT
);

CREATE TABLE evidence_links (
    link_id INTEGER PRIMARY KEY,
    from_target_id INTEGER NOT NULL REFERENCES targets(target_id),
    to_target_id INTEGER NOT NULL REFERENCES targets(target_id),
    link_kind TEXT NOT NULL,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    note TEXT
);

-- ================= BENCH TABLES =================

CREATE TABLE bench_cases (
    case_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    case_index INTEGER NOT NULL,
    probe_seq INTEGER NOT NULL DEFAULT 0,
    label TEXT NOT NULL,
    size_value REAL,
    x_value REAL,
    axis_name TEXT,
    axis_source TEXT,
    in_fit INTEGER NOT NULL DEFAULT 1,
    is_sentinel INTEGER NOT NULL DEFAULT 0,
    at_floor INTEGER NOT NULL DEFAULT 0,
    single_run INTEGER NOT NULL DEFAULT 0,
    wall_capped INTEGER NOT NULL DEFAULT 0,
    seed TEXT, -- Decimal U64, exact above SQLite's signed integer range
    seed_spread_json TEXT, -- Optional per-seed medians when Bench.seeded is used
    runs INTEGER NOT NULL,
    warmup_runs INTEGER NOT NULL,
    wall_ns INTEGER NOT NULL,
    cpu_runs INTEGER NOT NULL,
    cpu_wall_ns INTEGER NOT NULL,
    start_offset_ms INTEGER NOT NULL,
    minor_page_faults INTEGER,
    major_page_faults INTEGER,
    failed_stage TEXT,
    failed_reason TEXT,
    unwind_mode TEXT,
    unwind_samples INTEGER NOT NULL DEFAULT 0,
    unwind_rooted INTEGER NOT NULL DEFAULT 0,
    unwind_incomplete INTEGER NOT NULL DEFAULT 0,
    unwind_dropped INTEGER NOT NULL DEFAULT 0,
    unwind_elided INTEGER NOT NULL DEFAULT 0,
    unwind_too_deep INTEGER NOT NULL DEFAULT 0,
    unwind_signals INTEGER NOT NULL DEFAULT 0,
    unwind_ticks INTEGER NOT NULL DEFAULT 0,
    unwind_rule_misses INTEGER NOT NULL DEFAULT 0,
    unwind_read_failures INTEGER NOT NULL DEFAULT 0,
    UNIQUE (target_id, probe_seq, case_index)
);

CREATE TABLE bench_case_params (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    param_name TEXT NOT NULL,
    param_value REAL NOT NULL,
    is_size INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (case_id, param_name)
);

CREATE TABLE bench_case_metrics (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    metric TEXT NOT NULL,
    n INTEGER NOT NULL,
    min_val REAL NOT NULL,
    p5 REAL NOT NULL,
    q1 REAL NOT NULL,
    median REAL NOT NULL,
    mean REAL NOT NULL,
    q3 REAL NOT NULL,
    p95 REAL NOT NULL,
    p99 REAL NOT NULL,
    max_val REAL NOT NULL,
    stddev REAL,
    mad REAL,
    ci_low REAL,
    ci_high REAL,
    outliers INTEGER NOT NULL DEFAULT 0,
    drift_score REAL,
    bimodal INTEGER,
    PRIMARY KEY (case_id, metric)
);

CREATE TABLE bench_run_samples (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    run_idx INTEGER NOT NULL,
    ns REAL NOT NULL,
    instructions REAL,
    cycles REAL,
    PRIMARY KEY (case_id, run_idx)
);

CREATE TABLE bench_growth_fits (
    fit_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    axis_name TEXT NOT NULL,
    slice_at_json TEXT NOT NULL,
    metric TEXT NOT NULL,
    points INTEGER NOT NULL,
    exponent REAL,
    r2 REAL,
    class TEXT NOT NULL,
    class_low TEXT,
    class_high TEXT,
    shape TEXT,
    fixed REAL,
    scale REAL,
    power REAL,
    power_low REAL,
    power_high REAL,
    fixed_share REAL,
    misfit REAL,
    spread REAL,
    unsettled_reason TEXT,
    step_from REAL,
    step_to REAL,
    max_growth_declared TEXT,
    max_growth_over INTEGER NOT NULL DEFAULT 0,
    max_growth_judged INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE bench_function_growth (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    series TEXT NOT NULL,
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    decl_line INTEGER NOT NULL,
    share_largest REAL NOT NULL,
    exponent REAL NOT NULL,
    r2 REAL NOT NULL,
    class TEXT NOT NULL,
    via_callee TEXT,
    per_case_json TEXT NOT NULL,
    PRIMARY KEY (target_id, series, frame_id)
);

CREATE TABLE bench_function_case_weights (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    series TEXT NOT NULL,
    share REAL NOT NULL,
    PRIMARY KEY (case_id, frame_id, series)
);

CREATE TABLE bench_alloc_sites (
    site_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    stack_id INTEGER NOT NULL REFERENCES stacks(stack_id),
    allocs INTEGER NOT NULL,
    requested_bytes INTEGER NOT NULL,
    moved_bytes INTEGER NOT NULL,
    peak_live_bytes INTEGER NOT NULL,
    short_lived_allocs INTEGER NOT NULL,
    is_cow_copy INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE bench_profile_weights (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    series TEXT NOT NULL,
    stack_id INTEGER NOT NULL REFERENCES stacks(stack_id),
    weight INTEGER NOT NULL,
    PRIMARY KEY (case_id, series, stack_id)
);

-- ================= FUZZ / OBSERVATIONS TABLES =================

CREATE TABLE fuzz_progress_ticks (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    tick_idx INTEGER NOT NULL,
    elapsed_ms INTEGER NOT NULL,
    attempted INTEGER NOT NULL,
    accepted INTEGER NOT NULL,
    decode_rejected INTEGER NOT NULL,
    property_rejected INTEGER NOT NULL,
    cov_edges INTEGER,
    cov_features INTEGER,
    corpus_units INTEGER,
    corpus_bytes INTEGER,
    goals_reached INTEGER NOT NULL,
    exec_per_sec REAL,
    peak_rss_mb REAL,
    PRIMARY KEY (target_id, tick_idx)
);

CREATE TABLE fuzz_examples (
    example_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    name TEXT NOT NULL,
    revision TEXT NOT NULL,
    witness_id INTEGER NOT NULL REFERENCES witnesses(witness_id),
    outcome TEXT NOT NULL,
    duration_ms REAL NOT NULL,
    finding_kind TEXT,
    trace_rules_passed INTEGER,
    capture_complete INTEGER,
    dropped_events INTEGER,
    UNIQUE (target_id, name)
);

CREATE TABLE fuzz_regions (
    region_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    scope_kind TEXT NOT NULL,
    example_id INTEGER REFERENCES fuzz_examples(example_id),
    parent_region_id INTEGER REFERENCES fuzz_regions(region_id),
    name TEXT NOT NULL,
    occurrence INTEGER NOT NULL DEFAULT 1,
    complete INTEGER NOT NULL DEFAULT 1,
    allocs INTEGER NOT NULL,
    reallocs INTEGER NOT NULL,
    deallocs INTEGER NOT NULL,
    requested_bytes INTEGER NOT NULL,
    entry_live_allocs INTEGER,
    entry_live_bytes INTEGER,
    exit_live_allocs INTEGER,
    exit_live_bytes INTEGER,
    peak_live_bytes INTEGER NOT NULL,
    baseline_allocs INTEGER,
    baseline_reallocs INTEGER,
    baseline_requested_bytes INTEGER,
    baseline_peak_live_bytes INTEGER,
    baseline_status TEXT,
    observed_inputs INTEGER,
    sampled_inputs INTEGER
);

CREATE TABLE fuzz_goals (
    goal_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    name TEXT NOT NULL,
    required INTEGER NOT NULL DEFAULT 1,
    reached INTEGER NOT NULL DEFAULT 0,
    hit_inputs INTEGER NOT NULL DEFAULT 0,
    first_source TEXT,
    first_attempt INTEGER,
    first_elapsed_ms INTEGER,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    UNIQUE (target_id, name)
);

CREATE TABLE fuzz_trace_events (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    scope_kind TEXT NOT NULL,
    seq INTEGER NOT NULL,
    example_id INTEGER REFERENCES fuzz_examples(example_id),
    event_kind TEXT NOT NULL,
    region_name TEXT,
    name TEXT NOT NULL
);

CREATE UNIQUE INDEX fuzz_trace_events_example
    ON fuzz_trace_events(target_id, scope_kind, example_id, seq) WHERE example_id IS NOT NULL;
CREATE UNIQUE INDEX fuzz_trace_events_other
    ON fuzz_trace_events(target_id, scope_kind, seq) WHERE example_id IS NULL;

CREATE TABLE fuzz_trace_rules (
    rule_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    scope_kind TEXT NOT NULL,
    example_id INTEGER REFERENCES fuzz_examples(example_id),
    region_name TEXT NOT NULL,
    rule_kind TEXT NOT NULL,
    arg_a TEXT NOT NULL,
    arg_b TEXT,
    expected_count INTEGER,
    observed_a INTEGER NOT NULL,
    observed_b INTEGER NOT NULL,
    passed INTEGER NOT NULL
);

CREATE TABLE fuzz_findings (
    finding_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    finding_kind TEXT NOT NULL,
    message TEXT NOT NULL,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    minimized_witness_id INTEGER REFERENCES witnesses(witness_id),
    original_bytes INTEGER NOT NULL,
    minimized_bytes INTEGER,
    shrink_steps INTEGER,
    shrink_duration_ms INTEGER,
    breadcrumbs_json TEXT,
    input_captured INTEGER NOT NULL DEFAULT 1,
    trace_complete INTEGER NOT NULL DEFAULT 1,
    dropped_trace_events INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE fuzz_worst_frontier (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    metric TEXT NOT NULL,
    per_byte INTEGER NOT NULL DEFAULT 0,
    per_byte_floor INTEGER NOT NULL DEFAULT 32,
    budget_limit REAL,
    size_class_bytes INTEGER NOT NULL,
    typical_median REAL,
    worst_value REAL NOT NULL,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    PRIMARY KEY (target_id, metric, size_class_bytes)
);

-- ================= MODEL TABLES =================

CREATE TABLE model_runs (
    target_id INTEGER PRIMARY KEY REFERENCES targets(target_id),
    mode TEXT NOT NULL,
    verdict TEXT NOT NULL,
    extent TEXT,
    depth_limit, -- INTEGER or decimal TEXT beyond I64
    max_depth_reached INTEGER,
    total_states INTEGER,
    total_steps INTEGER,
    verify_mode TEXT,
    blame_mode TEXT,
    outside_rejects INTEGER,
    trace_len_p50 REAL,
    trace_len_max INTEGER,
    paired_target_id INTEGER REFERENCES targets(target_id)
);

CREATE TABLE model_trace_histogram (
    target_id INTEGER NOT NULL REFERENCES model_runs(target_id),
    minimum INTEGER NOT NULL,
    inputs INTEGER NOT NULL,
    PRIMARY KEY (target_id, minimum)
);

CREATE TABLE model_depth_frontier (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    depth INTEGER NOT NULL,
    new_states INTEGER NOT NULL,
    revisited_transitions INTEGER NOT NULL,
    self_loops INTEGER NOT NULL,
    deadlocks INTEGER NOT NULL,
    PRIMARY KEY (target_id, depth)
);

CREATE TABLE model_rules (
    rule_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    name TEXT NOT NULL,
    rule_kind TEXT NOT NULL,
    verdict TEXT NOT NULL,
    hit_count INTEGER,
    blamed INTEGER NOT NULL DEFAULT 0,
    shortest_trace_id INTEGER
);

CREATE TABLE model_events (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    event_name TEXT NOT NULL,
    times_enabled INTEGER NOT NULL,
    times_taken INTEGER NOT NULL,
    times_disabled INTEGER NOT NULL,
    self_loops INTEGER NOT NULL,
    rules_violated_json TEXT NOT NULL,
    rules_reached_json TEXT NOT NULL,
    PRIMARY KEY (target_id, event_name)
);

CREATE TABLE model_trace_steps (
    trace_id INTEGER NOT NULL,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    trace_purpose TEXT NOT NULL,
    rule_name TEXT NOT NULL,
    step_idx INTEGER NOT NULL,
    event_name TEXT,
    state_before_json TEXT NOT NULL,
    state_after_json TEXT NOT NULL,
    diff_json TEXT NOT NULL,
    enabled_events_json TEXT NOT NULL,
    disabled_events_json TEXT NOT NULL,
    rules_triggered_json TEXT NOT NULL,
    PRIMARY KEY (trace_id, step_idx)
);

CREATE TABLE model_abstract_edges (
    edge_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    from_state_id TEXT NOT NULL,
    from_label TEXT NOT NULL,
    from_depth INTEGER NOT NULL,
    to_state_id TEXT NOT NULL,
    to_label TEXT NOT NULL,
    to_depth INTEGER NOT NULL,
    event_name TEXT NOT NULL,
    transition_count INTEGER NOT NULL DEFAULT 1,
    is_init INTEGER NOT NULL DEFAULT 0,
    is_at_rest INTEGER NOT NULL DEFAULT 0,
    is_stranded_scc INTEGER NOT NULL DEFAULT 0,
    on_counterexample INTEGER NOT NULL DEFAULT 0
);

-- ================= SOLVE TABLES =================

CREATE TABLE solve_claims (
    claim_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    name TEXT NOT NULL,
    query_kind TEXT NOT NULL,
    verdict TEXT NOT NULL,
    wall_ns INTEGER,
    free_variables INTEGER,
    input_bits INTEGER,
    solver_variables INTEGER,
    clauses INTEGER,
    conflicts INTEGER,
    conflict_budget NOT NULL, -- INTEGER or decimal TEXT beyond I64
    decisions INTEGER,
    propagations INTEGER,
    restarts INTEGER,
    assumptions_json TEXT,
    error_message TEXT
);

CREATE TABLE solve_variables (
    claim_id INTEGER NOT NULL REFERENCES solve_claims(claim_id),
    solution_index INTEGER NOT NULL DEFAULT 0,
    var_order INTEGER NOT NULL,
    name TEXT NOT NULL,
    sort TEXT NOT NULL DEFAULT 'number',
    width_bits INTEGER NOT NULL,
    -- Decimal text preserves the full unsigned 64-bit range.
    range_lo TEXT,
    range_hi TEXT,
    value_u64 TEXT,
    signed_i64 INTEGER,
    near_proposal_u64 TEXT,
    boundary_tag TEXT,
    PRIMARY KEY (claim_id, solution_index, var_order)
);

CREATE TABLE solve_blast_ops (
    claim_id INTEGER NOT NULL REFERENCES solve_claims(claim_id),
    op_name TEXT NOT NULL,
    width_bits INTEGER NOT NULL,
    op_count INTEGER NOT NULL,
    clauses_added INTEGER NOT NULL,
    PRIMARY KEY (claim_id, op_name, width_bits)
);

CREATE TABLE solve_eval_nodes (
    claim_id INTEGER NOT NULL REFERENCES solve_claims(claim_id),
    solution_index INTEGER NOT NULL DEFAULT 0,
    node_id INTEGER NOT NULL,
    parent_node_id INTEGER,
    label TEXT NOT NULL,
    op_name TEXT NOT NULL,
    width_bits INTEGER,
    value_u64 TEXT,
    signed_i64 INTEGER,
    defined INTEGER NOT NULL,
    claim_holds INTEGER,
    is_fault_origin INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (claim_id, solution_index, node_id)
);

-- ================= PROFILE TABLES =================

CREATE TABLE profile_inputs (
    input_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    probe_seq INTEGER NOT NULL DEFAULT 0,
    name TEXT NOT NULL,
    source_kind TEXT NOT NULL,
    witness_id INTEGER NOT NULL REFERENCES witnesses(witness_id),
    byte_len INTEGER NOT NULL,
    accepted INTEGER NOT NULL,
    ns_min REAL NOT NULL,
    ns_median REAL NOT NULL,
    ns_iqr REAL NOT NULL,
    insns_min REAL,
    insns_median REAL,
    cycles_min REAL,
    allocs INTEGER NOT NULL,
    alloc_bytes INTEGER NOT NULL,
    peak_live_bytes INTEGER NOT NULL,
    realloc_moved_bytes INTEGER,
    stack_bytes INTEGER,
    edges_hit INTEGER
);

CREATE TABLE profile_weights (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    probe_seq INTEGER NOT NULL DEFAULT 0,
    series TEXT NOT NULL,
    stack_id INTEGER NOT NULL REFERENCES stacks(stack_id),
    weight INTEGER NOT NULL,
    PRIMARY KEY (target_id, probe_seq, series, stack_id)
);

CREATE TABLE profile_coverage_lines (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    probe_seq INTEGER NOT NULL DEFAULT 0,
    source_id INTEGER NOT NULL REFERENCES source_files(source_id),
    line INTEGER NOT NULL,
    hits INTEGER,
    cpu_samples INTEGER,
    alloc_bytes INTEGER,
    PRIMARY KEY (target_id, probe_seq, source_id, line)
);

CREATE TABLE profile_coverage_functions (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    probe_seq INTEGER NOT NULL DEFAULT 0,
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    edges_total INTEGER NOT NULL,
    edges_hit INTEGER NOT NULL,
    PRIMARY KEY (target_id, probe_seq, frame_id)
);

-- ================= ERGONOMIC SQL VIEWS =================

CREATE VIEW v_suite_overview AS
SELECT t.target_id, t.seq_order, t.name, t.kind, t.module_hint, t.status, t.trust_level,
       t.started_ms, t.duration_ms, t.summary_line
FROM targets t
ORDER BY t.seq_order;

CREATE VIEW v_bench_run_health AS
SELECT c.target_id, c.case_id, c.label, c.x_value, s.run_idx,
       s.ns, s.instructions, s.cycles,
       CASE WHEN s.cycles > 0 THEN ROUND(s.instructions / s.cycles, 3) END AS ipc,
       CASE WHEN s.ns > 0 THEN ROUND(s.cycles / s.ns, 3) END AS effective_ghz
FROM bench_run_samples s
JOIN bench_cases c ON c.case_id = s.case_id;

CREATE VIEW v_bench_case_summary AS
SELECT c.target_id, c.case_id, c.probe_seq, c.case_index, c.label, c.x_value, c.runs,
       c.single_run, m.metric, m.median, m.q3 - m.q1 AS iqr, m.mad,
       m.ci_low, m.ci_high, c.minor_page_faults, c.major_page_faults,
       ROUND(100.0 * c.unwind_rooted / NULLIF(c.unwind_samples, 0), 2) AS unwind_pct
FROM bench_cases c
LEFT JOIN bench_case_metrics m ON m.case_id = c.case_id;

CREATE VIEW v_fuzz_goal_gaps AS
SELECT t.target_id, g.goal_id, t.name AS target_name, g.name AS goal_name, g.required, g.reached,
       g.hit_inputs, g.first_source, g.first_elapsed_ms
FROM fuzz_goals g
JOIN targets t ON t.target_id = g.target_id
WHERE g.required = 1 OR g.reached = 1
ORDER BY g.reached ASC, g.hit_inputs ASC;

CREATE VIEW v_solve_pressure AS
SELECT c.claim_id, c.target_id, t.name AS target_name, c.name AS claim_name, c.verdict,
       c.input_bits, c.solver_variables, c.clauses,
       ROUND(CAST(c.clauses AS REAL) / NULLIF(c.solver_variables, 0), 2) AS clause_var_ratio,
       c.conflicts, c.conflict_budget,
       ROUND(100.0 * c.conflicts / NULLIF(CAST(c.conflict_budget AS REAL), 0), 2) AS budget_pct,
       ROUND(CAST(c.propagations AS REAL) / NULLIF(c.decisions, 0), 1) AS props_per_decision
FROM solve_claims c
JOIN targets t ON t.target_id = c.target_id;

-- Index target and case slices that are not already covered by their primary key.
CREATE INDEX idx_notes_target ON notes(target_id);
CREATE INDEX idx_evidence_links_from ON evidence_links(from_target_id);
CREATE INDEX idx_evidence_links_to ON evidence_links(to_target_id);
CREATE INDEX idx_bench_fits_target ON bench_growth_fits(target_id);
CREATE INDEX idx_bench_alloc_sites_target ON bench_alloc_sites(target_id, case_id);
CREATE INDEX idx_fuzz_examples_target ON fuzz_examples(target_id);
CREATE INDEX idx_fuzz_regions_target ON fuzz_regions(target_id, scope_kind, example_id);
CREATE INDEX idx_fuzz_goals_target ON fuzz_goals(target_id);
CREATE INDEX idx_fuzz_trace_rules_target ON fuzz_trace_rules(target_id, scope_kind, example_id);
CREATE INDEX idx_fuzz_findings_target ON fuzz_findings(target_id);
CREATE INDEX idx_model_rules_target ON model_rules(target_id);
CREATE INDEX idx_model_trace_steps_target ON model_trace_steps(target_id, trace_id, step_idx);
CREATE INDEX idx_model_abstract_edges_target ON model_abstract_edges(target_id);
CREATE INDEX idx_solve_claims_target ON solve_claims(target_id);
CREATE INDEX idx_profile_inputs_target ON profile_inputs(target_id, source_kind);
