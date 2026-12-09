# The selected input-bearing `invalid` leaf denies typed follow-up whatever its
# status (`ok`, a provider `error`) and whether or not it is a not-sent
# position. The server publishes `follow_up_denied` row metadata for it, offers
# Retry (and Edit) through its valid parent, and keeps the composer read-only
# without a reason. Mirrors Python: test_history_invalid_terminal_denial.py
# (shinychat#gvga) and the shared recovery contract (shinychat#hcep).

dl_fixture <- function() {
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- FileConversationStore$new(dir = fx$dir)
  fx$provider <- 0L
  fx$inputs <- list()
  fx$contexts <- list()
  fx$fault <- "none"
  fx$shrink <- FALSE
  fx$fail_save <- FALSE
  fx$client <- deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      fx$inputs[[length(fx$inputs) + 1L]] <- prompt
      fx$contexts[[length(fx$contexts) + 1L]] <- lapply(
        get_turns_recorded(fx$client),
        hist_v2_canonical_turn_json
      )
      paste0("echo: ", prompt[[1]])
    },
    tail_for = function(seq) {
      if (identical(fx$fault, "mid")) {
        if (isTRUE(fx$shrink)) {
          fx$client$set_turns(list())
        }
        stop("stream broke")
      }
      ""
    }
  )
  fx
}

dl_on_save <- function(fx) {
  function(values) {
    if (isTRUE(fx$fail_save)) {
      stop("save boom")
    }
    list(label = "x")
  }
}

dl_quiet <- function(code) {
  withCallingHandlers(
    code,
    warning = function(w) invokeRestart("muffleWarning")
  )
}

dl_private <- function(owner) owner$.__enclos_env__$private

dl_notifications <- function(env = parent.frame()) {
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

dl_actions <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

dl_last <- function(spy, type) tail(dl_actions(spy, type), 1L)[[1]]

dl_meta <- function(spy, index) {
  dl_last(spy, "update_exchange_metadata")$data[[as.character(index)]]
}

# A healthy first exchange, then a second the response of which succeeds but
# whose settlement capture (`on_save`) fails, leaving `n_0002` as an `ok`
# exchange with an `invalid` checkpoint.
dl_ok_denied <- function(fx, owner, session, spy) {
  dl_send(fx, owner, session, "X", 1L)
  fx$fail_save <- TRUE
  dl_quiet({
    owner$on_user_input("B")
    session$setInputs(chat_user_input = "B")
    wait_for(session, function() {
      identical(owner$record@nodes$n_0002@checkpoint, "invalid")
    })
  })
  fx$fail_save <- FALSE
  dl_wait_for_offer(session, spy)
}

# The terminal write and settlement publish while the response task still
# counts as busy, which withholds Retry; the owner describes the selection
# again once the task is idle.
dl_wait_for_offer <- function(session, spy) {
  wait_for(session, function() {
    updates <- dl_actions(spy, "history_update")
    length(updates) > 0L && isTRUE(tail(updates, 1L)[[1]]$active_can_resubmit)
  })
}

dl_send <- function(fx, owner, session, text, count, fault = "none") {
  fx$fault <- fault
  dl_quiet({
    owner$on_user_input(text)
    session$setInputs(chat_user_input = text)
    wait_for(session, function() identical(owner$record@response_count, count))
  })
  fx$fault <- "none"
}

dl_resubmit <- function(session, id, kind = "retry", index = 2L) {
  session$setInputs(
    chat_message_resubmit = list(index = index, kind = kind, requestId = id)
  )
}

dl_edit <- function(session, id, content = "B prime", index = 2L) {
  session$setInputs(
    chat_message_edit = list(index = index, content = content, requestId = id)
  )
}

dl_reason <- function(code) {
  tryCatch(code, shinychat_history_rejected = function(e) e$message)
}

# What a refused request must leave alone.
dl_snapshot <- function(fx, owner) {
  list(
    record = owner$record,
    puts = length(list.files(fx$dir, recursive = TRUE)),
    turns = lapply(get_turns_recorded(fx$client), hist_v2_canonical_turn_json),
    provider = fx$provider,
    restriction = dl_private(owner)$restriction,
    isolated = dl_private(owner)$isolated
  )
}

test_that("hist_v2_node_denies_typed_followup() is every input-bearing invalid node", {
  node <- function(status, checkpoint, has_input = TRUE, not_sent = NULL) {
    node <- HistV2ExchangeNode(
      parent_id = "n_0001",
      status = status,
      checkpoint = checkpoint
    )
    if (has_input) {
      node@input <- new_hist_v2_stored_message(
        "user",
        list(list(content = "q", content_type = "markdown"))
      )
    }
    node@not_sent <- not_sent
    node
  }
  for (status in c("ok", "error", "cancelled")) {
    expect_true(hist_v2_node_denies_typed_followup(node(status, "invalid")))
  }
  # A not-sent position is a subset with its own meaning.
  ok_leaf <- node("ok", "invalid")
  expect_false(hist_v2_node_not_sent(ok_leaf))
  expect_true(hist_v2_node_denies_typed_followup(ok_leaf))
  expect_true(hist_v2_node_not_sent(node("error", "invalid", TRUE, TRUE)))
  expect_true(hist_v2_node_denies_typed_followup(node(
    "error",
    "invalid",
    TRUE,
    TRUE
  )))
  # An inputless invalid position has no displayed input to lose.
  expect_false(hist_v2_node_denies_typed_followup(node("ok", "invalid", FALSE)))
  expect_false(hist_v2_node_denies_typed_followup(node("ok", "valid")))
  expect_false(hist_v2_node_denies_typed_followup(node("ok", "candidate")))
})

test_that("an ok + invalid leaf publishes follow_up_denied, Retry and a read-only composer at settlement", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    node <- owner$record@nodes$n_0002
    # The outcome is truthful: only the checkpoint is invalid, and it is not
    # a not-sent position.
    expect_identical(node@status, "ok")
    expect_identical(node@checkpoint, "invalid")
    expect_false(hist_v2_node_not_sent(node))
    expect_null(dl_private(owner)$restriction)

    row <- dl_meta(spy, 2)
    expect_identical(row$status, "ok")
    expect_true(row$follow_up_denied)
    expect_true(row$retryable)
    expect_true(row$parent_editable)
    expect_null(row$preparation_failed)
    # The earlier healthy row is unmarked and not retryable.
    first <- dl_meta(spy, 0)
    expect_null(first$follow_up_denied)
    expect_false(first$retryable)

    update <- dl_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_null(update$active_read_only_reason)
    expect_true(update$active_can_resubmit)
  })
})

test_that("a stream-end capture failure republishes the denial for a provider error", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  # A shrunk context is not itself a capture failure; one the model capture
  # cannot read invalidates the node when the response ends.
  read_turns <- get_turns_recorded
  local_mocked_bindings(
    get_turns_recorded = function(client) {
      if (isTRUE(fx$shrink) && length(client$get_turns()) == 0L) {
        stop("turns unreadable")
      }
      read_turns(client)
    }
  )
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    dl_send(fx, owner, session, "X", 1L)
    fx$shrink <- TRUE
    spy$messages <- list()
    dl_send(fx, owner, session, "B", 2L, fault = "mid")
    dl_wait_for_offer(session, spy)
    node <- owner$record@nodes$n_0002
    expect_identical(c(node@status, node@checkpoint), c("error", "invalid"))
    expect_false(hist_v2_node_not_sent(node))

    row <- dl_meta(spy, 2)
    expect_true(row$follow_up_denied)
    expect_true(row$retryable)
    expect_null(row$preparation_failed)
    update <- dl_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_null(update$active_read_only_reason)
    expect_true(update$active_can_resubmit)
  })
})

test_that("typed follow-up from the denied leaf is refused and changes nothing", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    before <- dl_snapshot(fx, owner)
    expect_error(owner$on_user_input("follow up"), "Cannot continue")
    expect_identical(dl_snapshot(fx, owner), before)
  })
})

test_that("Retry from an ok + invalid leaf restores the valid parent and continues", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    denied <- owner$record@nodes$n_0002
    first_context <- fx$contexts[[2]]
    provider <- fx$provider

    dl_resubmit(session, "retry")
    wait_for(session, function() identical(owner$record@response_count, 3L))

    expect_identical(fx$provider, provider + 1L)
    expect_identical(fx$inputs[[length(fx$inputs)]][[1]], "B")
    # The provider saw the parent's context; the denied exchange's reply
    # never reached it.
    expect_identical(fx$contexts[[length(fx$contexts)]], first_context)
    record <- owner$record
    expect_identical(record@active_leaf, "n_0003")
    expect_identical(record@nodes$n_0003@parent_id, "n_0001")
    expect_identical(record@nodes$n_0003@status, "ok")
    expect_identical(record@nodes$n_0003@checkpoint, "valid")
    expect_identical(record@nodes$n_0002, denied)

    # The recovered selection is no longer read-only or denied.
    expect_false(dl_last(spy, "history_update")$active_read_only)
    expect_null(dl_meta(spy, 2)$follow_up_denied)
    fx$fail_save <- FALSE
    dl_send(fx, owner, session, "after", 4L)
    expect_identical(owner$record@nodes$n_0004@parent_id, "n_0003")
  })
})

test_that("Edit from an ok + invalid leaf restores the valid parent and continues", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    denied <- owner$record@nodes$n_0002
    first_context <- fx$contexts[[2]]

    dl_edit(session, "edit")
    wait_for(session, function() identical(owner$record@response_count, 3L))

    expect_identical(fx$inputs[[length(fx$inputs)]][[1]], "B prime")
    expect_identical(fx$contexts[[length(fx$contexts)]], first_context)
    record <- owner$record
    expect_identical(record@nodes$n_0003@parent_id, "n_0001")
    expect_identical(record@nodes$n_0003@checkpoint, "valid")
    expect_identical(record@nodes$n_0002, denied)
    expect_false(dl_last(spy, "history_update")$active_read_only)
    dl_send(fx, owner, session, "after", 4L)
  })
})

test_that("Retry is scoped to the selected denied leaf", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    dl_send(fx, owner, session, "X", 1L)
    dl_send(fx, owner, session, "B", 2L)
    spy$messages <- list()
    dl_private(owner)$send_metadata()
    # Healthy ok rows are never retryable merely because the rule exists.
    expect_false(dl_meta(spy, 0)$retryable)
    expect_false(dl_meta(spy, 2)$retryable)
    expect_null(dl_meta(spy, 2)$follow_up_denied)
    before <- dl_snapshot(fx, owner)
    expect_identical(dl_reason(owner$resubmit(2L, "retry", "r1")), "target")
    expect_identical(dl_snapshot(fx, owner), before)
  })
})

test_that("an interior row under a denied leaf offers no Retry", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_send(fx, owner, session, "X", 1L, fault = "mid")
    fx$fail_save <- TRUE
    dl_quiet({
      owner$on_user_input("B")
      session$setInputs(chat_user_input = "B")
      wait_for(session, function() {
        identical(owner$record@nodes$n_0002@checkpoint, "invalid")
      })
    })
    fx$fail_save <- FALSE
    spy$messages <- list()
    dl_private(owner)$send_metadata()
    # X is a failed row with a valid checkpoint (retryable while a healthy
    # leaf is selected), but the live model is not trusted while a denied
    # leaf is selected, so only the selected leaf offers Retry.
    expect_false(dl_meta(spy, 0)$retryable)
    expect_null(dl_meta(spy, 0)$follow_up_denied)
    expect_true(dl_meta(spy, 2)$retryable)
    expect_true(dl_meta(spy, 2)$follow_up_denied)
  })
})

test_that("model_unavailable lets the selected denied leaf Retry or Edit through its parent", {
  for (kind in c("retry", "edit")) {
    fx <- dl_fixture()
    seen <- dl_notifications()
    with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
      owner <- resolve_history_owner(session, "chat")
      dl_ok_denied(fx, owner, session, spy)
      private <- dl_private(owner)
      private$mark_restriction("model_unavailable")
      spy$messages <- list()
      private$send_metadata()
      private$send_navigation_update()
      update <- dl_last(spy, "history_update")
      expect_identical(update$active_read_only_reason, "model_unavailable")
      expect_true(update$active_can_resubmit)
      expect_true(dl_meta(spy, 2)$follow_up_denied)
      expect_true(dl_meta(spy, 2)$retryable)

      # An ordinary row stays read-only; only the selected denied leaf
      # recovers.
      before <- dl_snapshot(fx, owner)
      expect_identical(
        dl_reason(owner$resubmit(0L, "retry", "r0")),
        "read_only"
      )
      expect_identical(dl_reason(owner$edit(0L, "x", "e0")), "read_only")
      expect_identical(dl_snapshot(fx, owner), before)

      if (identical(kind, "retry")) {
        dl_resubmit(session, "go")
      } else {
        dl_edit(session, "go")
      }
      wait_for(session, function() identical(owner$record@response_count, 3L))
      expect_null(private$restriction)
      expect_identical(owner$record@nodes$n_0003@checkpoint, "valid")
      expect_false(dl_last(spy, "history_update")$active_read_only)
    })
  }
})

test_that("app_restore_failed keeps the failed recovery read-only and retryable", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    private <- dl_private(owner)
    denied <- owner$record@nodes$n_0002
    owner$add_restore_callback(function(values) stop("callback broken"))
    dl_quiet({
      dl_edit(session, "failing")
      session$flushReact()
    })
    # The staged attempt is the selected not-sent position, behind the same
    # restriction a failed callback always installs; the denied branch stays.
    expect_identical(private$restriction, "app_restore_failed")
    expect_identical(owner$record@nodes$n_0002, denied)
    leaf <- owner$record@nodes[[owner$record@active_leaf]]
    expect_true(hist_v2_node_not_sent(leaf))
    expect_identical(
      dl_last(spy, "history_update")$active_read_only_reason,
      "app_restore_failed"
    )
    # The failed recovery stays recoverable: the staged not-sent row offers
    # Retry again.
    spy$messages <- list()
    private$send_metadata()
    private$send_navigation_update()
    expect_true(dl_last(spy, "history_update")$active_can_resubmit)
    row <- dl_meta(spy, 2)
    expect_true(row$retryable)
    expect_true(row$preparation_failed)
  })
})

test_that("source isolation keeps the denied leaf view-only", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    private <- dl_private(owner)
    private$isolated <- TRUE
    spy$messages <- list()
    private$send_metadata()
    private$send_navigation_update()
    expect_false(dl_meta(spy, 2)$retryable)
    expect_false(dl_last(spy, "history_update")$active_can_resubmit)
    expect_identical(
      dl_last(spy, "history_update")$active_read_only_reason,
      "interrupted"
    )
    before <- dl_snapshot(fx, owner)
    expect_identical(dl_reason(owner$resubmit(2L, "retry", "r")), "read_only")
    expect_identical(dl_reason(owner$edit(2L, "x", "e")), "read_only")
    expect_identical(dl_snapshot(fx, owner), before)
  })
})

test_that("a denied leaf without a valid parent is view-only", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    private <- dl_private(owner)
    record <- owner$record
    record@nodes$n_0001@checkpoint <- "invalid"
    owner$record <- record
    spy$messages <- list()
    private$send_metadata()
    private$send_navigation_update()
    row <- dl_meta(spy, 2)
    expect_true(row$follow_up_denied)
    expect_false(row$parent_editable)
    expect_false(row$retryable)
    update <- dl_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_false(update$active_can_resubmit)
    before <- dl_snapshot(fx, owner)
    expect_identical(dl_reason(owner$resubmit(2L, "retry", "r")), "parent")
    expect_identical(dl_reason(owner$edit(2L, "x", "e")), "parent")
    expect_identical(dl_snapshot(fx, owner), before)
  })
})

test_that("a busy producer withdraws the offer and blocks the click", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, on_save = dl_on_save(fx), {
    owner <- resolve_history_owner(session, "chat")
    dl_ok_denied(fx, owner, session, spy)
    private <- dl_private(owner)
    private$response_busy <- function() TRUE
    spy$messages <- list()
    private$send_metadata()
    private$send_navigation_update()
    expect_true(dl_meta(spy, 2)$follow_up_denied)
    expect_false(dl_meta(spy, 2)$retryable)
    expect_false(dl_last(spy, "history_update")$active_can_resubmit)
    before <- dl_snapshot(fx, owner)
    expect_identical(
      dl_reason(owner$resubmit(2L, "retry", "r")),
      "unavailable"
    )
    expect_identical(dl_snapshot(fx, owner), before)
  })
})

test_that("a terminal incomplete row keeps preparation_failed and is not marked denied", {
  fx <- dl_fixture()
  seen <- dl_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    dl_send(fx, owner, session, "X", 1L)
    dl_send(fx, owner, session, "B", 2L)
    private <- dl_private(owner)
    for (status in c("error", "cancelled")) {
      record <- owner$record
      record@nodes$n_0002@status <- status
      record@nodes$n_0002@checkpoint <- "invalid"
      record@nodes$n_0002@not_sent <- identical(status, "error")
      owner$record <- record
      expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0002))
      spy$messages <- list()
      private$send_metadata()
      row <- dl_meta(spy, 2)
      expect_true(row$preparation_failed)
      expect_null(row$follow_up_denied)
      expect_true(row$retryable)
    }
  })
})

# An `error` leaf whose stream-end model capture failed is invalid but not
# not-sent. The restriction gate exempts only that selected denied leaf; a
# valid `error` row stays read-only under the same restriction.
dl_error_leaf <- function(fx, owner, session, spy, capture_fails) {
  dl_send(fx, owner, session, "X", 1L)
  fx$shrink <- capture_fails
  dl_send(fx, owner, session, "B", 2L, fault = "mid")
  fx$shrink <- FALSE
  if (capture_fails) {
    dl_wait_for_offer(session, spy)
  }
}

test_that("a selected error + invalid leaf retries under a restriction; a valid error row does not", {
  fx <- NULL
  read_turns <- get_turns_recorded
  local_mocked_bindings(
    get_turns_recorded = function(client) {
      if (isTRUE(fx$shrink) && length(client$get_turns()) == 0L) {
        stop("turns unreadable")
      }
      read_turns(client)
    }
  )
  for (capture_fails in c(TRUE, FALSE)) {
    fx <- dl_fixture()
    seen <- dl_notifications()
    for (reason in c("app_restore_failed", "model_unavailable")) {
      with_hist_v2_chat(fx$client, fx$store, {
        owner <- resolve_history_owner(session, "chat")
        dl_error_leaf(fx, owner, session, spy, capture_fails)
        private <- dl_private(owner)
        node <- owner$record@nodes$n_0002
        expect_identical(node@status, "error")
        expect_identical(identical(node@checkpoint, "invalid"), capture_fails)
        expect_false(hist_v2_node_not_sent(node))
        private$mark_restriction(reason)
        before <- dl_snapshot(fx, owner)
        if (capture_fails) {
          dl_resubmit(session, "retry")
          wait_for(session, function() {
            identical(owner$record@response_count, 3L)
          })
          expect_identical(owner$record@nodes$n_0003@parent_id, "n_0001")
          expect_identical(owner$record@nodes$n_0003@checkpoint, "valid")
          expect_null(private$restriction)
        } else {
          expect_identical(
            dl_reason(owner$resubmit(2L, "retry", "r")),
            "read_only"
          )
          expect_identical(dl_snapshot(fx, owner), before)
        }
      })
    }
  }
})
