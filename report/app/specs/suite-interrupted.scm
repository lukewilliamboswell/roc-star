(test "A run that was stopped has checks that were not run, and none that is still running"
  (setup (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "r1" :url "/api/suite" :status 200 :body "{\"report_file\":[{\"name\":\"night.sqlite\"}],\"run_meta\":[{\"started_at_utc\":\"2026-12-22T03:14:18.717Z\",\"status\":\"interrupted\",\"command\":\"check suite\"}],\"targets\":[{\"target_id\":1,\"name\":\"rows round trip\",\"kind\":\"fuzz\",\"status\":\"error\",\"trust_level\":\"degraded\",\"summary_line\":\"Worker terminated with Windows exception 0xC000013A\",\"duration_ms\":8896},{\"target_id\":2,\"name\":\"parse rows\",\"kind\":\"profile\",\"status\":\"pending\"},{\"target_id\":3,\"name\":\"sort rows\",\"kind\":\"bench_workload\",\"status\":\"pending\"}],\"assurance\":[],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-title") "1 target needs attention")
    (expect-text (test-id "suite-run-state") "The run was stopped before every target ran.")
    (expect-text (test-id "suite-counts") "Of 3 targets, 1 stopped early and 2 were not run.")
    (expect-visible (text "Not run (2)"))
    (expect-visible (text "The whole check. The run ended before it did."))
  ))
