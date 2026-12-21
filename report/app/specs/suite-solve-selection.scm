(test "Open a failed property first and show its own requested certificate on both tabs"
  (setup (initial-location "/#/solve/8?token=abcd"))
  (steps
    (stub-http "mixed claims" :url "/api/solve/8" :status 200 :body "{\"target\":[{\"target_id\":8,\"name\":\"Queries\",\"kind\":\"solve\",\"status\":\"finding\"}],\"claims\":[{\"claim_id\":1,\"name\":\"good\",\"verdict\":\"Proved\",\"certified\":1},{\"claim_id\":2,\"name\":\"missing\",\"verdict\":\"None\",\"expect_mode\":\"Satisfiable\",\"certify_requested\":1,\"certified\":0}]}")
    (run-effect 1)
    (expect-text (test-id "solve-verdict") "missing · None")
    (expect-visible (text "Requested, unverified"))
    (click (text "Solver effort"))
    (expect-visible (text "Proof certificate"))
    (expect-visible (text "Requested, unverified"))
  ))
