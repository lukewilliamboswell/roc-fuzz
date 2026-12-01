(test "An attached suite can start a new benchmark measurement"
  (setup (initial-location "/#/bench/4?token=abcd"))
  (steps
    (stub-http "bench target" :url "/api/bench/4" :status 200 :body "{\"target\":[{\"target_id\":4,\"name\":\"Scan\",\"kind\":\"bench_workload\",\"status\":\"verified\"}],\"cases\":[],\"metrics\":[]}")
    (run-effect 1)
    (stub-http "live probes" :url "/api/probes?target=4" :status 200 :body "{\"live\":[{\"enabled\":1,\"busy\":0}],\"probes\":[]}")
    (run-effect 2)
    (click (test-id "probe-submit"))
    (expect-request 1 :method "POST" :url "/api/bench/runs")
    (stub-http "measurement started" :url "/api/bench/runs" :status 202 :body "{\"probe_id\":8,\"status\":\"running\"}")
    (run-effect 3)
    (expect-text (test-id "probe-message") "Measurement request accepted.")
  ))
