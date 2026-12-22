(test "A bench answer without its cases is an error, not an empty page"
  (setup (initial-location "/#/bench/3?token=abcd"))
  (steps
    (stub-http "r1" :url "/api/bench/3" :status 200 :body "{\"run_meta\":[{\"headline_metric\":\"ns\"}],\"target\":[{\"target_id\":3,\"name\":\"queue\",\"kind\":\"bench_workload\",\"status\":\"verified\"}],\"notes\":[],\"related_links\":[],\"commands\":[],\"metrics\":[],\"growth\":[],\"functions\":[],\"frames\":[],\"sources\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "suite-not-sent") "Something is missing here. The report server did not send: cases. Open the recording with the version of roc-star that made it, or a newer one.")
  ))
