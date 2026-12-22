(test "With one parameter the list beside the chart selects every case"
  (setup (initial-location "/#/bench/3?token=abcd"))
  (steps
    (stub-http "bench" :url "/api/bench/3" :status 200 :body "{\"target\":[{\"target_id\":3,\"name\":\"Queue workload\",\"kind\":\"bench_workload\",\"status\":\"verified\"}],\"run_meta\":[{\"headline_metric\":\"ns\",\"counter_backend\":\"none\"}],\"cases\":[{\"case_id\":12,\"label\":\"small\",\"x_value\":16,\"single_run\":1,\"runs\":1,\"in_fit\":1},{\"case_id\":15,\"label\":\"large\",\"x_value\":64,\"runs\":15,\"in_fit\":1}],\"metrics\":[{\"case_id\":12,\"metric\":\"ns\",\"median\":50},{\"case_id\":15,\"metric\":\"ns\",\"median\":100,\"p5\":95,\"q1\":98,\"q3\":103,\"p95\":110},{\"case_id\":15,\"metric\":\"alloc_bytes\",\"median\":192},{\"case_id\":15,\"metric\":\"peak_live_bytes\",\"median\":64}],\"params\":[{\"case_id\":12,\"param_name\":\"size\",\"param_value\":16},{\"case_id\":15,\"param_name\":\"size\",\"param_value\":64}],\"growth\":[],\"alloc_sites\":[],\"functions\":[{\"frame_id\":8,\"name\":\"draw\",\"module\":\"Queue\",\"series\":\"cpu\",\"share_largest\":0.5}],\"function_cases\":[{\"case_id\":12,\"frame_id\":8,\"series\":\"cpu\",\"share\":0.3},{\"case_id\":15,\"frame_id\":8,\"series\":\"cpu\",\"share\":0.5}],\"sources\":[]}")
    (run-effect 1)
    (expect-visible (text "Median wall time per case"))
    (expect-absent (test-id "bench-case-select"))
    (click (text "small"))
    (expect-current-location "/#/bench/3?token=abcd&case=12")
    (click (text "large"))
    (expect-current-location "/#/bench/3?token=abcd&case=15")
    (click (text "Memory"))
    (expect-visible (test-id "bench-case-select"))
  ))
