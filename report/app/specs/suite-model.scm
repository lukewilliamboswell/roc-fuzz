(test "A model fragment loads just the requested model and shows its bounded horizon"
  (setup (initial-location "/#/model/2?token=abcd"))
  (steps
    (stub-http "selected model" :url "/api/model/2" :status 200 :body "{\"target\":[{\"target_id\":2,\"name\":\"Queue\",\"kind\":\"model_explore\",\"status\":\"passed_bounded\"}],\"run\":[{\"extent\":\"Bounded\",\"depth_limit\":2,\"total_states\":10}],\"frontier\":[{\"depth\":0,\"new_states\":1,\"revisited_transitions\":0,\"self_loops\":0},{\"depth\":1,\"new_states\":3,\"revisited_transitions\":0,\"self_loops\":1}],\"rules\":[{\"rule_id\":1,\"name\":\"FIFO\",\"rule_kind\":\"always\",\"verdict\":\"held\"}],\"events\":[],\"traces\":[],\"edges\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-target-title") "Queue")
    (expect-text (test-id "model-horizon") "Bounded at depth 2 · 10 unique states · the search made no claim beyond this depth")
    (expect-visible (text "FIFO"))
  ))
