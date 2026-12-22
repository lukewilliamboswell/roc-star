(test "A recording that is still marked as running claims neither that it is nor that it is not"
  (setup (initial-media "(min-width: 1000px)" true) (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "r1" :url "/api/suite" :status 200 :body "{\"report_file\":[{\"name\":\"night.sqlite\"}],\"run_meta\":[{\"started_at_utc\":\"2026-12-22T03:14:18.717Z\",\"status\":\"running\",\"command\":\"check suite\"}],\"targets\":[{\"target_id\":1,\"name\":\"rows round trip\",\"kind\":\"solve\",\"status\":\"running\"},{\"target_id\":2,\"name\":\"parse rows\",\"kind\":\"profile\",\"status\":\"pending\"},{\"target_id\":3,\"name\":\"sort rows\",\"kind\":\"bench_workload\",\"status\":\"pending\"}],\"assurance\":[],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-title") "3 targets have no result")
    (expect-text (test-id "suite-run-state") "The run did not finish, or is still going.")
    (expect-visible (text "No result (3)"))
    (expect-text (test-id "check-sentence") "This target has not finished. The run did not finish, or is still going.")
  ))
