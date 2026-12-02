# Public history withdrawal, end to end in real Chrome.
#
# This file fills the coverage map's withdrawal row: cancel() from
# chat_enable_history() after chat_server(history = FALSE) — the
# soft-deprecated manual path — withdraws history in the browser. The app
# (apps/history-public-withdraw) exposes that cancel() behind a button.
# After an exchange and an edit (which creates a sibling), pressing it keeps
# the transcript (DOM and store) and removes Edit and the branch controls.
# The R-level behaviour, including the enabled = false history_update and
# that later input is not admitted by an owner, is test-chat_history_public.R's
# cancel() withdrawal test; the soft deprecation warning is covered there
# too.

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

  # One exchange, then an edit of it: the edit adds a sibling, so branch
  # controls (2 / 2) exist for the withdrawal to leave stale.
  pub_send(app, "one")
  expect_identical(pub_messages(app), c("one", "echo: one"))
  pub_wait_for_node(history_dir, "n_0001")
  pub_edit_last(app, "one prime")
  pub_wait_settled(app, "echo: one prime")
  pub_wait_sibling_label(app, "2 / 2")
  pub_wait_for_node(history_dir, "n_0002")

  # Record every sibling navigation the page sends to the server, then
  # navigate once through the live controls so the recorder is proven.
  app$run_js(
    "
    window.navigations = [];
    const setInputValue = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = function(name, ...rest) {
      if (name === 'chat_message_navigate') navigations.push(name);
      return setInputValue(name, ...rest);
    };
    "
  )
  pub_sibling_key(app, "Previous")
  pub_wait_settled(app, "echo: one")
  pub_wait_sibling_label(app, "1 / 2")
  expect_identical(app$get_js("navigations.length"), 1L)

  stored <- pub_record(history_dir)
  expect_identical(stored$active_leaf, "n_0001")
  bytes <- pub_record_bytes(history_dir)
  # The exchange is editable while history is live, so its Edit button can
  # only disappear because of the withdrawal.
  expect_true(pub_has_button(app, "Edit message"))
  expect_true(pub_has_button(app, "Next version"))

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
  expect_identical(record$nodes$n_0002, stored$nodes$n_0002)
  expect_identical(record$active_leaf, "n_0001")
  expect_identical(pub_record_bytes(history_dir), bytes)
  expect_true(app$get_js(paste0(
    pub_composer,
    ".getAttribute('aria-readonly') === null"
  )))

  # Edit is gone on every user message.
  expect_false(pub_has_button(app, "Edit message"))

  # So are the branch controls: the stale 1 / 2 metadata is withdrawn with
  # history, since no server owner remains to act on a click. Nothing is
  # left to click, and no navigation was sent after the one recorded above.
  expect_false(pub_has_button(app, "Previous version"))
  expect_false(pub_has_button(app, "Next version"))
  expect_null(pub_sibling_label(app))
  app$run_js(
    "document.querySelectorAll('#chat .shiny-chat-sibling-nav button').forEach(b => b.click())"
  )
  pub_wait_idle(app)
  expect_identical(app$get_js("navigations.length"), 1L)
  expect_identical(pub_record_bytes(history_dir), bytes)
})
