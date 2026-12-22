(test "A suite that still runs keeps its rows in order until the reader groups them"
  (setup (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "going" :url "/api/suite" :status 200 :body "{\"report_file\":[{\"name\":\"night.sqlite\",\"writer_gone\":0}],\"run_meta\":[{\"status\":\"running\"}],\"targets\":[{\"target_id\":1,\"seq_order\":1,\"name\":\"first\",\"kind\":\"solve\",\"status\":\"verified\",\"trust_level\":\"full\"},{\"target_id\":2,\"seq_order\":2,\"name\":\"second\",\"kind\":\"solve\",\"status\":\"running\",\"trust_level\":\"full\"},{\"target_id\":3,\"seq_order\":3,\"name\":\"third\",\"kind\":\"solve\",\"status\":\"pending\",\"trust_level\":\"full\"}],\"assurance\":[],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-run-state") "The run is still going. New results appear here.")
    (expect-visible (text "This check is running now."))
    (expect-visible (text "In the order of the run"))
    (tick-interval 2000)
    (stub-http "over" :url "/api/suite" :status 200 :body "{\"report_file\":[{\"name\":\"night.sqlite\",\"writer_gone\":null}],\"run_meta\":[{\"status\":\"ok\"}],\"targets\":[{\"target_id\":1,\"seq_order\":1,\"name\":\"first\",\"kind\":\"solve\",\"status\":\"verified\",\"trust_level\":\"full\"},{\"target_id\":2,\"seq_order\":2,\"name\":\"second\",\"kind\":\"solve\",\"status\":\"finding\",\"trust_level\":\"full\"},{\"target_id\":3,\"seq_order\":3,\"name\":\"third\",\"kind\":\"solve\",\"status\":\"verified\",\"trust_level\":\"full\"}],\"assurance\":[],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 2)
    (expect-text (test-id "suite-title") "1 check needs attention")
    ; The rows stay where the reader's pointer is.
    (expect-visible (text "In the order of the run"))
    (click (test-id "suite-group"))
    (expect-visible (text "Failed or not finished (1)"))
    (expect-absent (text "In the order of the run"))
  ))
