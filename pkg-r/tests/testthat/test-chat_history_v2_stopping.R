# Stop after a bound stream enters `stopping` until the stream drains: its
# final settlement (or an exit where no producer pull will start) releases
# the gate. While stopping, client-rewriting transitions are refused without
# mutation. Drain is a pull-protocol signal, not producer quiescence. Only the
# final drain of an ordinary input stream that opened captures the client
# (test-chat_history_v2_cancelled.R); every other drain leaves the client and
# the display-only cancelled terminal alone.

held_promise <- function() {
  handle <- new.env(parent = emptyenv())
  handle$promise <- promises::promise(function(resolve, reject) {
    handle$resolve <- resolve
    handle$reject <- reject
  })
  handle
}

run_slash <- function(session, command, id, user_text = "") {
  session$setInputs(
    chat_slash_command = list(
      command = command,
      userText = user_text,
      echo = TRUE,
      client_message_id = id
    )
  )
}

shown <- function(spy, text) {
  any(grepl(text, unlist(spy$messages), fixed = TRUE))
}

latest_action <- function(spy, type) {
  actions <- Filter(
    function(action) identical(action$type, type),
    wire_actions(spy)
  )
  if (length(actions)) actions[[length(actions)]]
}

refused_transition <- function(session, spy, input, payload, heading) {
  spy$messages <- list()
  expect_warning(
    do.call(session$setInputs, stats::setNames(list(payload), input)),
    heading
  )
  rejected <- latest_action(spy, "history_transition_rejected")
  expect_identical(rejected$requestId, payload$requestId)
}

# Snapshot everything a refused transition must leave alone.
stopping_snapshot <- function(owner, store, client, chat) {
  list(
    record = hist_v2_detach_record(owner$record),
    puts = length(store$puts),
    turns = lapply(client$get_turns(), function(turn) turn@text),
    prompt = client$get_system_prompt(),
    client = chat$client
  )
}

# --- Characterization: what Stop already guarantees --------------------------

test_that("Stop before a stream binds leaves transitions available", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("draft")
    owner$cancel_stream()
    # No receipt was bound, so no producer pull can start.
    expect_false(owner$is_stopping())
    # The admitted input settles as cancelled with nothing displayed.
    expect_length(store$puts, 2L)
    stopped <- store$puts[[2]]$nodes$n_0001
    expect_identical(stopped$status, "cancelled")
    expect_identical(stopped$checkpoint, "invalid")
    expect_length(stopped$messages, 0L)
    expect_length(stopped$state, 0L)
    # A late binding finds no open exchange.
    expect_null(owner$bind_stream(chat$client))
    chat$new_chat()
    expect_null(owner$record)
    expect_length(store$puts, 2L)
  })
})

test_that("Stop after a stream completes does not gate transitions", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "finished")
    wait_for(session, function() length(store$puts) == 2L)
    session$setInputs(chat_cancel = 1L)
    expect_false(owner$is_stopping())
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "valid")
    chat$new_chat()
    expect_null(owner$record)
  })
})

test_that("a synchronous slash completion drains its receipt immediately", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("note", "Note", function() chat$append("noted"))
    run_slash(session, "note", "note")
    identity <- owner$.__enclos_env__$private$stream_identity
    expect_true(isTRUE(identity$drained))
    session$setInputs(chat_cancel = 1L)
    expect_false(owner$is_stopping())
  })
})

# --- Held slash producer ------------------------------------------------------

test_that("a stopped slash producer refuses client-rewriting transitions until it drains", {
  held <- held_promise()
  client <- deterministic_chat(
    tail_for = function(seq) if (seq == 2L) held$promise else ""
  )
  replacement <- deterministic_chat(system_prompt = "Replacement")
  store <- LoggingStore$new()
  other <- seed_saved_conversation(store, conversation_partition("chat", "u1"))
  settled <- FALSE
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "first")
    wait_for(session, function() length(store$puts) == 3L)
    chat$slash_command("held", "Hold", function() {
      result <- chat$append(client$stream_async("held input"))
      promises::finally(result, function() settled <<- TRUE)
    })
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    expect_false(owner$is_stopping())

    spy$messages <- list()
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    stopping <- owner$.__enclos_env__$private$phases$stopping
    expect_length(stopping, 1L)
    expect_identical(stopping[[1]]$record_id, owner$record@id)
    expect_identical(stopping[[1]]$node_id, "n_0002")
    # Stop publishes the gated transition state.
    expect_false(latest_action(spy, "history_update")$active_can_resubmit)

    before <- stopping_snapshot(owner, store, client, chat)
    refused_transition(
      session,
      spy,
      "chat_history_new",
      list(requestId = "new"),
      "Could not start a new chat"
    )
    refused_transition(
      session,
      spy,
      "chat_message_edit",
      list(requestId = "edit", index = 0L, content = "rewritten"),
      "Could not edit the saved message"
    )
    refused_transition(
      session,
      spy,
      "chat_message_edit",
      list(requestId = "edit-stopped", index = 2L, content = "/held again"),
      "Could not edit the saved message"
    )
    refused_transition(
      session,
      spy,
      "chat_message_resubmit",
      list(requestId = "retry", index = 2L, kind = "retry"),
      "Could not retry the saved message"
    )
    refused_transition(
      session,
      spy,
      "chat_message_navigate",
      list(requestId = "nav", index = 0L, direction = "next"),
      "Could not switch to the saved version"
    )
    refused_transition(
      session,
      spy,
      "chat_history_select",
      list(requestId = "select", id = other),
      "Could not open conversation"
    )
    refused_transition(
      session,
      spy,
      "chat_history_delete",
      list(requestId = "delete", id = other),
      "Could not delete conversation"
    )
    expect_error(shiny::isolate(chat$new_chat()), "stopped response")
    expect_error(
      shiny::isolate(chat$set_client(replacement)),
      "stopped response"
    )
    expect_warning(
      expect_null(submit_chat_input(session, "typed")),
      "Could not send message"
    )
    expect_identical(stopping_snapshot(owner, store, client, chat), before)
    expect_identical(replacement$get_turns(), list())
    expect_true(owner$is_stopping())

    # A hung producer stays gated: nothing times the gate out.
    for (i in 1:5) {
      later::run_now(0.02)
      session$flushReact()
    }
    expect_true(owner$is_stopping())
    expect_false(settled)

    spy$messages <- list()
    held$resolve("late slash output")
    wait_for(session, function() settled)
    expect_false(owner$is_stopping())
    expect_false(shown(spy, "late slash output"))
    # Drain republishes navigation and metadata, and writes nothing.
    expect_false(is.null(latest_action(spy, "history_update")))
    expect_false(is.null(latest_action(spy, "update_exchange_metadata")))
    expect_identical(length(store$puts), before$puts)
    expect_identical(
      hist_v2_detach_record(owner$record),
      before$record
    )
    expect_identical(
      store$puts[[length(store$puts)]]$nodes$n_0002$status,
      "cancelled"
    )

    # After drain, New chat proceeds.
    shiny::isolate(chat$new_chat())
    expect_null(owner$record)
    shiny::isolate(chat$set_client(replacement))
    expect_identical(chat$client, replacement)
  })
})

test_that("Retry metadata is disabled while stopping and enabled after drain", {
  held <- held_promise()
  client <- deterministic_chat(
    tail_for = function(seq) if (seq == 1L) held$promise else ""
  )
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("broken", "Fail", function() stop("broken command"))
    chat$slash_command("held", "Hold", function() {
      chat$append(client$stream_async("held input"))
    })
    expect_warning(run_slash(session, "broken", "broken"), "slash command")
    expect_identical(owner$record@nodes$n_0001@status, "error")
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
    spy$messages <- list()
    owner$.__enclos_env__$private$send_metadata()
    expect_true(
      latest_action(spy, "update_exchange_metadata")$data[["0"]]$retryable
    )
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    # One row for the failed exchange's input plus its stored messages.
    index <- as.character(1L + length(owner$record@nodes$n_0001@messages))

    spy$messages <- list()
    session$setInputs(chat_cancel = 1L)
    stopped <- latest_action(spy, "update_exchange_metadata")$data
    expect_identical(stopped[[index]]$status, "cancelled")
    expect_true(stopped[[index]]$preparation_failed)
    expect_null(stopped[[index]]$error_message)
    expect_false(stopped[[index]]$retryable)
    # The selected cancelled leaf is not a trustworthy view, so the earlier
    # failed row is not advertised either.
    expect_false(stopped[["0"]]$retryable)
    expect_false(latest_action(spy, "history_update")$active_can_resubmit)
    refused_transition(
      session,
      spy,
      "chat_message_resubmit",
      list(requestId = "early", index = as.integer(index), kind = "retry"),
      "Could not retry the saved message"
    )

    spy$messages <- list()
    held$resolve("late")
    wait_for(session, function() !owner$is_stopping())
    expect_true(
      latest_action(spy, "update_exchange_metadata")$data[[index]]$retryable
    )
    expect_true(latest_action(spy, "history_update")$active_can_resubmit)
    puts <- length(store$puts)
    session$setInputs(
      chat_message_resubmit = list(
        requestId = "after",
        index = as.integer(index),
        kind = "retry"
      )
    )
    wait_for(session, function() length(store$puts) >= puts + 2L)
    expect_null(latest_action(spy, "history_transition_rejected"))
    leaf <- owner$record@nodes[[owner$record@active_leaf]]
    expect_identical(leaf@parent_id, "n_0001")
    expect_false(identical(owner$record@active_leaf, "n_0002"))
    expect_identical(owner$record@nodes$n_0002@status, "cancelled")
  })
})

test_that("a stopped slash producer that fails still drains without publishing", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  store <- LoggingStore$new()
  failed <- FALSE
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("held", "Hold", function() {
      result <- chat$append(client$stream_async("held input"))
      promises::catch(result, function(e) failed <<- TRUE)
    })
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    puts <- length(store$puts)
    spy$messages <- list()
    held$reject(simpleError("late provider failure"))
    wait_for(session, function() failed)
    expect_false(owner$is_stopping())
    expect_length(store$puts, puts)
    expect_false(shown(spy, "late provider failure"))
    expect_null(latest_action(spy, "remove_loading"))
  })
})

test_that("a slash handler failure gates transitions while its stream is live", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  store <- LoggingStore$new()
  settled <- FALSE
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("leaky", "Fail after streaming", function() {
      result <- chat$append(client$stream_async("leaky input"))
      promises::finally(result, function() settled <<- TRUE)
      stop("handler failed")
    })
    spy$messages <- list()
    expect_warning(run_slash(session, "leaky", "leaky"), "slash command")
    expect_identical(owner$record@nodes$n_0001@status, "error")
    expect_true(owner$is_stopping())
    expect_false(
      latest_action(spy, "update_exchange_metadata")$data[["0"]]$retryable
    )
    refused_transition(
      session,
      spy,
      "chat_message_resubmit",
      list(requestId = "early", index = 0L, kind = "retry"),
      "Could not retry the saved message"
    )
    spy$messages <- list()
    held$resolve("late")
    wait_for(session, function() settled)
    expect_false(owner$is_stopping())
    expect_false(shown(spy, "late"))
  })
})

test_that("double Stop keeps the gate until the stopped stream drains", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  with_hist_v2_chat(client, LoggingStore$new(), {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("held", "Hold", function() {
      chat$append(client$stream_async("held input"))
    })
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    session$setInputs(chat_cancel = 1L)
    session$setInputs(chat_cancel = 2L)
    owner$cancel_stream()
    expect_true(owner$is_stopping())
    expect_length(owner$.__enclos_env__$private$phases$stopping, 1L)
    held$resolve("")
    wait_for(session, function() !owner$is_stopping())
  })
})

# --- Held ordinary producer --------------------------------------------------

test_that("a stopped ordinary producer drains before transitions proceed", {
  held <- held_promise()
  client <- deterministic_chat(
    tail_for = function(seq) if (seq == 1L) held$promise else ""
  )
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "held")
    wait_for(session, function() shown(spy, "echo: held"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    before <- stopping_snapshot(owner, store, client, chat)
    refused_transition(
      session,
      spy,
      "chat_history_new",
      list(requestId = "new"),
      "Could not start a new chat"
    )
    refused_transition(
      session,
      spy,
      "chat_message_edit",
      list(requestId = "edit", index = 0L, content = "rewritten"),
      "Could not edit the saved message"
    )
    expect_identical(stopping_snapshot(owner, store, client, chat), before)
    spy$messages <- list()
    held$resolve("late chunk")
    wait_for(session, function() {
      !owner$is_stopping() &&
        !identical(shiny::isolate(chat$status()), "streaming")
    })
    expect_false(shown(spy, "late chunk"))
    # The ordinary stream's final drain promoted the cancelled leaf: one
    # capture write, and its partial context is the client's actual turns.
    expect_identical(length(store$puts), before$puts + 1L)
    expect_identical(owner$record@nodes$n_0001@status, "cancelled")
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
    # A checkpoint leaf offers Retry from its valid parent.
    expect_true(
      latest_action(spy, "update_exchange_metadata")$data[["0"]]$retryable
    )
    # The checkpoint leaf is writable, not a read-only recovery view.
    expect_false(latest_action(spy, "history_update")$active_read_only)
    session$setInputs(
      chat_message_edit = list(
        requestId = "edit-after",
        index = 0L,
        content = "rewritten"
      )
    )
    wait_for(session, function() shown(spy, "echo: rewritten"))
    expect_null(latest_action(spy, "history_transition_rejected"))
  })
})

test_that("a receipt stopped before streaming drains when the task skips it", {
  store <- LoggingStore$new()
  owner <- NULL
  client <- deterministic_chat(before_stream = function(contents) {
    # Stop lands after the task started but before the stream is appended.
    owner$cancel_stream()
    expect_true(owner$is_stopping())
  })
  with_hist_v2_chat(client, store, {
    owner <<- resolve_history_owner(session, "chat")
    submit_chat_input(session, "skipped")
    wait_for(session, function() {
      !identical(shiny::isolate(chat$status()), "streaming")
    })
    expect_false(owner$is_stopping())
    expect_false(shown(spy, "echo: skipped"))
    # The generator was never pulled.
    expect_length(client$get_turns(), 0L)
    expect_length(store$puts, 2L)
    expect_identical(store$puts[[2]]$nodes$n_0001$status, "cancelled")
    # No pull: nothing to capture, so the terminal stays display-only.
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "invalid")
    expect_identical(owner$record@nodes$n_0001@checkpoint, "invalid")
  })
})

test_that("a receipt stopped while its task is queued drains when the task starts", {
  owner <- NULL
  session_ref <- NULL
  queued <- FALSE
  client <- deterministic_chat()
  store <- R6::R6Class(
    inherit = LoggingStore,
    public = list(put = function(partition, record) {
      super$put(partition, record)
      if (!queued && identical(record$nodes$n_0001$status, "ok")) {
        queued <<- TRUE
        # While the first task is still settling, admit and bind the next
        # input; its task invocation queues behind the running one.
        submit_chat_input(session_ref, "queued")
        expect_identical(
          owner$.__enclos_env__$private$phases$responding,
          "n_0002"
        )
        expect_false(is.null(owner$.__enclos_env__$private$stream_identity))
        owner$cancel_stream()
        expect_true(owner$is_stopping())
      }
    })
  )$new()
  with_hist_v2_chat(client, store, {
    owner <<- resolve_history_owner(session, "chat")
    session_ref <<- session
    submit_chat_input(session, "first")
    wait_for(session, function() queued && !owner$is_stopping())
    expect_false(shown(spy, "echo: queued"))
    expect_length(client$get_turns(), 2L)
    expect_identical(
      store$puts[[length(store$puts)]]$nodes$n_0002$status,
      "cancelled"
    )
    # The queued task skipped its producer: a no-pull drain never captures.
    expect_identical(
      store$puts[[length(store$puts)]]$nodes$n_0002$checkpoint,
      "invalid"
    )
    expect_identical(owner$record@nodes$n_0002@checkpoint, "invalid")
  })
})

test_that("a refused stream drains its receipt", {
  held <- held_promise()
  client <- deterministic_chat()
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    blocker <- coro::async_generator(function() {
      await(held$promise)
      yield("blocker")
    })()
    chat$slash_command("refused", "Refused", function() {
      chat_append("chat", blocker, session = session)
      result <- chat$append(client$stream_async("refused input"))
      promises::catch(result, function(e) NULL)
      invisible(NULL)
    })
    expect_warning(
      {
        run_slash(session, "refused", "refused")
        for (i in 1:3) {
          later::run_now(0.02)
        }
      },
      "rejected"
    )
    identity <- owner$.__enclos_env__$private$stream_identity
    expect_true(isTRUE(identity$drained))
    owner$cancel_stream()
    expect_false(owner$is_stopping())
    held$resolve(NULL)
    wait_for(session, function() shown(spy, "blocker"))
  })
})

# --- Exactness and teardown ----------------------------------------------------

test_that("only the stopped receipt's drain releases the gate", {
  client <- deterministic_chat()
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/old", source = "slash")
    old <- owner$bind_stream(client, source = "slash")
    old_node <- owner$.__enclos_env__$private$phases$responding
    # A fresh record reuses the same node number.
    owner$record <- NULL
    owner$on_user_input("/new", source = "slash")
    expect_identical(owner$.__enclos_env__$private$phases$responding, old_node)
    receipt <- owner$bind_stream(client, source = "slash")
    owner$cancel_stream()
    expect_true(owner$is_stopping())
    old$drained()
    expect_true(owner$is_stopping())
    receipt$drained()
    expect_false(owner$is_stopping())
    receipt$drained()
    expect_false(owner$is_stopping())
  })
})

test_that("Stop after a receipt drained but before its exchange concluded adds no gate", {
  client <- deterministic_chat()
  with_hist_v2_chat(client, LoggingStore$new(), {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/settled", source = "slash")
    receipt <- owner$bind_stream(client, source = "slash")
    # The stream settled; its failure handler has not concluded yet.
    receipt$drained()
    owner$cancel_stream()
    expect_false(owner$is_stopping())
    expect_false(receipt$current())
  })
})

test_that("detach clears stopping and a late drain publishes nothing", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  store <- LoggingStore$new()
  settled <- FALSE
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("held", "Hold", function() {
      result <- chat$append(client$stream_async("held input"))
      promises::finally(result, function() settled <<- TRUE)
    })
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    owner$detach()
    expect_false(owner$is_stopping())
    puts <- length(store$puts)
    spy$messages <- list()
    held$resolve("late")
    wait_for(session, function() settled)
    expect_null(latest_action(spy, "history_update"))
    expect_null(latest_action(spy, "update_exchange_metadata"))
    expect_length(store$puts, puts)
  })
})

test_that("session end clears a stopping owner", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  with_hist_v2_chat(client, LoggingStore$new(), {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("held", "Hold", function() {
      chat$append(client$stream_async("held input"))
    })
    run_slash(session, "held", "held")
    wait_for(session, function() shown(spy, "echo: held input"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    session$close()
    expect_null(resolve_history_owner(session, "chat"))
    expect_false(owner$is_stopping())
    held$resolve("late")
    for (i in 1:5) {
      later::run_now(0.02)
    }
    expect_false(owner$is_stopping())
  })
})

test_that("set_client() during a stopped ordinary response waits for its task", {
  held <- held_promise()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  replacement <- deterministic_chat(system_prompt = "Replacement")
  with_hist_v2_chat(client, LoggingStore$new(), {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "held")
    wait_for(session, function() shown(spy, "echo: held"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    # The running task defers the swap rather than refusing it.
    shiny::isolate(chat$set_client(replacement))
    expect_identical(chat$client, client)
    expect_identical(owner$get_client(), client)
    held$resolve("late")
    wait_for(session, function() identical(chat$client, replacement))
    expect_false(owner$is_stopping())
    expect_identical(owner$get_client(), replacement)
    # The drain captured the stopped client before the swap applied.
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
  })
})
