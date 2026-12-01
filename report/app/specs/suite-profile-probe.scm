(test "A profile probe URL opens the selected measurement and offers the original profile"
  (setup (initial-location "/#/profile/6?token=abcd&probe=7"))
  (steps
    (stub-http "profile probe" :url "/api/profile/6?probe=7" :status 200 :body "{\"target\":[{\"target_id\":6,\"name\":\"Samples\",\"kind\":\"profile\",\"status\":\"verified\"}],\"inputs\":[]}")
    (run-effect 1)
    (stub-http "saved probes" :url "/api/probes?target=6" :status 200 :body "{\"live\":[{\"enabled\":0,\"busy\":0}],\"probes\":[{\"probe_id\":7,\"target_id\":6,\"status\":\"verified\",\"summary\":\"Recorded selected inputs.\"}]}")
    (run-effect 2)
    (expect-visible (text "Show original profile"))
    (expect-visible (text "Recorded selected inputs."))
    (expect-absent (test-id "probe-submit") :never-drawn)
  ))
