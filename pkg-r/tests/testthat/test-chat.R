library(htmltools)

test_that("Chat component markup", {
  expect_snapshot(chat_ui("chat"))

  # TODO: it'd be nice to mock the shinyChatMessage custom messages
})

test_that("chat_ui configures derived aside favicons from the environment", {
  withr::local_envvar(list(SHINYCHAT_ASIDE_FAVICON = NULL))
  expect_no_match(as.character(chat_ui("chat")), "aside-favicon", fixed = TRUE)

  Sys.setenv(SHINYCHAT_ASIDE_FAVICON = "false")
  expect_match(
    as.character(chat_ui("chat")),
    'aside-favicon="false"',
    fixed = TRUE
  )

  Sys.setenv(SHINYCHAT_ASIDE_FAVICON = "TrUe")
  expect_no_match(as.character(chat_ui("chat")), "aside-favicon", fixed = TRUE)

  Sys.setenv(SHINYCHAT_ASIDE_FAVICON = "sometimes")
  expect_error(chat_ui("chat"), "SHINYCHAT_ASIDE_FAVICON")
})

test_that("chat_ui() emits tool-grouping only when non-default", {
  ui_default <- chat_ui("chat")
  expect_null(ui_default$attribs[["tool-grouping"]])

  ui_tool <- chat_ui("chat", tool_grouping = "tool")
  expect_null(ui_tool$attribs[["tool-grouping"]])

  ui_all <- chat_ui("chat", tool_grouping = "all")
  expect_equal(ui_all$attribs[["tool-grouping"]], "all")

  ui_none <- chat_ui("chat", tool_grouping = "none")
  expect_equal(ui_none$attribs[["tool-grouping"]], "none")

  expect_snapshot(chat_ui("chat", tool_grouping = "all"))
})

test_that("chat_ui() emits and validates show-thinking-after-s", {
  expect_null(chat_ui("chat")$attribs[["show-thinking-after-s"]])
  expect_equal(
    chat_ui("chat", show_thinking_after_s = 10)$attribs[[
      "show-thinking-after-s"
    ]],
    "10"
  )
  expect_equal(
    chat_ui("chat", show_thinking_after_s = -1)$attribs[[
      "show-thinking-after-s"
    ]],
    "-1"
  )

  expect_error(
    chat_ui("chat", show_thinking_after_s = Inf),
    "show_thinking_after_s"
  )
  expect_error(
    chat_ui("chat", show_thinking_after_s = 61),
    "no greater than 60"
  )
})

test_that("chat_ui() renders toolbar_input and footer islands", {
  ui <- chat_ui(
    "chat",
    toolbar_input = htmltools::tags$span("Toolbar input"),
    footer = htmltools::tags$span("Footer")
  )
  html <- as.character(ui)

  expect_match(html, "<shiny-chat-input-toolbar>", fixed = TRUE)
  expect_match(html, "Toolbar input", fixed = TRUE)
  expect_match(html, "<shiny-chat-footer>", fixed = TRUE)
  expect_match(html, "Footer", fixed = TRUE)
})

test_that("chat_ui() errors for an invalid tool_grouping value", {
  expect_snapshot(
    error = TRUE,
    chat_ui("chat", tool_grouping = "invalid")
  )
})

test_that("chat_ui() marks history-owned chats", {
  # The bare attribute holds the composer until the server's first
  # `history_update`.
  expect_true(is.na(chat_ui("chat")$attribs[["data-shinychat-history"]]))
  expect_null(
    chat_ui("chat", history = FALSE)$attribs[["data-shinychat-history"]]
  )
})

test_that("chat_ui() validates history", {
  expect_snapshot(error = TRUE, chat_ui("chat", history = NA))
  expect_snapshot(error = TRUE, chat_ui("chat", history = "yes"))
})

test_that("chat_ui(icon_assistant = FALSE) removes the icon", {
  # FALSE removes the icon: the container carries icon-assistant="".
  ui <- chat_ui("chat", icon_assistant = FALSE)
  expect_equal(ui$attribs[["icon-assistant"]], "")
  expect_match(as.character(ui), 'icon-assistant=""', fixed = TRUE)
})

test_that("chat_ui(icon_assistant = TRUE) omits the icon attribute", {
  ui_true <- chat_ui("chat", icon_assistant = TRUE)
  expect_null(ui_true$attribs[["icon-assistant"]])
  expect_no_match(as.character(ui_true), "icon-assistant", fixed = TRUE)
})

test_that("chat_ui(icon_assistant = NULL) (the default) removes the icon", {
  ui_null <- chat_ui("chat")
  expect_equal(ui_null$attribs[["icon-assistant"]], "")
  expect_match(as.character(ui_null), 'icon-assistant=""', fixed = TRUE)
})

test_that("chat_ui() puts a custom assistant icon on the container only", {
  icon <- htmltools::HTML("<span>ROBOT</span>")
  ui <- chat_ui("chat", icon_assistant = icon)
  expect_match(ui$attribs[["icon-assistant"]], "ROBOT", fixed = TRUE)
  # No static messages: the icon appears only in the container attribute.
  expect_no_match(as.character(ui), "<shiny-chat-message ", fixed = TRUE)
})

test_that("resolve_icon_attr() translates the boolean sentinel", {
  expect_null(resolve_icon_attr(NULL))
  expect_null(resolve_icon_attr(TRUE))
  expect_equal(resolve_icon_attr(FALSE), "")
  expect_equal(resolve_icon_attr("<span>x</span>"), "<span>x</span>")
})

test_that("chat_ui(icon_send = ...) sets the icon-send attribute", {
  ui <- chat_ui("chat", icon_send = htmltools::HTML("<span>UP</span>"))
  expect_equal(ui$attribs[["icon-send"]], "<span>UP</span>")
  expect_match(
    as.character(ui),
    'icon-send="&lt;span&gt;UP&lt;/span&gt;"',
    fixed = TRUE
  )
})

test_that("chat_ui(icon_send = FALSE/NULL) omits the icon-send attribute", {
  for (icon_send in list(NULL, FALSE)) {
    ui <- chat_ui("chat", icon_send = icon_send)
    expect_null(ui$attribs[["icon-send"]])
    expect_no_match(as.character(ui), "icon-send", fixed = TRUE)
  }
})

test_that("chat_ui(icon_send = TRUE) is rejected", {
  expect_error(chat_ui("chat", icon_send = TRUE), "does not accept `TRUE`")
})

test_that("resolve_send_icon_attr() has no blank/FALSE state", {
  expect_null(resolve_send_icon_attr(NULL))
  expect_null(resolve_send_icon_attr(FALSE))
  expect_error(resolve_send_icon_attr(TRUE), "does not accept `TRUE`")
  expect_equal(resolve_send_icon_attr("<span>x</span>"), "<span>x</span>")
})

test_that("chat_append_stream() returns the stream contents as string if all text", {
  local_mocked_bindings(
    chat_append_message = coro::async(function(...) invisible())
  )

  stream <- coro::async_generator(function() {
    for (i in c("Hello", ",", " world", "!")) {
      yield(i)
    }
  })

  p <- chat_append_stream("chat", stream())
  res <- sync(p)

  expect_promise(p, "fulfilled")
  expect_equal(res, "Hello, world!")
})

test_that("chat_append_stream() returns the stream contents as list if not all text", {
  local_mocked_bindings(
    chat_append_message = coro::async(function(...) invisible())
  )

  stream <- coro::async_generator(function() {
    for (i in c("Hello", ",", " world", "!")) {
      yield(ellmer::ContentText(i))
    }
  })

  p <- chat_append_stream("chat", stream())
  res <- sync(p)

  expect_promise(p, "fulfilled")

  expect_true(is.list(res))
  expect_true(every(res, inherits, "ellmer::ContentText"))
  expect_equal(
    paste(map_chr(res, ellmer::contents_text), collapse = ""),
    "Hello, world!"
  )
})

test_that("chat_append_stream() reports a stream that fails before it yields by notification only", {
  messages <- list()
  actions <- list()
  notices <- list()
  local_mocked_bindings(
    chat_append_message = function(
      id,
      msg,
      chunk = TRUE,
      operation = c("append", "replace"),
      icon = NULL,
      session = getDefaultReactiveDomain()
    ) {
      messages[[length(messages) + 1]] <<- list(
        id = id,
        msg = msg,
        chunk = chunk,
        operation = operation
      )
      invisible()
    },
    send_chat_action = function(id, action, ...) {
      actions[[length(actions) + 1L]] <<- action$type
    }
  )
  local_mocked_bindings(
    showNotification = function(ui, ..., type = "message") {
      notices[[length(notices) + 1L]] <<- list(ui = ui, type = type)
      invisible()
    },
    .package = "shiny"
  )
  withr::local_options(shiny.sanitize.errors = TRUE)

  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    # A synchronous generator, the shape `ellmer::Chat$stream_async()` returns:
    # the request runs on first advance, so a provider that rejects the turn
    # outright throws before the coroutine reaches its first `await`.
    stream <- coro::generator(function() {
      stop("boom")
      yield(1)
    })

    p <- chat_append_stream("chat", stream())
    expect_warning(
      res <- tryCatch(sync(p), error = identity),
      regexp = "chat_append_stream"
    )

    expect_promise(p, "rejected")
    expect_equal(conditionMessage(res), "boom")
    expect_s3_class(res, "shiny.silent.error")

    # Only the empty start and end of the display stream: the error is not an
    # extra (or an enlarged) live assistant message.
    expect_length(messages, 2)
    expect_equal(
      map_chr(messages, function(m) as.character(m$chunk)),
      c("start", "end")
    )
    expect_equal(messages[[2]]$msg, list(role = "assistant", content = ""))
    expect_equal(messages[[2]]$operation, "append")
    expect_false(any(grepl(
      "boom|error",
      map_chr(messages, function(m) m$msg$content)
    )))

    # The loading state is cleared and the user is notified, sanitized.
    expect_equal(unlist(actions), "remove_loading")
    expect_length(notices, 1L)
    expect_equal(notices[[1]]$type, "error")
    expect_equal(
      notices[[1]]$ui,
      "An error occurred. Please try again or contact the app author."
    )
  })
})

test_that("chat_append_stream() notifies the actual message when errors are not sanitized", {
  notices <- list()
  local_mocked_bindings(
    chat_append_message = function(...) invisible(),
    send_chat_action = function(...) invisible()
  )
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notices[[length(notices) + 1L]] <<- ui
      invisible()
    },
    .package = "shiny"
  )
  withr::local_options(shiny.sanitize.errors = FALSE)

  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    stream <- coro::generator(function() {
      stop("visible-detail")
      yield(1)
    })
    p <- chat_append_stream("chat", stream())
    expect_warning(tryCatch(sync(p), error = identity), "chat_append_stream")
    expect_equal(notices, list("visible-detail"))
  })
})

test_that("chat_append_stream() handles errors in the stream", {
  local_mocked_bindings(
    chat_append_message = coro::async(function(...) invisible())
  )

  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    stream <- coro::async_generator(function() {
      for (i in 1:3) {
        yield(i)
      }
      stop("boom")
    })

    p <- chat_append_stream("chat", stream())
    expect_warning(
      res <- tryCatch(sync(p), error = identity),
      regexp = 'chat_append_stream'
    )

    expect_promise(p, "rejected")

    expect_s3_class(res, class = c("condition", "error"))
    expect_s3_class(res, class = "shiny.silent.error")
    expect_equal(conditionMessage(res), "boom")
  })
})

# A stream that holds its display open until `finish()` is called, or fails
# with `fail()`. Mirrors a provider stream suspended on a network read.
held_stream <- function() {
  resolve <- NULL
  reject <- NULL
  gate <- promises::promise(function(res, rej) {
    resolve <<- res
    reject <<- rej
  })
  stream <- coro::async_generator(function() {
    await(gate)
    yield("held")
  })
  list(
    stream = stream(),
    finish = function() resolve(NULL),
    fail = function() reject(simpleError("boom"))
  )
}

# Records every message `chat_append_message()` would send, and whether the
# history/bookmark hooks `chat_append_stream()` threads a stream through ran.
local_append_spy <- function(env = parent.frame()) {
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  spy$bookmark <- 0L
  spy$history <- 0L
  local_mocked_bindings(
    chat_append_message = function(id, msg, chunk = TRUE, ...) {
      spy$messages[[length(spy$messages) + 1L]] <- list(
        id = id,
        content = msg$content,
        chunk = chunk
      )
      invisible()
    },
    chat_update_bookmark = function(id, stream_promise, ...) {
      spy$bookmark <- spy$bookmark + 1L
      stream_promise
    },
    chat_history_on_response = function(id, stream_promise, ...) {
      spy$history <- spy$history + 1L
      stream_promise
    },
    .env = env
  )
  spy
}

# Settle `p`, returning its rejection (the second element) or value.
settle <- function(p) {
  tryCatch(sync(p), error = identity)
}

test_that("a second stream is rejected while one is active, then admitted", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    session <- shiny::getDefaultReactiveDomain()
    first <- held_stream()
    p1 <- chat_append_stream("chat", first$stream)
    expect_length(spy$messages, 1L)
    expect_equal(spy$messages[[1]]$chunk, "start")
    expect_equal(c(spy$bookmark, spy$history), c(1L, 1L))

    second <- held_stream()
    p2 <- chat_append_stream("chat", second$stream)
    expect_warning(res <- settle(p2), "was rejected")
    expect_s3_class(res, "shinychat_stream_active")
    expect_s3_class(res, "shiny.silent.error")
    expect_promise(p2, "rejected")
    # Nothing reached the wire, the bookmark, or history for the refusal.
    expect_length(spy$messages, 1L)
    expect_equal(c(spy$bookmark, spy$history), c(1L, 1L))

    first$finish()
    expect_equal(sync(p1), "held")

    third <- held_stream()
    p3 <- chat_append_stream("chat", third$stream)
    expect_length(spy$messages, 4L) # start, chunk, end of the first; then start
    expect_equal(spy$messages[[4]]$chunk, "start")
    third$finish()
    expect_equal(sync(p3), "held")
  })
})

test_that("chat_append() is rejected during an active stream and succeeds after", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    held <- held_stream()
    p <- chat_append_stream("chat", held$stream)
    n <- length(spy$messages)

    rejected <- chat_append("chat", "side-channel notice")
    expect_warning(res <- settle(rejected), "was rejected")
    expect_s3_class(res, "shinychat_stream_active")
    expect_length(spy$messages, n)

    held$finish()
    sync(p)
    n <- length(spy$messages)

    expect_equal(sync(chat_append("chat", "later notice")), "later notice")
    expect_equal(
      vapply(spy$messages[-seq_len(n)], function(m) as.character(m$chunk), ""),
      c("start", "TRUE", "end")
    )
  })
})

test_that("back-to-back complete appends are admitted in one flush", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    p1 <- chat_append("chat", "one")
    p2 <- chat_append("chat", "two")
    expect_equal(sync(p1), "one")
    expect_equal(sync(p2), "two")
    expect_length(spy$messages, 6L)
  })
})

test_that("the reservation is released after every terminal path", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    expect_released <- function() {
      held <- held_stream()
      p <- chat_append_stream("chat", held$stream)
      # A refused append proves the reservation is held; settling the probe
      # proves it is free again.
      expect_warning(
        expect_s3_class(
          settle(chat_append("chat", "x")),
          "shinychat_stream_active"
        ),
        "was rejected"
      )
      held$finish()
      sync(p)
      expect_equal(sync(chat_append("chat", "ok")), "ok")
    }
    expect_released()

    # Fails before the coroutine reaches its first `await`.
    sync_fail <- coro::generator(function() {
      stop("boom")
      yield(1)
    })
    withr::local_options(shiny.sanitize.errors = TRUE)
    expect_warning(
      res <- settle(chat_append_stream("chat", sync_fail())),
      "chat_append_stream"
    )
    expect_s3_class(res, "shiny.silent.error")
    expect_equal(
      sync(chat_append("chat", "after pre-yield")),
      "after pre-yield"
    )

    # Fails after the stream is open.
    held <- held_stream()
    p <- chat_append_stream("chat", held$stream)
    held$fail()
    expect_warning(res <- settle(p), "chat_append_stream")
    expect_equal(conditionMessage(res), "boom")
    expect_equal(sync(chat_append("chat", "after error")), "after error")
  })
})

# bookmark-on-response is wired by chat_restore() (chat_update_bookmark in
# R/chat_restore.R): the doBookmark() fires only after the stream promise
# resolves, so the captured client state is the settled exchange, and
# existing tests only spy on the hook (local_append_spy mocks it out).
test_that("bookmark-on-response captures the settled state after the stream resolves", {
  fx <- new.env(parent = emptyenv())
  fx$release <- NULL
  client <- deterministic_chat(
    reply_for = function(prompt, seq) "streamed reply",
    # Hold the stream open at its tail until the test releases it.
    tail_for = function(seq) {
      promises::promise(function(resolve, reject) {
        fx$release <- resolve
      })
    }
  )

  # MockShinySession's onBookmark() is a no-op and doBookmark() does not run
  # registered callbacks (same technique as bk_session() in
  # test-chat_history_v2_bookmark.R): record the callbacks and drive them.
  calls <- new.env(parent = emptyenv())
  calls$funs <- list()
  session <- shiny::MockShinySession$new()
  assign(
    "onBookmark",
    function(fun) {
      calls$funs <- c(calls$funs, list(fun))
      function() {
        calls$funs <- calls$funs[-length(calls$funs)]
      }
    },
    envir = session
  )
  bookmarked <- list()
  session$doBookmark <- function() {
    state <- new.env(parent = emptyenv())
    state$values <- list()
    for (fun in calls$funs) {
      fun(state)
    }
    bookmarked[[length(bookmarked) + 1L]] <<- state$values
  }

  shiny::withReactiveDomain(session, {
    chat_restore("chat", client, bookmark_on_input = FALSE)
  })

  # An out-of-band stream that stalls at its tail: the display is open and
  # the bookmark must wait for the stream to resolve.
  p <- shiny::withReactiveDomain(session, {
    chat_append("chat", client$stream_async("hi"), session = session)
  })
  deadline <- Sys.time() + 5
  while (is.null(fx$release) && Sys.time() < deadline) {
    later::run_now(0.02)
  }
  expect_false(is.null(fx$release))
  expect_length(bookmarked, 0L)

  fx$release("")
  shiny::withReactiveDomain(session, {
    expect_equal(sync(p), "streamed reply")
  })
  expect_length(bookmarked, 1L)

  # The captured value is client_get_state() output, and it round-trips
  # through client_set_state() into a fresh client holding the full reply.
  expect_equal(bookmarked[[1]]$chat$version, 1)
  fresh <- deterministic_chat()
  client_set_state(fresh, bookmarked[[1]]$chat)
  turns <- fresh$get_turns()
  expect_length(turns, 2L)
  expect_identical(ellmer::contents_text(turns[[1]]), "hi")
  expect_identical(ellmer::contents_text(turns[[2]]), "streamed reply")
})

test_that("a stream whose ownership is revoked releases without display", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    current <- TRUE
    drains <- 0L
    ownership <- list(
      owner = NULL,
      current = function() current,
      set_open = function(open) NULL,
      note_chunk = function() NULL,
      streamed = function() FALSE,
      drained = function(final = NULL) drains <<- drains + 1L
    )
    held <- held_stream()
    p <- chat_append_stream("chat", held$stream, ownership = ownership)

    # Revoked while suspended: the display stream is over, so the next stream
    # is admitted at once, without waiting for the old producer to settle.
    current <- FALSE
    n <- length(spy$messages)
    next_stream <- held_stream()
    p_next <- chat_append_stream("chat", next_stream$stream)
    expect_equal(spy$messages[[n + 1L]]$chunk, "start")

    # The stale producer settles later. It sends nothing, and releasing its
    # own (superseded) token must not free the stream that replaced it.
    n <- length(spy$messages)
    held$finish()
    sync(p)
    expect_identical(drains, 1L)
    expect_length(spy$messages, n)
    expect_warning(
      expect_s3_class(
        settle(chat_append("chat", "x")),
        "shinychat_stream_active"
      ),
      "was rejected"
    )

    next_stream$finish()
    sync(p_next)
    expect_equal(sync(chat_append("chat", "ok")), "ok")
  })
})

test_that("a stale ownership that never settles does not strand the reservation", {
  spy <- local_append_spy()
  shiny::withReactiveDomain(shiny::MockShinySession$new(), {
    current <- TRUE
    drains <- 0L
    ownership <- list(
      owner = NULL,
      current = function() current,
      set_open = function(open) NULL,
      note_chunk = function() NULL,
      streamed = function() FALSE,
      drained = function(final = NULL) drains <<- drains + 1L
    )
    # A synchronous stream whose first read observes the revocation and
    # returns early, before the final chunk.
    stream <- coro::generator(function() {
      current <<- FALSE
      yield("late")
    })
    p <- chat_append_stream("chat", stream(), ownership = ownership)
    expect_null(sync(p))
    expect_identical(drains, 1L)
    expect_equal(sync(chat_append("chat", "ok")), "ok")
  })
})

test_that("the reservation is keyed by the module-namespaced chat id", {
  spy <- local_append_spy()
  session <- shiny::MockShinySession$new()
  a <- session$makeScope("a")
  b <- session$makeScope("b")
  held <- held_stream()
  p <- chat_append_stream("chat", held$stream, session = a)

  # Same id in another module, and the root, are separate chats.
  expect_equal(sync(chat_append("chat", "b", session = b)), "b")
  expect_equal(sync(chat_append("chat", "root", session = session)), "root")
  expect_equal(sync(chat_append("other", "a-other", session = a)), "a-other")

  expect_warning(
    expect_s3_class(
      settle(chat_append("chat", "x", session = a)),
      "shinychat_stream_active"
    ),
    "active"
  )
  held$finish()
  sync(p)
  expect_equal(sync(chat_append("chat", "ok", session = a)), "ok")
})

test_that("chat_server handles string user_input values", {
  local_mocked_bindings(
    chat_restore = function(...) function() invisible(NULL),
    chat_append = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  args_seen <- NULL
  client <- structure(
    list(
      stream_async = function(...) {
        args_seen <<- rlang::list2(...)
        NULL
      },
      last_turn = function() NULL
    ),
    class = "Chat"
  )

  shiny::testServer(
    function(input, output, session) {
      chat_server(
        "chat",
        client,
        history = FALSE,
        session = session
      )
    },
    {
      expect_no_warning(session$setInputs(chat_user_input = "hello"))
      expect_identical(args_seen[[1]], "hello")
      later::run_now(0.05)
      session$flushReact()
    }
  )
})

test_that("chat_server warns when bookmark_on_input is used", {
  local_mocked_bindings(
    chat_restore = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  client <- structure(list(), class = "Chat")

  shiny::testServer(
    function(input, output, session) {
      lifecycle::expect_deprecated(
        chat_server(
          "chat",
          client,
          history = FALSE,
          bookmark_on_input = TRUE,
          session = session
        ),
        "bookmark_on_input"
      )
    },
    {}
  )
})

test_that("chat_server warns when bookmark_on_response is used", {
  local_mocked_bindings(
    chat_restore = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  client <- structure(list(), class = "Chat")

  shiny::testServer(
    function(input, output, session) {
      lifecycle::expect_deprecated(
        chat_server(
          "chat",
          client,
          history = FALSE,
          bookmark_on_response = TRUE,
          session = session
        ),
        "bookmark_on_response"
      )
    },
    {}
  )
})

test_that("chat_append_message() emits segment payloads incl. thinking", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- action
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  chat_append_message(
    "chat",
    list(role = "assistant", content = "hello"),
    chunk = FALSE,
    session = session
  )
  th <- structure("reasoning", class = "shinychat_thinking")
  chat_append_message(
    "chat",
    list(role = "assistant", content = th),
    chunk = TRUE,
    session = session
  )

  msg <- captured[[1]]
  expect_equal(msg$type, "message")
  expect_null(msg$message$content)
  expect_equal(msg$message$segments[[1]]$content, "hello")
  expect_equal(msg$message$segments[[1]]$content_type, "markdown")

  chunk <- captured[[2]]
  expect_equal(chunk$content_type, "thinking")
})

test_that("chat_append_message() non-streaming message carries inline mixed segments", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  req_block <- new_tool_card(
    "tool_request",
    request_id = "req-1",
    tool_name = "get_weather",
    intent = "Check weather",
    arguments = '{"location": "NYC"}'
  )
  res_block <- structure(
    list(
      type = "tool_result",
      version = 1L,
      request_id = "req-1",
      tool_name = "get_weather",
      status = "success",
      value = "Sunny, 72F",
      value_type = "markdown"
    ),
    class = c("shinychat_tool_result", "shinychat_block")
  )

  result <- withVisible(chat_append_message(
    "chat",
    list(
      role = "assistant",
      content = list("Hello ", req_block, " world ", res_block)
    ),
    chunk = FALSE,
    session = session
  ))
  expect_identical(result, list(value = NULL, visible = FALSE))

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  expect_equal(msg$message$role, "assistant")

  segments <- msg$message$segments
  expect_length(segments, 4)

  expect_equal(segments[[1]]$content, "Hello ")
  expect_equal(segments[[1]]$content_type, "markdown")

  expect_equal(segments[[2]]$type, "tool_request")
  expect_equal(segments[[2]]$request_id, "req-1")
  expect_equal(segments[[2]]$tool_name, "get_weather")

  expect_equal(segments[[3]]$content, " world ")
  expect_equal(segments[[3]]$content_type, "markdown")

  expect_equal(segments[[4]]$type, "tool_result")
  expect_equal(segments[[4]]$request_id, "req-1")
  expect_equal(segments[[4]]$status, "success")
  expect_equal(segments[[4]]$value, "Sunny, 72F")
})

test_that("chat_append_message() streaming emits chunk_start, interleaved chunk/block_insert, chunk_end", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  req_block <- new_tool_card(
    "tool_request",
    request_id = "req-s1",
    tool_name = "search",
    intent = "Search",
    arguments = '{"q": "shiny"}'
  )
  res_block <- structure(
    list(
      type = "tool_result",
      version = 1L,
      request_id = "req-s1",
      tool_name = "search",
      status = "success",
      value = "Found 3 results",
      value_type = "markdown"
    ),
    class = c("shinychat_tool_result", "shinychat_block")
  )

  chat_append_message(
    "chat",
    list(
      role = "assistant",
      content = list("Starting ", req_block)
    ),
    chunk = "start",
    session = session
  )

  chat_append_message(
    "chat",
    list(
      role = "assistant",
      content = list(" processing ", res_block)
    ),
    chunk = TRUE,
    session = session
  )

  chat_append_message(
    "chat",
    list(role = "assistant", content = list(" done")),
    chunk = "end",
    session = session
  )

  expect_equal(captured[[1]]$action$type, "chunk_start")
  expect_equal(captured[[1]]$action$message$role, "assistant")
  expect_length(captured[[1]]$action$message$segments, 2)
  expect_equal(captured[[1]]$action$message$segments[[1]]$content, "Starting ")
  expect_equal(captured[[1]]$action$message$segments[[2]]$type, "tool_request")

  expect_equal(captured[[2]]$action$type, "chunk")
  expect_equal(captured[[2]]$action$content, " processing ")
  expect_equal(captured[[2]]$action$content_type, "markdown")

  expect_equal(captured[[3]]$action$type, "block_insert")
  expect_equal(captured[[3]]$action$block$type, "tool_result")
  expect_equal(captured[[3]]$action$block$request_id, "req-s1")

  expect_equal(captured[[4]]$action$type, "chunk")
  expect_equal(captured[[4]]$action$content, " done")

  expect_equal(captured[[5]]$action$type, "chunk_end")
})

test_that("chat_append_message() replace with block content wipes before re-emitting parts", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  res_block <- structure(
    list(
      type = "tool_result",
      version = 1L,
      request_id = "req-r1",
      tool_name = "search",
      status = "success",
      value = "Found 3 results",
      value_type = "markdown"
    ),
    class = c("shinychat_tool_result", "shinychat_block")
  )

  chat_append_message(
    "chat",
    list(
      role = "assistant",
      content = list("Before ", res_block, " After")
    ),
    chunk = TRUE,
    operation = "replace",
    session = session
  )

  expect_equal(captured[[1]]$action$type, "chunk")
  expect_equal(captured[[1]]$action$operation, "replace")
  expect_equal(captured[[1]]$action$content, "")

  expect_equal(captured[[2]]$action$type, "chunk")
  expect_equal(captured[[2]]$action$operation, "append")
  expect_equal(captured[[2]]$action$content, "Before ")

  expect_equal(captured[[3]]$action$type, "block_insert")
  expect_equal(captured[[3]]$action$block$type, "tool_result")

  expect_equal(captured[[4]]$action$type, "chunk")
  expect_equal(captured[[4]]$action$operation, "append")
  expect_equal(captured[[4]]$action$content, " After")
})

test_that("chat_append_message() block-level html deps are session-processed and on the block", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  dep <- htmltools::htmlDependency(
    name = "block-test-dep",
    version = "2.0.0",
    src = ".",
    script = "test.js"
  )

  res_block <- structure(
    list(
      type = "tool_result",
      version = 1L,
      request_id = "req-d1",
      tool_name = "compute",
      status = "success",
      value = "42",
      value_type = "markdown"
    ),
    class = c("shinychat_tool_result", "shinychat_block")
  )
  attr(res_block, "shinychat_html_deps") <- list(dep)

  chat_append_message(
    "chat",
    list(role = "assistant", content = res_block),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")

  block_seg <- msg$message$segments[[1]]
  expect_equal(block_seg$type, "tool_result")
  expect_false(is.null(block_seg$html_deps))
  dep_names <- vapply(block_seg$html_deps, function(d) d$name, character(1))
  expect_true("block-test-dep" %in% dep_names)

  expect_false(is.null(captured[[1]]$html_deps))
  env_dep_names <- vapply(
    captured[[1]]$html_deps,
    function(d) d$name,
    character(1)
  )
  expect_true("block-test-dep" %in% env_dep_names)

  expect_null(attr(block_seg, "shinychat_html_deps"))
})

test_that("chat_append_message() non-string HTML content deps are session-processed (no raw dep objects, no duplicates)", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  dep <- htmltools::htmlDependency(
    name = "island-test-dep",
    version = "1.0.0",
    src = ".",
    script = "island.js"
  )

  content <- htmltools::div("trusted HTML", dep)
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")

  segments <- msg$message$segments
  block_seg <- segments[[which(vapply(
    segments,
    function(s) identical(s$type, "html_block"),
    logical(1)
  ))]]
  expect_equal(block_seg$type, "html_block")
  expect_false(is.null(block_seg$html_deps))

  expect_false(is.null(captured[[1]]$html_deps))

  all_deps <- c(block_seg$html_deps, captured[[1]]$html_deps)

  is_raw_dep <- vapply(
    all_deps,
    function(d) {
      "html_dependency" %in% class(d)
    },
    logical(1)
  )
  expect_false(any(is_raw_dep))

  dep_names <- vapply(all_deps, function(d) d$name, character(1))
  expect_true("island-test-dep" %in% dep_names)

  expect_equal(sum(dep_names == "island-test-dep"), 2L)
  expect_equal(
    sum(
      vapply(block_seg$html_deps, function(d) d$name, character(1)) ==
        "island-test-dep"
    ),
    1L
  )
  expect_equal(
    sum(
      vapply(captured[[1]]$html_deps, function(d) d$name, character(1)) ==
        "island-test-dep"
    ),
    1L
  )

  expect_null(attr(block_seg, "shinychat_html_deps"))
})

test_that("chat_append_message() emits web_search and web_search_results blocks as segments", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  search_block <- new_web_block("web_search", query = "shinychat docs")
  results_block <- new_web_block(
    "web_search_results",
    sources = list(list(url = "https://example.com", title = "Example"))
  )

  chat_append_message(
    "chat",
    list(
      role = "assistant",
      content = list("Searching... ", search_block, results_block)
    ),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 3)

  expect_equal(segments[[1]]$content, "Searching... ")
  expect_equal(segments[[1]]$content_type, "markdown")

  expect_equal(segments[[2]]$type, "web_search")
  expect_equal(segments[[2]]$version, 1L)
  expect_equal(segments[[2]]$query, "shinychat docs")

  expect_equal(segments[[3]]$type, "web_search_results")
  expect_equal(segments[[3]]$version, 1L)
  expect_length(segments[[3]]$sources, 1L)
  expect_equal(segments[[3]]$sources[[1]]$url, "https://example.com")
})

test_that("chat_append_message() emits web_fetch block as segment", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  fetch_block <- new_web_block(
    "web_fetch",
    url = "https://example.com",
    status = "success"
  )

  chat_append_message(
    "chat",
    list(role = "assistant", content = fetch_block),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 1)
  expect_equal(segments[[1]]$type, "web_fetch")
  expect_equal(segments[[1]]$version, 1L)
  expect_equal(segments[[1]]$url, "https://example.com")
  expect_equal(segments[[1]]$status, "success")
})

test_that("chat_append_message() streaming emits block_insert for web blocks", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  search_block <- new_web_block("web_search", query = "test")

  chat_append_message(
    "chat",
    list(role = "assistant", content = list(search_block, " done")),
    chunk = "end",
    session = session
  )

  expect_equal(captured[[1]]$action$type, "block_insert")
  expect_equal(captured[[1]]$action$block$type, "web_search")
  expect_equal(captured[[1]]$action$block$query, "test")

  expect_equal(captured[[2]]$action$type, "chunk")
  expect_equal(captured[[2]]$action$content, " done")

  expect_equal(captured[[3]]$action$type, "chunk_end")
})

test_that("chat_append_message() non-string HTML tag produces html_block segment", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::div("Hello world")
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 1)

  expect_equal(segments[[1]]$type, "html_block")
  expect_equal(segments[[1]]$version, 1L)
  expect_match(segments[[1]]$content, "Hello world", fixed = TRUE)
  expect_match(segments[[1]]$content, "<div", fixed = TRUE)
})

test_that("chat_append_message() React element stays as string html segment", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::tag(
    "shiny-custom",
    list(`data-shinychat-react` = NA, "content")
  )
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 1)

  expect_null(segments[[1]]$type)
  expect_equal(segments[[1]]$content_type, "html")
  expect_match(segments[[1]]$content, "shiny-custom", fixed = TRUE)
})

test_that("chat_append_message() mixed tag list produces html_block + string segments", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::tagList(
    htmltools::tag("shiny-react-thing", list(`data-shinychat-react` = NA)),
    htmltools::div("trusted HTML")
  )
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 2)

  expect_null(segments[[1]]$type)
  expect_equal(segments[[1]]$content_type, "html")
  expect_match(segments[[1]]$content, "shiny-react-thing", fixed = TRUE)

  expect_equal(segments[[2]]$type, "html_block")
  expect_equal(segments[[2]]$version, 1L)
  expect_match(segments[[2]]$content, "trusted HTML", fixed = TRUE)
})

test_that("chat_append_message() mixed tagList homogenizes to one escaped html_block", {
  # tagList() content is an HTML container: the bare string is an escaped
  # text node, NOT a markdown segment — matching every shipped release's
  # behavior. To mix markdown and UI in one message, use list() content.
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::tagList("**markdown** and <i>raw</i>", tags$b("html"))
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 1)

  # A single trusted html_block; the bare string is HTML-escaped inside it
  # (executable HTML is neutralized, markdown is not processed).
  expect_equal(segments[[1]]$type, "html_block")
  expect_equal(segments[[1]]$version, 1L)
  expect_match(
    segments[[1]]$content,
    "**markdown** and &lt;i&gt;raw&lt;/i&gt;",
    fixed = TRUE
  )
  expect_match(segments[[1]]$content, "<b>html</b>", fixed = TRUE)
})

test_that("chat_append_message() tagList (HTML container) vs list (segment list) differ by contract", {
  # tagList("**md**", tag): bare string is an escaped text node inside a
  # single html_block. list("**md**", tag): bare string is a markdown
  # segment. The container declares the semantics.
  capture_segments <- function(content) {
    captured <- list()
    local_mocked_bindings(
      send_chat_action = function(id, action, html_deps = NULL, session) {
        captured[[length(captured) + 1]] <<- list(
          action = action,
          html_deps = html_deps
        )
        invisible()
      }
    )
    session <- shiny::MockShinySession$new()
    chat_append_message(
      "chat",
      list(role = "assistant", content = content),
      chunk = FALSE,
      session = session
    )
    captured[[1]]$action$message$segments
  }

  taglist_segments <- capture_segments(
    htmltools::tagList("**md**", tags$b("x"))
  )
  list_segments <- capture_segments(
    list("**md**", tags$b("x"))
  )

  # tagList: one html_block with the string escaped inside
  expect_length(taglist_segments, 1)
  expect_equal(taglist_segments[[1]]$type, "html_block")
  expect_match(taglist_segments[[1]]$content, "**md**", fixed = TRUE)

  # list: markdown string segment + html_block
  expect_length(list_segments, 2)
  expect_null(list_segments[[1]]$type)
  expect_equal(list_segments[[1]]$content, "**md**")
  expect_equal(list_segments[[1]]$content_type, "markdown")
  expect_equal(list_segments[[2]]$type, "html_block")
})

test_that("build_wire_segments() coalesces adjacent bare strings with a paragraph break", {
  # Direct concatenation is unsafe at a markdown seam ("text" + "# Title"
  # fuses); adjacent markdown strings join with "\n\n", matching
  # coalesce_content_strings() and Python's _parts_to_segments().
  block <- structure(
    list(
      type = "tool_result",
      version = 1L,
      request_id = "req-1",
      tool_name = "get_weather",
      status = "success",
      value = "Sunny",
      value_type = "markdown"
    ),
    class = c("shinychat_tool_result", "shinychat_block")
  )

  segments <- build_wire_segments(list("# Title", "body text"), NULL)$segments
  expect_length(segments, 1)
  expect_equal(segments[[1]]$content, "# Title\n\nbody text")
  expect_equal(segments[[1]]$content_type, "markdown")

  # Blocks bound the coalescing: strings on either side stay separate.
  segments <- build_wire_segments(list("a", block, "b"), NULL)$segments
  expect_length(segments, 3)
  expect_equal(segments[[1]]$content, "a")
  expect_equal(segments[[2]]$type, "tool_result")
  expect_equal(segments[[3]]$content, "b")

  # A markdown string does not coalesce onto an html island residual.
  segments <- build_wire_segments(
    list(htmltools::HTML("<b>x</b>"), "after"),
    NULL
  )$segments
  expect_length(segments, 2)
  expect_equal(segments[[1]]$type, "html_block")
  expect_equal(segments[[2]]$content, "after")
  expect_equal(segments[[2]]$content_type, "markdown")
})

test_that("build_html_island_segments_static() splits react islands and lifts deps", {
  dep <- htmltools::htmlDependency("testdep-static", "1.0.0", "")
  react_tag <- tags$div("react", `data-shinychat-react` = NA)
  content <- tagList(tags$div("before", dep), react_tag, tags$div("after"))

  result <- build_html_island_segments_static(content)

  types <- vapply(
    result$segments,
    function(seg) seg[["type"]] %||% "html",
    character(1)
  )
  expect_equal(types, c("html_block", "html", "html_block"))
  expect_equal(result$segments[[2]]$content_type, "html")
  expect_match(
    result$segments[[2]]$content,
    "data-shinychat-react",
    fixed = TRUE
  )

  # Deps are returned alongside, not serialized onto the block.
  expect_true(
    "testdep-static" %in% vapply(result$deps, function(d) d$name, character(1))
  )
  expect_null(attr(result$segments[[1]], "shinychat_html_deps"))
})

test_that("chat_append_message() mixed tagList renders all children in one html_block", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  # tag, then bare string, then tag — all render into a single html_block
  # in source order
  content <- htmltools::tagList(
    tags$div("first"),
    "**middle**",
    tags$span("last")
  )
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  segments <- captured[[1]]$action$message$segments
  expect_length(segments, 1)
  expect_equal(segments[[1]]$type, "html_block")

  block <- segments[[1]]$content
  expect_match(block, "<div>first</div>", fixed = TRUE)
  expect_match(block, "**middle**", fixed = TRUE)
  expect_match(block, "<span>last</span>", fixed = TRUE)
  expect_true(
    regexpr("<div>first</div>", block, fixed = TRUE) <
      regexpr("**middle**", block, fixed = TRUE) &&
      regexpr("**middle**", block, fixed = TRUE) <
        regexpr("<span>last</span>", block, fixed = TRUE)
  )
})

test_that("chat_append_message() htmltools::HTML() string becomes an html_block", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::HTML("<p>raw html</p>")
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = FALSE,
    session = session
  )

  expect_length(captured, 1)
  msg <- captured[[1]]$action
  expect_equal(msg$type, "message")
  segments <- msg$message$segments
  expect_length(segments, 1)

  expect_equal(segments[[1]]$type, "html_block")
  expect_equal(segments[[1]]$version, 1L)
  expect_match(segments[[1]]$content, "<p>raw html</p>", fixed = TRUE)
})

test_that("chat_append_message() streaming emits block_insert for html_block", {
  captured <- list()
  local_mocked_bindings(
    send_chat_action = function(id, action, html_deps = NULL, session) {
      captured[[length(captured) + 1]] <<- list(
        action = action,
        html_deps = html_deps
      )
      invisible()
    }
  )
  session <- shiny::MockShinySession$new()

  content <- htmltools::div("block content")
  chat_append_message(
    "chat",
    list(role = "assistant", content = content),
    chunk = "end",
    session = session
  )

  expect_equal(captured[[1]]$action$type, "block_insert")
  expect_equal(captured[[1]]$action$block$type, "html_block")
  expect_match(
    captured[[1]]$action$block$content,
    "block content",
    fixed = TRUE
  )

  expect_equal(captured[[2]]$action$type, "chunk_end")
})

test_that("chat_server() exposes a failed response until the next succeeds", {
  local_mocked_bindings(
    chat_restore = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  session <- shiny::MockShinySession$new()

  client <- mock_chat_client()
  attempts <- 0
  client$stream_async <- function(...) {
    attempts <<- attempts + 1
    if (attempts == 1) {
      stop("boom")
    }
    "recovered"
  }

  # Driven against a session we keep open, since settling an ExtendedTask and
  # then letting `testServer()` tear its session down leaks an unhandled
  # rejection.
  mod <- shiny::withReactiveDomain(session, {
    chat_server("chat", client, history = FALSE, session = session)
  })

  shiny::withReactiveDomain(session, {
    expect_null(shiny::isolate(mod$last_error()))

    suppressWarnings({
      session$setInputs(chat_user_input = "hi")

      deadline <- Sys.time() + 5
      while (
        is.null(shiny::isolate(mod$last_error())) && Sys.time() < deadline
      ) {
        later::run_now(0.05)
        session$flushReact()
      }
    })

    expect_false(is.null(shiny::isolate(mod$last_error())))
    expect_equal(shiny::isolate(mod$status()), "idle")
    expect_equal(conditionMessage(shiny::isolate(mod$last_error())), "boom")

    session$setInputs(chat_user_input = "retry")

    deadline <- Sys.time() + 5
    while (
      (!is.null(shiny::isolate(mod$last_error())) ||
        shiny::isolate(mod$status()) != "idle") &&
        Sys.time() < deadline
    ) {
      later::run_now(0.05)
      session$flushReact()
    }

    # Allow the ExtendedTask's finally callback to settle before teardown.
    later::run_now(0.05)
    session$flushReact()

    expect_equal(attempts, 2)
    expect_equal(shiny::isolate(mod$status()), "idle")
    expect_null(shiny::isolate(mod$last_error()))
  })
})

test_that("chat_ui(messages = ) is removed", {
  expect_error(
    chat_ui("chat", messages = list("Foo", "Bar")),
    class = "lifecycle_error_deprecated"
  )
  expect_error(
    chat_ui("chat", messages = NULL),
    class = "lifecycle_error_deprecated"
  )
  expect_snapshot(error = TRUE, chat_ui("chat", messages = list("Foo")))
})

test_that("page_chat(messages = ) and chat_mod_ui(messages = ) are removed", {
  expect_error(
    page_chat("Assistant", messages = "Hi!"),
    class = "lifecycle_error_deprecated"
  )
  expect_error(
    page_chat("Assistant", messages = NULL),
    class = "lifecycle_error_deprecated"
  )
  expect_error(
    suppressWarnings(chat_mod_ui("chat", messages = list("Hi!"))),
    class = "lifecycle_error_deprecated"
  )
})
