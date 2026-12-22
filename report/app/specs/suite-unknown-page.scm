(test "An unknown page has a way back"
  (setup (initial-location "/#/nowhere?token=abcd"))
  (steps
    (expect-visible (text "There is no such page"))
    (expect-visible (role link :name "All checks"))
  ))
