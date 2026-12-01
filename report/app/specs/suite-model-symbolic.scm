(test "Symbolic model renders k_bound, actions_checked, and NotInductive horizon"
  (setup (initial-location "/#/model/10?token=abcd"))
  (steps
    (stub-http "symbolic model" :url "/api/model/10" :status 200 :body "{\"target\":[{\"target_id\":10,\"name\":\"WindowSym\",\"kind\":\"model_explore\",\"status\":\"inconclusive\"}],\"run\":[{\"mode\":\"symbolic_k_inductive\",\"verdict\":\"NotInductive\",\"extent\":\"Inconclusive\",\"k_bound\":3,\"actions_checked\":4}],\"frontier\":[],\"rules\":[{\"rule_id\":1,\"name\":\"seq_monotonic\",\"rule_kind\":\"always\",\"verdict\":\"violated\",\"shortest_trace_id\":1}],\"events\":[],\"traces\":[{\"target_id\":10,\"trace_id\":1,\"step_idx\":0,\"trace_purpose\":\"counterexample\",\"event_name\":null,\"state_before_json\":\"{\\\"summary\\\":\\\"s0\\\"}\",\"state_after_json\":\"{\\\"summary\\\":\\\"s0\\\"}\",\"diff_json\":\"{}\",\"enabled_events_json\":\"[\\\"Ack\\\"]\"},{\"target_id\":10,\"trace_id\":1,\"step_idx\":1,\"trace_purpose\":\"counterexample\",\"event_name\":\"Ack\",\"state_before_json\":\"{\\\"summary\\\":\\\"s0\\\"}\",\"state_after_json\":\"{\\\"summary\\\":\\\"s1\\\"}\",\"diff_json\":\"{}\",\"enabled_events_json\":\"[]\"}],\"edges\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-target-title") "WindowSym")
    (expect-text (test-id "model-horizon") "Invariant is not inductive · reachable or unreachable spurious predecessor · k = 3 · 4 actions checked")
  ))
