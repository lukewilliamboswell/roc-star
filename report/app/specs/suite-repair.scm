(test "A failed report request can be retried, and a report path is never the reason"
  (setup (initial-media "(min-width: 1000px)" true) (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "r7" :url "/api/suite" :status 503 :body "{}")
    (run-effect 1)
    (expect-visible (test-id "suite-problem"))
    (expect-visible (test-id "suite-retry"))
    (stub-http "r8" :url "/api/suite" :status 200 :body "{\"run_meta\":[{\"status\":\"findings\"}],\"targets\":[{\"target_id\":7,\"name\":\"Parser\",\"kind\":\"fuzz\",\"status\":\"finding\",\"trust_level\":\"full\",\"summary_line\":\"Report: roc-star-suite-8c104f/7/report.json\"}],\"repairs\":[{\"target_id\":7,\"failure_mode\":\"roc_crash\"}],\"assurance\":[],\"evidence_links\":[],\"notes\":[],\"coverage\":[]}")
    (click (test-id "suite-retry"))
    (run-effect 2)
    (expect-absent (test-id "suite-retry"))
    (expect-text (test-id "check-sentence") "The code crashed or failed on an input.")
    (expect-absent (text "Report: roc-star-suite-8c104f/7/report.json.") :never-drawn)
  ))
