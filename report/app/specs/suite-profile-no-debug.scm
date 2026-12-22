(test "A profile of a build without debug info says how to get the source"
  (setup (initial-location "/#/profile/2?token=abcd"))
  (steps
    (stub-http "profile" :url "/api/profile/2" :status 200 :body "{\"run_meta\":[{\"debug_info\":0}],\"target\":[{\"target_id\":2,\"name\":\"Queue\",\"kind\":\"profile\",\"status\":\"verified\",\"trust_level\":\"full\"}],\"notes\":[{\"note_id\":1,\"target_id\":2,\"severity\":\"info\",\"code\":\"worker_note\",\"message\":\"no debug info: rebuild with --debug for Roc function names and lines\"}],\"inputs\":[{\"input_id\":1,\"name\":\"example/one\",\"source_kind\":\"example\",\"byte_len\":8,\"ns_median\":90,\"probe_seq\":0}],\"weights\":[{\"series\":\"cpu\",\"stack_id\":1,\"weight\":60}],\"stacks\":[{\"stack_id\":1,\"frame_ids_json\":\"[10]\"}],\"frames\":[{\"frame_id\":10,\"name\":\"0x140001000\",\"module\":\"\",\"line\":0,\"kind\":\"roc\"}],\"functions\":[],\"lines\":[],\"sources\":[]}")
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
    (expect-text (test-id "no-source") "No source is shown, because the program was built without debug info. Build it again with roc build --debug, then record again. The measurements here are valid without it.")
  ))
