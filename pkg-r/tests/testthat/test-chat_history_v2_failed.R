# Faithful not-sent positions: a failed edit leaves a not-sent sibling that
# can be browsed, reloaded and replayed without ever being written or applied.

# Python: test_history_node_first.py
# test_terminal_incomplete_predicate_requires_status_input_checkpoint_not_sent
# holds the same matrix over `node_is_terminal_incomplete`.
test_that("hist_v2_node_not_sent() classifies terminal incomplete positions", {
  node <- function(status, checkpoint, not_sent, has_input) {
    node <- HistV2ExchangeNode(
      parent_id = "n_0001",
      status = status,
      checkpoint = checkpoint
    )
    if (isTRUE(has_input)) {
      node@input <- new_hist_v2_stored_message(
        "user",
        list(list(content = "B", content_type = "markdown"))
      )
    }
    node@not_sent <- not_sent
    node
  }
  # Only the full conjunction classifies a known stopped attempt.
  expect_true(hist_v2_node_not_sent(node("error", "invalid", TRUE, TRUE)))
  # Each single missing fact does not: a bare terminal status, or an
  # invalid checkpoint without the not-sent marker, never classifies.
  expect_false(hist_v2_node_not_sent(node("error", "invalid", NULL, TRUE)))
  expect_false(hist_v2_node_not_sent(node("error", "invalid", FALSE, TRUE)))
  expect_false(hist_v2_node_not_sent(node("error", "invalid", TRUE, FALSE)))
  expect_false(hist_v2_node_not_sent(node("error", "valid", TRUE, TRUE)))
  expect_false(hist_v2_node_not_sent(node("error", "candidate", TRUE, TRUE)))
  # A live pending producer or an invalid success is not terminal.
  expect_false(hist_v2_node_not_sent(node("pending", "invalid", TRUE, TRUE)))
  expect_false(hist_v2_node_not_sent(node("ok", "invalid", TRUE, TRUE)))
  # Stop's explicit cancelled + invalid terminal is, with or without the
  # marker; it still needs input, and a valid cancelled node is a checkpoint.
  expect_true(hist_v2_node_not_sent(node("cancelled", "invalid", TRUE, TRUE)))
  expect_true(hist_v2_node_not_sent(node("cancelled", "invalid", NULL, TRUE)))
  expect_false(hist_v2_node_not_sent(node("cancelled", "invalid", NULL, FALSE)))
  expect_false(hist_v2_node_not_sent(node("cancelled", "valid", NULL, TRUE)))
  # Python also covers a missing checkpoint; a HistV2ExchangeNode always
  # carries a character checkpoint (derived on load), so the
  # NULL-checkpoint case cannot be constructed in R.
})

FailPutStore <- R6::R6Class(
  "FailPutStore",
  inherit = FileConversationStore,
  public = list(
    puts = 0L,
    fail_from = Inf,
    put = function(partition, record) {
      self$puts <- self$puts + 1L
      if (self$puts >= self$fail_from) {
        stop("put failed")
      }
      super$put(partition, record)
    }
  )
)

fa_attachment <- list(
  mime = "text/plain",
  data_url = "data:text/plain;base64,YQ==",
  name = "a.txt",
  size = 1L
)

# The fixture owns the fault toggles. `mode` selects what the restore callback
# does: "narrow" succeeds but leaves get_system_prompt unreadable, "throw"
# poisons the live prompt and raises, "turns" succeeds but leaves the recorded
# turns unreadable, "change" legitimately rewrites the
# restored parent's prompt and last reply, and "none" is healthy (and heals).
fa_fixture <- function() {
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- FailPutStore$new(dir = fx$dir)
  fx$provider <- 0L
  fx$inputs <- list()
  fx$restore_calls <- 0L
  fx$values <- NULL
  fx$mode <- "none"
  fx$client <- deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      fx$inputs[[length(fx$inputs) + 1L]] <- prompt
      paste0("echo: ", prompt[[1]])
    }
  )
  fx$reader <- fx$client$get_system_prompt
  fx$turns_reader <- fx$client$get_turns
  fx
}

fa_set_reader <- function(client, reader) {
  unlockBinding("get_system_prompt", client)
  client$get_system_prompt <- reader
  lockBinding("get_system_prompt", client)
}

fa_set_turns_reader <- function(client, reader) {
  unlockBinding("get_turns", client)
  client$get_turns <- reader
  lockBinding("get_turns", client)
}

fa_add_callback <- function(fx, owner) {
  owner$add_restore_callback(function(values) {
    fx$restore_calls <- fx$restore_calls + 1L
    fx$values <- values
    if (identical(fx$mode, "throw")) {
      fx$client$set_system_prompt("poisoned")
      stop("callback broken")
    }
    fa_set_reader(
      fx$client,
      if (identical(fx$mode, "narrow")) function() 42 else fx$reader
    )
    fa_set_turns_reader(
      fx$client,
      if (identical(fx$mode, "turns")) {
        function(...) stop("turns unreadable")
      } else {
        fx$turns_reader
      }
    )
    if (identical(fx$mode, "change")) {
      fx$client$set_system_prompt("changed")
      kept <- fx$client$get_turns()[[1]]
      reply <- ellmer::Turn("assistant", list(ellmer::ContentText("changed")))
      fx$client$set_turns(list(kept, reply))
    }
  })
}

fa_private <- function(owner) owner$.__enclos_env__$private

fa_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

# X -> B (-> C when `descendant`): rows 0-1 are X, rows 2-3 are B.
fa_build <- function(owner, session, descendant = FALSE) {
  fa_send(owner, session, "X", 1L)
  fa_send(owner, session, "B", 2L)
  if (descendant) {
    fa_send(owner, session, "C", 3L)
  }
}

fa_edit <- function(
  session,
  content = "B prime",
  id = "edit",
  attachments = NULL,
  exchange_id = "n_0002"
) {
  payload <- list(
    index = 2L,
    content = content,
    requestId = id,
    exchange_id = exchange_id
  )
  payload$attachments <- attachments
  session$setInputs(chat_message_edit = payload)
}

fa_navigate <- function(session, direction, id) {
  session$setInputs(
    chat_message_navigate = list(
      index = 2L,
      direction = direction,
      requestId = id
    )
  )
}

fa_actions <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

fa_last <- function(spy, type) {
  tail(fa_actions(spy, type), 1L)[[1]]
}

fa_displayed <- function(spy) {
  vapply(
    fa_actions(spy, "message"),
    function(x) x$message$segments[[1]]$content,
    ""
  )
}

fa_record_file <- function(fx) {
  list.files(fx$dir, "^record\\.json$", recursive = TRUE, full.names = TRUE)
}

fa_bytes <- function(fx) {
  file <- fa_record_file(fx)
  readBin(file, "raw", n = file.info(file)$size)
}

fa_strip_selection <- function(raw) {
  raw$active_leaf <- NULL
  raw$updated_at <- NULL
  raw$nodes <- lapply(raw$nodes, function(node) {
    node["selected_child"] <- NULL
    node
  })
  raw
}

fa_turns <- function(client) {
  lapply(get_turns_recorded(client), hist_v2_canonical_turn_json)
}

test_that("FA1 a narrow fault leaves a not-sent selection and no restriction", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fa_build(owner, session, descendant = TRUE)
      before <- only_record(fx$store, partition)
      fa_add_callback(fx, owner)
      fx$mode <- "narrow"
      baseline <- fx$provider
      spy$messages <- list()
      expect_warning(
        fa_edit(session, attachments = list(fa_attachment)),
        "Could not edit the saved message"
      )
      expect_identical(fx$restore_calls, 1L)
      expect_identical(fx$provider, baseline)

      # Selection-derived read-only, with no restriction behind it.
      expect_null(fa_private(owner)$restriction)
      expect_true(fa_private(owner)$selected_not_sent())
      expect_identical(owner$record@active_leaf, "n_0004")
      expect_error(owner$on_user_input("blocked"), "Cannot continue")
      update <- fa_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_null(update$active_read_only_reason)
      types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
      expect_false("input_received" %in% types)
      expect_identical(sum(types == "history_edit_projection"), 1L)

      # Error fields, no own state, attachments kept.
      after <- only_record(fx$store, partition)
      node <- after$nodes$n_0004
      expect_identical(node$status, "error")
      expect_identical(node$error$message, "Message not sent.")
      expect_identical(node$checkpoint, "invalid")
      expect_true(node$not_sent)
      expect_length(node$state, 0L)
      expect_identical(node$input$attachments, list(fa_attachment))
      expect_identical(after$active_leaf, "n_0004")
      expect_identical(after$nodes$n_0001$children, list("n_0002", "n_0004"))
      expect_identical(after$nodes$n_0001$selected_child, "n_0004")
      # B and its descendants are untouched in the parsed file.
      expect_identical(after$nodes$n_0002, before$nodes$n_0002)
      expect_identical(after$nodes$n_0003, before$nodes$n_0003)
      expect_length(owner$record@nodes$n_0004@state, 0L)

      expect_equal(
        fa_last(spy, "update_siblings")$data[["2"]],
        list(index = 1L, total = 2L)
      )
      metadata <- fa_last(spy, "update_exchange_metadata")$data[["2"]]
      expect_identical(metadata$status, "error")
      expect_true(metadata$preparation_failed)
      expect_identical(metadata$error_message, "Message not sent.")
      # FB: Retry is available when the parent path still restores.
      expect_true(metadata$retryable)
    }
  )
})

test_that("FA1 a failure before the first put also leaves no restriction", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$store$fail_from <- fx$store$puts + 1L
    expect_warning(fa_edit(session), "Could not edit the saved message")
    expect_identical(fx$restore_calls, 0L)
    expect_null(fa_private(owner)$restriction)
    expect_true(fa_private(owner)$selected_not_sent())
  })
})

test_that("FA2 browsing a not-sent sibling is display-only and never locks the healthy branch", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fa_build(owner, session)
      fa_add_callback(fx, owner)
      fx$mode <- "narrow"
      expect_warning(fa_edit(session), "Could not edit the saved message")
      failed <- only_record(fx$store, partition)
      b_values <- hist_v2_resolve_values(
        hist_v2_record_from_list(failed),
        "n_0002"
      )
      baseline <- fx$provider
      calls <- fx$restore_calls

      # Prev: B's model, display and values come back; no restriction.
      fx$mode <- "none"
      fa_set_reader(fx$client, fx$reader)
      spy$messages <- list()
      expect_true(owner$navigate(2L, "prev", "prev"))
      expect_identical(fx$restore_calls, calls + 1L)
      expect_identical(fx$values, b_values)
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_null(fa_private(owner)$restriction)
      expect_false(fa_private(owner)$selected_not_sent())
      expect_identical(fa_displayed(spy), c("X", "echo: X", "B", "echo: B"))
      expect_identical(
        fa_turns(fx$client),
        lapply(
          hist_v2_resolve_turns(owner$record, "n_0002"),
          hist_v2_canonical_turn_json
        )
      )
      expect_identical(fx$client$get_system_prompt(), "old")
      expect_false(fa_last(spy, "history_update")$active_read_only)

      # Next: B' is shown without applying anything. B, which is valid and
      # unrestricted, is still captured on the way out.
      fx$client$set_system_prompt("B edit")
      live <- fa_turns(fx$client)
      calls <- fx$restore_calls
      spy$messages <- list()
      expect_true(owner$navigate(2L, "next", "next"))
      expect_identical(fx$restore_calls, calls)
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_identical(fa_turns(fx$client), live)
      expect_identical(fx$client$get_system_prompt(), "B edit")
      expect_identical(fa_displayed(spy), c("X", "echo: X", "B prime"))
      expect_true(fa_last(spy, "history_update")$active_read_only)
      expect_null(fa_private(owner)$restriction)
      after <- only_record(fx$store, partition)
      expect_identical(
        hist_v2_resolve_system_prompt(
          hist_v2_record_from_list(after),
          "n_0002"
        ),
        "B edit"
      )
      expect_length(after$nodes$n_0003$state, 0L)
      expect_identical(after$active_leaf, "n_0003")

      # B' is still never captured, and B stays continuable.
      expect_true(owner$navigate(2L, "prev", "prev-again"))
      expect_length(only_record(fx$store, partition)$nodes$n_0003$state, 0L)
      expect_identical(fx$provider, baseline)
      fa_send(owner, session, "D", 3L)
      expect_identical(fx$provider, baseline + 1L)
      expect_identical(owner$record@nodes$n_0002@children, "n_0004")
      expect_identical(
        only_record(fx$store, partition)$nodes$n_0004$checkpoint,
        "valid"
      )
    }
  )
})

test_that("FA3 a parent-callback failure is a resolvable restriction", {
  fx <- fa_fixture()
  notifications <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notifications[[length(notifications) + 1L]] <<- ui
    },
    .package = "shiny"
  )
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fa_build(owner, session)
      fa_add_callback(fx, owner)
      fx$mode <- "throw"
      baseline <- fx$provider
      spy$messages <- list()
      expect_warning(fa_edit(session), "Could not edit the saved message")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      update <- fa_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "app_restore_failed")
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_identical(fx$provider, baseline)
      failed <- only_record(fx$store, partition)

      # Browse to B while the callback is still broken.
      notifications <<- character()
      spy$messages <- list()
      expect_warning(
        fa_navigate(session, "prev", "broken"),
        "Could not switch to the saved version"
      )
      expect_identical(notifications, "Could not switch to the saved version")
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      expect_identical(fa_displayed(spy), c("X", "echo: X", "B", "echo: B"))
      expect_identical(
        fa_last(spy, "history_update")$active_read_only_reason,
        "app_restore_failed"
      )
      expect_identical(fx$client$get_system_prompt(), "poisoned")

      # While restricted, the poisoned live model is never captured.
      expect_true(owner$navigate(2L, "next", "display-only"))
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      expect_identical(fx$client$get_system_prompt(), "poisoned")
      expect_identical(
        fa_strip_selection(only_record(fx$store, partition)),
        fa_strip_selection(failed)
      )

      # Fix the callback and browse back: the model is applied and the
      # restriction clears.
      fx$mode <- "none"
      calls <- fx$restore_calls
      spy$messages <- list()
      expect_true(owner$navigate(2L, "prev", "fixed"))
      expect_identical(fx$restore_calls, calls + 1L)
      expect_null(fa_private(owner)$restriction)
      expect_identical(fx$client$get_system_prompt(), "old")
      expect_identical(
        fa_turns(fx$client),
        lapply(
          hist_v2_resolve_turns(owner$record, "n_0002"),
          hist_v2_canonical_turn_json
        )
      )
      update <- fa_last(spy, "history_update")
      expect_false(update$active_read_only)
      expect_null(update$active_read_only_reason)
      expect_identical(
        fa_strip_selection(only_record(fx$store, partition)),
        fa_strip_selection(failed)
      )
    }
  )
})

test_that("FA3 a broken callback keeps the restriction when a valid target fails again", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "throw"
    expect_warning(fa_edit(session), "Could not edit the saved message")
    expect_error(owner$navigate(2L, "prev", "one"), "callback broken")
    expect_true(owner$navigate(2L, "next", "two"))
    expect_error(owner$navigate(2L, "prev", "three"), "callback broken")
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
  })
})

test_that("leaving a display-only not-sent visit applies the whole target prompt", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    expect_warning(
      fa_edit(session, id = "failed"),
      "Could not edit the saved message"
    )
    fx$mode <- "none"
    fa_set_reader(fx$client, fx$reader)
    # Siblings of B are now [B, B' (not sent), B3]; B3 has its own prompt.
    expect_true(owner$navigate(2L, "prev", "back"))
    fa_edit(session, content = "B3", id = "healthy")
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_identical(owner$record@active_leaf, "n_0004")
    fx$client$set_system_prompt("P3")

    # B3 -> B' only redisplays, so the live model still carries P3.
    expect_true(owner$navigate(2L, "prev", "to-failed"))
    expect_true(fa_private(owner)$selected_not_sent())
    expect_identical(fx$client$get_system_prompt(), "P3")
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0004"),
      "P3"
    )
    # B' resolves to the same prompt as B, so a delta would keep P3.
    expect_true(owner$navigate(2L, "prev", "to-b"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(fx$client$get_system_prompt(), "old")
    expect_true(owner$navigate(2L, "next", "away"))
    saved <- hist_v2_record_from_list(only_record(fx$store, partition))
    expect_identical(hist_v2_resolve_system_prompt(saved, "n_0002"), "old")
    expect_identical(hist_v2_resolve_system_prompt(saved, "n_0004"), "P3")
  })
})

test_that("a failed put during a display-only visit changes nothing", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    expect_warning(fa_edit(session), "Could not edit the saved message")
    fx$mode <- "none"
    fa_set_reader(fx$client, fx$reader)
    expect_true(owner$navigate(2L, "prev", "back"))
    before <- only_record(fx$store, partition)
    fx$store$fail_from <- fx$store$puts + 1L
    spy$messages <- list()
    expect_error(owner$navigate(2L, "next", "next"), "put failed")
    # Nothing was applied, so there is no restriction and the display, the
    # record and the file all stay on B.
    expect_null(fa_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_false(
      "clear" %in%
        vapply(
          wire_actions(spy),
          function(x) x$type %||% "",
          ""
        )
    )
    expect_identical(only_record(fx$store, partition), before)
    expect_false(fa_last(spy, "history_update")$active_read_only)
  })
})

test_that("FA4 a not-sent selection reloads read-only and writes nothing", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    expect_warning(
      fa_edit(session, attachments = list(fa_attachment)),
      "Could not edit the saved message"
    )
  })
  partition <- conversation_partition("chat", "u1")
  record <- only_record(fx$store, partition)
  expect_identical(record$active_leaf, "n_0003")
  bytes <- fa_bytes(fx)
  provider <- fx$provider
  fresh <- deterministic_chat(
    "old",
    reply_for = function(prompt, seq) stop("provider must not run")
  )
  restored <- 0L
  boot <- shiny::MockShinySession$new()
  boot$restoreContext <- list(
    active = TRUE,
    values = list(
      chat_history_exchange_pointer = list(
        conversation_id = record$id,
        node_id = record$active_leaf
      )
    )
  )
  with_hist_v2_chat(fresh, fx$store, session = boot, {
    owner <- resolve_history_owner(session, "chat")
    metadata <- fa_actions(spy, "update_exchange_metadata")
    expect_true(metadata[[1L]]$data[["2"]]$retryable)
    chat$history$on_restore(function(values) restored <<- restored + 1L)
    session$flushReact()
    wait_for(session, function() {
      is.null(fa_private(owner)$phases$restoring_values)
    })
    expect_identical(restored, 0L)
    expect_identical(fa_displayed(spy), c("X", "echo: X", "B prime"))
    attempted <- Filter(
      function(x) identical(x$message$segments[[1]]$content, "B prime"),
      fa_actions(spy, "message")
    )
    expect_length(attempted, 1L)
    expect_identical(
      attempted[[1]]$message$attachments,
      list(fa_attachment)
    )
    expect_identical(fresh$get_system_prompt(), "old")
    expect_length(fresh$get_turns(), 2L)
    expect_null(fa_private(owner)$restriction)
    expect_true(fa_private(owner)$selected_not_sent())
    update <- fa_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_null(update$active_read_only_reason)
    metadata <- fa_last(spy, "update_exchange_metadata")$data[["2"]]
    expect_true(metadata$preparation_failed)
    expect_identical(metadata$error_message, "Message not sent.")
    expect_equal(
      fa_last(spy, "update_siblings")$data[["2"]],
      list(index = 1L, total = 2L)
    )

    expect_error(owner$on_user_input("blocked"), "Cannot continue")
    owner$save()
    owner$save_on_disconnect()
    fa_private(owner)$settle_response("n_0003", record$id)
    expect_identical(fa_bytes(fx), bytes)

    # Browsing away and back works after the reload.
    expect_true(owner$navigate(2L, "prev", "prev"))
    expect_identical(restored, 1L)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_true(owner$navigate(2L, "next", "next"))
    expect_identical(restored, 1L)
    expect_identical(owner$record@active_leaf, "n_0003")
  })
  expect_identical(fx$provider, provider)
})

test_that("FA4 a pending or candidate selection restores as an interrupted viewer", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    raw <- only_record(fx$store, partition)
    bytes <- fa_bytes(fx)
    puts <- fx$store$puts
    # A finished `ok` + `invalid` leaf restores selected (shinychat#5c5j);
    # an `error` + `invalid` leaf without `not_sent` still isolates.
    for (shape in list(c("ok", "candidate"), c("error", "invalid"))) {
      raw$nodes$n_0002$status <- shape[[1]]
      raw$nodes$n_0002$checkpoint <- shape[[2]]
      spy$messages <- list()
      owner$restore(raw$id, hist_v2_record_from_list(raw))
      wait_for(session, function() {
        is.null(fa_private(owner)$phases$restoring_values)
      })
      # The unresolved leaf is replaced by its nearest checkpoint ancestor,
      # shown read-only; nothing is written back.
      expect_identical(owner$record@active_leaf, "n_0001")
      expect_true(fa_private(owner)$isolated)
      expect_identical(fa_displayed(spy), c("X", "echo: X"))
      update <- fa_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "interrupted")
      expect_false(update$active_can_resubmit)
    }
    expect_identical(fx$store$puts, puts)
    expect_identical(fa_bytes(fx), bytes)
  })
})

test_that("FA5 a failed terminal put notifies once with the fixed text", {
  fx <- fa_fixture()
  notifications <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notifications[[length(notifications) + 1L]] <<- ui
    },
    .package = "shiny"
  )
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    # The admission put is durable; the terminal put of the failure is not.
    fx$store$fail_from <- fx$store$puts + 2L
    warnings <- character()
    spy$messages <- list()
    withCallingHandlers(
      fa_edit(session),
      warning = function(w) {
        warnings <<- c(warnings, conditionMessage(w))
        invokeRestart("muffleWarning")
      }
    )
    text <- paste(
      "This message was not sent and could not be saved.",
      "It may not survive reload."
    )
    expect_identical(notifications, text)
    expect_length(warnings, 1L)
    expect_match(warnings, text, fixed = TRUE)
    expect_identical(fx$store$puts, fx$store$fail_from)
    # The in-memory not-sent selection stays visible and selected.
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_true(fa_private(owner)$selected_not_sent())
    expect_true(fa_last(spy, "history_update")$active_read_only)
    expect_true(
      fa_last(spy, "update_exchange_metadata")$data[["2"]]$preparation_failed
    )
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_identical(sum(types == "history_transition_complete"), 1L)
  })
})

test_that("FA5 a failed terminal put and list still settle and unlock the client", {
  # A store that is degraded for writes and reads: `fail_staged()`'s
  # navigation update reads `list()`, and its failure must neither keep the
  # `preparation_failed` metadata and `remove_loading` from the wire nor
  # replace the primary `shinychat_failed_edit_not_saved` error.
  ListFailStore <- R6::R6Class(
    "ListFailStore",
    inherit = FailPutStore,
    public = list(
      fail_list = FALSE,
      list = function(partition) {
        if (self$fail_list) {
          stop("list failed")
        }
        super$list(partition)
      }
    )
  )
  fx <- fa_fixture()
  fx$store <- ListFailStore$new(dir = fx$dir)
  local_mocked_bindings(
    showNotification = function(ui, ...) invisible(),
    .package = "shiny"
  )
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    fx$store$fail_from <- fx$store$puts + 2L
    fx$store$fail_list <- TRUE
    warnings <- character()
    spy$messages <- list()
    withCallingHandlers(
      fa_edit(session),
      warning = function(w) {
        warnings <<- c(warnings, conditionMessage(w))
        invokeRestart("muffleWarning")
      }
    )
    # The primary error is the (silently handled) failed-edit-not-saved
    # error: a list failure never surfaces as the edit's error.
    expect_false(any(grepl("Could not edit the saved message", warnings)))
    expect_true(any(grepl("could not be saved", warnings)))
    expect_true(any(grepl("Could not announce the failed message", warnings)))
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_true("remove_loading" %in% types)
    expect_true(
      fa_last(spy, "update_exchange_metadata")$data[["2"]]$preparation_failed
    )
    expect_identical(sum(types == "history_transition_complete"), 1L)
    expect_true(fa_private(owner)$selected_not_sent())
  })
})

test_that("FA5 a durable terminal put does not notify about storage", {
  fx <- fa_fixture()
  notifications <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notifications[[length(notifications) + 1L]] <<- ui
    },
    .package = "shiny"
  )
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    fa_add_callback(fx, owner)
    fx$mode <- "narrow"
    expect_warning(fa_edit(session), "Could not edit the saved message")
    expect_false(any(grepl("could not be saved", notifications)))
  })
})

# --- Retry and Edit from a not-sent position ------------------------------

fb_resubmit <- function(session, id, kind = "retry", index = 2L) {
  session$setInputs(
    chat_message_resubmit = list(
      index = index,
      kind = kind,
      requestId = id
    )
  )
}

fb_types <- function(spy) {
  vapply(wire_actions(spy), function(x) x$type %||% "", "")
}

# Fail the edit of B (X -> B -> C when `descendant`) with `mode`, leaving a
# not-sent B' ("n_0004" with a descendant, "n_0003" without).
fb_failed <- function(fx, owner, session, mode, descendant = TRUE, ...) {
  fa_build(owner, session, descendant = descendant)
  fa_add_callback(fx, owner)
  fx$mode <- mode
  expect_warning(
    fa_edit(session, attachments = list(fa_attachment), ...),
    "Could not edit the saved message"
  )
}

fb_notifications <- function(env = parent.frame()) {
  seen <- new.env(parent = emptyenv())
  seen$text <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) {
      seen$text[[length(seen$text) + 1L]] <- ui
    },
    .package = "shiny",
    .env = env
  )
  seen
}

# Everything a refused request must leave alone.
fb_snapshot <- function(fx, owner) {
  list(
    file = fa_bytes(fx),
    record = owner$record,
    turns = fa_turns(fx$client),
    prompt = fx$client$get_system_prompt(),
    restriction = fa_private(owner)$restriction,
    provider = fx$provider
  )
}

test_that("FB1 Retry restores the parent and admits a new sibling exactly once", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fb_failed(fx, owner, session, "throw")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      expect_identical(owner$record@active_leaf, "n_0004")
      expect_identical(fx$client$get_system_prompt(), "poisoned")
      failed <- only_record(fx$store, partition)
      baseline <- fx$provider
      calls <- fx$restore_calls

      # The not-sent row offers Retry even though the model is poisoned.
      metadata <- fa_last(spy, "update_exchange_metadata")$data[["2"]]
      expect_true(metadata$retryable)
      expect_true(metadata$preparation_failed)
      expect_true(fa_last(spy, "history_update")$active_can_resubmit)

      fx$mode <- "none"
      spy$messages <- list()
      fb_resubmit(session, "retry-1")
      wait_for(session, function() identical(owner$record@response_count, 4L))

      expect_identical(fx$restore_calls, calls + 1L)
      expect_identical(fx$provider, baseline + 1L)
      # The original input and its attachment reached the provider.
      sent <- fx$inputs[[length(fx$inputs)]]
      expect_identical(sent[[1]], "B prime")
      expect_length(sent, 2L)
      expect_true(inherits(sent[[2]], "ellmer::Content"))
      expect_null(fa_private(owner)$restriction)
      expect_identical(owner$record@active_leaf, "n_0005")
      expect_identical(
        owner$record@nodes$n_0001@children,
        c("n_0002", "n_0004", "n_0005")
      )
      expect_identical(owner$record@nodes$n_0001@selected_child, "n_0005")

      types <- fb_types(spy)
      expect_identical(sum(types == "history_edit_projection"), 1L)
      projection <- fa_last(spy, "history_edit_projection")
      expect_identical(projection$requestId, "retry-1")
      expect_identical(projection$index, 2L)
      expect_identical(projection$content, "B prime")
      expect_identical(projection$attachments, list(fa_attachment))
      expect_identical(projection$exchange_id, "n_0005")
      expect_identical(sum(types == "history_transition_complete"), 1L)
      expect_false("history_transition_rejected" %in% types)

      # The parent was restored without capturing the poisoned model or the
      # not-sent leaf; the failed node and the originals are untouched.
      after <- only_record(fx$store, partition)
      expect_identical(after$nodes$n_0004, failed$nodes$n_0004)
      expect_identical(after$nodes$n_0002, failed$nodes$n_0002)
      expect_identical(after$nodes$n_0003, failed$nodes$n_0003)
      expect_identical(after$nodes$n_0001$state, failed$nodes$n_0001$state)
      expect_false(grepl("poisoned", rawToChar(fa_bytes(fx)), fixed = TRUE))
      expect_identical(
        after$nodes$n_0005$input$attachments,
        list(fa_attachment)
      )
      expect_identical(after$nodes$n_0005$status, "ok")
      expect_identical(after$nodes$n_0005$checkpoint, "valid")
      expect_identical(fx$client$get_system_prompt(), "old")

      update <- fa_last(spy, "history_update")
      expect_false(update$active_read_only)
      expect_false(update$active_can_resubmit)
      expect_null(update$active_read_only_reason)

      # A repeated request ID is not admitted twice.
      session$setInputs(
        chat_message_resubmit = list(
          index = 2L,
          kind = "retry",
          requestId = "retry-1",
          nonce = 2L
        )
      )
      session$flushReact()
      expect_identical(fx$provider, baseline + 1L)
      expect_identical(
        owner$record@nodes$n_0001@children,
        c("n_0002", "n_0004", "n_0005")
      )
    }
  )
})

test_that("FB1 Retry also recovers from a narrow model fault", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
    expect_null(fa_private(owner)$restriction)
    failed <- only_record(fx$store, partition)
    baseline <- fx$provider
    # The unreadable prompt also blocks set_system_prompt, so the app is fixed
    # (reader healed) before the retry.
    fx$mode <- "none"
    fa_set_reader(fx$client, fx$reader)
    spy$messages <- list()
    fb_resubmit(session, "narrow-retry")
    wait_for(session, function() identical(owner$record@response_count, 4L))
    expect_identical(fx$provider, baseline + 1L)
    expect_identical(owner$record@active_leaf, "n_0005")
    expect_identical(fx$client$get_system_prompt(), "old")
    after <- only_record(fx$store, partition)
    expect_identical(after$nodes$n_0004, failed$nodes$n_0004)
    expect_identical(after$nodes$n_0005$checkpoint, "valid")
    expect_false(fa_last(spy, "history_update")$active_can_resubmit)
  })
})

test_that("FB2 a repeat failure creates a failed sibling and leaves B' alone", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fb_failed(fx, owner, session, "throw")
      failed <- only_record(fx$store, partition)
      baseline <- fx$provider
      calls <- fx$restore_calls

      # The callback is still broken: B'' fails and B' is unchanged.
      spy$messages <- list()
      expect_warning(
        fb_resubmit(session, "again"),
        "Could not retry the saved message"
      )
      expect_identical(fx$restore_calls, calls + 1L)
      expect_identical(fx$provider, baseline)
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      expect_identical(owner$record@active_leaf, "n_0005")
      expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0005))
      expect_identical(
        owner$record@nodes$n_0001@children,
        c("n_0002", "n_0004", "n_0005")
      )
      second <- only_record(fx$store, partition)
      expect_identical(second$nodes$n_0004, failed$nodes$n_0004)
      expect_identical(
        second$nodes$n_0005$input$attachments,
        list(fa_attachment)
      )
      expect_length(second$nodes$n_0005$state, 0L)
      types <- fb_types(spy)
      expect_identical(sum(types == "history_edit_projection"), 1L)
      expect_false("input_received" %in% types)
      update <- fa_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "app_restore_failed")
      expect_true(update$active_can_resubmit)
      expect_true(
        fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
      )
      expect_equal(
        fa_last(spy, "update_siblings")$data[["2"]],
        list(index = 2L, total = 3L)
      )

      # Fix the callback; an Edit from the failed B'' succeeds as B'''.
      fx$mode <- "none"
      spy$messages <- list()
      fa_edit(
        session,
        content = "B three",
        id = "edit-3",
        exchange_id = "n_0005"
      )
      wait_for(session, function() identical(owner$record@response_count, 4L))
      expect_identical(fx$provider, baseline + 1L)
      expect_identical(fx$inputs[[length(fx$inputs)]][[1]], "B three")
      expect_null(fa_private(owner)$restriction)
      expect_identical(owner$record@active_leaf, "n_0006")
      expect_identical(
        owner$record@nodes$n_0001@children,
        c("n_0002", "n_0004", "n_0005", "n_0006")
      )
      expect_false(fa_last(spy, "history_update")$active_read_only)
      third <- only_record(fx$store, partition)
      expect_identical(third$nodes$n_0004, failed$nodes$n_0004)
      expect_identical(third$nodes$n_0005, second$nodes$n_0005)
      expect_identical(third$nodes$n_0006$checkpoint, "valid")
    }
  )
})

test_that("FB2 a repeat narrow failure keeps the restriction clear and Retry still works", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
    baseline <- fx$provider
    expect_warning(
      fb_resubmit(session, "again"),
      "Could not retry the saved message"
    )
    expect_null(fa_private(owner)$restriction)
    expect_identical(fx$provider, baseline)
    expect_identical(owner$record@active_leaf, "n_0005")
    expect_true(fa_private(owner)$can_resubmit())
    fx$mode <- "none"
    fa_set_reader(fx$client, fx$reader)
    fb_resubmit(session, "third")
    wait_for(session, function() identical(owner$record@response_count, 4L))
    expect_identical(fx$provider, baseline + 1L)
    expect_identical(owner$record@active_leaf, "n_0006")
  })
})

test_that("FB2 a first failure of the clearing step keeps the restriction", {
  # The restriction clears only after the restore and the live-model check
  # succeed: a callback that succeeds but leaves the prompt unreadable must
  # not clear it.
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "throw")
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    fx$mode <- "narrow"
    expect_warning(
      fb_resubmit(session, "narrow-again"),
      "Could not retry the saved message"
    )
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    expect_true(fa_private(owner)$selected_not_sent())
    expect_true(fa_private(owner)$can_resubmit())
  })
})

test_that("FB3 refusals are pre-staging and change nothing", {
  fx <- fa_fixture()
  seen <- fb_notifications()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fb_failed(fx, owner, session, "narrow")
      fx$mode <- "none"
      fa_set_reader(fx$client, fx$reader)

      refused <- function(request, reason, setup = NULL) {
        before <- fb_snapshot(fx, owner)
        seen$text <- character()
        spy$messages <- list()
        suppressWarnings(request())
        types <- fb_types(spy)
        expect_length(seen$text, 1L)
        expect_identical(sum(types == "history_transition_rejected"), 1L)
        expect_identical(sum(types == "history_transition_complete"), 1L)
        expect_false("history_edit_projection" %in% types)
        expect_identical(
          fa_last(spy, "history_transition_rejected")$reason,
          reason
        )
        after <- fb_snapshot(fx, owner)
        expect_identical(after, before)
      }
      target <- "This message can no longer be resubmitted."

      # regenerate and unknown kinds
      refused(function() fb_resubmit(session, "regen", "regenerate"), target)
      refused(function() fb_resubmit(session, "edit-kind", "edit"), target)
      # index that is not the selected leaf's row
      refused(function() fb_resubmit(session, "bad-index", index = 0L), target)
      refused(function() fb_resubmit(session, "no-row", index = 9L), target)

      # a busy producer
      private <- fa_private(owner)
      private$response_busy <- function() TRUE
      expect_false(private$can_resubmit())
      private$send_navigation_update()
      expect_false(fa_last(spy, "history_update")$active_can_resubmit)
      refused(
        function() fb_resubmit(session, "busy"),
        "This message cannot be resubmitted right now. Please try again."
      )
      private$response_busy <- function() FALSE

      # a parent made invalid
      record <- owner$record
      record@nodes$n_0001@checkpoint <- "invalid"
      owner$record <- record
      expect_false(private$can_resubmit())
      private$send_metadata()
      private$send_navigation_update()
      expect_false(
        fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
      )
      expect_false(fa_last(spy, "history_update")$active_can_resubmit)
      refused(
        function() fb_resubmit(session, "bad-parent"),
        paste(
          "This message cannot be resubmitted because its previous",
          "state checkpoint is unavailable."
        )
      )
      record@nodes$n_0001@checkpoint <- "valid"
      owner$record <- record
      expect_true(private$can_resubmit())
    }
  )
})

test_that("FB3 Retry of a healthy row is refused and an ordinary error row is retryable only unrestricted", {
  fx <- fa_fixture()
  seen <- fb_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
    fx$mode <- "none"
    fa_set_reader(fx$client, fx$reader)
    expect_true(owner$navigate(2L, "prev", "back"))
    spy$messages <- list()
    update <- NULL
    private <- fa_private(owner)
    private$send_navigation_update()
    expect_false(fa_last(spy, "history_update")$active_can_resubmit)
    expect_false(private$can_resubmit())

    # Healthy B.
    before <- fb_snapshot(fx, owner)
    seen$text <- character()
    spy$messages <- list()
    suppressWarnings(fb_resubmit(session, "healthy"))
    expect_identical(
      fa_last(spy, "history_transition_rejected")$reason,
      "This message can no longer be resubmitted."
    )
    expect_length(seen$text, 1L)
    expect_identical(fb_snapshot(fx, owner), before)

    # An ordinary error row (provider failure) is not a not-sent position.
    # It is retryable, but only while nothing restricts the
    # conversation (the error rows themselves are covered in
    # test-chat_history_v2_errors.R).
    record <- hist_v2_finish_exchange(
      owner$record,
      "n_0002",
      "error",
      "provider boom"
    )
    owner$record <- record
    expect_false(hist_v2_node_not_sent(owner$record@nodes$n_0002))
    private$send_metadata()
    expect_true(fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable)
    private$mark_restriction("app_restore_failed")
    spy$messages <- list()
    private$send_metadata()
    expect_false(fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable)
    before <- fb_snapshot(fx, owner)
    seen$text <- character()
    spy$messages <- list()
    suppressWarnings(fb_resubmit(session, "ordinary"))
    expect_identical(
      fa_last(spy, "history_transition_rejected")$reason,
      "This conversation is read-only, so this message cannot be resubmitted."
    )
    expect_length(seen$text, 1L)
    expect_identical(fb_snapshot(fx, owner), before)
  })
})

test_that("FB3 a duplicate request ID causes no second mutation or notification", {
  fx <- fa_fixture()
  seen <- fb_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
    seen$text <- character()
    # A refused request is remembered, so replaying its ID is silent.
    suppressWarnings(fb_resubmit(session, "dup", "regenerate"))
    expect_length(seen$text, 1L)
    before <- fb_snapshot(fx, owner)
    spy$messages <- list()
    session$setInputs(
      chat_message_resubmit = list(
        index = 2L,
        kind = "retry",
        requestId = "dup",
        nonce = 2L
      )
    )
    session$flushReact()
    expect_length(seen$text, 1L)
    expect_identical(fb_snapshot(fx, owner), before)
    expect_identical(
      sum(fb_types(spy) == "history_edit_projection"),
      0L
    )
    # A payload with no request ID is ignored outright.
    session$setInputs(chat_message_resubmit = list(index = 2L, kind = "retry"))
    session$flushReact()
    expect_length(seen$text, 1L)
    expect_identical(fb_snapshot(fx, owner), before)
  })
})

test_that("FB3 the owner rejects with the wire reason classes", {
  # Direct owner call: the reject classes are the wire contract.
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
    reason <- function(code) {
      tryCatch(code, shinychat_history_rejected = function(e) e$message)
    }
    expect_identical(reason(owner$resubmit(2L, "regenerate", "r1")), "target")
    expect_identical(reason(owner$resubmit(2L, "edit", "r2")), "target")
    expect_identical(reason(owner$resubmit("two", "retry", "r3")), "target")
    expect_identical(reason(owner$resubmit(7L, "retry", "r4")), "target")
    private <- fa_private(owner)
    private$phases$responding <- "n_0001"
    expect_identical(reason(owner$resubmit(2L, "retry", "r5")), "unavailable")
    private$phases$responding <- NULL
    private$restriction <- "model_unavailable"
    # `model_unavailable` resolves only for the selected not-sent leaf (A5
    # covers its recovery); an ordinary row stays read-only.
    expect_identical(reason(owner$resubmit(0L, "retry", "r6")), "read_only")
    expect_identical(reason(owner$edit(0L, "x", "r7")), "read_only")
    expect_true(private$can_resubmit())
    private$restriction <- NULL
    expect_true(private$can_resubmit())
  })
})

test_that("FB4 follow-up input and explicit save at a not-sent leaf change nothing", {
  fx <- fa_fixture()
  seen <- fb_notifications()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fb_failed(fx, owner, session, "narrow")
      before <- fb_snapshot(fx, owner)
      expect_error(owner$on_user_input("follow up"), "Cannot continue")
      seen$text <- character()
      spy$messages <- list()
      session$setInputs(
        chat_user_input = list(text = "follow up", client_message_id = "m1")
      )
      session$flushReact()
      expect_identical(fb_snapshot(fx, owner), before)

      owner$save()
      owner$save_on_disconnect()
      expect_identical(fb_snapshot(fx, owner), before)
      expect_identical(owner$record@nodes$n_0004@checkpoint, "invalid")
      expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0004))
    }
  )
})

test_that("FB1 Edit of an earlier row from a not-sent selection skips outgoing capture", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "throw", descendant = FALSE)
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    failed <- only_record(fx$store, partition)
    fx$mode <- "none"
    baseline <- fx$provider
    session$setInputs(
      chat_message_edit = list(
        index = 0L,
        content = "X prime",
        requestId = "edit-x"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_identical(fx$provider, baseline + 1L)
    expect_null(fa_private(owner)$restriction)
    after <- only_record(fx$store, partition)
    expect_identical(after$nodes$n_0003, failed$nodes$n_0003)
    expect_identical(after$nodes$n_0002, failed$nodes$n_0002)
    expect_false(grepl("poisoned", rawToChar(fa_bytes(fx)), fixed = TRUE))
  })
})

test_that("FB1 a not-sent selection restored at boot offers Retry once the starter exists", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow")
  })
  partition <- conversation_partition("chat", "u1")
  record <- only_record(fx$store, partition)
  bytes <- fa_bytes(fx)
  provider <- fx$provider
  fresh <- deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      paste0("echo: ", prompt[[1]])
    }
  )
  with_hist_v2_chat(
    fresh,
    fx$store,
    restore_id = record$id,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_true(fa_private(owner)$selected_not_sent())
      expect_true(fa_last(spy, "history_update")$active_can_resubmit)
      expect_true(
        fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
      )
      expect_identical(fa_bytes(fx), bytes)
      expect_identical(fx$provider, provider)

      fb_resubmit(session, "after-reload")
      wait_for(session, function() identical(owner$record@response_count, 4L))
      expect_identical(fx$provider, provider + 1L)
      expect_identical(owner$record@active_leaf, "n_0005")
      expect_identical(
        owner$record@nodes$n_0001@children,
        c("n_0002", "n_0004", "n_0005")
      )
    }
  )
})

test_that("FB1 Retry records restore drift only on the new sibling", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "narrow", descendant = FALSE)
    failed <- only_record(fx$store, partition)
    healthy <- list(
      turns = lapply(
        hist_v2_resolve_turns(owner$record, "n_0002"),
        hist_v2_canonical_turn_json
      ),
      prompt = hist_v2_resolve_system_prompt(owner$record, "n_0002")
    )
    expect_identical(healthy$prompt, "old")

    # The app overrides the restored model before Retry admits input.
    fx$mode <- "change"
    fa_set_reader(fx$client, fx$reader)
    fb_resubmit(session, "retry-change")
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_identical(owner$record@active_leaf, "n_0004")

    # The failed node is byte-identical in the file.
    after <- only_record(fx$store, partition)
    expect_identical(after$nodes$n_0003, failed$nodes$n_0003)
    expect_length(after$nodes$n_0003$state, 0L)
    expect_identical(after$nodes$n_0001$state, failed$nodes$n_0001$state)
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0004"),
      "changed"
    )
    # The original healthy sibling still resolves to its own context.
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0002"),
      "old"
    )
    expect_identical(
      lapply(
        hist_v2_resolve_turns(owner$record, "n_0002"),
        hist_v2_canonical_turn_json
      ),
      healthy$turns
    )

    # Reselecting the failed node still inherits the parent's saved context.
    expect_true(owner$navigate(2L, "prev", "to-failed"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0003"),
      "old"
    )
    parent_turns <- lapply(
      hist_v2_resolve_turns(owner$record, "n_0001"),
      hist_v2_canonical_turn_json
    )
    expect_identical(
      lapply(
        hist_v2_resolve_turns(owner$record, "n_0003"),
        hist_v2_canonical_turn_json
      ),
      parent_turns
    )
    # Reloading at the failed node keeps the same parent context.
    owner$restore(owner$record@id)
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(fx$client$get_system_prompt(), "old")
    expect_identical(fa_turns(fx$client), parent_turns)
    expect_identical(
      only_record(fx$store, partition)$nodes$n_0003$state,
      failed$nodes$n_0003$state
    )
  })
})

test_that("an explicit save during a failing navigation callback persists nothing", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fa_build(owner, session)
    # A healthy edit leaves two valid siblings; B' is selected, unrestricted.
    fa_edit(session)
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_null(fa_private(owner)$restriction)
    before <- only_record(fx$store, partition)

    saved <- NULL
    chat$history$on_restore(function(values) {
      fx$client$set_system_prompt("poisoned")
      saved <<- chat$history$save()
      stop("callback broken")
    })
    expect_error(owner$navigate(2L, "prev", "to-b"), "callback broken")
    expect_false(saved)
    expect_identical(fx$client$get_system_prompt(), "poisoned")
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    # Only the selection moved: no write carried the poisoned model.
    after <- only_record(fx$store, partition)
    expect_identical(after$active_leaf, "n_0002")
    expect_identical(fa_strip_selection(after), fa_strip_selection(before))
    expect_false(grepl("poisoned", rawToChar(fa_bytes(fx)), fixed = TRUE))
    # Once the navigation settled, the facade is still gated by the restriction.
    expect_false(chat$history$save())
  })
})

test_that("FB2 a turns-only failure keeps the restriction when Retry recovers", {
  # The first read of the live turns used to happen only at admission, after
  # the restriction had already been cleared.
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "throw", descendant = FALSE)
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    failed <- only_record(fx$store, partition)
    baseline <- fx$provider

    fx$mode <- "turns"
    expect_warning(
      fb_resubmit(session, "turns-only"),
      "Could not retry the saved message"
    )
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    expect_identical(fx$provider, baseline)
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0004))
    after <- only_record(fx$store, partition)
    expect_identical(after$nodes$n_0003, failed$nodes$n_0003)
    expect_identical(after$nodes$n_0002, failed$nodes$n_0002)
    expect_identical(
      after$nodes$n_0001$children,
      list("n_0002", "n_0003", "n_0004")
    )
    expect_true(fa_private(owner)$can_resubmit())

    # A healed app recovers, which finally clears the reason.
    fx$mode <- "none"
    fb_resubmit(session, "healed")
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_null(fa_private(owner)$restriction)
    expect_identical(fx$provider, baseline + 1L)
  })
})

test_that("FB2 a turns-only failure keeps the restriction when Edit recovers", {
  fx <- fa_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    fb_failed(fx, owner, session, "throw", descendant = FALSE)
    failed <- only_record(fx$store, partition)
    baseline <- fx$provider

    fx$mode <- "turns"
    expect_warning(
      fa_edit(session, "B again", id = "edit-turns", exchange_id = "n_0003"),
      "Could not edit the saved message"
    )
    expect_identical(fa_private(owner)$restriction, "app_restore_failed")
    expect_identical(fx$provider, baseline)
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0004))
    expect_identical(
      only_record(fx$store, partition)$nodes$n_0003,
      failed$nodes$n_0003
    )
  })
})

test_that("a not-sent restore invalidates the queued restore it replaces", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(conversation = fx$conversation),
    {
      owner <- resolve_history_owner(session, "chat")
      fx$conversation <- "one"
      fa_build(owner, session)
      valid_id <- owner$record@id
      owner$new_chat()

      fx$conversation <- "two"
      fb_failed(fx, owner, session, "narrow", descendant = FALSE)
      failed_id <- owner$record@id
      expect_false(identical(failed_id, valid_id))
      fx$mode <- "none"
      fa_set_reader(fx$client, fx$reader)
      fx$values <- NULL
      calls <- fx$restore_calls

      # Two restores before the flush: a valid conversation, then a file
      # whose selected leaf is not-sent.
      spy$messages <- list()
      owner$restore(valid_id)
      expect_false(is.null(fa_private(owner)$phases$restoring_values))
      owner$restore(failed_id)
      expect_identical(owner$record@id, failed_id)
      expect_true(fa_private(owner)$selected_not_sent())
      expect_null(fa_private(owner)$phases$restoring_values)
      expect_true(fa_private(owner)$can_resubmit())
      expect_true(
        fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
      )

      session$flushReact()
      expect_identical(fx$restore_calls, calls)
      expect_null(fx$values)
      expect_null(fa_private(owner)$phases$restoring_values)
      expect_true(fa_private(owner)$can_resubmit())
      expect_true(fa_last(spy, "history_update")$active_can_resubmit)
      expect_true(
        fa_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
      )
    }
  )
})

# Browsing an incompatible sibling under app_restore_failed applies the
# target's values but never its (unusable) model, keeps the first reason, and
# stays recoverable: back on the failed leaf a healed Retry restores the
# parent, never the poisoned detour model. Python:
# test_recovery_unavailable_target_model_cannot_clear_app_failure /
# test_recovery_unavailable_detour_keeps_app_failure_recoverable /
# test_recovery_retry_after_unavailable_detour_restores_parent.
test_that("FA3 an unavailable detour under app_restore_failed stays display-only and recoverable", {
  fx <- fa_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) list(setting = "saved"),
    {
      owner <- resolve_history_owner(session, "chat")
      fb_failed(fx, owner, session, "throw", descendant = FALSE)
      failed <- only_record(fx$store, partition)
      baseline <- fx$provider

      # Heal the callback, then make the edited row's recorded context
      # (still a browsable sibling) unusable: a browse to it cannot clear
      # app_restore_failed.
      fx$mode <- "none"
      record <- owner$record
      entry <- record@nodes$n_0002@state[["shinychat:turns"]]
      record@nodes$n_0002@state[["shinychat:turns"]] <- new_hist_v2_state_entry(
        "shinychat:turns",
        2L,
        entry@mode,
        entry@data
      )
      owner$record <- record

      calls <- fx$restore_calls
      spy$messages <- list()
      expect_true(owner$navigate(2L, "prev", "unavailable-detour"))
      expect_identical(owner$record@active_leaf, "n_0002")
      # Values apply even when the model does not.
      expect_identical(fx$restore_calls, calls + 1L)
      expect_identical(fx$values, list(setting = "saved"))
      expect_identical(fx$client$get_system_prompt(), "poisoned")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      update <- fa_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "app_restore_failed")
      expect_false(fa_private(owner)$can_resubmit())

      # Back on the failed B': the offer to retry is back.
      expect_true(owner$navigate(2L, "next", "return-failed"))
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_identical(fa_private(owner)$restriction, "app_restore_failed")
      expect_true(fa_private(owner)$can_resubmit())

      # A healed Retry restores the parent, never the poisoned detour
      # model, and clears the restriction.
      spy$messages <- list()
      fb_resubmit(session, "detour-retry")
      wait_for(session, function() identical(owner$record@response_count, 3L))
      expect_identical(fx$provider, baseline + 1L)
      expect_null(fa_private(owner)$restriction)
      expect_identical(owner$record@active_leaf, "n_0004")
      expect_identical(fx$client$get_system_prompt(), "old")
      expect_false(fa_last(spy, "history_update")$active_read_only)

      # The failed node and the parent's recorded context are untouched
      # (only the deliberately corrupted entry and the selections moved).
      after <- only_record(fx$store, partition)
      expect_identical(after$nodes$n_0003, failed$nodes$n_0003)
      expect_identical(after$nodes$n_0001$state, failed$nodes$n_0001$state)
      expect_identical(after$nodes$n_0004$checkpoint, "valid")
    }
  )
})
