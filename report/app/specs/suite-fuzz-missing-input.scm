(test "A finding without an input cannot borrow the goal witness for replay"
  (setup (initial-location "/#/fuzz/4?token=abcd"))
  (steps
    (stub-http "mixed inputs" :url "/api/fuzz/4" :status 200 :body "{\"target\":[{\"target_id\":4,\"name\":\"Parser\",\"kind\":\"fuzz\",\"status\":\"finding\"}],\"goals\":[{\"goal_id\":1,\"name\":\"valid\",\"hit_inputs\":1,\"witness_id\":11}],\"findings\":[{\"finding_id\":1,\"message\":\"Interrupted\",\"finding_kind\":\"timeout\"},{\"finding_id\":2,\"message\":\"No trace\",\"finding_kind\":\"crash\"}]}")
    (run-effect 1)
    (click (text "Goals"))
    (stub-http "goal input" :url "/api/witness/11" :status 200 :body "{\"witness\":[{\"witness_id\":11,\"shown_text\":\"valid input\"}]}")
    (run-effect 2)
    (expect-visible (text "Copy replay command"))
    (click (text "Failures"))
    (expect-visible (text "No input was saved for this finding."))
    (expect-visible (text "No trace"))
    (expect-absent (text "Copy replay command"))
  ))
