(test "Without a kept input or an example the report cannot claim a pass"
  (setup (initial-media "(min-width: 1000px)" true) (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "run" :url "/api/suite" :status 200 :body "{\"run_meta\":[{\"status\":\"ok\"}],\"targets\":[{\"target_id\":4,\"name\":\"parse packet\",\"kind\":\"fuzz\",\"status\":\"verified\",\"trust_level\":\"full\"},{\"target_id\":5,\"name\":\"check header\",\"kind\":\"fuzz\",\"status\":\"verified\",\"trust_level\":\"caveat\"}],\"assurance\":[{\"target_id\":4,\"fuzz_attempted\":900,\"fuzz_accepted\":0,\"fuzz_examples_total\":0},{\"target_id\":5,\"fuzz_attempted\":0,\"fuzz_accepted\":0,\"fuzz_examples_total\":1}],\"notes\":[],\"evidence_links\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-title") "1 target needs attention")
    (stub-http "target" :url "/api/fuzz/4" :status 200 :body "{\"run_meta\":[{\"status\":\"ok\"}],\"target\":[{\"target_id\":4,\"name\":\"parse packet\",\"kind\":\"fuzz\",\"status\":\"verified\",\"trust_level\":\"full\"}],\"assurance\":[{\"target_id\":4,\"fuzz_attempted\":900,\"fuzz_accepted\":0,\"fuzz_examples_total\":0}],\"examples\":[],\"progress\":[],\"notes\":[],\"related_links\":[],\"commands\":[],\"regions\":[],\"goals\":[],\"trace_events\":[],\"trace_rules\":[],\"findings\":[],\"frontier\":[]}")
    (run-effect 2)
    ; Hide the list so only the selected target has a badge.
    (click (test-id "suite-expand"))
    (expect-text (test-id "check-badge") "Evidence incomplete")
    (expect-text (test-id "check-sentence") "The target kept no random inputs. The recording shows no examples.")
    (expect-text (test-id "check-advice") "Check why the target rejects inputs. Add an example it accepts and adjust the generator to produce more like it.")
    ; A verified example with no progress ticks establishes exactly that much.
    (stub-http "examples" :url "/api/fuzz/5" :status 200 :body "{\"run_meta\":[{\"status\":\"ok\"}],\"target\":[{\"target_id\":5,\"name\":\"check header\",\"kind\":\"fuzz\",\"status\":\"verified\",\"trust_level\":\"caveat\"}],\"assurance\":[{\"target_id\":5,\"fuzz_attempted\":0,\"fuzz_accepted\":0,\"fuzz_examples_total\":1}],\"examples\":[{\"example_id\":1,\"name\":\"valid header\",\"outcome\":\"passed\"}],\"progress\":[],\"notes\":[],\"related_links\":[],\"commands\":[],\"regions\":[],\"goals\":[],\"trace_events\":[],\"trace_rules\":[],\"findings\":[],\"frontier\":[]}")
    (run-effect 3)
    (click (test-id "pager-next"))
    (expect-text (test-id "suite-target-title") "check header")
    (expect-text (test-id "check-badge") "Examples only")
    (expect-text (test-id "check-sentence") "The declared examples passed. No other input was tried.")
    (expect-text (test-id "check-advice") "Build with --fuzz and run this target again to try random inputs.")
  ))
