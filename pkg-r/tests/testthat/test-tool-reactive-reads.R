# Regression tests for issue #475: a tool that reads a reactive value while
# `chat_server()` streams a response (or a greeting) must get a snapshot
# instead of an error.
#
# `chat_server()` runs both the response stream (`append_stream_task`) and an
# LLM-generated greeting stream (`greeting_stream_task`) inside a
# `shiny::ExtendedTask`, which masks the reactive context (sets it to `NULL`)
# for the task's body. ellmer streams via chained `promises` (through
# `coro`), and each `promises::then()` callback re-enters whatever reactive
# context was active when it was *registered* -- which, without the fix
# below, is the masked `NULL` context from `ExtendedTask`. That masking
# therefore follows the whole chain, not just the synchronous call, so any
# reactive read anywhere in the stream -- including deep inside ellmer's own
# tool-invocation, several promise hops later -- fails with "Can't access
# reactive value ... outside of reactive consumer." A hand-written
# `observeEvent()` + `client$stream_async()` + `chat_append()` app was never
# affected, because its promise chain is registered under the *real* observer
# context, not a masked one.
#
# The fix wraps each task's body in `shiny::isolate()`, so the context
# captured at registration time -- and therefore every later `then()` in the
# chain -- is isolate's throwaway `Context` instead of `NULL`: reads succeed
# as snapshots, and (as before) take no dependency.

# A minimal env-based ellmer::Chat stand-in with a settable `stream_async`,
# mirroring `helper-mock-chat.R`'s `mock_chat_client()` but kept local to
# avoid depending on which same-named helper another test file's top-level
# code last left installed (see test-greeting.R, which redefines
# `mock_chat_client` for its own purposes).
tool_reads_mock_client <- function(turns = list()) {
  stored_turns <- turns
  obj <- list2env(
    list(
      conversation_id = NULL,
      get_turns = function() stored_turns,
      set_turns = function(value) {
        stored_turns <<- value
        invisible(obj)
      },
      get_tools = function() list(),
      set_tools = function(tools) invisible(NULL),
      get_system_prompt = function() NULL,
      set_system_prompt = function(prompt) invisible(NULL),
      get_provider = function() mock_provider(),
      get_model = function() "mock-model",
      clone = function() tool_reads_mock_client(stored_turns),
      last_turn = function() {
        if (length(stored_turns) > 0) {
          stored_turns[[length(stored_turns)]]
        } else {
          NULL
        }
      }
    ),
    parent = emptyenv()
  )
  class(obj) <- c("Chat", "R6")
  obj
}

# Pump the event loop and `session`'s reactive flush until `done()` is TRUE
# or `timeout` elapses (`wait_until()` in helper-sync.R doesn't flush
# reactives, which a `chat_server()`-driven ExtendedTask needs).
pump_until <- function(session, done, timeout = 5) {
  deadline <- Sys.time() + timeout
  while (!isTRUE(done()) && Sys.time() < deadline) {
    later::run_now(0.05)
    session$flushReact()
  }
}

test_that("chat_server() lets a response stream read a reactive input value", {
  local_mocked_bindings(
    chat_restore = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  session <- shiny::MockShinySession$new()
  session$setInputs(n = 42)

  read_value <- NULL
  read_error <- NULL

  # Stands in for ellmer invoking a registered tool mid-stream -- a real
  # tool commonly reads current app state the same way.
  stream_gen <- coro::generator(function() {
    yield("Let me check.\n\n")
    tryCatch(
      read_value <<- session$input$n,
      error = function(e) read_error <<- e
    )
    yield(paste0("You picked: ", read_value))
  })

  client <- tool_reads_mock_client()
  client$stream_async <- function(...) stream_gen()

  mod <- shiny::withReactiveDomain(session, {
    chat_server("chat", client, history = FALSE, session = session)
  })

  shiny::withReactiveDomain(session, {
    session$setInputs(chat_user_input = "hi")
    pump_until(session, function() shiny::isolate(mod$status()) == "idle")
  })

  expect_null(read_error)
  expect_identical(read_value, 42)
})

test_that("chat_server() lets an LLM-generated greeting stream read a reactive input value", {
  local_mocked_bindings(
    chat_restore = function(...) invisible(NULL),
    send_chat_action = function(...) invisible(NULL)
  )

  session <- shiny::MockShinySession$new()
  session$setInputs(n = 7)

  read_value <- NULL
  read_error <- NULL

  gen <- coro::async_generator(function() {
    yield("Hi")
    tryCatch(
      read_value <<- session$input$n,
      error = function(e) read_error <<- e
    )
    yield(paste0(" - you picked ", read_value))
  })

  client <- tool_reads_mock_client()
  greeting <- function() chat_greeting(gen())

  shiny::withReactiveDomain(session, {
    chat_server(
      "chat",
      client,
      greeting = greeting,
      history = FALSE,
      session = session
    )
    session$setInputs(chat_greeting_requested = 1L)
    pump_until(session, function() !is.null(read_value) || !is.null(read_error))
  })

  expect_null(read_error)
  expect_identical(read_value, 7)
})
