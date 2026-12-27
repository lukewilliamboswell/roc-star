(test "A page without its access token says how to get one"
  (setup (initial-location "/#/suite"))
  (steps
    (stub-http "r9" :url "/api/suite" :status 401 :body "{\"error\":\"token\"}")
    (run-effect 1)
    (expect-visible (test-id "suite-problem"))
    (expect-text (test-id "suite-problem-reason") "This page was opened without the access key of the report. Open the full address that roc-star printed. It has the form http://127.0.0.1:PORT/#/suite?token=…")
    (expect-absent (test-id "suite-retry") :never-drawn)
  ))
