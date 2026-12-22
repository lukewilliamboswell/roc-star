(test "An input that allocated nothing is told below a chart that cannot show it"
  (setup (initial-location "/#/profile/2?token=abcd"))
  (steps
    (stub-http "profile" :url "/api/profile/2" :status 200 :body "{\"run_meta\":[{\"debug_info\":1}],\"target\":[{\"target_id\":2,\"name\":\"Queue\",\"kind\":\"profile\",\"status\":\"verified\",\"trust_level\":\"full\"}],\"notes\":[],\"inputs\":[{\"input_id\":1,\"name\":\"one\",\"source_kind\":\"example\",\"byte_len\":8,\"alloc_bytes\":0,\"probe_seq\":0},{\"input_id\":2,\"name\":\"two\",\"source_kind\":\"example\",\"byte_len\":16,\"alloc_bytes\":64,\"probe_seq\":0}],\"weights\":[],\"stacks\":[],\"frames\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-absent (test-id "chart-aside"))
    (click (text "Log–log"))
    (expect-text (test-id "chart-aside") "Requested bytes: 1 of 2 points is zero, which this scale cannot show.")
    (click (text "Linear"))
    (expect-absent (test-id "chart-aside"))
  ))
