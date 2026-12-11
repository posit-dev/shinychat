# Stop settles the open exchange as a cancelled terminal (shinychat#fd2d):
# `cancelled` with an `invalid` checkpoint, holding the accepted input and the
# display R actually emitted for it (pending UI and the partial reply its
# receipt folded). Stop itself reads and captures nothing. A late producer
# result writes nothing, and Retry restores the valid parent once the stopped
# stream has drained. An ordinary input stream's final drain additionally
# promotes the node to a checkpoint (shinychat#y0tb); claimed slash streams
# and clients that never pulled stay display-only. Python reads the same record
# shape (pkg-py/tests/test_history_cancelled_terminal.py).

cx_private <- function(owner) owner$.__enclos_env__$private

cx_pump <- function(session) {
  for (i in 1:5) {
    later::run_now(0.02)
    session$flushReact()
  }
}

# A stream whose chunks the test releases one at a time.
cx_gated_stream <- function(n) {
  resolvers <- vector("list", n)
  rejecters <- vector("list", n)
  gates <- lapply(seq_len(n), function(i) {
    promises::promise(function(resolve, reject) {
      resolvers[[i]] <<- resolve
      rejecters[[i]] <<- reject
    })
  })
  list(
    stream = coro::generator(function() {
      for (gate in gates) {
        yield(gate)
      }
    })(),
    resolve = function(i, value) resolvers[[i]](value),
    reject = function(i, error) rejecters[[i]](error)
  )
}

cx_dependency <- function(name, env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  writeLines("window.cx = true;", file.path(dir, "dep.js"))
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = dir),
    script = "dep.js"
  )
}

cx_display <- function(node) {
  vapply(
    node$messages,
    function(m) paste0(m$role, ": ", m$segments[[1]]$content),
    ""
  )
}

cx_last <- function(spy, type) {
  actions <- Filter(
    function(action) identical(action$type, type),
    wire_actions(spy)
  )
  if (length(actions)) actions[[length(actions)]]
}

cx_shown <- function(spy, text) {
  any(grepl(text, unlist(spy$messages), fixed = TRUE))
}

# Start an ordinary exchange or a claimed slash stream over `stream`; `before`
# shows out-of-band UI after admission and before the stream opens.
cx_start <- function(session, owner, chat, client, stream, slash, before) {
  if (slash) {
    owner$on_user_input("/claimed", source = "slash")
    owner$dispatch_slash(function() {
      before()
      chat$append(stream)
      list()
    })
    return(invisible())
  }
  owner$on_user_input("hello")
  before()
  ownership <- owner$bind_stream(client)
  chat_append_stream("chat", stream, session = session, ownership = ownership)
  invisible()
}

for (slash in c(FALSE, TRUE)) {
  path <- if (slash) "claimed slash stream" else "ordinary stream"
  input <- if (slash) "/claimed" else "hello"

  test_that(
    paste("Stop settles emitted display without reading the client:", path),
    {
      store <- LoggingStore$new()
      client <- deterministic_chat()
      dep <- cx_dependency("cx-partial-dep")
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        gate <- cx_gated_stream(4)
        cx_start(session, owner, chat, client, gate$stream, slash, function() {
          sync(chat_append("chat", "notice", session = session))
        })
        cx_pump(session)
        gate$resolve(1, "par")
        gate$resolve(2, "tial")
        cx_pump(session)
        gate$resolve(3, htmltools::tagList(htmltools::div("widget"), dep))
        cx_pump(session)
        expect_length(store$puts, 1L)
        root_before <- store$puts[[1]]$nodes$n_0000

        # Settlement never touches the shared client.
        spy$messages <- list()
        with_mocked_bindings(
          owner$cancel_stream(),
          get_turns_recorded = function(...) stop("Stop read the client")
        )
        expect_true(owner$is_stopping())

        expect_length(store$puts, 2L)
        raw <- store$puts[[2]]
        node <- raw$nodes$n_0001
        expect_identical(node$status, "cancelled")
        expect_identical(node$checkpoint, "invalid")
        expect_null(node$error)
        expect_null(node$not_sent)
        expect_identical(node$input$segments[[1]]$content, input)
        # No model or values snapshot, and the starting frame is unchanged.
        expect_length(node$state, 0L)
        expect_identical(raw$nodes$n_0000, root_before)
        # The input replays from `input`; messages hold what was displayed.
        expect_identical(
          cx_display(node),
          c("assistant: notice", "assistant: partial")
        )
        partial <- node$messages[[2]]$segments
        types <- vapply(partial, function(seg) seg$type %||% "text", "")
        expect_true("html_block" %in% types)
        expect_identical(
          vapply(partial[[1]]$html_deps, function(d) d$name, ""),
          "cx-partial-dep"
        )
        expect_null(cx_private(owner)$pending_ui)
        expect_null(cx_private(owner)$phases$responding)

        # Metadata describes a cancelled row without a failure; Retry waits
        # for the drain.
        row <- cx_last(spy, "update_exchange_metadata")$data[["0"]]
        expect_identical(row$status, "cancelled")
        expect_true(row$preparation_failed)
        expect_null(row$error_message)
        expect_false(row$retryable)
        expect_false(cx_last(spy, "history_update")$active_can_resubmit)
        expect_false(is.null(cx_last(spy, "history_update")$conversations))

        # Late success writes nothing and releases the gate.
        before <- store$puts
        gate$resolve(4, " late")
        wait_for(session, function() !owner$is_stopping())
        expect_identical(store$puts, before)
        expect_false(cx_shown(spy, " late"))
        expect_identical(owner$record@nodes$n_0001@status, "cancelled")
        row <- cx_last(spy, "update_exchange_metadata")$data[["0"]]
        expect_true(row$retryable)
      })
    }
  )

  test_that(paste("a late producer failure after Stop writes nothing:", path), {
    store <- LoggingStore$new()
    client <- deterministic_chat()
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      gate <- cx_gated_stream(2)
      cx_start(session, owner, chat, client, gate$stream, slash, function() {
        NULL
      })
      cx_pump(session)
      gate$resolve(1, "early")
      cx_pump(session)
      owner$cancel_stream()
      before <- store$puts
      spy$messages <- list()
      suppressWarnings({
        gate$reject(2, simpleError("late failure"))
        wait_for(session, function() !owner$is_stopping())
      })
      expect_identical(store$puts, before)
      node <- before[[2]]$nodes$n_0001
      expect_identical(node$status, "cancelled")
      expect_identical(cx_display(node), "assistant: early")
      expect_null(node$error)
      expect_false(cx_shown(spy, "late failure"))
    })
  })
}

# --- Held producers through the chat_server() wiring -------------------------

held_handle <- function() {
  handle <- new.env(parent = emptyenv())
  handle$promise <- promises::promise(function(resolve, reject) {
    handle$resolve <- resolve
    handle$reject <- reject
  })
  handle
}

test_that("a held ordinary Stop is display-only until it drains, then continues", {
  held <- held_handle()
  client <- deterministic_chat(
    tail_for = function(seq) if (seq == 2L) held$promise else ""
  )
  store <- LoggingStore$new()
  saves <- 0L
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(n = saves)
    },
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "first")
      wait_for(session, function() {
        identical(owner$record@nodes$n_0001@checkpoint, "valid")
      })
      submit_chat_input(session, "held")
      wait_for(session, function() cx_shown(spy, "echo: held"))
      puts <- length(store$puts)
      saves_before <- saves

      session$setInputs(chat_cancel = 1L)
      expect_true(owner$is_stopping())
      expect_length(store$puts, puts + 1L)
      node <- store$puts[[puts + 1L]]$nodes$n_0002
      expect_identical(node$status, "cancelled")
      expect_identical(node$checkpoint, "invalid")
      expect_identical(cx_display(node), "assistant: echo: held")
      # Stop itself runs no app capture and writes no model entry; only the
      # admission values entry, written before Stop, remains.
      expect_identical(saves, saves_before)
      expect_null(node$state[["shinychat:turns"]])
      expect_null(node$state[["shinychat:system_prompt"]])

      # While the producer may still be pulling, typed input is refused.
      expect_warning(
        expect_null(submit_chat_input(session, "typed")),
        "Could not send message"
      )
      held$resolve("late tail")
      wait_for(session, function() {
        !owner$is_stopping() &&
          !identical(shiny::isolate(chat$status()), "streaming")
      })
      cx_pump(session)
      # The final drain captured the client's context, then the app values
      # after reactive settlement: two more writes, nothing displayed.
      expect_length(store$puts, puts + 3L)
      expect_false(cx_shown(spy, "late tail"))
      expect_identical(saves, saves_before + 1L)
      captured <- store$puts[[puts + 2L]]$nodes$n_0002
      expect_identical(captured$checkpoint, "candidate")
      settled <- store$puts[[puts + 3L]]$nodes$n_0002
      expect_identical(settled$status, "cancelled")
      expect_identical(settled$checkpoint, "valid")
      expect_identical(cx_display(settled), "assistant: echo: held")
      expect_false(is.null(settled$state[["shinychat:turns"]]))
      expect_false(is.null(settled$state[["shinychat:values"]]))
      expect_identical(
        owner$record@nodes$n_0002@checkpoint,
        "valid"
      )
      # A writable checkpoint leaf is not a read-only recovery view.
      update <- cx_last(spy, "history_update")
      expect_false(update$active_read_only)
      expect_false(update$active_can_resubmit)

      # Continuation is allowed and carries the stopped exchange's context.
      submit_chat_input(session, "typed")
      wait_for(session, function() {
        identical(owner$record@nodes[[owner$record@active_leaf]]@status, "ok")
      })
      leaf <- owner$record@active_leaf
      expect_identical(owner$record@nodes[[leaf]]@parent_id, "n_0002")
      expect_identical(
        vapply(client$get_turns(), function(turn) turn@text, ""),
        c("first", "echo: first", "held", "echo: held", "typed", "echo: typed")
      )

      # Retry of the checkpointed cancelled row restores its valid parent.
      row <- cx_last(spy, "update_exchange_metadata")$data[["2"]]
      expect_identical(row$status, "cancelled")
      expect_true(row$retryable)
      expect_null(row$preparation_failed)
      spy$messages <- list()
      session$setInputs(
        chat_message_resubmit = list(
          requestId = "retry",
          index = 2L,
          kind = "retry"
        )
      )
      wait_for(session, function() {
        leaf <- owner$record@active_leaf
        identical(owner$record@nodes[[leaf]]@status, "ok") &&
          identical(owner$record@nodes[[leaf]]@parent_id, "n_0001")
      })
      expect_identical(owner$record@nodes$n_0002@status, "cancelled")
      expect_identical(
        vapply(client$get_turns(), function(turn) turn@text, ""),
        c("first", "echo: first", "held", "echo: held")
      )
    }
  )
})

test_that("a held slash Stop is cancelled and its late success writes nothing", {
  held <- held_handle()
  client <- deterministic_chat(tail_for = function(seq) held$promise)
  store <- LoggingStore$new()
  settled <- FALSE
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("held", "Hold", function() {
      chat$append("before the stream")
      result <- chat$append(client$stream_async("held input"))
      promises::finally(result, function() settled <<- TRUE)
    })
    session$setInputs(
      chat_slash_command = list(
        command = "held",
        userText = "",
        echo = TRUE,
        client_message_id = "held"
      )
    )
    wait_for(session, function() cx_shown(spy, "echo: held input"))
    session$setInputs(chat_cancel = 1L)
    expect_true(owner$is_stopping())
    stopped <- store$puts[[length(store$puts)]]
    node <- stopped$nodes$n_0001
    expect_identical(node$status, "cancelled")
    expect_identical(node$checkpoint, "invalid")
    expect_identical(
      cx_display(node),
      c("assistant: before the stream", "assistant: echo: held input")
    )
    expect_length(node$state, 0L)
    puts <- length(store$puts)
    held$resolve("late slash output")
    wait_for(session, function() settled)
    expect_false(owner$is_stopping())
    expect_length(store$puts, puts)
    expect_false(cx_shown(spy, "late slash output"))
    expect_identical(owner$record@nodes$n_0001@status, "cancelled")
  })
})

# --- Root and completion -------------------------------------------

test_that("a cancelled leaf under an invalid parent offers no Retry", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("draft")
    # No valid parent to restore: the root's starting frame is unusable.
    owner$record@nodes$n_0000@checkpoint <- "invalid"
    spy$messages <- list()
    owner$cancel_stream()
    expect_false(owner$is_stopping())
    expect_identical(owner$record@nodes$n_0001@status, "cancelled")
    row <- cx_last(spy, "update_exchange_metadata")$data[["0"]]
    expect_false(row$retryable)
    expect_false(row$parent_editable)
    expect_false(cx_last(spy, "history_update")$active_can_resubmit)
    expect_warning(
      session$setInputs(
        chat_message_resubmit = list(
          requestId = "r",
          index = 0L,
          kind = "retry"
        )
      ),
      "Could not retry the saved message"
    )
    # New chat still leaves the position.
    chat$new_chat()
    expect_null(owner$record)
  })
})

test_that("Stop with no open exchange writes nothing", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    owner$cancel_stream()
    expect_null(owner$record)
    submit_chat_input(session, "finished")
    wait_for(session, function() length(store$puts) == 2L)
    before <- store$puts
    owner$cancel_stream()
    session$setInputs(chat_cancel = 1L)
    expect_identical(store$puts, before)
    expect_identical(owner$record@nodes$n_0001@status, "ok")
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
  })
})

# --- File reload ----------------------------------------------------------------

test_that("a cancelled leaf reloads from a file store and retries from its parent", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  held <- held_handle()
  client <- deterministic_chat(
    tail_for = function(seq) if (seq == 2L) held$promise else ""
  )
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$history$on_save(function(values) list(tab = "saved"))
    submit_chat_input(session, "first")
    wait_for(session, function() {
      identical(owner$record@nodes$n_0001@checkpoint, "valid")
    })
    submit_chat_input(session, "held")
    wait_for(session, function() cx_shown(spy, "echo: held"))
    session$setInputs(chat_cancel = 1L)
    id <<- owner$record@id
    # The producer never settles: this session stays gated until reload.
    expect_true(owner$is_stopping())
  })
  partition <- conversation_partition("chat", "u1")
  raw <- store$get(partition, id)
  expect_identical(raw$active_leaf, "n_0002")
  expect_identical(raw$nodes$n_0002$status, "cancelled")
  expect_identical(raw$nodes$n_0002$checkpoint, "invalid")
  expect_null(raw$nodes$n_0002$state[["shinychat:turns"]])
  bytes <- jsonlite::toJSON(raw, auto_unbox = TRUE)

  fresh <- deterministic_chat()
  restored <- list()
  with_hist_v2_chat(fresh, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    chat$history$on_restore(function(values) {
      restored[[length(restored) + 1L]] <<- values
    })
    wait_for(session, function() identical(owner$record@id, id))
    session$flushReact()
    expect_false(cx_private(owner)$isolated)
    expect_true(cx_private(owner)$selected_not_sent())
    expect_length(restored, 0L)
    shown <- vapply(
      Filter(
        function(a) identical(a$type, "message"),
        wire_actions(spy)
      ),
      function(a) a$message$segments[[1]]$content,
      ""
    )
    expect_identical(shown, c("first", "echo: first", "held", "echo: held"))
    row <- cx_last(spy, "update_exchange_metadata")$data[["2"]]
    expect_identical(row$status, "cancelled")
    expect_true(row$preparation_failed)
    expect_null(row$error_message)
    expect_true(row$retryable)
    update <- cx_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_null(update$active_read_only_reason)
    expect_true(update$active_can_resubmit)
    # Restore applied the parent's context: nothing was captured at Stop.
    expect_identical(
      vapply(fresh$get_turns(), function(turn) turn@text, ""),
      c("first", "echo: first")
    )

    # Ordinary continuation and save leave the record alone.
    expect_error(owner$on_user_input("typed"), "Cannot continue")
    owner$save()
    expect_identical(
      jsonlite::toJSON(store$get(partition, id), auto_unbox = TRUE),
      bytes
    )

    session$setInputs(
      chat_message_resubmit = list(
        requestId = "retry",
        index = 2L,
        kind = "retry"
      )
    )
    wait_for(session, function() {
      identical(owner$record@nodes[[owner$record@active_leaf]]@status, "ok")
    })
    leaf <- owner$record@active_leaf
    expect_identical(owner$record@nodes[[leaf]]@parent_id, "n_0001")
    expect_identical(restored, list(list(tab = "saved")))
    expect_identical(owner$record@nodes$n_0002@status, "cancelled")
    expect_identical(
      vapply(fresh$get_turns(), function(turn) turn@text, ""),
      c("first", "echo: first", "held", "echo: held")
    )
  })
})
