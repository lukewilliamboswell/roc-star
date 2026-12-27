(test "The page of a check that was not run says so"
  (setup (initial-location "/#/profile/2?token=abcd"))
  (steps
    (stub-http "r1" :url "/api/profile/2" :status 200 :body "{\"run_meta\":[{\"status\":\"interrupted\"}],\"target\":[{\"target_id\":2,\"name\":\"parse rows\",\"kind\":\"profile\",\"status\":\"pending\"}],\"notes\":[],\"related_links\":[],\"commands\":[],\"inputs\":[],\"weights\":[],\"lines\":[],\"functions\":[],\"stacks\":[],\"frames\":[],\"sources\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "check-badge") "Not run")
    (expect-text (test-id "check-sentence") "The run ended before this target did, so it has no result.")
    (expect-visible (text "The whole target. The run ended before it did."))
  ))
