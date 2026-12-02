# Public history withdrawal, end to end in real Chrome.
#
# This file fills the coverage map's withdrawal row: cancel() from
# chat_enable_history() after chat_server(history = FALSE) — the
# soft-deprecated manual path — withdraws history in the browser. The app
# (apps/history-public-withdraw) exposes that cancel() behind a button.
# After one exchange, pressing it keeps the transcript (DOM and store) and
# removes Edit. The R-level behaviour, including the enabled = false
# history_update and that later input is not admitted by an owner, is
# test-chat_history_public.R's cancel() withdrawal test; the soft
# deprecation warning is covered there too.

test_that("public history: cancel() withdrawal keeps the transcript and removes Edit", {
  history_dir <- pub_setup()
  app <- shinytest2::AppDriver$new(test_path("apps/history-public-withdraw"))
  withr::defer(app$stop())

  # chat_server(history = FALSE) releases the marked composer with its
  # own enabled = false history_update before chat_enable_history() boots
  # the owner, so any unlock here may come from either update; the settled
  # node and the Edit button asserted below prove history is live before
  # the withdrawal.
  pub_wait_unlocked(app)

  # One exchange; its node settles in the store before the withdrawal.
  pub_send(app, "one")
  expect_identical(pub_messages(app), c("one", "echo: one"))
  stored <- pub_wait_for_node(history_dir, "n_0001")
  expect_identical(stored$active_leaf, "n_0001")
  bytes <- pub_record_bytes(history_dir)
  # The exchange is editable while history is live, so its Edit button can
  # only disappear because of the withdrawal.
  expect_true(pub_has_button(app, "Edit message"))

  # Press the app's withdraw button, which calls the cancel() returned by
  # chat_enable_history(), and wait for its enabled = false history_update.
  pub_track_actions(app)
  app$run_js("document.getElementById('withdraw').click()")
  pub_wait_for(
    app,
    "actions.some(a => a.type === 'history_update' && a.enabled === false)"
  )
  pub_wait_idle(app)

  # The transcript stays exactly as it was, in the DOM and in the store,
  # and the composer stays writable.
  expect_identical(pub_messages(app), c("one", "echo: one"))
  record <- pub_record(history_dir)
  expect_identical(record$nodes$n_0001, stored$nodes$n_0001)
  expect_identical(record$active_leaf, "n_0001")
  expect_identical(pub_record_bytes(history_dir), bytes)
  expect_true(app$get_js(paste0(
    pub_composer,
    ".getAttribute('aria-readonly') === null"
  )))

  # Edit is gone on every user message.
  expect_false(pub_has_button(app, "Edit message"))

  # A withdrawal hides Edit but leaves stale sibling controls behind
  # when branches exist ("Hide stale branch navigation when R history is
  # withdrawn"), so this test deliberately does not assert that the sibling
  # buttons disappear.
})
