(test "A profile that stopped before any input has no chart, scale or drag instruction"
  (setup (initial-location "/#/profile/19?token=abcd"))
  (steps
    (stub-http "page" :url "/api/profile/19" :status 200 :body "{\"run_meta\":[{\"status\":\"findings\",\"os\":\"windows\",\"arch\":\"x86_64\",\"headline_metric\":\"ns\",\"instrumented\":1}],\"target\":[{\"target_id\":19,\"name\":\"the parser's crash\",\"kind\":\"profile\",\"status\":\"error\",\"failure_reason\":\"Not profiled: an input crashed with \\\"LET needs a name\\\"\"}],\"inputs\":[],\"weights\":[],\"notes\":[],\"commands\":[{\"command_id\":1,\"action\":\"rerun\",\"subject_kind\":\"target\",\"subject_id\":19,\"shell\":\"sh\",\"label\":\"Run this target again\",\"text\":\"check suite\"}]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "check-badge") "Stopped early")
    (expect-visible (test-id "profile-nothing"))
    (expect-text (test-id "check-sentence") "Profiling stopped when an input crashed with \"LET needs a name\".")
    (expect-absent (text "Per byte") :never-drawn)
    (expect-absent (text "Select a point to see its input. Drag across several to profile only those again.") :never-drawn)
    (expect-visible (text "check suite"))
  ))
