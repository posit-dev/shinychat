# Display capture is independent of model turns: what a history chat stores
# and reloads is what it actually displayed (the user's `input` row once, then
# the emitted messages), even when a transforming stream or a no-client slash
# handler makes that differ from the client's turns.

# The rows the server put on the live wire, in order, as `role: text`.
# Streamed messages fold their start and chunks; complete messages stand alone.
dc_wire_rows <- function(spy) {
  rows <- character()
  open <- FALSE
  for (action in wire_actions(spy)) {
    type <- action$type %||% ""
    if (type == "chunk_start") {
      rows <- c(
        rows,
        paste0(
          action$message$role,
          ": ",
          action$message$segments[[1]]$content
        )
      )
      open <- TRUE
    } else if (type == "chunk" && open) {
      rows[[length(rows)]] <- paste0(rows[[length(rows)]], action$content)
    } else if (type == "chunk_end") {
      open <- FALSE
    } else if (type == "message") {
      rows <- c(
        rows,
        paste0(action$message$role, ": ", action$message$segments[[1]]$content)
      )
    }
  }
  rows
}

# The rows a fresh session replays when it restores conversation `id`.
dc_replay_rows <- function(store, id) {
  rows <- NULL
  with_hist_v2_chat(deterministic_chat(), store, restore_id = id, {
    rows <<- dc_wire_rows(spy)
  })
  rows
}

dc_turn_texts <- function(client) {
  vapply(
    client$get_turns(),
    function(turn) turn@contents[[1]]@text,
    character(1)
  )
}

dc_slash <- function(session, command) {
  session$flushReact()
  session$setInputs(
    chat_slash_command = list(
      command = command,
      userText = "",
      echo = TRUE,
      client_message_id = "dc-1"
    )
  )
}

test_that("an ordinary exchange stores and reloads the emitted display, not the model turns", {
  skip_if_not_installed("ellmer")
  # The stream displays a tail the model never recorded.
  client <- deterministic_chat(tail_for = function(seq) " [display only]")
  store <- FileConversationStore$new(withr::local_tempdir())
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "hello")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    id <<- owner$record@id

    # Live wire: the reply as displayed, tail included.
    expect_identical(dc_wire_rows(spy), "assistant: echo: hello [display only]")
    # The model turns differ from the display.
    expect_identical(dc_turn_texts(client), c("hello", "echo: hello"))

    node <- only_record(store, partition)$nodes$n_0001
    expect_identical(node$status, "ok")
    # The envelope's schema_version owns the message contract: fresh input
    # and captured messages carry no version of their own.
    expect_false("version" %in% names(node$input))
    expect_false("version" %in% names(node$messages[[1]]))
    expect_identical(
      node_display(node),
      c("user: hello", "assistant: echo: hello [display only]")
    )
  })
  expect_identical(
    dc_replay_rows(store, id),
    c("user: hello", "assistant: echo: hello [display only]")
  )
})

test_that("a transforming slash stream reloads what it displayed, with the input once", {
  skip_if_not_installed("ellmer")
  client <- deterministic_chat()
  shout <- coro::generator(function(stream) {
    for (chunk in stream) {
      yield(toupper(chunk))
    }
  })
  store <- FileConversationStore$new(withr::local_tempdir())
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("shout", "Shout", function() {
      chat$append(shout(client$stream_async("quiet words")))
      invisible(NULL)
    })
    dc_slash(session, "shout")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    id <<- owner$record@id

    # Uppercase on the wire; the turns stay lowercase.
    expect_identical(dc_wire_rows(spy), "assistant: ECHO: QUIET WORDS")
    expect_identical(
      dc_turn_texts(client),
      c("quiet words", "echo: quiet words")
    )

    node <- only_record(store, partition)$nodes$n_0001
    expect_identical(node$status, "ok")
    expect_identical(node$input$segments[[1]]$content, "/shout")
    expect_identical(
      node_display(node),
      c("user: /shout", "assistant: ECHO: QUIET WORDS")
    )
  })
  expect_identical(
    dc_replay_rows(store, id),
    c("user: /shout", "assistant: ECHO: QUIET WORDS")
  )
})

test_that("a no-client slash command reloads its display with no fabricated assistant row", {
  skip_if_not_installed("ellmer")
  client <- deterministic_chat()
  store <- FileConversationStore$new(withr::local_tempdir())
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("note", "Note", function() chat$append("note"))
    chat$slash_command("silent", "Silent", function() invisible(NULL))
    dc_slash(session, "note")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    id <<- owner$record@id
    expect_identical(dc_wire_rows(spy), "assistant: note")
    expect_length(client$get_turns(), 0L)
    node <- only_record(store, partition)$nodes$n_0001
    expect_identical(node_display(node), c("user: /note", "assistant: note"))

    # A command that displays nothing stores only its input row.
    spy$messages <- list()
    dc_slash(session, "silent")
    wait_for(session, function() identical(owner$record@response_count, 2L))
    expect_identical(dc_wire_rows(spy), character())
    silent <- only_record(store, partition)$nodes$n_0002
    expect_length(silent$messages, 0L)
    expect_identical(node_display(silent), "user: /silent")
  })
  expect_identical(
    dc_replay_rows(store, id),
    c("user: /note", "assistant: note", "user: /silent")
  )
})
