(test "A mutant check that is not in the recording says so"
  (setup (initial-location "/#/mutants/99?token=abcd"))
  (steps
    (stub-http "gone" :url "/api/mutants/99" :status 404 :body "{}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-visible (text "This report has no such target. It may be from another recording."))
  ))
