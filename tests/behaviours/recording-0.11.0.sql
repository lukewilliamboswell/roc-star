-- A recording that roc-star 0.11.0 made: a proof that failed and a model that held.
PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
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
CREATE TABLE bench_case_params (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    param_name TEXT NOT NULL,
    param_value REAL NOT NULL,
    is_size INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (case_id, param_name)
);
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
CREATE TABLE bench_function_case_weights (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    series TEXT NOT NULL,
    share REAL NOT NULL,
    PRIMARY KEY (case_id, frame_id, series)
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
CREATE TABLE bench_profile_weights (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    series TEXT NOT NULL,
    stack_id INTEGER NOT NULL REFERENCES stacks(stack_id),
    weight INTEGER NOT NULL,
    PRIMARY KEY (case_id, series, stack_id)
);
CREATE TABLE bench_run_samples (
    case_id INTEGER NOT NULL REFERENCES bench_cases(case_id),
    run_idx INTEGER NOT NULL,
    ns REAL NOT NULL,
    instructions REAL,
    cycles REAL,
    PRIMARY KEY (case_id, run_idx)
);
CREATE TABLE evidence_links (
    link_id INTEGER PRIMARY KEY,
    from_target_id INTEGER NOT NULL REFERENCES targets(target_id),
    to_target_id INTEGER NOT NULL REFERENCES targets(target_id),
    link_kind TEXT NOT NULL,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    note TEXT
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
CREATE TABLE fuzz_trace_events (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    scope_kind TEXT NOT NULL,
    seq INTEGER NOT NULL,
    example_id INTEGER REFERENCES fuzz_examples(example_id),
    event_kind TEXT NOT NULL,
    region_name TEXT,
    name TEXT NOT NULL
);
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
INSERT INTO "model_abstract_edges" VALUES(1,2,'0','0',0,'1','1',1,'Add',1,1,0,0,0);
INSERT INTO "model_abstract_edges" VALUES(2,2,'1','1',1,'2','2',2,'Add',1,0,0,0,0);
INSERT INTO "model_abstract_edges" VALUES(3,2,'2','2',2,'3','3',3,'Add',1,0,1,0,0);
CREATE TABLE model_depth_frontier (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    depth INTEGER NOT NULL,
    new_states INTEGER NOT NULL,
    revisited_transitions INTEGER NOT NULL,
    self_loops INTEGER NOT NULL,
    deadlocks INTEGER NOT NULL,
    PRIMARY KEY (target_id, depth)
);
INSERT INTO "model_depth_frontier" VALUES(2,0,1,0,0,0);
INSERT INTO "model_depth_frontier" VALUES(2,1,1,0,0,0);
INSERT INTO "model_depth_frontier" VALUES(2,2,1,0,0,0);
INSERT INTO "model_depth_frontier" VALUES(2,3,1,0,0,0);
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
INSERT INTO "model_events" VALUES(2,'Add',3,3,1,0,'[]','[]');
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
INSERT INTO "model_rules" VALUES(1,2,'below four','always','held',NULL,0,NULL);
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
    cycle_start_step INTEGER,
    bounded_reason TEXT,
    k_bound INTEGER,
    actions_checked INTEGER,
    por_mode TEXT,
    por_disabled_reason TEXT,
    dedup_mode TEXT,
    paired_target_id INTEGER REFERENCES targets(target_id)
);
INSERT INTO "model_runs" VALUES(2,'bfs_search','Holds','Exhausted',9,3,4,3,'EveryStep','FirstRule',NULL,NULL,NULL,NULL,NULL,NULL,NULL,'disabled',NULL,'Exact',NULL);
CREATE TABLE model_trace_histogram (
    target_id INTEGER NOT NULL REFERENCES model_runs(target_id),
    minimum INTEGER NOT NULL,
    inputs INTEGER NOT NULL,
    PRIMARY KEY (target_id, minimum)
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
CREATE TABLE mutant_results (
    mutant_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    slot INTEGER NOT NULL,
    name TEXT NOT NULL,
    outcome TEXT NOT NULL,
    kill_kind TEXT,
    primary_rule TEXT,
    blamed_rules_json TEXT,
    trace_len INTEGER,
    states_visited INTEGER,
    steps_checked INTEGER,
    duration_ms INTEGER,
    phase TEXT,
    witness_id INTEGER REFERENCES witnesses(witness_id),
    witness_text TEXT,
    error_message TEXT,
    UNIQUE (target_id, slot),
    UNIQUE (target_id, name)
);
CREATE TABLE mutant_summaries (
    target_id INTEGER PRIMARY KEY REFERENCES targets(target_id),
    mode TEXT NOT NULL,
    baseline_ok INTEGER NOT NULL DEFAULT 0,
    baseline_status TEXT,
    baseline_duration_ms INTEGER,
    total_mutants INTEGER NOT NULL DEFAULT 0,
    killed_mutants INTEGER NOT NULL DEFAULT 0,
    survived_mutants INTEGER NOT NULL DEFAULT 0,
    crashed_mutants INTEGER NOT NULL DEFAULT 0,
    errored_mutants INTEGER NOT NULL DEFAULT 0,
    mutation_score_pct REAL,
    seconds_per_mutant INTEGER,
    paired_target_id INTEGER REFERENCES targets(target_id)
);
CREATE TABLE notes (
    note_id INTEGER PRIMARY KEY,
    target_id INTEGER REFERENCES targets(target_id),
    severity TEXT NOT NULL, -- info | caveat | warning | error
    code TEXT NOT NULL,
    message TEXT NOT NULL
);
INSERT INTO "notes" VALUES(1,NULL,'caveat','no_pmu','Hardware counters were unavailable. Timing uses the monotonic wall clock.');
CREATE TABLE probes (
    probe_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    status TEXT NOT NULL CHECK (status IN ('running','verified','inconclusive','finding','error','cancelled')),
    started_at_utc TEXT NOT NULL,
    finished_at_utc TEXT,
    summary TEXT
);
CREATE TABLE profile_coverage_functions (
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    probe_seq INTEGER NOT NULL DEFAULT 0,
    frame_id INTEGER NOT NULL REFERENCES frames(frame_id),
    edges_total INTEGER NOT NULL,
    edges_hit INTEGER NOT NULL,
    PRIMARY KEY (target_id, probe_seq, frame_id)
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
CREATE TABLE run_meta (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    schema_version TEXT NOT NULL CHECK (schema_version = 'roc-star-db/2'),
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
INSERT INTO "run_meta" VALUES(1,'roc-star-db/2','2026-12-22T06:35:26.897Z','2026-12-22T06:35:27.148Z','findings','old.exe suite --db=old.sqlite',NULL,NULL,NULL,NULL,NULL,NULL,'old.exe','96288e7b1bbca695993038fbeabf132af2d106df09d8b54d92240230d24e433f',NULL,0,'windows',NULL,'x86_64','gnu','AMD64',NULL,16,NULL,NULL,33409024000,4096,NULL,'ns','none','none',0,0.0,NULL,'QueryPerformanceCounter',100.0,NULL,1,NULL,NULL,NULL,NULL,NULL);
CREATE TABLE solve_blast_ops (
    claim_id INTEGER NOT NULL REFERENCES solve_claims(claim_id),
    op_name TEXT NOT NULL,
    width_bits INTEGER NOT NULL,
    op_count INTEGER NOT NULL,
    clauses_added INTEGER NOT NULL,
    PRIMARY KEY (claim_id, op_name, width_bits)
);
INSERT INTO "solve_blast_ops" VALUES(1,'less',8,1,27);
INSERT INTO "solve_blast_ops" VALUES(1,'query_and_domain',0,1,3);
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
    error_message TEXT,
    certified INTEGER NOT NULL DEFAULT 0,
    certify_requested INTEGER NOT NULL DEFAULT 0,
    proof_steps INTEGER,
    unsat_core_json TEXT,
    dropped_hypotheses_json TEXT,
    vacuous INTEGER NOT NULL DEFAULT 0,
    vacuity_status TEXT,
    necessity_status TEXT,
    expect_mode TEXT,
    diagnostic_json TEXT
);
INSERT INTO "solve_claims" VALUES(1,1,'always below seven','prove','Refuted',402100,1,8,18,30,0,1000,5,16,0,NULL,NULL,0,1,NULL,NULL,NULL,0,'not_applicable','not_checked',NULL,NULL);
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
INSERT INTO "solve_eval_nodes" VALUES(1,0,0,NULL,'less','less',1,NULL,NULL,1,0,0);
INSERT INTO "solve_eval_nodes" VALUES(1,0,1,0,'a','variable',8,'7',7,1,NULL,0);
INSERT INTO "solve_eval_nodes" VALUES(1,0,2,0,'7','literal',8,'7',7,1,NULL,0);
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
INSERT INTO "solve_variables" VALUES(1,0,0,'a','number',8,'0','255','7',7,NULL,NULL);
CREATE TABLE source_files (
    source_id INTEGER PRIMARY KEY,
    module TEXT NOT NULL,
    path TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    mtime_mismatch INTEGER NOT NULL DEFAULT 0,
    content TEXT NOT NULL,
    UNIQUE (module, path, sha256)
);
CREATE TABLE stacks (
    stack_id INTEGER PRIMARY KEY,
    depth INTEGER NOT NULL,
    frame_ids_json TEXT NOT NULL UNIQUE
);
CREATE TABLE targets (
    target_id INTEGER PRIMARY KEY,
    seq_order INTEGER NOT NULL UNIQUE CHECK (seq_order >= 1),
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('solve', 'model_explore', 'model_mutants', 'fuzz', 'fuzz_mutants', 'bench_workload', 'bench_scenario', 'profile')),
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
INSERT INTO "targets" VALUES(1,1,'always below seven','solve',NULL,'finding','full','finding',153,147,NULL,NULL);
INSERT INTO "targets" VALUES(2,2,'counts to three','model_explore',NULL,'verified','full','verified',301,29,NULL,NULL);
CREATE TABLE trace (
    seq INTEGER PRIMARY KEY,
    ts_ns INTEGER NOT NULL,
    thread INTEGER NOT NULL,
    scope TEXT NOT NULL CHECK (scope IN ('host', 'app')),
    phase TEXT NOT NULL CHECK (phase IN ('begin', 'end', 'point')),
    name TEXT NOT NULL,
    -- On an end, the seq of its begin; otherwise the begin it happened inside.
    span INTEGER,
    payload TEXT CHECK (payload IS NULL OR json_valid(payload)),
    target_id INTEGER REFERENCES targets(target_id),
    worker_seq INTEGER,
    worker_ns INTEGER
);
INSERT INTO "trace" VALUES(1,452800,32452,'host','begin','suite',NULL,'{"members":2,"fuzz_seconds":60,"instrumented":false}',NULL,NULL,NULL);
INSERT INTO "trace" VALUES(2,756300,32452,'host','begin','member',1,'{"name":"always below seven","kind":"solve"}',1,NULL,NULL);
INSERT INTO "trace" VALUES(3,822700,32452,'host','begin','worker',2,'{"role":"member"}',1,NULL,NULL);
INSERT INTO "trace" VALUES(4,137171200,32452,'host','point','worker.spawned',3,'{"pid":33768}',1,NULL,NULL);
INSERT INTO "trace" VALUES(5,145219900,32452,'host','begin','frame',3,'{"tag":"solve_start","len":17,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(6,145477900,32452,'host','end','frame',5,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(7,145826300,32452,'host','begin','frame',3,'{"tag":"solve_claims","len":502,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(8,145993700,32452,'host','end','frame',7,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(9,146031600,32452,'host','begin','frame',3,'{"tag":"solve_blast_ops","len":81,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(10,146103100,32452,'host','end','frame',9,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(11,146248100,32452,'host','begin','frame',3,'{"tag":"solve_blast_ops","len":92,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(12,146322500,32452,'host','end','frame',11,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(13,146355400,32452,'host','begin','frame',3,'{"tag":"solve_variables","len":194,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(14,146425100,32452,'host','end','frame',13,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(15,146473400,32452,'host','begin','frame',3,'{"tag":"solve_eval_nodes","len":211,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(16,146551600,32452,'host','end','frame',15,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(17,146598600,32452,'host','begin','frame',3,'{"tag":"solve_eval_nodes","len":202,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(18,146659800,32452,'host','end','frame',17,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(19,146819000,32452,'host','begin','frame',3,'{"tag":"solve_eval_nodes","len":201,"claim":0}',1,NULL,NULL);
INSERT INTO "trace" VALUES(20,146885600,32452,'host','end','frame',19,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(21,146917800,32452,'host','begin','frame',3,'{"tag":"verdict","len":1,"verdict":2}',1,NULL,NULL);
INSERT INTO "trace" VALUES(22,146951100,32452,'host','end','frame',21,'{"accepted":true}',1,NULL,NULL);
INSERT INTO "trace" VALUES(23,147740200,32452,'host','point','worker.exit',3,'{"exited":true,"exit_code":1,"raw":1}',1,NULL,NULL);
INSERT INTO "trace" VALUES(24,148017200,32452,'host','point','stream.end',3,'{"truncated":false,"pending_bytes":0,"frames":9}',1,NULL,NULL);
INSERT INTO "trace" VALUES(25,148132200,32452,'host','end','worker',3,'{"reaped":true,"exited":true,"exit_code":1,"truncated":false,"frames":9}',1,NULL,NULL);
INSERT INTO "trace" VALUES(26,148340900,32452,'host','end','member',2,'{"status":"finding","reason":"verdict"}',1,NULL,NULL);
INSERT INTO "trace" VALUES(27,148468100,32452,'host','begin','member',1,'{"name":"counts to three","kind":"model_explore"}',2,NULL,NULL);
INSERT INTO "trace" VALUES(28,152823700,32452,'host','begin','worker',27,'{"role":"member"}',2,NULL,NULL);
INSERT INTO "trace" VALUES(29,157465400,32452,'host','point','worker.spawned',28,'{"pid":6388}',2,NULL,NULL);
INSERT INTO "trace" VALUES(30,175827000,32452,'host','point','worker.exit',28,'{"exited":true,"exit_code":0,"raw":0}',2,NULL,NULL);
INSERT INTO "trace" VALUES(31,175996600,32452,'host','begin','frame',28,'{"tag":"model_depth_frontier","len":81}',2,NULL,NULL);
INSERT INTO "trace" VALUES(32,176128300,32452,'host','end','frame',31,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(33,176167900,32452,'host','begin','frame',28,'{"tag":"model_depth_frontier","len":81}',2,NULL,NULL);
INSERT INTO "trace" VALUES(34,176226600,32452,'host','end','frame',33,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(35,176255000,32452,'host','begin','frame',28,'{"tag":"model_depth_frontier","len":81}',2,NULL,NULL);
INSERT INTO "trace" VALUES(36,176307000,32452,'host','end','frame',35,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(37,176464200,32452,'host','begin','frame',28,'{"tag":"model_depth_frontier","len":81}',2,NULL,NULL);
INSERT INTO "trace" VALUES(38,176524200,32452,'host','end','frame',37,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(39,176552500,32452,'host','begin','frame',28,'{"tag":"model_runs","len":322}',2,NULL,NULL);
INSERT INTO "trace" VALUES(40,176622200,32452,'host','end','frame',39,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(41,176683200,32452,'host','begin','frame',28,'{"tag":"model_rules","len":116}',2,NULL,NULL);
INSERT INTO "trace" VALUES(42,176781900,32452,'host','end','frame',41,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(43,176812800,32452,'host','begin','frame',28,'{"tag":"model_events","len":141}',2,NULL,NULL);
INSERT INTO "trace" VALUES(44,176874000,32452,'host','end','frame',43,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(45,176931600,32452,'host','begin','frame',28,'{"tag":"model_abstract_edges","len":223}',2,NULL,NULL);
INSERT INTO "trace" VALUES(46,176999500,32452,'host','end','frame',45,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(47,177026700,32452,'host','begin','frame',28,'{"tag":"model_abstract_edges","len":224}',2,NULL,NULL);
INSERT INTO "trace" VALUES(48,177081000,32452,'host','end','frame',47,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(49,177185100,32452,'host','begin','frame',28,'{"tag":"model_abstract_edges","len":223}',2,NULL,NULL);
INSERT INTO "trace" VALUES(50,177248300,32452,'host','end','frame',49,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(51,177280200,32452,'host','begin','frame',28,'{"tag":"verdict","len":1,"verdict":0}',2,NULL,NULL);
INSERT INTO "trace" VALUES(52,177307800,32452,'host','end','frame',51,'{"accepted":true}',2,NULL,NULL);
INSERT INTO "trace" VALUES(53,177343700,32452,'host','point','stream.end',28,'{"truncated":false,"pending_bytes":0,"frames":11}',2,NULL,NULL);
INSERT INTO "trace" VALUES(54,177505400,32452,'host','end','worker',28,'{"reaped":true,"exited":true,"exit_code":0,"truncated":false,"frames":11}',2,NULL,NULL);
INSERT INTO "trace" VALUES(55,177847400,32452,'host','end','member',27,'{"status":"verified","reason":"verdict"}',2,NULL,NULL);
INSERT INTO "trace" VALUES(56,177956600,32452,'host','end','suite',1,'{"status":"findings","exit_code":1}',NULL,NULL,NULL);
INSERT INTO "trace" VALUES(57,177990400,32452,'host','point','run.end',NULL,'{"ending":"exit","exit_code":1,"reason":"findings"}',NULL,NULL,NULL);
CREATE TABLE trace_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
INSERT INTO "trace_meta" VALUES('trace_version','roc-star-suite-trace/1');
INSERT INTO "trace_meta" VALUES('app','old.exe');
INSERT INTO "trace_meta" VALUES('app_build','96288e7b1bbca695993038fbeabf132af2d106df09d8b54d92240230d24e433f');
INSERT INTO "trace_meta" VALUES('host_build','unreleased+windows-x86_64-gnu+zig0.17.1+fast');
INSERT INTO "trace_meta" VALUES('host_os','windows');
INSERT INTO "trace_meta" VALUES('detail','frames');
INSERT INTO "trace_meta" VALUES('payloads','full');
INSERT INTO "trace_meta" VALUES('payload_encoding','json');
INSERT INTO "trace_meta" VALUES('full_buffer','wait');
INSERT INTO "trace_meta" VALUES('driver','spec');
INSERT INTO "trace_meta" VALUES('frame_bodies','facts');
INSERT INTO "trace_meta" VALUES('app_order','relayed');
INSERT INTO "trace_meta" VALUES('app_inputs','examples,findings');
INSERT INTO "trace_meta" VALUES('app_full_buffer','drop');
INSERT INTO "trace_meta" VALUES('app_event_limit','1024');
INSERT INTO "trace_meta" VALUES('app_value_limit','4096');
INSERT INTO "trace_meta" VALUES('app_values_limit','262144');
CREATE TABLE witnesses (
    witness_id INTEGER PRIMARY KEY,
    sha256 TEXT NOT NULL UNIQUE,
    byte_len INTEGER NOT NULL,
    raw_bytes BLOB NOT NULL,
    shown_text TEXT
);
CREATE TABLE worker_notes (
    note_id INTEGER PRIMARY KEY,
    target_id INTEGER NOT NULL REFERENCES targets(target_id),
    severity TEXT NOT NULL DEFAULT 'info' CHECK (severity IN ('info', 'caveat', 'warning', 'error')),
    code TEXT NOT NULL,
    trust_level TEXT NOT NULL DEFAULT 'full' CHECK (trust_level IN ('full', 'caveat', 'degraded')),
    message TEXT NOT NULL,
    details_json TEXT
);
CREATE INDEX probes_target ON probes(target_id, probe_id);
CREATE UNIQUE INDEX fuzz_trace_events_example
    ON fuzz_trace_events(target_id, scope_kind, example_id, seq) WHERE example_id IS NOT NULL;
CREATE UNIQUE INDEX fuzz_trace_events_other
    ON fuzz_trace_events(target_id, scope_kind, seq) WHERE example_id IS NULL;
CREATE VIEW v_trace_spans AS
SELECT b.seq, e.seq AS end_seq, b.scope, b.name, b.target_id, b.span AS parent,
       b.ts_ns AS start_ns, e.ts_ns - b.ts_ns AS duration_ns,
       b.payload AS args, e.payload AS result
FROM trace b
LEFT JOIN trace e ON e.span = b.seq AND e.phase = 'end'
WHERE b.phase = 'begin';
CREATE VIEW trace_integrity AS
SELECT count(*) AS records, coalesce(max(seq), 0) - count(*) AS lost,
       coalesce(max(name = 'run.end'), 0) AS ended
FROM trace;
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
CREATE VIEW spec_mutants AS
SELECT m.mutant_id, m.target_id, m.slot, m.name AS mutant_name, m.name,
       m.outcome, m.kill_kind, m.primary_rule, m.blamed_rules_json,
       m.trace_len, m.states_visited, m.steps_checked, m.duration_ms,
       m.phase, m.witness_id, m.witness_text, m.error_message
FROM mutant_results m;
CREATE VIEW v_spec_mutation_score AS
SELECT t.target_id, t.name AS target_name, t.kind,
       coalesce(s.baseline_ok, 1) AS baseline_ok,
       coalesce(s.total_mutants, count(m.mutant_id)) AS total_mutants,
       coalesce(s.killed_mutants, coalesce(sum(CASE WHEN m.outcome IN ('Killed', 'KilledByCrash') THEN 1 ELSE 0 END), 0)) AS killed_mutants,
       coalesce(s.survived_mutants, coalesce(sum(CASE WHEN m.outcome = 'Survived' THEN 1 ELSE 0 END), 0)) AS survived_mutants,
       coalesce(s.crashed_mutants, coalesce(sum(CASE WHEN m.outcome = 'KilledByCrash' THEN 1 ELSE 0 END), 0)) AS crashed_mutants,
       coalesce(
           s.mutation_score_pct,
           CASE
               WHEN coalesce(s.total_mutants, count(m.mutant_id)) = 0 THEN NULL
               ELSE ROUND(100.0 * coalesce(s.killed_mutants, sum(CASE WHEN m.outcome IN ('Killed', 'KilledByCrash') THEN 1 ELSE 0 END)) / coalesce(s.total_mutants, count(m.mutant_id)), 2)
           END
       ) AS mutation_score_pct
FROM targets t
LEFT JOIN mutant_summaries s ON s.target_id = t.target_id
LEFT JOIN mutant_results m ON m.target_id = t.target_id
WHERE t.kind IN ('model_mutants', 'fuzz_mutants')
GROUP BY t.target_id;
CREATE VIEW v_solve_bottlenecks AS
SELECT c.claim_id, c.target_id, t.name AS target_name, c.name AS claim_name,
       c.query_kind, c.verdict, c.certified, c.vacuous, c.expect_mode,
       c.clauses, c.conflicts, c.conflict_budget,
       b.op_name AS top_op_name,
       b.width_bits AS top_op_width_bits,
       b.op_count AS top_op_count,
       b.clauses_added AS top_op_clauses,
       ROUND(100.0 * b.clauses_added / NULLIF(c.clauses, 0), 2) AS clause_share_pct,
       e.node_id AS fault_node_id,
       e.label AS fault_label,
       e.op_name AS fault_op_name,
       c.unsat_core_json
FROM solve_claims c
JOIN targets t ON t.target_id = c.target_id
LEFT JOIN solve_blast_ops b ON b.claim_id = c.claim_id
    AND b.op_name <> 'query_and_domain'
    AND NOT EXISTS (
        SELECT 1 FROM solve_blast_ops b2
        WHERE b2.claim_id = c.claim_id
          AND b2.op_name <> 'query_and_domain'
          AND (b2.clauses_added > b.clauses_added
               OR (b2.clauses_added = b.clauses_added AND (b2.op_name < b.op_name OR (b2.op_name = b.op_name AND b2.width_bits < b.width_bits))))
    )
LEFT JOIN solve_eval_nodes e ON e.claim_id = c.claim_id
    AND e.solution_index = 0
    AND e.is_fault_origin = 1
    AND NOT EXISTS (
        SELECT 1 FROM solve_eval_nodes e2
        WHERE e2.claim_id = c.claim_id AND e2.solution_index = 0 AND e2.is_fault_origin = 1 AND e2.node_id < e.node_id
    );
CREATE VIEW v_model_diagnostics AS
SELECT m.target_id, t.name AS target_name, t.status, m.mode, m.verdict, m.extent,
       m.bounded_reason, m.cycle_start_step, m.k_bound, m.actions_checked,
       m.por_mode, m.por_disabled_reason, m.dedup_mode,
       m.depth_limit, m.max_depth_reached, m.total_states, m.total_steps,
       m.outside_rejects,
       (SELECT json_group_array(r.name) FROM model_rules r WHERE r.target_id = m.target_id AND r.blamed = 1) AS blamed_rules_json,
       (SELECT json_group_array(r.name) FROM model_rules r WHERE r.target_id = m.target_id AND r.verdict = 'unreached') AS unreached_rules_json,
       (SELECT json_group_array(e.event_name) FROM model_events e WHERE e.target_id = m.target_id AND e.times_enabled = 0) AS dead_events_json,
       (SELECT max(s.step_idx) FROM model_trace_steps s WHERE s.target_id = m.target_id AND s.trace_purpose IN ('counterexample', 'crash_trace', 'lasso_stem', 'lasso_cycle')) AS shortest_counterexample_len
FROM model_runs m
JOIN targets t ON t.target_id = m.target_id;
CREATE VIEW v_fuzz_health AS
SELECT t.target_id, t.name AS target_name, t.status, t.trust_level,
       coalesce(lt.attempted, 0) AS attempted,
       coalesce(lt.accepted, 0) AS accepted,
       coalesce(lt.decode_rejected, 0) AS decode_rejected,
       coalesce(lt.property_rejected, 0) AS property_rejected,
       m.outside_rejects,
       (SELECT count(*) FROM fuzz_goals g WHERE g.target_id = t.target_id AND g.required = 1) AS required_goals,
       (SELECT count(*) FROM fuzz_goals g WHERE g.target_id = t.target_id AND g.required = 1 AND g.reached = 0) AS unreached_goals,
       (SELECT json_group_array(g.name) FROM fuzz_goals g WHERE g.target_id = t.target_id AND g.required = 1 AND g.reached = 0) AS unreached_goal_names_json,
       (SELECT count(*) FROM fuzz_findings f WHERE f.target_id = t.target_id) AS finding_count,
       (SELECT group_concat(DISTINCT f.finding_kind) FROM fuzz_findings f WHERE f.target_id = t.target_id) AS finding_kinds
FROM targets t
LEFT JOIN fuzz_progress_ticks lt ON lt.target_id = t.target_id
    AND lt.tick_idx = (SELECT max(tick_idx) FROM fuzz_progress_ticks p WHERE p.target_id = t.target_id)
LEFT JOIN model_runs m ON m.target_id = t.target_id
WHERE t.kind = 'fuzz';
CREATE VIEW v_bench_health AS
SELECT t.target_id, t.name AS target_name, t.kind, t.status, t.trust_level,
       (SELECT count(*) FROM bench_cases c WHERE c.target_id = t.target_id AND c.probe_seq = 0 AND c.failed_stage IS NOT NULL) AS failed_cases,
       (SELECT max(g.max_growth_over) FROM bench_growth_fits g WHERE g.target_id = t.target_id) AS max_growth_over,
       (SELECT max(CASE WHEN g.unsettled_reason IS NOT NULL THEN 1 ELSE 0 END) FROM bench_growth_fits g WHERE g.target_id = t.target_id) AS has_unsettled_fit,
       (SELECT group_concat(DISTINCT g.unsettled_reason) FROM bench_growth_fits g WHERE g.target_id = t.target_id AND g.unsettled_reason IS NOT NULL) AS unsettled_reasons,
       json_extract(t.validity_json, '$.machine_busy') AS machine_busy,
       json_extract(t.validity_json, '$.sentinel_drift') AS sentinel_drift
FROM targets t
WHERE t.kind IN ('bench_workload', 'bench_scenario');
CREATE VIEW v_repair_queue AS
SELECT CASE t.status
           WHEN 'error' THEN 1
           WHEN 'finding' THEN 2
           WHEN 'inconclusive' THEN 3
           ELSE 4
       END AS priority,
       t.target_id, t.seq_order, t.name AS target_name, t.kind, t.status, t.trust_level,
       CASE
           WHEN t.kind IN ('solve', 'model_explore') AND (
               EXISTS (
                   SELECT 1 FROM solve_claims s WHERE s.target_id = t.target_id AND s.verdict IN ('Disagreement', 'InvalidProof')
               ) OR EXISTS (
                   SELECT 1 FROM model_runs m WHERE m.target_id = t.target_id AND m.verdict IN ('Disagreement', 'InvalidProof')
               )
           ) THEN 'platform_defect'
           WHEN t.kind = 'solve' AND (
               EXISTS (
                   SELECT 1 FROM solve_claims s WHERE s.target_id = t.target_id AND (s.vacuous = 1 OR s.verdict IN ('Vacuous', 'Problem', 'Disabled') OR (s.verdict = 'None' AND s.expect_mode = 'Satisfiable'))
               ) OR EXISTS (
                   SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code IN ('solve_redundant_given', 'solve_disabled_by_truth_false', 'solve_vacuous_disjunction')
               ) OR EXISTS (
                   SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code IN ('solve_redundant_given', 'solve_disabled_by_truth_false', 'solve_vacuous_disjunction')
               )
           ) THEN 'spec_or_invariant_defect'
           WHEN t.kind = 'solve' AND (
               EXISTS (
                   SELECT 1 FROM solve_claims s WHERE s.target_id = t.target_id AND (s.verdict IN ('GaveUp','Incomplete') OR s.necessity_status = 'budget_skipped')
               ) OR EXISTS (
                   SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code IN ('solve_vacuity_check_capped', 'solve_necessity_check_gave_up')
               ) OR EXISTS (
                   SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code IN ('solve_vacuity_check_capped', 'solve_necessity_check_gave_up')
               )
           ) THEN 'resource_or_horizon_ceiling'
           WHEN EXISTS (
               SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'solve_certify_budget_exceeded'
           ) OR EXISTS (
               SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'solve_certify_budget_exceeded'
           ) THEN 'artifact_or_environment_drift'
           WHEN t.kind = 'solve' THEN 'code_defect'
           WHEN t.kind IN ('model_mutants', 'fuzz_mutants') AND EXISTS (
               SELECT 1 FROM mutant_results r WHERE r.target_id = t.target_id AND r.outcome = 'InvalidReduction'
           ) THEN 'spec_or_invariant_defect'
           WHEN t.kind IN ('model_mutants', 'fuzz_mutants') AND EXISTS (
               SELECT 1 FROM mutant_results r WHERE r.target_id = t.target_id AND r.outcome IN ('TimedOut','BoundedMiss')
           ) THEN 'resource_or_horizon_ceiling'
           WHEN t.kind IN ('model_mutants', 'fuzz_mutants') AND t.status = 'finding' THEN 'spec_or_invariant_defect'
           WHEN t.kind IN ('model_mutants', 'fuzz_mutants') AND EXISTS (
               SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'fuzz_build_required_for_mutant_exploration'
           ) THEN 'artifact_or_environment_drift'
           WHEN t.kind = 'model_explore' AND EXISTS (
               SELECT 1 FROM model_runs m WHERE m.target_id = t.target_id AND m.verdict IN ('Broken', 'Stuck', 'WeakProgressWitness', 'VacuousAction', 'PorUnsound', 'KeyCollision')
           ) THEN 'spec_or_invariant_defect'
           WHEN t.kind = 'model_explore' AND t.status = 'inconclusive' AND EXISTS (
               SELECT 1 FROM model_runs m WHERE m.target_id = t.target_id AND m.verdict = 'GaveUp'
           ) THEN 'resource_or_horizon_ceiling'
           WHEN t.kind = 'model_explore' AND t.status = 'inconclusive' AND EXISTS (
               SELECT 1 FROM model_runs m WHERE m.target_id = t.target_id AND m.extent = 'Bounded'
           ) THEN 'search_or_generator_blind_spot'
           WHEN t.kind = 'model_explore' AND t.status = 'inconclusive' THEN 'spec_or_invariant_defect'
           WHEN t.kind = 'model_explore' AND t.status = 'passed_bounded' THEN 'resource_or_horizon_ceiling'
           WHEN t.kind = 'model_explore' AND t.status IN ('verified', 'improved') AND (
               EXISTS (
                   SELECT 1 FROM model_events e WHERE e.target_id = t.target_id AND e.times_enabled = 0
               ) OR EXISTS (
                   SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code IN ('symbolic_goals_unchecked', 'custom_key_new_states_verify')
               ) OR EXISTS (
                   SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code IN ('symbolic_goals_unchecked', 'custom_key_new_states_verify')
               )
           ) THEN 'spec_or_invariant_defect'
           WHEN t.kind = 'model_explore' THEN 'code_defect'
           WHEN t.kind = 'fuzz' AND t.status = 'inconclusive' THEN 'search_or_generator_blind_spot'
           WHEN t.kind = 'fuzz' AND EXISTS (
               SELECT 1 FROM fuzz_findings f WHERE f.target_id = t.target_id AND f.finding_kind IN ('timeout', 'oom')
           ) THEN 'resource_or_horizon_ceiling'
           WHEN t.kind = 'fuzz' AND t.status = 'finding' THEN 'code_defect'
           WHEN t.kind = 'fuzz' AND (
               EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'fuzz_build_required')
               OR EXISTS (SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'fuzz_build_required')
           ) THEN 'artifact_or_environment_drift'
           WHEN t.kind IN ('bench_workload', 'bench_scenario') AND EXISTS (
               SELECT 1 FROM v_bench_health b WHERE b.target_id = t.target_id AND (b.machine_busy = 1 OR abs(coalesce(b.sentinel_drift, 0.0)) > 0.05)
           ) THEN 'artifact_or_environment_drift'
           WHEN t.kind IN ('bench_workload', 'bench_scenario') AND EXISTS (
               SELECT 1 FROM bench_cases c WHERE c.target_id = t.target_id AND c.probe_seq = 0 AND c.failed_stage = 'setup'
           ) THEN 'spec_or_invariant_defect'
           WHEN t.kind IN ('bench_workload', 'bench_scenario') AND t.status = 'finding' THEN 'code_defect'
           WHEN t.kind IN ('bench_workload', 'bench_scenario') THEN 'resource_or_horizon_ceiling'
           WHEN EXISTS (
               SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code IN ('fuzz_build_required', 'solve_certify_budget_exceeded')
           ) OR EXISTS (
               SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code IN ('fuzz_build_required', 'solve_certify_budget_exceeded')
           ) THEN 'artifact_or_environment_drift'
           ELSE 'code_defect'
       END AS repair_class,
       CASE
           WHEN t.kind IN ('model_mutants', 'fuzz_mutants') AND EXISTS (
               SELECT 1 FROM v_spec_mutation_score ms WHERE ms.target_id = t.target_id AND ms.survived_mutants > 0
           ) THEN 'survived_mutants'
           WHEN t.kind = 'solve' THEN coalesce(
               (SELECT s.verdict FROM solve_claims s WHERE s.target_id = t.target_id AND s.verdict NOT IN ('Proved', 'Found', 'Listed') ORDER BY s.claim_id LIMIT 1),
               (SELECT wn.code FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.severity <> 'info' ORDER BY wn.note_id LIMIT 1),
               t.status
           )
           WHEN t.kind = 'model_explore' THEN coalesce(
               (SELECT m.verdict FROM model_runs m WHERE m.target_id = t.target_id AND m.verdict NOT IN ('Holds', 'passed')),
               (SELECT 'dead_events' FROM model_events e WHERE e.target_id = t.target_id AND e.times_enabled = 0 LIMIT 1),
               (SELECT wn.code FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.severity <> 'info' ORDER BY wn.note_id LIMIT 1),
               (SELECT m.verdict FROM model_runs m WHERE m.target_id = t.target_id),
               t.status
           )
           WHEN t.kind = 'fuzz' THEN coalesce((SELECT group_concat(DISTINCT f.finding_kind) FROM fuzz_findings f WHERE f.target_id = t.target_id), t.status)
           WHEN t.kind IN ('bench_workload', 'bench_scenario') AND EXISTS (
               SELECT 1 FROM bench_cases c WHERE c.target_id = t.target_id AND c.probe_seq = 0 AND c.failed_stage IS NOT NULL
           ) THEN 'bench_case_failed'
           WHEN t.kind IN ('bench_workload', 'bench_scenario') AND EXISTS (
               SELECT 1 FROM bench_growth_fits g WHERE g.target_id = t.target_id AND g.max_growth_over = 1
           ) THEN 'max_growth_exceeded'
           ELSE t.status
       END AS failure_mode,
       t.summary_line
FROM targets t
WHERE t.status IN ('error', 'finding', 'inconclusive', 'passed_bounded')
   OR t.trust_level IN ('caveat', 'degraded')
   OR EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.severity <> 'info')
   OR (t.kind = 'model_explore' AND EXISTS (SELECT 1 FROM model_events e WHERE e.target_id = t.target_id AND e.times_enabled = 0))
ORDER BY priority ASC, t.seq_order ASC;
CREATE VIEW v_assurance_summary AS
WITH base AS (
    SELECT t.target_id,
           t.seq_order,
           t.name,
           t.kind,
           t.status,
           t.trust_level,
           t.summary_line,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id) AS claim_count,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.verdict IN ('Proved', 'None') AND c.vacuous = 0) AS certifiable_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.verdict = 'Proved') AS proved_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.query_kind IN ('prove', 'prove_when')) AS prove_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND (c.verdict IN ('Proved', 'Found', 'Listed') OR (c.verdict = 'None' AND coalesce(c.expect_mode, '') <> 'Satisfiable')) AND c.vacuous = 0) AS ok_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.certified = 1 AND c.verdict IN ('Proved','None') AND c.vacuous = 0) AS certified_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.certify_requested = 1) AS certify_requested_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.vacuity_status IN ('checked_witnessed', 'checked_sat')) AS vacuity_checked_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.vacuity_status = 'ignored') AS vacuity_ignored_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND (c.vacuous = 1 OR c.verdict = 'Vacuous' OR c.vacuity_status = 'vacuous')) AS vacuous_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND (c.verdict = 'Disabled' OR c.vacuity_status = 'skipped_literal_false')) AS disabled_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND (c.verdict = 'Incomplete' OR c.vacuity_status = 'incomplete')) AS vacuity_incomplete_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.necessity_status = 'budget_skipped') AS necessity_skipped_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.necessity_status = 'necessary') AS necessary_claims,
           (EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'solve_vacuity_check_capped')
             OR EXISTS (SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'solve_vacuity_check_capped')) AS capped,
           (EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'solve_conditional_bridge')
             OR EXISTS (SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'solve_conditional_bridge')) AS conditional_bridge,
           (EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'solve_enumeration_limit')
             OR EXISTS (SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'solve_enumeration_limit')) AS enumeration_limit,
           EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'symmetry_assumed') AS assumed_symmetry,
           EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'por_validated') AS validated_por,
           (SELECT count(*) FROM mutant_results r WHERE r.target_id = t.target_id AND r.outcome = 'TimedOut') AS timeouts,
           (SELECT count(*) FROM mutant_results r WHERE r.target_id = t.target_id AND r.outcome = 'InvalidReduction') AS invalid_reductions,
           (SELECT count(*) FROM mutant_results r WHERE r.target_id = t.target_id AND r.outcome = 'BoundedMiss') AS bounded_misses,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND c.necessity_status IN ('necessary', 'redundant')) AS necessity_checked_claims,
           (SELECT count(*) FROM solve_claims c WHERE c.target_id = t.target_id AND (c.necessity_status = 'redundant' OR (c.dropped_hypotheses_json IS NOT NULL AND c.dropped_hypotheses_json NOT IN ('[]', 'null', '')))) AS redundant_hypotheses_claims,
           (SELECT MAX(ROUND(100.0 * c.conflicts / NULLIF(CAST(c.conflict_budget AS REAL), 0), 1)) FROM solve_claims c WHERE c.target_id = t.target_id AND c.conflicts IS NOT NULL) AS max_budget_pct,
           CASE WHEN t.kind = 'model_explore' THEN m.mode ELSE NULL END AS model_mode,
           CASE WHEN t.kind = 'model_explore' THEN m.verdict ELSE NULL END AS model_verdict,
           CASE WHEN t.kind = 'model_explore' THEN m.extent ELSE NULL END AS model_extent,
           CASE WHEN t.kind = 'model_explore' THEN m.bounded_reason ELSE NULL END AS bounded_reason,
           CASE WHEN t.kind = 'model_explore' THEN m.k_bound ELSE NULL END AS k_bound,
           CASE WHEN t.kind = 'model_explore' THEN m.dedup_mode ELSE NULL END AS dedup_mode,
           CASE WHEN t.kind = 'model_explore' THEN m.por_mode ELSE NULL END AS por_mode,
           CASE WHEN t.kind = 'model_explore' THEN m.por_disabled_reason ELSE NULL END AS por_disabled_reason,
           CASE WHEN t.kind = 'model_explore' THEN m.verify_mode ELSE NULL END AS verify_mode,
           CASE WHEN t.kind = 'model_explore' THEN m.total_states ELSE NULL END AS total_states,
           CASE WHEN t.kind = 'model_explore' THEN (SELECT count(*) FROM model_rules r WHERE r.target_id = t.target_id AND r.rule_kind IN ('sometimes', 'step_sometimes') AND r.verdict = 'reached') ELSE NULL END AS goals_reached,
           CASE WHEN t.kind = 'model_explore' THEN (SELECT count(*) FROM model_rules r WHERE r.target_id = t.target_id AND r.rule_kind IN ('sometimes', 'step_sometimes')) ELSE NULL END AS goals_total,
           CASE WHEN t.kind = 'model_explore' THEN (SELECT count(*) FROM model_events e WHERE e.target_id = t.target_id AND e.times_enabled = 0) ELSE NULL END AS dead_events,
           CASE WHEN t.kind = 'fuzz' THEN coalesce(lt.attempted, 0) ELSE NULL END AS fuzz_attempted,
           CASE WHEN t.kind = 'fuzz' THEN coalesce(lt.accepted, 0) ELSE NULL END AS fuzz_accepted,
           CASE WHEN t.kind = 'fuzz' AND coalesce(lt.attempted, 0) > 0 THEN ROUND(100.0 * lt.accepted / lt.attempted, 1) ELSE NULL END AS fuzz_accepted_pct,
           CASE WHEN t.kind = 'fuzz' THEN coalesce(lt.decode_rejected, 0) ELSE NULL END AS fuzz_decode_rejected,
           CASE WHEN t.kind = 'fuzz' THEN coalesce(lt.property_rejected, 0) ELSE NULL END AS fuzz_property_rejected,
           CASE WHEN t.kind = 'fuzz' THEN (SELECT count(*) FROM fuzz_goals g WHERE g.target_id = t.target_id AND g.reached = 1) ELSE NULL END AS fuzz_goals_reached,
           CASE WHEN t.kind = 'fuzz' THEN (SELECT count(*) FROM fuzz_goals g WHERE g.target_id = t.target_id) ELSE NULL END AS fuzz_goals_total,
           CASE WHEN t.kind = 'fuzz' THEN (SELECT count(*) FROM fuzz_examples ex WHERE ex.target_id = t.target_id) ELSE NULL END AS fuzz_examples_total,
           CASE WHEN t.kind = 'fuzz' THEN (
               SELECT count(*) FROM (
                   SELECT witness_id FROM fuzz_examples WHERE target_id = t.target_id AND witness_id IS NOT NULL
                   UNION
                   SELECT witness_id FROM fuzz_goals WHERE target_id = t.target_id AND witness_id IS NOT NULL
                   UNION
                   SELECT witness_id FROM fuzz_findings WHERE target_id = t.target_id AND witness_id IS NOT NULL
                   UNION
                   SELECT minimized_witness_id FROM fuzz_findings WHERE target_id = t.target_id AND minimized_witness_id IS NOT NULL
                   UNION
                   SELECT witness_id FROM fuzz_worst_frontier WHERE target_id = t.target_id AND witness_id IS NOT NULL
               )
           ) ELSE NULL END AS fuzz_retained_witnesses,
           CASE WHEN t.kind = 'fuzz' THEN (SELECT count(*) FROM fuzz_trace_rules tr WHERE tr.target_id = t.target_id AND tr.passed = 1) ELSE NULL END AS fuzz_trace_rules_passed,
           CASE WHEN t.kind = 'fuzz' THEN (SELECT count(*) FROM fuzz_trace_rules tr WHERE tr.target_id = t.target_id) ELSE NULL END AS fuzz_trace_rules_total,
           CASE WHEN t.kind IN ('model_mutants', 'fuzz_mutants') THEN ms.total_mutants ELSE NULL END AS total_mutants,
           CASE WHEN t.kind IN ('model_mutants', 'fuzz_mutants') THEN ms.killed_mutants ELSE NULL END AS killed_mutants,
           CASE WHEN t.kind IN ('model_mutants', 'fuzz_mutants') THEN ms.survived_mutants ELSE NULL END AS survived_mutants,
           CASE WHEN t.kind IN ('model_mutants', 'fuzz_mutants') THEN coalesce(
               ms.mutation_score_pct,
               CASE WHEN coalesce(ms.total_mutants, 0) > 0 THEN ROUND(100.0 * ms.killed_mutants / ms.total_mutants, 2) END
           ) ELSE NULL END AS mutation_score_pct,
           CASE
               WHEN t.kind IN ('model_mutants', 'fuzz_mutants') THEN coalesce(
                   ms.paired_target_id,
                   (SELECT el.to_target_id FROM evidence_links el WHERE el.from_target_id = t.target_id AND el.link_kind = 'mutants_to_spec' ORDER BY el.link_id LIMIT 1)
               )
               WHEN t.kind = 'model_explore' THEN m.paired_target_id
               ELSE NULL
           END AS paired_target_id,
           EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'symbolic_goals_unchecked') AS has_symbolic_goals_unchecked,
           EXISTS (SELECT 1 FROM worker_notes wn WHERE wn.target_id = t.target_id AND wn.code = 'solve_redundant_given') AS has_redundant_note,
           CASE
               WHEN t.kind = 'solve' THEN (
                   SELECT el.to_target_id FROM evidence_links el
                   WHERE el.from_target_id = t.target_id AND el.link_kind = 'solve_to_fuzz'
                   ORDER BY el.link_id LIMIT 1
               )
               WHEN t.kind = 'model_explore' THEN coalesce(
                   (SELECT el.to_target_id FROM evidence_links el
                    WHERE el.from_target_id = t.target_id AND el.link_kind = 'model_to_fuzz'
                    ORDER BY el.link_id LIMIT 1),
                   (SELECT pt.target_id FROM targets pt WHERE pt.target_id = m.paired_target_id AND pt.kind = 'fuzz')
               )
               ELSE NULL
           END AS paired_fuzz_id,
           coalesce(
               (SELECT el.from_target_id FROM evidence_links el
                WHERE el.to_target_id = t.target_id AND el.link_kind = 'mutants_to_spec'
                ORDER BY el.link_id LIMIT 1),
               (SELECT ms2.target_id FROM mutant_summaries ms2
                WHERE ms2.paired_target_id = t.target_id
                ORDER BY ms2.target_id LIMIT 1)
           ) AS paired_mutants_id,
           CASE
               WHEN t.kind = 'model_explore' THEN (
                   SELECT el.from_target_id FROM evidence_links el
                   WHERE el.to_target_id = t.target_id AND el.link_kind = 'symbolic_to_model'
                   ORDER BY el.link_id LIMIT 1
               )
               ELSE NULL
           END AS paired_symbolic_id,
           CASE
               WHEN t.kind = 'fuzz' THEN (
                   SELECT el.from_target_id FROM evidence_links el
                   WHERE el.to_target_id = t.target_id AND el.link_kind IN ('solve_to_fuzz', 'model_to_fuzz')
                   ORDER BY el.link_id LIMIT 1
               )
               WHEN t.kind = 'model_explore' THEN coalesce(
                   (SELECT el.to_target_id FROM evidence_links el
                    WHERE el.from_target_id = t.target_id AND el.link_kind = 'symbolic_to_model'
                    ORDER BY el.link_id LIMIT 1),
                   (SELECT pt.target_id FROM targets pt WHERE pt.target_id = m.paired_target_id AND pt.kind = 'model_explore')
               )
               ELSE NULL
           END AS paired_spec_id
    FROM targets t
    LEFT JOIN model_runs m ON m.target_id = t.target_id
    LEFT JOIN fuzz_progress_ticks lt ON lt.target_id = t.target_id
        AND lt.tick_idx = (SELECT max(p.tick_idx) FROM fuzz_progress_ticks p WHERE p.target_id = t.target_id)
    LEFT JOIN mutant_summaries ms ON ms.target_id = t.target_id
),
joined AS (
    SELECT b.*,
           pf.name AS paired_fuzz_name,
           pf.status AS paired_fuzz_status,
           coalesce(
               pms.mutation_score_pct,
               CASE WHEN coalesce(pms.total_mutants, 0) > 0 THEN ROUND(100.0 * pms.killed_mutants / pms.total_mutants, 2) END
           ) AS paired_mutation_score_pct
    FROM base b
    LEFT JOIN targets pf ON pf.target_id = b.paired_fuzz_id
    LEFT JOIN mutant_summaries pms ON pms.target_id = b.paired_mutants_id
)
SELECT j.target_id,
       j.seq_order,
       j.name,
       j.kind,
       j.status,
       j.trust_level,
       j.claim_count,
       j.certifiable_claims,
       j.certified_claims,
       j.certify_requested_claims,
       j.vacuity_checked_claims,
       j.vacuity_ignored_claims,
       j.necessity_checked_claims,
       j.necessity_skipped_claims,
       j.necessary_claims,
       j.vacuous_claims,
       j.disabled_claims,
       j.vacuity_incomplete_claims,
       j.capped,
       j.conditional_bridge,
       j.enumeration_limit,
       j.assumed_symmetry,
       j.validated_por,
       j.timeouts,
       j.invalid_reductions,
       j.bounded_misses,
       j.redundant_hypotheses_claims,
       j.max_budget_pct,
       j.model_mode,
       j.model_extent,
       j.bounded_reason,
       j.dedup_mode,
       j.por_mode,
       j.por_disabled_reason,
       j.verify_mode,
       j.total_states,
       j.goals_reached,
       j.goals_total,
       j.dead_events,
       j.fuzz_attempted,
       j.fuzz_accepted,
       j.fuzz_accepted_pct,
       j.fuzz_decode_rejected,
       j.fuzz_property_rejected,
       j.fuzz_goals_reached,
       j.fuzz_goals_total,
       j.fuzz_examples_total,
       j.fuzz_retained_witnesses,
       j.fuzz_trace_rules_passed,
       j.fuzz_trace_rules_total,
       j.total_mutants,
       j.killed_mutants,
       j.survived_mutants,
       j.mutation_score_pct,
       j.paired_target_id,
       j.paired_fuzz_id,
       j.paired_fuzz_name,
       j.paired_fuzz_status,
       j.paired_mutants_id,
       j.paired_mutation_score_pct,
       j.paired_symbolic_id,
       j.paired_spec_id,
       coalesce(
           nullif(
               substr(
                   CASE
                       WHEN j.kind = 'solve' THEN
                           CASE
                               WHEN j.claim_count > 0 AND (j.prove_claims > 0 OR j.proved_claims > 0) THEN ' · ' || j.proved_claims || '/' || j.claim_count || ' proved'
                               WHEN j.claim_count > 0 THEN ' · ' || j.ok_claims || '/' || j.claim_count || ' passed'
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.certifiable_claims > 0 AND j.certified_claims >= j.certifiable_claims THEN ' · DRUP certified'
                               WHEN j.certifiable_claims > 0 AND j.certified_claims > 0 THEN ' · ' || j.certified_claims || '/' || j.certifiable_claims || ' DRUP certified'
                               WHEN j.certifiable_claims > 0 THEN ' · uncertified'
                               ELSE ''
                           END ||
                           CASE WHEN j.conditional_bridge THEN ' · conditional bridge' ELSE '' END ||
                           CASE WHEN j.enumeration_limit THEN ' · enumeration limit reached' ELSE '' END ||
                           CASE WHEN j.vacuous_claims > 0 THEN ' · vacuous' ELSE '' END ||
                           CASE WHEN j.disabled_claims > 0 THEN ' · disabled premise' ELSE '' END ||
                           CASE WHEN j.vacuity_incomplete_claims > 0 OR j.capped THEN ' · vacuity incomplete' ELSE '' END ||
                           CASE WHEN j.vacuity_ignored_claims > 0 THEN ' · vacuity ignored' ELSE '' END ||
                           CASE
                               WHEN j.capped THEN ''
                               WHEN j.vacuity_checked_claims = j.claim_count AND j.claim_count > 0 THEN ' · vacuity witnessed'
                               WHEN j.vacuity_checked_claims > 0 THEN ' · vacuity checked ' || j.vacuity_checked_claims || '/' || j.claim_count
                               ELSE ''
                           END ||
                           CASE WHEN j.necessity_skipped_claims > 0 THEN ' · necessity budget skipped' ELSE '' END ||
                           CASE WHEN j.redundant_hypotheses_claims > 0 OR j.has_redundant_note = 1 THEN ' · redundant premise' ELSE '' END ||
                           CASE
                               WHEN j.necessary_claims = j.claim_count AND j.claim_count > 0 THEN ' · premises necessary'
                               WHEN j.necessary_claims > 0 THEN ' · premises necessary ' || j.necessary_claims || '/' || j.claim_count
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.paired_fuzz_id IS NOT NULL AND j.paired_fuzz_status IN ('verified', 'improved', 'passed_bounded') THEN ' · paired fuzz passed'
                               WHEN j.paired_fuzz_id IS NOT NULL THEN ' · paired fuzz ' || coalesce(j.paired_fuzz_status, 'paired')
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.max_budget_pct IS NOT NULL THEN ' · ' || CAST(ROUND(j.max_budget_pct, 0) AS INTEGER) || '% budget'
                               ELSE ''
                           END
                       WHEN j.kind = 'model_explore' THEN
                           CASE
                               WHEN j.model_mode LIKE 'symbolic_%' AND j.model_extent IS NOT NULL AND j.k_bound IS NOT NULL THEN ' · ' || j.model_extent || ' (k=' || j.k_bound || ')'
                               WHEN j.model_mode LIKE 'symbolic_%' AND j.model_extent IS NOT NULL THEN ' · ' || j.model_extent
                               WHEN j.model_extent IS NOT NULL AND j.total_states IS NOT NULL THEN ' · ' || j.model_extent || ' (' || j.total_states || ' states)'
                               WHEN j.model_extent IS NOT NULL THEN ' · ' || j.model_extent
                               WHEN j.model_verdict IS NOT NULL THEN ' · ' || j.model_verdict
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.certifiable_claims > 0 AND j.certified_claims >= j.certifiable_claims THEN ' · DRUP certified'
                               WHEN j.certifiable_claims > 0 AND j.certified_claims > 0 THEN ' · ' || j.certified_claims || '/' || j.certifiable_claims || ' DRUP certified'
                               WHEN j.model_mode LIKE 'symbolic_%' AND j.certifiable_claims > 0 THEN ' · uncertified'
                               ELSE ''
                           END ||
                           CASE WHEN j.assumed_symmetry THEN ' · assumed symmetry' ELSE '' END ||
                           CASE WHEN j.bounded_reason IS NOT NULL AND j.bounded_reason <> '' THEN ' · limit ' || j.bounded_reason ELSE '' END ||
                           CASE WHEN j.dedup_mode IS NOT NULL AND j.dedup_mode <> '' THEN ' · ' || j.dedup_mode ELSE '' END ||
                           CASE WHEN j.verify_mode IS NOT NULL AND j.verify_mode <> '' THEN ' · ' || j.verify_mode ELSE '' END ||
                           CASE
                               WHEN j.validated_por THEN ' · POR validated'
                               WHEN j.por_mode = 'active' THEN ' · POR conditional'
                               WHEN j.por_mode = 'auto_disabled' THEN ' · POR auto-disabled'
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.has_symbolic_goals_unchecked = 1 THEN ' · goals unchecked'
                               WHEN j.goals_total > 0 THEN ' · goals ' || j.goals_reached || '/' || j.goals_total
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.dead_events > 0 THEN ' · ' || j.dead_events || CASE WHEN j.dead_events = 1 THEN ' dead event' ELSE ' dead events' END
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.paired_fuzz_id IS NOT NULL THEN ' · fuzz ' || coalesce(j.paired_fuzz_status, 'paired')
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.paired_mutation_score_pct IS NOT NULL THEN ' · mutants ' || CAST(j.paired_mutation_score_pct AS INTEGER) || '%'
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.paired_symbolic_id IS NOT NULL THEN ' · symbolic paired'
                               ELSE ''
                           END
                       WHEN j.kind = 'fuzz' THEN
                           CASE
                               WHEN j.fuzz_attempted > 0 THEN ' · ' || CAST(ROUND(j.fuzz_accepted_pct, 0) AS INTEGER) || '% accepted'
                               WHEN j.fuzz_examples_total > 0 THEN ' · ' || j.fuzz_examples_total || CASE WHEN j.fuzz_examples_total = 1 THEN ' example only' ELSE ' examples only' END
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.fuzz_goals_total > 0 THEN ' · goals ' || j.fuzz_goals_reached || '/' || j.fuzz_goals_total
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.fuzz_retained_witnesses > 0 THEN ' · ' || j.fuzz_retained_witnesses || CASE WHEN j.fuzz_retained_witnesses = 1 THEN ' witness' ELSE ' witnesses' END
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.fuzz_trace_rules_total > 0 THEN ' · ' || j.fuzz_trace_rules_passed || '/' || j.fuzz_trace_rules_total || ' trace rules'
                               ELSE ''
                           END ||
                           CASE
                               WHEN j.paired_mutation_score_pct IS NOT NULL THEN ' · mutants ' || CAST(j.paired_mutation_score_pct AS INTEGER) || '%'
                               ELSE ''
                           END
                       WHEN j.kind IN ('model_mutants', 'fuzz_mutants') THEN
                           CASE
                               WHEN j.total_mutants IS NOT NULL THEN
                                   ' · ' || j.killed_mutants || '/' || j.total_mutants || ' killed' ||
                                   CASE WHEN j.mutation_score_pct IS NOT NULL THEN ' (' || CAST(j.mutation_score_pct AS INTEGER) || '%)' ELSE '' END ||
                                   CASE WHEN j.survived_mutants > 0 THEN ' · ' || j.survived_mutants || ' survived' ELSE '' END ||
                                   CASE WHEN j.timeouts > 0 THEN ' · ' || j.timeouts || ' timed out' ELSE '' END ||
                                   CASE WHEN j.invalid_reductions > 0 THEN ' · ' || j.invalid_reductions || ' invalid reductions' ELSE '' END ||
                                   CASE WHEN j.bounded_misses > 0 THEN ' · ' || j.bounded_misses || ' bounded misses' ELSE '' END
                               ELSE ''
                           END
                       ELSE ''
                   END,
                   4
               ),
               ''
           ),
           coalesce(j.summary_line, j.status)
       ) AS evidence_summary
FROM joined j;
CREATE INDEX idx_notes_target ON notes(target_id);
CREATE INDEX idx_worker_notes_target ON worker_notes(target_id);
CREATE INDEX idx_mutant_results_target ON mutant_results(target_id);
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
CREATE INDEX idx_trace_span ON trace(span);
CREATE INDEX idx_trace_target ON trace(target_id, seq);
COMMIT;
