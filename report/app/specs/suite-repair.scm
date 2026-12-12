(test "Retry a failed report request and identify the cause without relying on a temporary path"
  (setup (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "offline" :url "/api/suite" :status 503 :body "{}")
    (run-effect 1)
    (expect-visible (test-id "suite-retry"))
    (stub-http "recovered" :url "/api/suite" :status 200 :body "{\"targets\":[{\"target_id\":7,\"name\":\"Parser\",\"kind\":\"fuzz\",\"status\":\"finding\",\"summary_line\":\"Report: /tmp/example/report.json\"}],\"repairs\":[{\"target_id\":7,\"failure_mode\":\"roc_crash\"}]}")
    (click (test-id "suite-retry"))
    (run-effect 2)
    (expect-absent (test-id "suite-retry"))
    (expect-visible (text "Roc crash"))
  ))
