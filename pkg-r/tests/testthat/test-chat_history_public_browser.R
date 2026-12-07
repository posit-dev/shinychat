# Public history, end to end in real Chrome.
#
# Everything here goes through package-served assets and public
# `chat_server(history = history_options(...))` registration. The chain test
# drives apps/history-public (steps 1-5) and apps/history-v2-bookmark
# (step 6) with real paparazzi keyboard and pointer actions, and parses the
# store file with jsonlite::read_json() under SHINYCHAT_HISTORY_TEST_DIR at
# each step. The driver lives in helper-history-public.R and
# helper-history-paparazzi.R.
#
# Recorded harness facts the chain relies on:
# - A mid-pending reload cannot resume through localStorage: the active
#   conversation id is announced only at terminal capture, so every reload
#   here happens at a settled node. `restore_mode = "url"` is the public way
#   to resume a pending conversation (see open_conversation()).
# - Reloads and navigations return a fresh page context, so every
#   pub_reload() and history_pz_goto_query() result is reassigned.
#
# PRODUCER COVERAGE MAP. For every message the producer sends and every
# legacy-wire case, the passing public browser test that asserts it, or
# UNCOVERED with what is missing. Replicators fill the UNCOVERED rows, each
# in its own file named `test-chat_history_public_<topic>_browser.R`, using
# helper-history-public.R. Files: B = test-chat_history_v2_browser.R
# (admission app), F = test-chat_history_v2_failed_browser.R, H =
# test-chat_history_v2_held_browser.R, S = test-chat_history_restore_on_reload_browser.R,
# R = test-chat_history_v2_recovery_browser.R, U = test-chat-ui-history-browser.R,
# P = this file.
#
# v2 producer rows
# - input_received: COVERED. B "browser admission holds drafts and captures
#   only admitted exchanges" (held draft, then input_received for the
#   submission's client_message_id); S "file-backed history restores after
#   reload"; P chain step 2 (one input_received for the send).
# - input_rejected: PARTIAL. COVERED for text: B same test (refused ordinary
#   and slash drafts keep their text, nothing is rendered or stored).
#   UNCOVERED: a refused ordinary draft keeps its ATTACHMENTS (no browser
#   test stages an attachment on the composer).
# - parent_editable: UNCOVERED. No browser test asserts Edit is hidden when
#   the parent checkpoint is not valid. Reach it by editing the stored
#   record (store$put, as R does) so a child exchange sits under an invalid
#   parent, then open_conversation() and assert no Edit button.
# - history_edit_projection with exchange_id: COVERED. P chain step 3
#   (projection's exchange_id equals the staged node id); H "held edits
#   retain files on refusal and replay accepted files" (stale and malformed
#   projections are dropped, the real one replays).
# - history_transition_rejected / history_transition_complete (correlated,
#   stale request ids ignored): COVERED. H same test (rejected carries its
#   reason and the draft survives; an unrelated or stale complete leaves the
#   editor alone; a stale projection is ignored); F "browser Retry recovers
#   a callback failure after keyboard browse and reload" (complete for the
#   held edit's requestId).
# - preparation_failed: COVERED. F "browser browses and reloads a not-sent
#   position by keyboard" (one not-sent notice, live and after a fresh
#   reload); P chain steps 4-5.
# - active_can_resubmit: COVERED. F "browser Retry recovers a callback
#   failure after keyboard browse and reload" (Retry offered on the
#   read-only not-sent position after a fresh reload, then recovers); P
#   chain step 5.
# - held ordinary drafts and held edit drafts: COVERED. B "browser admission
#   holds drafts ..." (a draft update waits for acceptance and replays after
#   it; a held submit is discarded on rejection); H same test as above (the
#   edit draft and its attachment survive refusal and replay on accept).
# - attachments on input / on edit: PARTIAL. On edit COVERED: H and F "browser
#   Retry recovers a callback failure ..." (attachment kept, stored, resent
#   on Retry). UNCOVERED: on ordinary input (stage a file, send, assert the
#   stored input carries it; pair with the refused-draft row above).
#
# Legacy-wire cases (re-proved under v2)
# - ordinary submit carries a client_message_id and leaves one message:
#   COVERED. S (client_message_id, nothing rendered before acceptance, one
#   message after) and B "browser admission holds drafts ...". v2 replaces
#   the optimistic message with a held one.
# - programmatic draft update and attachment staging: PARTIAL. Draft update
#   COVERED: B same test (update_input value waits for acceptance).
#   UNCOVERED: programmatic attachment staging, and that the send carries the
#   staged file.
# - programmatic update_chat_user_input(submit = TRUE) sends once, then is
#   admitted and answered once: UNCOVERED. B uses submit = TRUE only as a
#   driver; nothing asserts exactly one wire submission, one admission and
#   one answer.
# - Edit / cancel keeps the text and sends nothing: UNCOVERED. F cancels an
#   editor only after a refused save; no test opens Edit, changes text,
#   cancels, and asserts the original stays and no chat_message_edit leaves.
# - Edit submit goes through history_edit_projection: COVERED. P chain step 3,
#   H, and test-chat_history_v2_branches_browser.R "browser browses and
#   reloads branches with their model and app state" (one projection, then
#   the replacement streams).
# - prev / next send exactly one navigation each: UNCOVERED. Browsing tests
#   assert the outcome, not the wire: nothing counts chat_message_navigate
#   inputs per click.
#
# Startup checks
# - default chat_ui() + history chat_server(): composer locked until the
#   first history_update; a message sent right after load is held, not
#   lost: UNCOVERED. B's early-packet test releases a raw packet on the
#   first history_update, which is the release gate, not a typed message
#   against a locked composer; no test asserts the locked state.
# - default chat_ui() + chat_server(history = FALSE): PARTIAL. COVERED: U
#   "history-off chat_server() unlocks a marked chat at startup" (unlocks,
#   answers). UNCOVERED: exactly one history_update with enabled = false,
#   and no Edit or sibling controls after the reply.
# - chat_ui(history = FALSE) + hand-built observeEvent() + chat_append()
#   loop, no chat_server(): PARTIAL. U "history-off chat_ui() accepts a typed
#   message right after load" types into apps/append-user-msg, which has
#   no observeEvent loop, so it asserts the typed message appears but not an
#   answer. UNCOVERED: an app with the hand-built loop that answers.
# - cancel() from chat_enable_history() after chat_server(history = FALSE)
#   withdraws history (transcript kept, Edit gone; do NOT assert the
#   sibling buttons vanish, that is the known gap): UNCOVERED. Only the
#   R-level test-chat_history_public.R "cancel() withdraws history ..."
#   exists; the app button stays uncovered browser work.
#
# Counts: 18 rows (9 v2 + 6 legacy + 3 startup), plus the withdrawal check = 19
# checks. COVERED 8 (input_received, history_edit_projection, transition
# pair, preparation_failed, active_can_resubmit, held drafts, legacy ordinary,
# legacy edit submit); PARTIAL 5 (input_rejected, attachments, legacy draft/staging,
# startup history-off server, startup hand-built loop); UNCOVERED 6 (parent_editable,
# legacy programmatic submit, legacy edit/cancel, legacy prev/next, startup locked/held,
# withdrawal). The PARTIAL rows' missing halves are UNCOVERED work.

test_that("public history: send, reload, edit, fail, browse and retry", {
  history_dir <- pub_setup()
  page <- history_pz_open(test_path("apps/history-public"))

  # 1. Fresh session: the greeting shows, "one" is answered, one exchange is
  # stored, and the composer unlocks.
  pub_wait_unlocked(page)
  page |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("Welcome", fixed = TRUE),
      target = "#chat"
    )
  pub_send(page, "one")
  expect_identical(pub_messages(page), c("one", "echo: one"))
  step1 <- pub_wait_for_node(history_dir, "n_0001")
  expect_named(step1$nodes, c("n_0000", "n_0001"))
  expect_identical(step1$active_leaf, "n_0001")
  expect_identical(step1$response_count, 1L)
  expect_identical(step1$nodes$n_0001$input$segments[[1]]$content, "one")
  expect_identical(step1$nodes$n_0001$status, "ok")
  expect_true(paparazzi::pz_evaluate(
    page,
    paste0(pub_composer, ".getAttribute('aria-readonly') === null")
  ))
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    "1"
  )

  # 2. Reload the tab: the transcript comes back from the file, with no
  # greeting. "two" reaches the provider with "one" in its context.
  bytes1 <- pub_record_bytes(history_dir)
  page <- pub_reload(page)
  page |> history_pz_expect_log("echo: one")
  pub_wait_unlocked(page)
  pub_wait_idle(page)
  expect_identical(pub_messages(page), c("one", "echo: one"))
  expect_false(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat').textContent.includes('Welcome')"
  ))
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    "0"
  )
  expect_identical(pub_record_bytes(history_dir), bytes1)
  pub_track_actions(page)
  pub_send(page, "two")
  expect_identical(
    pub_messages(page),
    c("one", "echo: one", "two", "echo: two")
  )
  # The server acknowledged the one submission with input_received.
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'input_received').length"
    ),
    1L
  )
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    "1"
  )
  page |>
    paparazzi::pz_expect_shiny_value(
      "user:one|assistant:echo: one",
      output = "provider_context",
      compare = identical
    )
  step2 <- pub_wait_for_node(history_dir, "n_0002")
  # The first exchange is unchanged except for its new child.
  expect_identical(step2$nodes$n_0001$children, list("n_0002"))
  first_exchange <- step2$nodes$n_0001
  first_exchange$children <- step1$nodes$n_0001$children
  expect_identical(first_exchange, step1$nodes$n_0001)
  expect_identical(step2$nodes$n_0002$input$segments[[1]]$content, "two")
  expect_identical(step2$active_leaf, "n_0002")

  # 3. Edit "two" to "two prime": a sibling appears with 2 / 2 controls, and
  # the original branch stays in the file.
  pub_edit_last(page, "two prime")
  pub_wait_settled(page, "echo: two prime")
  pub_wait_sibling_label(page, "2 / 2")
  expect_identical(
    pub_messages(page),
    c("one", "echo: one", "two prime", "echo: two prime")
  )
  # The provider saw only the edited exchange's parent context.
  page |>
    paparazzi::pz_expect_shiny_value(
      "user:one|assistant:echo: one",
      output = "provider_context",
      compare = identical
    )
  step3 <- pub_wait_for_node(history_dir, "n_0003")
  expect_identical(step3$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(step3$nodes$n_0001$selected_child, "n_0003")
  expect_identical(step3$active_leaf, "n_0003")
  expect_identical(step3$nodes$n_0002, step2$nodes$n_0002)
  expect_identical(step3$nodes$n_0003$input$segments[[1]]$content, "two prime")
  # The edit projection names the staged replacement.
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'history_edit_projection').map(a => a.exchange_id)"
    ),
    list("n_0003")
  )

  # 4. With the restore callback throwing, editing again fails before the
  # provider: the attempt shows as not sent, no provider call is made, and
  # the file holds a not_sent node.
  calls_before <- paparazzi::pz_get_shiny_value(page, output = "provider_calls")
  pub_set_fault(page, "throw")
  pub_edit_last(page, "two failed")
  pub_wait_not_sent(page)
  expect_identical(pub_not_sent_count(page), 1L)
  expect_identical(
    pub_messages(page)[3],
    "two failed"
  )
  expect_false(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('echo: two failed')")
  ))
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    calls_before
  )
  expect_identical(pub_sibling_label(page), "3 / 3")
  pub_wait_for(
    page,
    "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('.shiny-chat-readonly-message').textContent.includes('This message was not sent')"
  ))
  expect_true(pub_has_button(page, "Retry message"))
  step4 <- pub_record(history_dir)
  expect_identical(
    step4$nodes$n_0001$children,
    list("n_0002", "n_0003", "n_0004")
  )
  expect_identical(step4$active_leaf, "n_0004")
  expect_true(step4$nodes$n_0004$not_sent)
  expect_identical(step4$nodes$n_0004$status, "error")
  expect_identical(step4$nodes$n_0004$checkpoint, "invalid")
  expect_identical(
    step4$nodes$n_0004$input$segments[[1]]$content,
    "two failed"
  )
  expect_identical(step4$nodes$n_0002, step3$nodes$n_0002)
  expect_identical(step4$nodes$n_0003, step3$nodes$n_0003)

  # 5. The sibling buttons walk between the original, the edit and the
  # failed attempt; each displays correctly.
  pub_sibling_key(page, "Previous")
  pub_wait_settled(page, "echo: two prime")
  pub_wait_sibling_label(page, "2 / 3")
  expect_identical(pub_not_sent_count(page), 0L)
  pub_sibling_key(page, "Previous")
  page |>
    history_pz_expect_last_log("echo: two") |>
    pub_wait_idle() |>
    pub_wait_unlocked_or_readonly()
  pub_wait_sibling_label(page, "1 / 3")
  expect_false(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('two prime')")
  ))
  pub_sibling_key(page, "Next")
  pub_sibling_key(page, "Next")
  pub_wait_not_sent(page)
  pub_wait_sibling_label(page, "3 / 3")
  expect_identical(pub_messages(page)[3], "two failed")
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    calls_before
  )
  step5 <- pub_record(history_dir)
  expect_identical(step5$active_leaf, "n_0004")
  expect_identical(step5$nodes$n_0004, step4$nodes$n_0004)

  # Reload: the failed position comes back faithfully, with no provider call.
  bytes5 <- pub_record_bytes(history_dir)
  page <- pub_reload(page)
  pub_wait_not_sent(page)
  pub_wait_for(
    page,
    "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
  )
  expect_identical(pub_messages(page)[3], "two failed")
  expect_identical(pub_sibling_label(page), "3 / 3")
  expect_true(pub_has_button(page, "Retry message"))
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    "0"
  )
  expect_identical(pub_record_bytes(history_dir), bytes5)

  # Retry with the fault cleared (the new session starts healthy) recovers
  # the position as a new sibling and keeps the failed attempt on file.
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "fault_mode"),
    "none"
  )
  pub_click_button(page, "Retry message")
  pub_wait_settled(page, "echo: two failed")
  pub_wait_sibling_label(page, "4 / 4")
  expect_identical(pub_not_sent_count(page), 0L)
  expect_identical(
    paparazzi::pz_get_shiny_value(page, output = "provider_calls"),
    "1"
  )
  step5b <- pub_wait_for_node(history_dir, "n_0005")
  expect_identical(
    step5b$nodes$n_0001$children,
    list("n_0002", "n_0003", "n_0004", "n_0005")
  )
  expect_identical(step5b$active_leaf, "n_0005")
  expect_identical(step5b$nodes$n_0005$status, "ok")
  expect_identical(
    step5b$nodes$n_0005$input$segments[[1]]$content,
    "two failed"
  )
  expect_identical(step5b$nodes$n_0004, step4$nodes$n_0004)
  expect_identical(step5b$nodes$n_0002, step3$nodes$n_0002)
  expect_identical(step5b$nodes$n_0003, step3$nodes$n_0003)
})

test_that("public history: a settled response's bookmark restores the same node", {
  history_dir <- pub_setup("bookmark")
  bookmark_dir <- withr::local_tempdir()
  withr::local_envvar(SHINYCHAT_BOOKMARK_DIR = bookmark_dir)
  app_dir <- test_path("apps/history-v2-bookmark")

  # 6. A settled response puts ?_state_id_= in window.location.search.
  page <- history_pz_open(app_dir)
  pub_wait_unlocked(page)
  page |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("Welcome", fixed = TRUE),
      target = "#chat"
    )
  expect_identical(paparazzi::pz_evaluate(page, "window.location.search"), "")
  pub_send(page, "A")
  state_a <- NULL
  deadline <- Sys.time() + 15
  while (is.null(state_a) && Sys.time() < deadline) {
    state_a <- pub_wait_for_node(history_dir, "n_0001")$bookmark_state_id
    Sys.sleep(0.05)
  }
  expect_type(state_a, "character")
  pub_send(page, "B")
  # The bookmark is minted after the node is saved: wait for B's own state
  # id in the file, then for the address bar to carry it.
  stored <- NULL
  while (Sys.time() < deadline) {
    stored <- pub_wait_for_node(history_dir, "n_0002")
    if (
      !is.null(stored$bookmark_state_id) && stored$bookmark_state_id != state_a
    ) {
      break
    }
    Sys.sleep(0.05)
  }
  state_id <- stored$bookmark_state_id
  expect_false(identical(state_id, state_a))
  search <- paste0("?_state_id_=", state_id)
  pub_wait_for(
    page,
    sprintf("window.location.search === '%s'", search)
  )
  expect_match(state_id, "^[A-Za-z0-9]+$")
  expect_identical(stored$bookmark_state_id, state_id)
  expect_identical(stored$active_leaf, "n_0002")

  # Assigning that search in a new load restores the same node: the whole
  # transcript, no greeting, and the record unchanged.
  bytes <- pub_record_bytes(history_dir)
  fresh <- history_pz_open(app_dir)
  fresh <- history_pz_goto_query(fresh, paste0("_state_id_=", state_id))
  fresh |> history_pz_expect_log("echo: B")
  pub_wait_unlocked(fresh)
  pub_wait_idle(fresh)
  expect_identical(pub_messages(fresh), c("A", "echo: A", "B", "echo: B"))
  expect_false(paparazzi::pz_evaluate(
    fresh,
    "document.querySelector('#chat').textContent.includes('Welcome')"
  ))
  expect_identical(
    paparazzi::pz_evaluate(fresh, "window.location.search"),
    search
  )
  expect_identical(pub_record_bytes(history_dir), bytes)
  fresh |>
    paparazzi::pz_expect_shiny_value(
      paste(stored$id, stored$title, sep = ":"),
      output = "active",
      compare = identical
    )
})
