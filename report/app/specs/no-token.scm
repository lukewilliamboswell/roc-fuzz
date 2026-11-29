(test "A page opened without the access token says how to get one"
  (steps
    (stub-http "profile" :url "/api/profile" :status 401 :body "{\"error\":\"token\"}")
    (run-effect 1)
    (expect-text (test-id "load-error") "Loading the report was refused: this page has no valid access token. Open the URL the target printed; it ends in #token=…")
  ))
