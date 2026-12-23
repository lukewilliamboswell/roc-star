(test "A profile answer without its inputs is an error, not an empty page"
  (setup (initial-location "/#/profile/3?token=abcd"))
  (steps
    (stub-http "r1" :url "/api/profile/3" :status 200 :body "{\"run_meta\":[{\"headline_metric\":\"ns\"}],\"target\":[{\"target_id\":3,\"name\":\"queue\",\"kind\":\"profile\",\"status\":\"verified\"}],\"notes\":[],\"related_links\":[],\"commands\":[],\"weights\":[],\"lines\":[],\"functions\":[],\"stacks\":[],\"frames\":[],\"sources\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "suite-not-sent") "Something is missing here. The report server did not send: inputs. Open the recording with the version of roc-star that made it, or a newer one.")
  ))
