(test "A profile whose source was not found names it, and does not ask for a debug build"
  (setup (initial-location "/#/profile/2?token=abcd"))
  (steps
    (stub-http "profile" :url "/api/profile/2" :status 200 :body "{\"run_meta\":[{\"debug_info\":1}],\"target\":[{\"target_id\":2,\"name\":\"Queue\",\"kind\":\"profile\",\"status\":\"verified\",\"trust_level\":\"full\"}],\"notes\":[],\"inputs\":[{\"input_id\":1,\"name\":\"example/one\",\"source_kind\":\"example\",\"byte_len\":8,\"ns_median\":90,\"probe_seq\":0}],\"weights\":[{\"series\":\"cpu\",\"stack_id\":1,\"weight\":60}],\"stacks\":[{\"stack_id\":1,\"frame_ids_json\":\"[10]\"}],\"frames\":[{\"frame_id\":10,\"name\":\"Queue.pop\",\"module\":\"Queue\",\"line\":2,\"kind\":\"roc\"}],\"functions\":[],\"lines\":[],\"sources\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (stub-http "probes" :url "/api/probes?target=2" :status 200 :body "{\"live\":[{\"enabled\":0,\"busy\":0}],\"probes\":[]}")
    ; The graph is made in a turn after the page, and the source after that.
    (run-effect 3)
    (run-effect 4)
    (run-effect 5)
    (expect-text (test-id "check-badge") "Measured")
    (click (text "Stacks & source"))
    (expect-text (test-id "no-source") "No source is shown, because the source of Queue was not found when this was recorded. Record again with --source-dir=DIR, where DIR is the directory that holds it.")
  ))
