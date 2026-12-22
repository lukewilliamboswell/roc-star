(test "A query returning no missed required goals shows an empty result"
  (setup (initial-location "/#/sql?token=abcd"))
  (steps
    (stub-http "suite" :url "/api/suite" :status 200 :body "{\"run_meta\":[{\"status\":\"completed\"}],\"targets\":[{\"target_id\":1,\"name\":\"Parser\",\"kind\":\"fuzz\",\"status\":\"verified\",\"trust_level\":\"full\"}]}")
    (run-effect 1)
    (stub-http "query" :url "/api/sql" :status 200 :body "{\"columns\":[\"target_name\",\"goal_name\",\"hit_inputs\"],\"rows\":[],\"elapsed_ms\":2,\"truncated\":false}")
    (click (role button :name "Goals not reached"))
    (expect-value (test-id "suite-sql-text") "SELECT g.target_id, CASE WHEN EXISTS (SELECT 1 FROM notes n WHERE n.target_id = t.target_id AND n.code = 'trace_target') THEN 'trace' ELSE t.kind END AS kind,\n  g.target_name, t.status, g.goal_name, g.hit_inputs\nFROM v_fuzz_goal_gaps AS g JOIN targets AS t ON t.target_id = g.target_id\nWHERE g.required = 1 AND g.reached = 0\nORDER BY g.target_name, g.goal_name")
    (run-effect 2)
    (expect-visible (text "goal_name"))
    (expect-visible (text "No rows matched this query."))
    (expect-absent (text "No measurements recorded.") :never-drawn)))
