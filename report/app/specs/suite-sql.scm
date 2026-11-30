(test "The SQL observable view submits one read and renders exact unsigned text"
  (setup (initial-location "/#/sql?token=abcd"))
  (steps
    (stub-http "sql query" :url "/api/sql" :status 200 :body "{\"columns\":[\"limit\"],\"rows\":[[\"18446744073709551615\"]],\"elapsed_ms\":1,\"truncated\":false}")
    (click (test-id "suite-sql-run"))
    (run-effect 1)
    (expect-visible (text "limit"))
    (expect-visible (text "18446744073709551615"))
  ))
