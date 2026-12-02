# A failed owned stream (an ordinary reply or a claimed slash stream) keeps what
# R actually emitted for it: the accepted input, any UI shown before the stream
# opened, and the partial assistant message, folded as a UI stream folds its
# message. Nothing is read from the client for the display, no model or values
# entry is invented, and a revoked or concluded stream adds nothing.
#
# These tests drive the owner and `chat_append_stream()` directly so a chunk
# can be structured (an HTML island with dependencies) and the failure lands at
# a chosen point. Ordinary-path file/reload coverage is in
# test-chat_history_v2_errors.R.

# A stream whose chunks the test releases one at a time.
ep_gated_stream <- function(n) {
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

ep_pump <- function(session) {
  for (i in 1:5) {
    later::run_now(0.02)
    session$flushReact()
  }
}

ep_private <- function(owner) owner$.__enclos_env__$private

ep_dependency <- function(name, env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  writeLines("window.ep = true;", file.path(dir, "dep.js"))
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = dir),
    script = "dep.js"
  )
}

ep_notifications <- function(env = parent.frame()) {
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

# One `role: first segment` line per stored message.
ep_display <- function(node) {
  vapply(
    node$messages,
    function(m) paste0(m$role, ": ", m$segments[[1]]$content),
    ""
  )
}

# Start an ordinary exchange or a claimed slash stream over `stream` and return
# the stream's promise. `before` runs after admission and before the stream
# opens (out-of-band UI an app shows ahead of its reply).
ep_start <- function(
  session,
  owner,
  chat,
  client,
  stream,
  slash = FALSE,
  before = NULL
) {
  if (slash) {
    result <- NULL
    owner$on_user_input("/claimed", source = "slash")
    owner$dispatch_slash(function() {
      if (!is.null(before)) {
        before()
      }
      result <<- chat$append(stream)
      list()
    })
    return(result)
  }
  owner$on_user_input("hello")
  if (!is.null(before)) {
    before()
  }
  ownership <- owner$bind_stream(client)
  chat_append_stream("chat", stream, session = session, ownership = ownership)
}

for (slash in c(FALSE, TRUE)) {
  path <- if (slash) "claimed slash stream" else "ordinary stream"
  user <- if (slash) "user: /claimed" else "user: hello"

  test_that(
    paste("a failure before the first chunk keeps only the prefix:", path),
    {
      notices <- ep_notifications()
      store <- LoggingStore$new()
      client <- deterministic_chat()
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        gate <- ep_gated_stream(1)
        result <- ep_start(
          session,
          owner,
          chat,
          client,
          gate$stream,
          slash = slash,
          before = function() {
            sync(chat_append("chat", "notice", session = session))
          }
        )
        ep_pump(session)
        expect_length(store$puts, 1L)
        suppressWarnings({
          gate$reject(1, simpleError("boom before content"))
          wait_for(session, function() length(store$puts) == 2L)
        })
        expect_length(notices$text, 1L)

        node <- store$puts[[2]]$nodes$n_0001
        expect_identical(node$status, "error")
        # The empty start shell is not a reply.
        expect_identical(ep_display(node), c(user, "assistant: notice"))
        expect_null(ep_private(owner)$pending_ui)
      })
    }
  )

  test_that(
    paste("a failure after partial content keeps it after the prefix:", path),
    {
      notices <- ep_notifications()
      store <- LoggingStore$new()
      client <- deterministic_chat()
      dep <- ep_dependency("ep-partial-dep")
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        gate <- ep_gated_stream(4)
        result <- ep_start(
          session,
          owner,
          chat,
          client,
          gate$stream,
          slash = slash,
          before = function() {
            sync(chat_append("chat", "notice", session = session))
          }
        )
        ep_pump(session)
        gate$resolve(1, "par")
        gate$resolve(2, "tial")
        ep_pump(session)
        # Chunks never write the store while the stream runs.
        expect_length(store$puts, 1L)
        gate$resolve(3, htmltools::tagList(htmltools::div("widget"), dep))
        ep_pump(session)
        suppressWarnings({
          gate$reject(4, simpleError("boom after content"))
          wait_for(session, function() length(store$puts) == 2L)
        })
        expect_length(notices$text, 1L)

        raw <- store$puts[[2]]
        node <- raw$nodes$n_0001
        expect_identical(node$status, "error")
        expect_identical(
          vapply(node$messages, function(m) m$role, ""),
          c("user", "assistant", "assistant")
        )
        expect_identical(
          ep_display(node)[1:2],
          c(user, "assistant: notice")
        )

        # One assistant message: joined text, then the HTML island with its
        # dependency, as the live stream rendered them.
        partial <- node$messages[[3]]$segments
        expect_identical(partial[[1]]$content, "partial")
        expect_identical(partial[[1]]$content_type, "markdown")
        types <- vapply(partial, function(seg) seg$type %||% "text", "")
        expect_true("html_block" %in% types)
        expect_identical(
          vapply(partial[[1]]$html_deps, function(d) d$name, ""),
          "ep-partial-dep"
        )
        expect_false(grepl("boom after content", jsonlite::toJSON(raw)))

        # The error node stays a viewable terminal: the display alone does not
        # change what the checkpoint says about the model.
        expect_identical(node$error$message, HIST_V2_ERROR_STREAM_TERMINAL)
        expect_identical(ep_private(owner)$phases$responding, NULL)
      })
    }
  )

  test_that(paste("partial display adds no model or values state:", path), {
    notices <- ep_notifications()
    store <- LoggingStore$new()
    client <- deterministic_chat()
    with_hist_v2_chat(client, store, {
      chat$history$on_save(function(values) list(label = "kept"))
      owner <- resolve_history_owner(session, "chat")
      gate <- ep_gated_stream(2)
      result <- ep_start(
        session,
        owner,
        chat,
        client,
        gate$stream,
        slash = slash
      )
      ep_pump(session)
      gate$resolve(1, "PARTIAL-MARK")
      ep_pump(session)
      suppressWarnings({
        gate$reject(2, simpleError("boom"))
        wait_for(session, function() length(store$puts) >= 2L)
      })
      session$flushReact()

      node <- store$puts[[length(store$puts)]]$nodes$n_0001
      expect_identical(node$status, "error")
      expect_true(grepl("PARTIAL-MARK", jsonlite::toJSON(node$messages)))
      # The client never ran, so there is no model turn to fabricate from the
      # emitted text, and the values entry is the app's own.
      expect_false(grepl("PARTIAL-MARK", jsonlite::toJSON(node$state)))
      expect_true(all(
        names(node$state) %in%
          c("shinychat:turns", "shinychat:system_prompt", "shinychat:values")
      ))
      expect_length(get_turns_recorded(client), 0L)
      expect_length(node$state[["shinychat:turns"]]$data, 0L)
      values <- node$state[["shinychat:values"]]
      if (!is.null(values)) {
        expect_identical(values$data, list(label = "kept"))
      }
    })
  })
}

test_that("a stopped stream's late chunks and failure write nothing", {
  notices <- ep_notifications()
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    gate <- ep_gated_stream(3)
    owner$on_user_input("hello")
    ownership <- owner$bind_stream(client)
    result <- chat_append_stream(
      "chat",
      gate$stream,
      session = session,
      ownership = ownership
    )
    ep_pump(session)
    gate$resolve(1, "early")
    ep_pump(session)
    expect_identical(ownership$partial()@segments[[1]]$content, "early")

    # Stop settles what was emitted and revokes the receipt.
    owner$cancel_stream()
    expect_length(store$puts, 2L)
    stopped <- store$puts[[2]]$nodes$n_0001
    expect_identical(stopped$status, "cancelled")
    expect_identical(stopped$checkpoint, "invalid")
    expect_identical(ep_display(stopped), "assistant: early")
    before <- store$puts
    suppressWarnings({
      gate$resolve(2, " late")
      ep_pump(session)
      gate$reject(3, simpleError("late failure"))
      ep_pump(session)
    })
    expect_identical(store$puts, before)
    expect_identical(owner$record@nodes$n_0001@status, "cancelled")
    expect_length(owner$record@nodes$n_0001@messages, 1L)
    # A stale receipt neither records nor changes what it already held.
    ownership$note_emitted(list(
      role = "assistant",
      segments = list(list(content = "stale", content_type = "markdown")),
      deps = list(),
      icon = NULL
    ))
    expect_identical(ownership$partial()@segments[[1]]$content, "early")
    expect_length(notices$text, 0L)
  })
})

test_that("a concluded failure's partial is not carried into the next exchange", {
  notices <- ep_notifications()
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    gate <- ep_gated_stream(2)
    owner$on_user_input("hello")
    first <- owner$bind_stream(client)
    result <- chat_append_stream(
      "chat",
      gate$stream,
      session = session,
      ownership = first
    )
    ep_pump(session)
    gate$resolve(1, "first partial")
    ep_pump(session)
    suppressWarnings({
      gate$reject(2, simpleError("boom"))
      wait_for(session, function() length(store$puts) == 2L)
    })

    # The next exchange fails before it emits anything: only its input shows.
    gate2 <- ep_gated_stream(1)
    owner$on_user_input("again")
    second <- owner$bind_stream(client)
    expect_null(second$partial())
    result <- chat_append_stream(
      "chat",
      gate2$stream,
      session = session,
      ownership = second
    )
    ep_pump(session)
    suppressWarnings({
      gate2$reject(1, simpleError("boom again"))
      wait_for(session, function() length(store$puts) == 4L)
    })
    node <- store$puts[[4]]$nodes$n_0002
    expect_identical(ep_display(node), "user: again")
    expect_identical(
      ep_display(store$puts[[4]]$nodes$n_0001),
      c("user: hello", "assistant: first partial")
    )
  })
})

test_that("a slash handler failure after a claimed stream keeps what it emitted", {
  notices <- ep_notifications()
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/claimed", source = "slash")
    expect_warning(
      owner$dispatch_slash(function() {
        chat$append(coro::generator(function() {
          yield("sync ")
          yield("partial")
        })())
        list(error = simpleError("handler failed"))
      }),
      NA
    )
    wait_for(session, function() length(store$puts) == 2L)
    node <- store$puts[[2]]$nodes$n_0001
    expect_identical(node$status, "error")
    expect_identical(
      ep_display(node),
      c("user: /claimed", "assistant: sync partial")
    )
  })
})
