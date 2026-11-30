(test "The suite ledger shows serial target evidence and the measurement scope"
  (setup (initial-location "/#/suite?token=abcd"))
  (steps
    (stub-http "suite" :url "/api/suite" :status 200 :body "{\"run_meta\":[{\"os\":\"macos\",\"arch\":\"aarch64\",\"status\":\"finished\",\"headline_metric\":\"instructions\",\"counter_verified\":1,\"counter_backend\":\"proc_pid_rusage\",\"counter_scope\":\"process_user_kernel\"}],\"targets\":[{\"target_id\":1,\"name\":\"Midpoint\",\"kind\":\"solve\",\"status\":\"verified\",\"duration_ms\":12},{\"target_id\":2,\"name\":\"Queue\",\"kind\":\"model_explore\",\"status\":\"passed_bounded\",\"started_ms\":12,\"duration_ms\":7}],\"notes\":[{\"note_id\":1,\"message\":\"Kernel work is included.\"}],\"evidence_links\":[],\"coverage\":[]}")
    (run-effect 1)
    (expect-text (test-id "suite-title") "Suite report")
    (expect-text (test-id "suite-measurement") "Hardware counter · proc_pid_rusage · process user + kernel")
    (expect-visible (text "Kernel work is included."))
    (expect-visible (text "Midpoint"))
    (expect-visible (text "Queue"))
  ))
