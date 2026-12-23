(test "A check names the limits of its measurement and never says that nothing was left out"
  (setup (initial-location "/#/bench/3?token=abcd"))
  (steps
    (stub-http "bench" :url "/api/bench/3" :status 200 :body "{\"target\":[{\"target_id\":3,\"name\":\"count marks\",\"kind\":\"bench_workload\",\"status\":\"verified\",\"trust_level\":\"caveat\"}],\"run_meta\":[{\"headline_metric\":\"ns\",\"counter_backend\":\"none\",\"instrumented\":1}],\"host\":[],\"commands\":[],\"notes\":[{\"note_id\":1,\"target_id\":null,\"severity\":\"caveat\",\"code\":\"no_pmu\",\"message\":\"Hardware counters were unavailable.\"},{\"note_id\":2,\"target_id\":3,\"severity\":\"info\",\"code\":\"worker_note\",\"message\":\"build: instrumented (--fuzz)\"}],\"cases\":[{\"case_id\":12,\"label\":\"size 8\",\"x_value\":8,\"runs\":15,\"in_fit\":1}],\"metrics\":[{\"case_id\":12,\"metric\":\"ns\",\"median\":50}],\"params\":[],\"growth\":[],\"alloc_sites\":[],\"functions\":[],\"frames\":[],\"function_cases\":[],\"sources\":[]}")
    (run-effect 1)
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\": [{\"status\": \"ok\"}], \"targets\": [], \"assurance\": [], \"notes\": [], \"evidence_links\": []}")
    (run-effect 2)
    (expect-text (test-id "check-badge") "Measured with limits")
    (expect-text (test-id "check-sentence") "Fuzzing instrumentation was on, so times and CPU figures are higher than normal.")
    (expect-visible (text "Hardware counters were unavailable."))
    (expect-absent (text "The recording lists nothing that was left out.") :never-drawn)
  ))
