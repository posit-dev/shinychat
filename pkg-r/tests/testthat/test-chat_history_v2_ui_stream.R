# A standalone `chat_append()` stream (a generator or promise no exchange
# owns) is UI the history owner captures once it ends, never while it
# streams: chunks never write the store, a non-root position persists only an
# unresolved marker with no messages, and the terminal message is written
# once. The association is separate from the exchange ownership receipt and
# from the display reservation.

# A stream whose chunks the test releases one at a time: `resolve(i, value)`
# delivers chunk `i`, `reject(i, error)` fails the stream there.
gated_stream <- function(n) {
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

pump <- function(session) {
  for (i in 1:5) {
    later::run_now(0.02)
    session$flushReact()
  }
}

ui_private <- function(owner) owner$.__enclos_env__$private

# A turn pair the app adds to the live client while a stream runs.
ui_add_turns <- function(client) {
  client$add_turn(
    ellmer::Turn("user", list(ellmer::ContentText("app question"))),
    ellmer::Turn("assistant", list(ellmer::ContentText("app answer"))),
    log_tokens = FALSE
  )
}

record_text <- function(record) {
  as.character(jsonlite::toJSON(record, auto_unbox = TRUE))
}

# Everything the store was ever handed, as one string.
stored_text <- function(store) {
  paste(
    vapply(
      store$puts,
      function(record) {
        as.character(jsonlite::toJSON(record, auto_unbox = TRUE))
      },
      character(1)
    ),
    collapse = "\n"
  )
}

node_texts <- function(node) {
  vapply(
    node$messages,
    function(message) {
      paste0(message$role, ": ", message$segments[[1]]$content)
    },
    character(1)
  )
}

ui_dependency <- function(name, env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  writeLines(
    sprintf("window.%s = true;", gsub("-", "_", name)),
    file.path(dir, "dep.js")
  )
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = dir),
    script = "dep.js"
  )
}

# A conversation with one settled exchange, so the next stream opens a
# non-root inputless child.
with_settled_exchange <- function(client, store, code, ...) {
  code <- rlang::enquo(code)
  with_hist_v2_chat(client, store, ..., {
    submit_chat_input(session, "question")
    wait_for(session, function() length(store$puts) >= 2L)
    rlang::eval_tidy(
      code,
      data = list(
        session = session,
        spy = spy,
        chat = chat,
        partition = partition
      )
    )
  })
}

test_that("a non-root inputless stream persists a marker, never its chunks", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_settled_exchange(client, store, {
    owner <- resolve_history_owner(session, "chat")
    puts <- length(store$puts)
    ui <- gated_stream(3)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)

    # Start: one unresolved marker for the new child, with no messages.
    expect_length(store$puts, puts + 1L)
    marker <- store$puts[[puts + 1L]]
    child <- marker$nodes$n_0002
    expect_null(child$input)
    expect_identical(child$parent_id, "n_0001")
    expect_identical(child$status, "pending")
    expect_identical(child$checkpoint, "candidate")
    expect_length(child$messages, 0L)
    expect_identical(marker$active_leaf, "n_0002")
    # The earlier exchange is untouched.
    expect_length(marker$nodes$n_0001$messages, 2L)

    # Chunks are display-only: no store write, and the node stays empty.
    ui$resolve(1, "par")
    pump(session)
    ui$resolve(2, "tial")
    pump(session)
    expect_length(store$puts, puts + 1L)
    expect_false(grepl("partial", stored_text(store), fixed = TRUE))
    expect_length(owner$record@nodes[["n_0002"]]@messages, 0L)

    ui$resolve(3, " done")
    expect_equal(sync(app), "partial done")
    expect_length(store$puts, puts + 2L)
    final <- store$puts[[puts + 2L]]$nodes$n_0002
    expect_identical(node_texts(final), "assistant: partial done")
    expect_identical(final$status, "ok")
    expect_identical(final$checkpoint, "valid")
    expect_null(final$input)
    expect_identical(store$puts[[puts + 2L]]$active_leaf, "n_0002")
    expect_null(ui_private(owner)$phases$ui_streaming)
  })
})

test_that("a fresh root stream is not published until it ends and holds input off", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    ui <- gated_stream(2)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "hello ")
    pump(session)

    # Nothing is stored or announced while it streams; the root is held in
    # memory as an unfinished position.
    expect_length(store$puts, 0L)
    root <- owner$record@nodes[["n_0000"]]
    expect_identical(root@status, "pending")
    expect_identical(root@checkpoint, "candidate")
    expect_length(root@messages, 0L)
    # The chat cannot continue from a position still streaming.
    expect_warning(
      contents <- submit_chat_input(session, "too early"),
      "Could not send message"
    )
    expect_null(contents)
    expect_length(store$puts, 0L)

    ui$resolve(2, "world")
    expect_equal(sync(app), "hello world")
    expect_length(store$puts, 1L)
    saved <- store$puts[[1]]
    expect_named(saved$nodes, "n_0000")
    expect_identical(node_texts(saved$nodes$n_0000), "assistant: hello world")
    expect_identical(saved$nodes$n_0000$status, "ok")
    expect_identical(saved$nodes$n_0000$checkpoint, "valid")
    expect_identical(saved$title, "New chat")
    expect_identical(shiny::isolate(owner$conversation_id()), saved$id)

    # The chat continues from the finished position.
    submit_chat_input(session, "typed")
    wait_for(session, function() identical(owner$record@response_count, 2L))
  })
})

test_that("an assistant stream captures model and app state at the end; a user stream captures none", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  saves <- 0L
  with_settled_exchange(
    client,
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(saves = saves)
    },
    {
      owner <- resolve_history_owner(session, "chat")
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0001"]]@checkpoint, "valid")
      })
      saves_before <- saves
      puts <- length(store$puts)

      ui <- gated_stream(1)
      app <- chat_append("chat", ui$stream, session = session)
      pump(session)
      # Turns the app adds while it streams belong to the captured context.
      ui_add_turns(client)
      expect_identical(saves, saves_before)
      ui$resolve(1, "assistant ui")
      sync(app)
      terminal <- store$puts[[puts + 2L]]$nodes$n_0002
      expect_identical(terminal$status, "ok")
      expect_identical(terminal$checkpoint, "candidate")
      expect_identical(terminal$state[["shinychat:turns"]]$mode, "delta")
      expect_length(terminal$state[["shinychat:turns"]]$data, 2L)
      # App values settle on the next flush, like a response.
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0002"]]@checkpoint, "valid")
      })
      expect_identical(
        owner$record@nodes[["n_0002"]]@state[["shinychat:values"]]@data,
        list(saves = saves)
      )
      expect_gt(saves, saves_before)
      expect_identical(owner$record@response_count, 2L)

      # A user-role stream is generic UI: no state entry, no capture, no
      # `on_save`, no response.
      saves_before <- saves
      puts <- length(store$puts)
      ui <- gated_stream(2)
      app <- chat_append("chat", ui$stream, role = "user", session = session)
      pump(session)
      ui$resolve(1, "user ")
      pump(session)
      ui$resolve(2, "ui")
      sync(app)
      pump(session)
      node <- store$puts[[length(store$puts)]]$nodes$n_0003
      expect_length(store$puts, puts + 2L)
      expect_identical(node_texts(node), "user: user ui")
      expect_identical(node$status, "ok")
      expect_identical(node$checkpoint, "valid")
      expect_length(node$state, 0L)
      expect_identical(saves, saves_before)
      expect_identical(owner$record@response_count, 2L)
    }
  )
})

test_that("terminal stream content with HTML dependencies survives a fresh restore", {
  dep <- ui_dependency("ui-stream-dep")
  dir <- withr::local_tempdir()
  id <- NULL
  with_hist_v2_chat(deterministic_chat(), FileConversationStore$new(dir), {
    owner <- resolve_history_owner(session, "chat")
    ui <- gated_stream(2)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "before ")
    pump(session)
    ui$resolve(2, htmltools::tagList(htmltools::div("widget"), dep))
    sync(app)
    id <<- owner$record@id
  })
  envelopes <- NULL
  with_hist_v2_chat(
    deterministic_chat(),
    FileConversationStore$new(dir),
    restore_id = id,
    {
      session$flushReact()
      envelopes <<- lapply(spy$messages, function(m) m$message)
    }
  )
  shown <- Filter(function(e) identical(e$action$type, "message"), envelopes)
  expect_length(shown, 1L)
  dep_names <- unlist(lapply(shown[[1]]$html_deps, function(d) d$name))
  expect_true("ui-stream-dep" %in% dep_names)
  expect_identical(shown[[1]]$action$message$segments[[1]]$content, "before ")
})

test_that("a pre-reply UI stream joins the open exchange without concluding it", {
  ctx <- new.env()
  streamed <- FALSE
  client <- deterministic_chat(before_stream = function(contents) {
    if (!streamed) {
      streamed <<- TRUE
      # Complete synchronously, before the reply opens the display.
      sync(chat_append(
        "chat",
        coro::generator(function() {
          yield("notice ")
          yield("stream")
        })(),
        session = ctx$session
      ))
    }
  })
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "question")
    wait_for(session, function() identical(owner$record@response_count, 1L))

    # Admission and the terminal write only: the UI stream wrote nothing.
    expect_length(store$puts, 2L)
    expect_length(store$puts[[1]]$nodes$n_0001$messages, 0L)
    expect_false(grepl("notice", record_text(store$puts[[1]]), fixed = TRUE))
    node <- store$puts[[2]]$nodes$n_0001
    expect_identical(
      node_texts(node),
      c(
        "user: question",
        "assistant: notice stream",
        "assistant: echo: question"
      )
    )
    expect_identical(node$status, "ok")
    expect_identical(node$checkpoint, "valid")
    expect_identical(store$puts[[2]]$response_count, 1L)
    expect_null(ui_private(owner)$phases$ui_streaming)
    expect_null(ui_private(owner)$pending_ui)
  })
})

test_that("a stream error keeps representable content, a projected error and releases everything", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  notices <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notices[[length(notices) + 1L]] <<- ui
      invisible()
    },
    .package = "shiny"
  )
  withr::local_options(shiny.sanitize.errors = TRUE)
  with_settled_exchange(client, store, {
    owner <- resolve_history_owner(session, "chat")
    private <- ui_private(owner)

    # After content: the shown text stays, the error is the projected one.
    ui <- gated_stream(2)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "some text")
    pump(session)
    ui$reject(2, simpleError("secret provider detail https://x.invalid?key=1"))
    expect_warning(
      res <- tryCatch(sync(app), error = identity),
      "An error occurred"
    )
    expect_match(conditionMessage(res), "secret provider detail")
    # The user is told by a sanitized notification; the live message list
    # gets no error text, and no wire action carries the raw detail.
    expect_identical(
      notices,
      "An error occurred. Please try again or contact the app author."
    )
    expect_false(any(grepl(
      "secret provider|An error occurred",
      unlist(spy$messages)
    )))
    record <- store$puts[[length(store$puts)]]
    node <- record$nodes$n_0002
    expect_identical(node_texts(node), "assistant: some text")
    expect_identical(node$status, "error")
    expect_identical(node$error$message, HIST_V2_ERROR_STREAM_TERMINAL)
    expect_false(grepl("secret provider", stored_text(store), fixed = TRUE))
    expect_identical(node$checkpoint, "valid")
    expect_null(private$phases$ui_streaming)

    # The reservation is free: the next append is accepted and recorded.
    sync(chat_append("chat", "after", session = session))
    expect_identical(
      node_texts(store$puts[[length(store$puts)]]$nodes$n_0003),
      "assistant: after"
    )

    # Before any chunk: nothing representable, the start-phase error.
    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$reject(1, simpleError("boom"))
    expect_warning(
      res <- tryCatch(sync(app), error = identity),
      "An error occurred"
    )
    expect_match(conditionMessage(res), "boom")
    node <- store$puts[[length(store$puts)]]$nodes$n_0004
    expect_length(node$messages, 0L)
    expect_identical(node$status, "error")
    expect_identical(node$error$message, HIST_V2_ERROR_STREAM_START)
    expect_null(private$phases$ui_streaming)
  })
})

test_that("a failed user stream is retained as a usable error position", {
  store <- LoggingStore$new()
  with_settled_exchange(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    ui <- gated_stream(2)
    app <- chat_append("chat", ui$stream, role = "user", session = session)
    pump(session)
    ui$resolve(1, "partial user ui")
    pump(session)
    ui$reject(2, simpleError("boom"))
    expect_warning(
      res <- tryCatch(sync(app), error = identity),
      "An error occurred"
    )
    expect_match(conditionMessage(res), "boom")
    node <- store$puts[[length(store$puts)]]$nodes$n_0002
    expect_identical(node_texts(node), "user: partial user ui")
    expect_identical(node$status, "error")
    expect_identical(node$error$message, HIST_V2_ERROR_STREAM_TERMINAL)
    expect_identical(node$checkpoint, "valid")
    expect_length(node$state, 0L)
    # It does not strand the next input.
    submit_chat_input(session, "next")
    wait_for(session, function() identical(owner$record@response_count, 2L))
  })
})

test_that("a failed model capture or save at the end keeps the display and releases everything", {
  store <- LoggingStore$new()
  with_settled_exchange(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    private <- ui_private(owner)

    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    testthat::with_mocked_bindings(
      {
        ui$resolve(1, "kept")
        suppressMessages(suppressWarnings(sync(app)))
      },
      get_turns_recorded = function(client) stop("capture exploded")
    )
    node <- store$puts[[length(store$puts)]]$nodes$n_0002
    expect_identical(node_texts(node), "assistant: kept")
    expect_identical(node$checkpoint, "invalid")
    expect_identical(node$status, "ok")
    expect_null(private$phases$ui_streaming)

    # A failed terminal save is reported and never wedges the next append.
    # The chat cannot continue from the invalid leaf, so UI after it is
    # display-only; restore the leaf's validity to exercise the next stream.
    owner$record@nodes[["n_0002"]]@checkpoint <- "valid"
    unlockBinding("put", store)
    real_put <- store$put
    store$put <- function(partition, record) {
      if (identical(record$nodes[[record$active_leaf]]$status, "pending")) {
        return(real_put(partition, record))
      }
      stop("disk full")
    }
    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "unsaved")
    expect_equal(suppressMessages(suppressWarnings(sync(app))), "unsaved")
    expect_null(private$phases$ui_streaming)
    expect_true(any(grepl("unsaved", unlist(spy$messages))))
    store$put <- real_put
    sync(chat_append("chat", "later", session = session))
    expect_null(private$phases$ui_streaming)
  })
})

test_that("a failed marker write is reported and the terminal write retries it", {
  store <- LoggingStore$new()
  with_settled_exchange(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    private <- ui_private(owner)
    puts <- length(store$puts)

    unlockBinding("put", store)
    real_put <- store$put
    store$put <- function(partition, record) {
      if (identical(record$nodes[[record$active_leaf]]$status, "pending")) {
        stop("disk full")
      }
      real_put(partition, record)
    }
    ui <- gated_stream(1)
    expect_warning(
      {
        app <- chat_append("chat", ui$stream, session = session)
        pump(session)
      },
      "Could not save conversation"
    )

    # The marker did not reach the store; the failure was reported, and the
    # stream stays associated and displayed.
    expect_length(store$puts, puts)
    expect_false(is.null(private$phases$ui_streaming))
    expect_identical(owner$record@nodes[["n_0002"]]@status, "pending")

    store$put <- real_put
    ui$resolve(1, "retried")
    expect_equal(sync(app), "retried")
    expect_length(store$puts, puts + 1L)
    final <- store$puts[[puts + 1L]]$nodes$n_0002
    expect_identical(node_texts(final), "assistant: retried")
    expect_identical(final$status, "ok")
    expect_identical(final$checkpoint, "valid")
    expect_null(private$phases$ui_streaming)
    # The next append is not wedged.
    sync(chat_append("chat", "later", session = session))
    expect_length(store$puts, puts + 2L)
  })
})

test_that("the single-stream guard refuses a competing append before any history mutation", {
  store <- LoggingStore$new()
  with_settled_exchange(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    puts <- length(store$puts)
    shown <- length(spy$messages)
    record <- owner$record

    expect_warning(
      {
        refused <- chat_append("chat", "competing", session = session)
        res <- tryCatch(sync(refused), error = identity)
      },
      "was rejected"
    )
    expect_s3_class(res, "shinychat_stream_active")
    expect_length(spy$messages, shown)
    expect_length(store$puts, puts)
    expect_identical(owner$record, record)

    ui$resolve(1, "first")
    expect_equal(sync(app), "first")
    expect_identical(
      node_texts(store$puts[[length(store$puts)]]$nodes$n_0002),
      "assistant: first"
    )
  })
})

test_that("an unfinished marker restores as an interrupted view with no partial UI", {
  dir <- withr::local_tempdir()
  id <- NULL
  with_hist_v2_chat(deterministic_chat(), FileConversationStore$new(dir), {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "question")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    ui <- gated_stream(2)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "partial")
    pump(session)
    id <<- owner$record@id
    # The session ends mid-stream: the marker is all that was stored.
    owner$detach()
    ui$resolve(2, " tail")
    suppressWarnings(try(sync(app), silent = TRUE))
    stored <- FileConversationStore$new(dir)$get(owner$partition, id)
    expect_identical(stored$nodes$n_0002$status, "pending")
    expect_length(stored$nodes$n_0002$messages, 0L)
  })
  store <- FileConversationStore$new(dir)
  before <- store$get(conversation_partition("chat", "u1"), id)
  with_hist_v2_chat(deterministic_chat(), store, restore_id = id, {
    session$flushReact()
    owner <- resolve_history_owner(session, "chat")
    shown <- vapply(
      Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      ),
      function(action) action$message$segments[[1]]$content,
      character(1)
    )
    expect_identical(shown, c("question", "echo: question"))
    expect_true(ui_private(owner)$isolated)
    # Source isolation: a new stream here is display-only and writes nothing.
    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    ui$resolve(1, "unsaved")
    sync(app)
    expect_null(ui_private(owner)$phases$ui_streaming)
  })
  expect_identical(store$get(conversation_partition("chat", "u1"), id), before)
})

test_that("streams in views that must not record are display-only and never write", {
  conditions <- list(
    replaying = function(owner, private) private$phases$replaying <- TRUE,
    restricted = function(owner, private) {
      private$restriction <- "model_unavailable"
    },
    initializing = function(owner, private) {
      private$phases$initializing <- TRUE
    },
    restoring = function(owner, private) {
      private$phases$restoring_values <- list(record_id = "x")
    }
  )
  for (name in names(conditions)) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      conditions[[name]](owner, ui_private(owner))
      shown <- length(spy$messages)
      ui <- gated_stream(2)
      app <- chat_append("chat", ui$stream, session = session)
      pump(session)
      expect_null(ui_private(owner)$phases$ui_streaming, info = name)
      ui$resolve(1, "a")
      pump(session)
      ui$resolve(2, "b")
      expect_equal(sync(app), "ab", info = name)
      expect_gt(length(spy$messages), shown)
      expect_length(store$puts, 0L)
      expect_null(owner$record, info = name)
    })
  }
})

test_that("a stale association writes nothing into a replaced record", {
  store <- LoggingStore$new()
  with_settled_exchange(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    private <- ui_private(owner)
    ui <- gated_stream(1)
    app <- chat_append("chat", ui$stream, session = session)
    pump(session)
    puts <- length(store$puts)
    # New chat is unavailable while the stream runs.
    expect_error(owner$new_chat(), class = "shinychat_history_rejected")
    # Replacing the record out from under the association (as a restore
    # would) leaves the stream's terminal content uncaptured.
    owner$record <- NULL
    ui$resolve(1, "orphan")
    expect_equal(sync(app), "orphan")
    expect_length(store$puts, puts)
    expect_null(owner$record)
    expect_null(private$phases$ui_streaming)
  })
})
