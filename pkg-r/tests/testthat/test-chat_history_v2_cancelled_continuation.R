# An ordinary Stop over a real ellmer client and a mocked transport. Stop
# writes the display-only cancelled terminal at once; the stream's final
# drain, after ellmer has closed off the `AssistantPartialTurn`, promotes it
# to a checkpoint the user can continue from. Ineligible or failed captures
# keep the `cancelled` + `invalid` terminal and release the gate for
# Retry/Edit. (Slash and arbitrary producers: test-chat_history_v2_cancelled.R.)

ct_pump <- function(session, n = 5L) {
  for (i in seq_len(n)) {
    later::run_now(0.02)
    session$flushReact()
  }
}

# Stop the way the browser does, then let the transport notice the
# controller, as ellmer's polling transport does.
ct_stop <- function(session, transport) {
  session$setInputs(chat_cancel = 1L)
  transport$wake()
}

ct_node <- function(owner, id = "n_0001") owner$record@nodes[[id]]

ct_partial_count <- function(turns) {
  sum(vapply(
    turns,
    function(turn) S7::S7_inherits(turn, ellmer::AssistantPartialTurn),
    logical(1)
  ))
}

ct_start <- function(session, owner, transport, text = "hello") {
  submit_chat_input(session, text)
  wait_for(session, function() length(transport$requests()) >= 1L)
}

test_that("Stop, final drain, then a follow-up carries the partial turn once", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("par")
    transport$push("tial")
    # Ellmer records a chunk when the consumer pulls the next one.
    wait_for(session, transport$idle)
    expect_length(store$puts, 1L)

    ct_stop(session, transport)
    # Display-only terminal first.
    expect_true(owner$is_stopping())
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "invalid")
    expect_null(store$puts[[2]]$nodes$n_0001$state[["shinychat:turns"]])

    wait_for(session, function() !owner$is_stopping())
    node <- ct_node(owner)
    expect_identical(node@status, "cancelled")
    expect_identical(node@checkpoint, "valid")
    expect_length(store$puts, 3L)
    captured <- store$puts[[3]]$nodes$n_0001
    expect_identical(captured$checkpoint, "valid")
    expect_false(is.null(captured$state[["shinychat:turns"]]))
    # Ellmer finalized the partial turn before the drain captured it.
    turns <- transport$client$get_turns()
    expect_identical(turn_texts(turns), c("hello", "partial"))
    expect_identical(ct_partial_count(turns), 1L)

    submit_chat_input(session, "again")
    wait_for(session, function() length(transport$requests()) >= 2L)
    transport$push("more")
    transport$finish()
    wait_for(session, function() {
      identical(owner$record@nodes[[owner$record@active_leaf]]@status, "ok")
    })
    request <- transport$requests()[[2]]
    expect_identical(turn_texts(request), c("hello", "partial", "again"))
    expect_identical(ct_partial_count(request), 1L)
    expect_identical(owner$record@nodes$n_0002@parent_id, "n_0001")
  })
})

test_that("Stop before the first content captures the empty partial turn", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    wait_for(session, transport$idle)
    ct_stop(session, transport)
    wait_for(session, function() !owner$is_stopping())
    node <- ct_node(owner)
    expect_identical(node@status, "cancelled")
    expect_identical(node@checkpoint, "valid")
    turns <- transport$client$get_turns()
    expect_length(turns, 2L)
    expect_identical(ct_partial_count(turns), 1L)
    # Nothing was displayed, so no reply message is stored.
    expect_length(node@messages, 0L)
  })
})

test_that("Stop between a producer yield and the consumer resume drops the chunk", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("seen")
    wait_for(session, transport$idle)
    # The producer yields "unseen" but the consumer has not resumed yet.
    transport$push("unseen")
    session$setInputs(chat_cancel = 1L)
    wait_for(session, function() !owner$is_stopping())
    expect_identical(ct_node(owner)@checkpoint, "valid")
    expect_identical(
      turn_texts(transport$client$get_turns()),
      c("hello", "seen")
    )
    shown <- unlist(lapply(wire_actions(spy), function(a) a$message$segments))
    expect_false(any(grepl("unseen", shown)))
    expect_identical(
      vapply(ct_node(owner)@messages, function(m) m@segments[[1]]$content, ""),
      "seen"
    )
  })
})

test_that("a pending set_client swap applies after the stopped capture", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  replacement <- deterministic_chat(system_prompt = "Replacement")
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("partial")
    wait_for(session, transport$idle)
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    shiny::isolate(chat$set_client(replacement))
    expect_identical(chat$client, transport$client)
    transport$wake()
    wait_for(session, function() identical(chat$client, replacement))
    expect_false(owner$is_stopping())
    node <- ct_node(owner)
    expect_identical(node@checkpoint, "valid")
    # The captured context is the stopped client's, not the replacement's.
    expect_identical(
      turn_texts(transport$client$get_turns()),
      c("hello", "partial")
    )
    expect_identical(turn_texts(replacement$get_turns()), c("hello", "partial"))
    expect_identical(
      hist_v2_detach_record(owner$record)$nodes$n_0001$checkpoint,
      "valid"
    )
  })
})

test_that("a capture failure leaves a recoverable cancelled invalid terminal", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("partial")
    wait_for(session, transport$idle)
    session$setInputs(chat_cancel = 1L)
    transport$wake()
    puts <- length(store$puts)
    expect_warning(
      with_mocked_bindings(
        wait_for(session, function() !owner$is_stopping()),
        get_turns_recorded = function(...) stop("capture failed")
      ),
      "Could not capture the stopped response"
    )
    node <- ct_node(owner)
    expect_identical(node@status, "cancelled")
    expect_identical(node@checkpoint, "invalid")
    expect_null(node@state[["shinychat:turns"]])
    expect_length(store$puts, puts)
    # The gate is released and Retry/Edit are offered; ordinary input is not.
    update <- Filter(
      function(a) identical(a$type, "history_update"),
      wire_actions(spy)
    )
    expect_true(update[[length(update)]]$active_can_resubmit)
    expect_error(owner$on_user_input("typed"), "Cannot continue")
    session$setInputs(
      chat_message_edit = list(requestId = "e", index = 0L, content = "edited")
    )
    wait_for(session, function() length(transport$requests()) >= 2L)
    expect_identical(turn_texts(transport$requests()[[2]]), "edited")
  })
})

test_that("a persistence failure keeps the stop-time terminal and releases the gate", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("partial")
    wait_for(session, transport$idle)
    session$setInputs(chat_cancel = 1L)
    puts <- length(store$puts)
    store$fail_put <- owner$record@id
    transport$wake()
    expect_warning(
      wait_for(session, function() !owner$is_stopping()),
      "Could not save the stopped response"
    )
    store$fail_put <- character(0)
    node <- ct_node(owner)
    expect_identical(node@status, "cancelled")
    expect_identical(node@checkpoint, "invalid")
    expect_length(store$puts, puts)
    expect_identical(
      store$get(owner$partition, owner$record@id)$nodes$n_0001$checkpoint,
      "invalid"
    )
    expect_error(owner$on_user_input("typed"), "Cannot continue")
    session$setInputs(
      chat_message_resubmit = list(requestId = "r", index = 0L, kind = "retry")
    )
    wait_for(session, function() length(transport$requests()) >= 2L)
    expect_identical(turn_texts(transport$requests()[[2]]), "hello")
  })
})

test_that("a stream that rejects after Stop never certifies the client", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("partial")
    wait_for(session, transport$idle)
    session$setInputs(chat_cancel = 1L)
    puts <- length(store$puts)
    suppressWarnings({
      transport$fail(simpleError("late failure"))
      wait_for(session, function() !owner$is_stopping())
    })
    node <- ct_node(owner)
    expect_identical(node@status, "cancelled")
    expect_identical(node@checkpoint, "invalid")
    expect_length(store$puts, puts)
  })
})

test_that("app values are captured only for a continuable stopped node", {
  store <- LoggingStore$new()
  transport <- ellmer_transport()
  saves <- 0L
  with_hist_v2_chat(
    transport$client,
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(n = saves)
    },
    {
      owner <- resolve_history_owner(session, "chat")
      ct_start(session, owner, transport)
      transport$push("partial")
      wait_for(session, transport$idle)
      before <- saves
      session$setInputs(chat_cancel = 1L)
      # Stop itself runs no app capture.
      expect_identical(saves, before)
      transport$wake()
      wait_for(session, function() !owner$is_stopping())
      ct_pump(session)
      expect_identical(saves, before + 1L)
      expect_identical(ct_node(owner)@checkpoint, "valid")
      stored <- store$puts[[length(store$puts)]]$nodes$n_0001
      expect_false(is.null(stored$state[["shinychat:values"]]))
      candidate <- store$puts[[length(store$puts) - 1L]]$nodes$n_0001
      expect_identical(candidate$checkpoint, "candidate")

      # An ineligible Stop (no pull: stopped before the task ran) captures
      # no app values.
      shiny::isolate(chat$new_chat())
      owner$on_user_input("never pulled")
      owner$bind_stream(transport$client)
      saves_ineligible <- saves
      owner$cancel_stream()
      ct_pump(session)
      expect_identical(saves, saves_ineligible)
    }
  )
})

test_that("a stopped checkpoint restores continuable from a file store", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  transport <- ellmer_transport()
  id <- NULL
  with_hist_v2_chat(transport$client, store, {
    owner <- resolve_history_owner(session, "chat")
    ct_start(session, owner, transport)
    transport$push("par")
    transport$push("tial")
    wait_for(session, transport$idle)
    ct_stop(session, transport)
    wait_for(session, function() !owner$is_stopping())
    expect_identical(ct_node(owner)@checkpoint, "valid")
    id <<- owner$record@id
  })

  # A fresh session reads the record back through JSON.
  restored <- ellmer_transport()
  with_hist_v2_chat(restored$client, store, restore_id = id, code = {
    session$flushReact()
    owner <- resolve_history_owner(session, "chat")
    turns <- restored$client$get_turns()
    expect_identical(turn_texts(turns), c("hello", "partial"))
    expect_identical(ct_partial_count(turns), 1L)

    submit_chat_input(session, "again")
    wait_for(session, function() length(restored$requests()) >= 1L)
    expect_identical(
      turn_texts(restored$requests()[[1]]),
      c("hello", "partial", "again")
    )
  })
})
