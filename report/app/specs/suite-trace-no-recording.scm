(test "A trace without a recording says what to add, and evaluates no goal"
  (setup (initial-location "/#/fuzz/16?token=abcd"))
  (steps
    (stub-http "page" :url "/api/fuzz/16" :status 200 :body "{\"run_meta\":[{\"status\":\"findings\",\"os\":\"windows\",\"arch\":\"x86_64\",\"headline_metric\":\"ns\",\"instrumented\":1}],\"target\":[{\"target_id\":16,\"name\":\"the recorded lock\",\"kind\":\"fuzz\",\"status\":\"nothing_to_check\",\"failure_reason\":\"This target declares no recording; add one to `examples`, or check a database with `validate`\"}],\"assurance\":[{\"target_id\":16,\"fuzz_attempted\":0}],\"notes\":[{\"note_id\":1,\"target_id\":16,\"severity\":\"info\",\"code\":\"trace_target\",\"message\":\"trace\"}],\"goals\":[{\"name\":\"the lock is held\",\"reached\":0,\"hit_inputs\":0}],\"commands\":[{\"command_id\":1,\"action\":\"rerun\",\"subject_kind\":\"target\",\"subject_id\":16,\"shell\":\"sh\",\"label\":\"Run this target again\",\"text\":\"check rerun\"}]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "check-badge") "No recording to replay")
    (expect-visible (text "Not evaluated"))
    (expect-text (test-id "check-advice") "Add a recording to the examples of this target. Or check a recorded database with this executable and validate DATABASE.sqlite --target='the recorded lock' --query-file=QUERY.sql.")
    (expect-absent (text "Not reached") :never-drawn)
  ))
