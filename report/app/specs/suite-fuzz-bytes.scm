(test "A failing input with bytes that cannot be printed is shown whole, with its declared example"
  (setup (initial-location "/#/fuzz/12?token=abcd"))
  (steps
    (stub-http "page" :url "/api/fuzz/12" :status 200 :body "{\"run_meta\":[{\"status\":\"findings\",\"os\":\"windows\",\"arch\":\"x86_64\",\"headline_metric\":\"ns\",\"instrumented\":1}],\"target\":[{\"target_id\":12,\"name\":\"search finds the magic\",\"kind\":\"fuzz\",\"status\":\"finding\"}],\"assurance\":[{\"target_id\":12,\"fuzz_attempted\":0,\"fuzz_examples_total\":1}],\"examples\":[{\"example_id\":1,\"name\":\"seed\",\"witness_id\":7,\"outcome\":\"failed\"}],\"findings\":[{\"finding_id\":3,\"target_id\":12,\"finding_kind\":\"roc_crash\",\"message\":\"found the magic number\",\"witness_id\":7,\"input_captured\":1,\"trace_complete\":1}],\"witnesses\":[{\"witness_id\":7,\"sha256\":\"cd\",\"byte_len\":10,\"shown_text\":\"ROC!\\u0001\\u0000\\u0000\\u0000\\u0000\\u0000\",\"hex_preview\":\"524f4321010000000000\"}],\"commands\":[{\"command_id\":1,\"action\":\"replay\",\"subject_kind\":\"finding\",\"subject_id\":3,\"shell\":\"sh\",\"label\":\"Replay this failure\",\"text\":\"check replay\"},{\"command_id\":2,\"action\":\"show\",\"subject_kind\":\"finding\",\"subject_id\":3,\"shell\":\"sh\",\"label\":\"Show the failing input\",\"text\":\"check show\"},{\"command_id\":3,\"action\":\"minimize\",\"subject_kind\":\"finding\",\"subject_id\":3,\"shell\":\"sh\",\"label\":\"Find a smaller failing input\",\"text\":\"check minimize\"},{\"command_id\":4,\"action\":\"rerun\",\"subject_kind\":\"target\",\"subject_id\":12,\"shell\":\"sh\",\"label\":\"Run this target again\",\"text\":\"check rerun\"}]}")
    (run-effect 1)
    (expect-text (test-id "witness-text") "ROC!\\x01\\x00\\x00\\x00\\x00\\x00")
    (expect-text (test-id "witness-size") "10 bytes. A byte that cannot be printed is written as \\x and two hex digits.")
    (expect-absent (text "Copy text") :never-drawn)
    (click (text "Copy stored hex"))
    (expect-clipboard "524f4321010000000000")
    (expect-text (test-id "fuzz-finding-origin") "The declared example seed crashed before random testing began.")
    (expect-visible (text "Other commands (3)"))
    (expect-text (test-id "check-summary") "Target: search finds the magic\nKind: Fuzz\nResult: Failed\nPage: #/fuzz/12\nSystem: windows x86_64\nNot checked:\n- Random inputs. The target stopped before it tried any.")
  ))
