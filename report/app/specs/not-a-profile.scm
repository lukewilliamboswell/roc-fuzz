(test "A profile that is not a roc-star profile says so instead of drawing"
  (steps
    (stub-http "profile" :url "/api/profile" :status 200 :body "{\"schema\":\"something-else\"}")
    (run-effect 1)
    (expect-text (test-id "load-error") "This is not a roc-star profile or bench report (schema \"something-else\").")
  ))
