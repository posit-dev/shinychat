# A real `ellmer::Chat` over a mocked transport, never a live provider.
#
# Only ellmer's `chat_perform()` is replaced: it returns an async generator
# that reads items the test pushes, and stops when the request's stream
# controller is cancelled, as ellmer's real transport does. Everything above
# it is ellmer's own: `stream_async()`, the `TurnAccumulator` that adds and
# finalizes the `AssistantPartialTurn`, controller reset, and turn storage.
#
# Items: `push(chunk)` delivers one OpenAI-compatible chunk, `wake()` makes
# the pending read re-check the controller (the real transport's poll tick),
# `finish()` ends the response and `fail(error)` makes it fail.
ellmer_transport <- function(env = parent.frame()) {
  state <- new.env(parent = emptyenv())
  state$queue <- list()
  state$waiter <- NULL
  state$requests <- list()
  state$controllers <- list()
  wake_item <- new.env(parent = emptyenv())
  done_item <- new.env(parent = emptyenv())

  deliver <- function(item) {
    if (!is.null(state$waiter)) {
      resolve <- state$waiter
      state$waiter <- NULL
      resolve(item)
    } else {
      state$queue[[length(state$queue) + 1L]] <- item
    }
    invisible()
  }
  pull <- function() {
    if (length(state$queue)) {
      item <- state$queue[[1L]]
      state$queue <- state$queue[-1L]
      return(promises::promise_resolve(item))
    }
    promises::promise(function(resolve, reject) state$waiter <- resolve)
  }
  perform <- function(
    provider,
    model,
    mode,
    turns,
    tools = NULL,
    type = NULL,
    otel_span = NULL,
    controller = NULL
  ) {
    state$requests[[length(state$requests) + 1L]] <- turns
    state$controllers[[length(state$controllers) + 1L]] <- controller
    coro::async_generator(function() {
      repeat {
        if (!is.null(controller) && controller$cancelled) {
          break
        }
        item <- await(pull())
        if (identical(item, done_item)) {
          break
        }
        if (identical(item, wake_item)) {
          next
        }
        if (inherits(item, "condition")) {
          stop(item)
        }
        yield(item)
      }
    })()
  }
  testthat::local_mocked_bindings(
    chat_perform = perform,
    .package = "ellmer",
    .env = env
  )
  client <- ellmer::chat_openai_compatible(
    base_url = "https://transport.invalid/v1",
    credentials = function() "unused",
    model = "mock"
  )
  list(
    client = client,
    state = state,
    requests = function() state$requests,
    push = function(text) {
      deliver(list(choices = list(list(delta = list(content = text)))))
    },
    wake = function() deliver(wake_item),
    # Whether the consumer has pulled again and is waiting for the next item.
    idle = function() !is.null(state$waiter),
    finish = function() {
      deliver(list(
        choices = list(list(
          delta = list(content = ""),
          finish_reason = "stop"
        )),
        usage = list(prompt_tokens = 1, completion_tokens = 1)
      ))
      deliver(done_item)
    },
    fail = function(error) deliver(error)
  )
}

turn_texts <- function(turns) {
  vapply(turns, function(turn) turn@text, "")
}
