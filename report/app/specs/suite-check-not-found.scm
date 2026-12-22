(test "A check from another recording is not shown as empty"
  (setup (initial-location "/#/model/99?token=abcd"))
  (steps
    (stub-http "r10" :url "/api/model/99" :status 404 :body "{\"error\":\"not found\"}")
    (run-effect 1)
    (expect-visible (text "This target could not be shown"))
    (expect-visible (text "This report has no such target. It may be from another recording."))
    (expect-absent (test-id "check-badge") :never-drawn)
  ))
