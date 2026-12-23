(test "A run whose process is gone is over, and the page does not wait for it"
  (setup (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "killed" :url "/api/suite" :status 200 :body "{\"report_file\":[{\"name\":\"night.sqlite\",\"writer_gone\":1}],\"run_meta\":[{\"status\":\"running\"}],\"targets\":[{\"target_id\":1,\"seq_order\":1,\"name\":\"first\",\"kind\":\"solve\",\"status\":\"verified\",\"trust_level\":\"full\"},{\"target_id\":2,\"seq_order\":2,\"name\":\"second\",\"kind\":\"solve\",\"status\":\"running\",\"trust_level\":\"full\"},{\"target_id\":3,\"seq_order\":3,\"name\":\"third\",\"kind\":\"solve\",\"status\":\"pending\",\"trust_level\":\"full\"}],\"assurance\":[],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-run-state") "The run ended before every target ran.")
    (expect-visible (text "Not run (2)"))
    (tick-interval 2000)
    (expect-pending-effects 0)
  ))
