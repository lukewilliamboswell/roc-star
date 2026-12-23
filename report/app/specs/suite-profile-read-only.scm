(test "A saved recording lets the reader look at its inputs, and offers no measurement"
  (setup (initial-location "/#/profile/6?token=abcd"))
  (steps
    (stub-http "profile" :url "/api/profile/6" :status 200 :body "{\"run_meta\": [{\"status\": \"findings\"}], \"target\": [{\"target_id\": 6, \"name\": \"Samples\", \"kind\": \"profile\", \"status\": \"verified\"}], \"inputs\": [{\"input_id\": 1, \"witness_id\": 11, \"name\": \"short\", \"byte_len\": 8, \"source_kind\": \"example\", \"ns_median\": 120, \"probe_seq\": 0}, {\"input_id\": 2, \"witness_id\": 12, \"name\": \"middle\", \"byte_len\": 64, \"source_kind\": \"example\", \"ns_median\": 700, \"probe_seq\": 0}, {\"input_id\": 3, \"witness_id\": 13, \"name\": \"long\", \"byte_len\": 512, \"source_kind\": \"example\", \"ns_median\": 5000, \"probe_seq\": 0}], \"related_links\": [{\"link_id\": 1, \"link_kind\": \"fuzz_to_profile\", \"direction\": \"incoming\", \"peer_target_id\": 4, \"peer_name\": \"rows survive\", \"peer_kind\": \"fuzz\", \"peer_status\": \"finding\"}]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (stub-http "saved probes" :url "/api/probes?target=6" :status 200 :body "{\"live\": [{\"enabled\": 0, \"busy\": 0}], \"probes\": []}")
    (run-effect 4)
    (expect-visible (text "Select a point to see its input."))
    (expect-absent (test-id "profile-ticks") :never-drawn)
    (expect-absent (test-id "probe-submit") :never-drawn)
  ))
