# Public history control-surface proofs in real Chrome: the rows the
# chain left UNCOVERED that concern Edit and the
# sibling controls. Reuses helper-history-public.R and
# helper-history-paparazzi.R (the shared drivers) and apps/history-public
# unchanged. Edit, cancel and the sibling controls are operated with real
# paparazzi pointer and keyboard actions; raw JavaScript is kept for Shiny
# wire interception only.
#
# Coverage map rows this file closes (see the map in
# test-chat_history_public_browser.R):
# - parent_editable: an exchange restored under a parent whose checkpoint
#   is not valid offers no enabled Edit affordance -- the disabled button
#   with "This message can't be edited." instead -- while the conversation
#   itself stays writable and continues to answer.
# - Edit/cancel: canceling an open edit keeps the message text and sends
#   nothing: no chat_message_edit reaches the server, no provider call is
#   made, the store file is untouched, and no transition appears on the
#   wire.
# - prev/next: each sibling press sends exactly one navigation
#   (chat_message_navigate), and the server settles each press with exactly
#   one correlated history_transition_complete -- no doubles.

test_that("public history: Edit is unavailable under an invalid parent", {
  history_dir <- pub_setup(restore_mode = "url")
  app_dir <- test_path("apps/history-public")
  enabled_edit <- paste0(
    "document.querySelectorAll(",
    "'#chat button[aria-label=\"Edit message\"]:not([aria-disabled=\"true\"])'",
    ").length"
  )
  disabled_edit_target <- "#chat button[aria-label=\"Edit message\"][aria-disabled=\"true\"]"
  disabled_edit <- paste0(
    "document.querySelectorAll(",
    jsonlite::toJSON(disabled_edit_target, auto_unbox = TRUE),
    ").length"
  )

  # Seed one settled exchange, then poison the root node's checkpoint
  # through the public store (store$put, as the recovery browser test does):
  # the first user message then sits under an invalid parent.
  seed <- history_pz_open(app_dir)
  pub_wait_unlocked(seed)
  pub_send(seed, "one")
  record <- pub_wait_for_node(history_dir, "n_0001")
  expect_identical(record$nodes$n_0000$checkpoint, "valid")
  # Contrast for the row: a valid parent offers exactly one enabled Edit.
  expect_identical(paparazzi::pz_evaluate(seed, enabled_edit), 1L)
  paparazzi::pz_close(seed)

  # The seed session's disconnect save can land a beat after close; wait
  # for the record file to fall quiet before rewriting it.
  quiet <- 0L
  last <- pub_record_bytes(history_dir)
  quiet_deadline <- Sys.time() + 15
  while (quiet < 3L) {
    if (Sys.time() > quiet_deadline) {
      stop("The seed record did not fall quiet after close.")
    }
    Sys.sleep(0.1)
    current <- pub_record_bytes(history_dir)
    if (identical(current, last)) {
      quiet <- quiet + 1L
    } else {
      quiet <- 0L
    }
    last <- current
  }

  store <- shinychat::FileConversationStore$new(dir = history_dir)
  partition <- shinychat:::conversation_partition("chat", "browser-public")
  raw <- store$get(partition, record$id)
  raw$nodes$n_0000$checkpoint <- "invalid"
  store$put(partition, raw)
  poisoned <- pub_record_bytes(history_dir)

  # A fresh session opens the poisoned conversation through the public url
  # restore: the transcript comes back with no provider call, the composer
  # stays writable (this is parent_editable, not a read-only view), and the
  # restore persists nothing.
  app <- history_pz_open(app_dir)
  pub_wait_unlocked(app)
  app <- open_conversation(app, record$id)
  history_pz_expect_log(app, "echo: one")
  pub_wait_unlocked(app)
  pub_wait_idle(app)
  expect_identical(pub_messages(app), c("one", "echo: one"))
  expect_false(paparazzi::pz_evaluate(
    app,
    paste0(pub_log_text, ".includes('Welcome')")
  ))
  paparazzi::pz_expect_shiny_value(
    app,
    "0",
    output = "provider_calls",
    compare = identical
  )
  paparazzi::pz_expect_shiny_value(
    app,
    "1",
    output = "restore_calls",
    compare = identical
  )

  # Edit is unavailable: the affordance is present but disabled, and no
  # enabled Edit button exists anywhere in the chat.
  expect_identical(paparazzi::pz_evaluate(app, enabled_edit), 0L)
  expect_identical(paparazzi::pz_evaluate(app, disabled_edit), 1L)

  # The disabled button does not open an editor.
  paparazzi::pz_act_click(app, disabled_edit_target)
  pub_wait_idle(app)
  expect_identical(paparazzi::pz_evaluate(app, enabled_edit), 0L)
  expect_true(paparazzi::pz_evaluate(
    app,
    "document.querySelector('#chat .shiny-chat-edit-box') === null"
  ))

  # The restore wrote nothing and left the poisoned checkpoint on disk.
  expect_identical(pub_record_bytes(history_dir), poisoned)
  on_disk <- pub_record(history_dir)
  expect_named(on_disk$nodes, c("n_0000", "n_0001"))
  expect_identical(on_disk$nodes$n_0000$checkpoint, "invalid")

  # The invalid parent gates only Edit: the conversation still answers, and
  # the new exchange -- whose own parent is valid -- gets an enabled Edit.
  pub_send(app, "two")
  pub_wait_for_node(history_dir, "n_0002")
  expect_identical(pub_output(app, "provider_calls"), "1")
  expect_identical(paparazzi::pz_evaluate(app, enabled_edit), 1L)
  expect_identical(paparazzi::pz_evaluate(app, disabled_edit), 1L)
})

test_that("public history: canceling an edit keeps the message and sends nothing", {
  history_dir <- pub_setup()
  app <- history_pz_open(test_path("apps/history-public"))

  pub_wait_unlocked(app)
  pub_track_actions(app)
  # Count every edit submission from here on (the setInputValue patch the
  # held-eds test uses); canceling must leave it at zero.
  paparazzi::pz_evaluate(
    app,
    "
    window.sendInput = Shiny.setInputValue.bind(Shiny);
    window.editSends = 0;
    Shiny.setInputValue = (key, value, options) => {
      if (key === 'chat_message_edit') window.editSends += 1;
      sendInput(key, value, options);
    };
  "
  )
  pub_send(app, "one")
  pub_wait_for_node(history_dir, "n_0001")
  bytes <- pub_record_bytes(history_dir)
  expect_identical(pub_output(app, "provider_calls"), "1")

  # Open the editor on the only user message and rewrite the draft, with
  # real pointer and keyboard actions.
  user_message <- paparazzi::pz_loc(
    "#chat .shiny-chat-user-message",
    which = "last"
  )
  edit_button <- paparazzi::pz_loc(
    "button[aria-label='Edit message']",
    within = user_message
  )
  edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"
  app |>
    paparazzi::pz_act_hover(user_message) |>
    paparazzi::pz_act_click(edit_button) |>
    paparazzi::pz_expect_visible(
      '#chat button[aria-label="Save and resend"]'
    ) |>
    paparazzi::pz_expect_visible(edit_box) |>
    paparazzi::pz_act_click(edit_box) |>
    paparazzi::pz_act_press("Mod+a") |>
    paparazzi::pz_act_type("one abandoned") |>
    paparazzi::pz_expect_js(
      "el => el.textContent.trim() === 'one abandoned'",
      target = "#chat .shiny-chat-edit-box"
    )

  # Cancel: the draft is discarded and the message keeps its text.
  app |>
    paparazzi::pz_act_click("#chat .shiny-chat-edit-cancel-outside") |>
    paparazzi::pz_expect_hidden('#chat button[aria-label="Save and resend"]')
  expect_true(paparazzi::pz_evaluate(
    app,
    "document.querySelector('#chat button[aria-label=\"Save and resend\"]') === null"
  ))
  pub_wait_idle(app)
  pub_wait_unlocked(app)
  expect_identical(pub_messages(app), c("one", "echo: one"))
  expect_false(paparazzi::pz_evaluate(
    app,
    paste0(pub_log_text, ".includes('abandoned')")
  ))

  # Nothing was sent: no chat_message_edit, no provider call, no store
  # write, and no edit or transition action on the wire.
  expect_identical(paparazzi::pz_evaluate(app, "window.editSends"), 0L)
  expect_identical(pub_output(app, "provider_calls"), "1")
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      "actions.filter(a => a.type === 'history_edit_projection' || a.type === 'history_transition_complete' || a.type === 'history_transition_rejected').length"
    ),
    0L
  )
  expect_identical(pub_record_bytes(history_dir), bytes)
  expect_named(pub_record(history_dir)$nodes, c("n_0000", "n_0001"))
})

test_that("public history: each sibling press sends exactly one navigation", {
  history_dir <- pub_setup()
  app <- history_pz_open(test_path("apps/history-public"))

  pub_wait_unlocked(app)
  pub_track_actions(app)
  pub_send(app, "one")
  pub_edit_last(app, "one prime")
  pub_wait_settled(app, "echo: one prime")
  pub_wait_sibling_label(app, "2 / 2")
  pub_wait_for_node(history_dir, "n_0002")

  # Record every navigation the page sends (the setInputValue patch the
  # held-eds test uses); each press must add exactly one.
  paparazzi::pz_evaluate(
    app,
    "
    window.sendInput = Shiny.setInputValue.bind(Shiny);
    window.navigateSends = [];
    Shiny.setInputValue = (key, value, options) => {
      if (key === 'chat_message_navigate') window.navigateSends.push(value);
      sendInput(key, value, options);
    };
  "
  )
  expect_identical(
    paparazzi::pz_evaluate(app, "window.navigateSends.length"),
    0L
  )

  # One Previous press: one navigation for the sibling group's index, and
  # exactly one correlated completion from the server.
  pub_sibling_key(app, "Previous")
  pub_wait_sibling_label(app, "1 / 2")
  pub_wait_idle(app)
  expect_identical(pub_messages(app), c("one", "echo: one"))
  expect_identical(
    paparazzi::pz_evaluate(app, "window.navigateSends.length"),
    1L
  )
  prev <- paparazzi::pz_evaluate(app, "window.navigateSends[0]")
  expect_identical(prev$index, 0L)
  expect_identical(prev$direction, "prev")
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      sprintf(
        "actions.filter(a => a.type === 'history_transition_complete' && a.requestId === %s).length",
        jsonlite::toJSON(prev$requestId, auto_unbox = TRUE)
      )
    ),
    1L
  )

  # One Next press back: the same, in the other direction. The edit replaced
  # the message at its position, so the transcript still holds one exchange.
  pub_sibling_key(app, "Next")
  pub_wait_sibling_label(app, "2 / 2")
  pub_wait_idle(app)
  expect_identical(
    pub_messages(app),
    c("one prime", "echo: one prime")
  )
  expect_identical(
    paparazzi::pz_evaluate(app, "window.navigateSends.length"),
    2L
  )
  nxt <- paparazzi::pz_evaluate(app, "window.navigateSends[1]")
  expect_identical(nxt$index, 0L)
  expect_identical(nxt$direction, "next")
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      sprintf(
        "actions.filter(a => a.type === 'history_transition_complete' && a.requestId === %s).length",
        jsonlite::toJSON(nxt$requestId, auto_unbox = TRUE)
      )
    ),
    1L
  )

  # A second round: still exactly one navigation and one completion per
  # press, with no request id ever sent twice.
  pub_sibling_key(app, "Previous")
  pub_wait_sibling_label(app, "1 / 2")
  pub_sibling_key(app, "Next")
  pub_wait_sibling_label(app, "2 / 2")
  pub_wait_idle(app)
  expect_identical(
    paparazzi::pz_evaluate(app, "window.navigateSends.length"),
    4L
  )
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      "navigateSends.filter((v, i, a) => a.findIndex(x => x.requestId === v.requestId) !== i).length"
    ),
    0L
  )
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      "actions.filter(a => a.type === 'history_transition_complete' && navigateSends.some(v => v.requestId === a.requestId)).length"
    ),
    4L
  )

  # Four presses, one conversation, no rejected navigation, and no new
  # nodes in the record.
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      "actions.filter(a => a.type === 'history_transition_rejected').length"
    ),
    0L
  )
  expect_named(pub_record(history_dir)$nodes, c("n_0000", "n_0001", "n_0002"))
})
