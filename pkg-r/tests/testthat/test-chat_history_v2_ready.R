# `chat$history$on_ready()`: dispatch after the initial history decision.
#
# Python: tests/test_history_ready.py holds the same matrix over the
# decorator form. R's initial decision for a string scope completes
# synchronously during chat_server(), while `chat$history$on_ready()`
# registers after it returns, so the owner schedules its dispatch for the
# end of the flush that finished the decision and sees those registrations.
# A deferred scope decides inside a flush and dispatches at its end — the
# same boundary that dispatches `on_restore` values.

skip_if_not_installed("ellmer")

# Messages a node displays, as `role: text` strings, in order.
ready_display <- function(node) {
  vapply(
    node$messages,
    function(message) {
      paste0(message$role, ": ", message$segments[[1]]$content)
    },
    character(1)
  )
}

ready_latest_update <- function(spy) {
  updates <- Filter(
    function(action) identical(action$type, "history_update"),
    wire_actions(spy)
  )
  tail(updates, 1)[[1]]
}

test_that("on_ready fires once, after admission opens and the greeting runs", {
  store <- LoggingStore$new()
  events <- character()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    greeting = function(client) {
      events <<- c(events, "greeting")
      "Hello!"
    },
    {
      owner <- resolve_history_owner(session, "chat")
      ready_seen <- list()
      restore_calls <- list()
      chat$history$on_ready(function(ready) {
        events <<- c(events, "ready")
        ready_seen <<- c(ready_seen, list(ready))
      })
      chat$history$on_restore(function(values) {
        restore_calls <<- c(restore_calls, list(values))
      })
      # Registration is safe while the decision is still pending.
      expect_false(owner$ready())
      expect_length(ready_seen, 0L)
      session$setInputs(chat_history_browser_token = "tok")
      wait_for(session, function() length(ready_seen) == 1L)
      ready <- ready_seen[[1]]
      expect_identical(class(ready), "shinychat_history_ready")
      expect_false(ready$restored)
      expect_false(ready$read_only)
      expect_null(ready$conversation_id)
      # The greeting ran before ready, and a fresh chat never calls
      # on_restore.
      expect_identical(events, c("greeting", "ready"))
      expect_length(restore_calls, 0L)
      # The initial decision only: more flushes and New chat don't refire.
      session$flushReact()
      owner$new_chat()
      session$flushReact()
      expect_length(ready_seen, 1L)
    }
  )
})

test_that("on_ready registered after chat_server() returns still fires", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    # The string scope's decision completed during chat_server(); a
    # callback registered afterwards must still see the ready event.
    expect_true(owner$ready())
    seen <- list()
    chat$history$on_ready(function(ready) seen <<- c(seen, list(ready)))
    expect_length(seen, 0L)
    session$flushReact()
    expect_length(seen, 1L)
    expect_false(seen[[1]]$restored)
    expect_false(seen[[1]]$read_only)
    expect_null(seen[[1]]$conversation_id)
  })
})

test_that("a restored conversation fires on_ready with its conversation id", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  rec_id <- seed_saved_conversation(store, partition)
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      seen <- list()
      chat$history$on_ready(function(ready) seen <<- c(seen, list(ready)))
      session$setInputs(chat_history_current_id = rec_id)
      wait_for(session, function() length(seen) == 1L)
      ready <- seen[[1]]
      expect_true(ready$restored)
      expect_false(ready$read_only)
      expect_identical(ready$conversation_id, rec_id)
    }
  )
})

test_that("a read-only restore fires on_ready with read_only", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  rec_id <- seed_saved_conversation(store, partition)
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      seen <- list()
      chat$history$on_restore(function(values) stop("app state is gone"))
      chat$history$on_ready(function(ready) seen <<- c(seen, list(ready)))
      expect_warning(
        session$setInputs(chat_history_current_id = rec_id),
        "Could not restore app values"
      )
      wait_for(session, function() length(seen) == 1L)
      ready <- seen[[1]]
      # The restored conversation stays browsable but cannot be continued;
      # ready fires and the callback decides what to do.
      expect_true(ready$restored)
      expect_true(ready$read_only)
      expect_identical(ready$conversation_id, rec_id)
      # The same signal the wire publishes as active_read_only.
      expect_true(ready_latest_update(spy)$active_read_only)
    }
  )
})

test_that("a failed initial restore that recovers fires on_ready once, fresh", {
  store <- LoggingStore$new()
  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications <<- c(notifications, title)
  })
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      seen <- list()
      chat$history$on_ready(function(ready) seen <<- c(seen, list(ready)))
      session$setInputs(chat_history_current_id = "c_missing")
      wait_for(session, function() length(seen) == 1L)
      # The recovered fresh chat is the initial decision, so the context is
      # a fresh one and it fired exactly once.
      ready <- seen[[1]]
      expect_false(ready$restored)
      expect_false(ready$read_only)
      expect_null(ready$conversation_id)
      expect_true(owner$ready())
      # The failure was reported to the app as a notification.
      expect_identical(
        unlist(notifications),
        "Could not restore conversation"
      )
    }
  )
})

test_that("an on_ready callback error warns and later callbacks still run", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    {
      seen <- list()
      chat$history$on_ready(function(ready) stop("seeding failed"))
      chat$history$on_ready(function(ready) seen <<- c(seen, list(ready)))
      expect_warning(
        session$setInputs(chat_history_browser_token = "tok"),
        "Could not run the history on_ready callback"
      )
      expect_length(seen, 1L)
      expect_true(resolve_history_owner(session, "chat")$ready())
    }
  )
})

test_that("an on_ready callback can read reactives and append without session=", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    {
      seen <- list()
      chat$history$on_ready(function(ready) {
        seen$ran <<- TRUE
        # A reactive read works without erroring the callback.
        seen$id <<- shiny::isolate(chat$history$conversation_id())
        # The session comes from the reactive domain, not an argument.
        sync(chat_append("chat", "seeded by ready"))
      })
      session$setInputs(chat_history_browser_token = "tok")
      wait_for(session, function() isTRUE(seen$ran))
      expect_null(seen$id)
      wait_for(session, function() length(store$puts) >= 1L)
    }
  )
})

test_that("appends and a root stream are admitted after ready; nothing earlier is replayed", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    {
      owner <- resolve_history_owner(session, "chat")
      # Before the decision, a complete append is displayed but not saved.
      sync(chat_append("chat", "too early", session = session))
      expect_length(store$puts, 0L)
      chat$history$on_ready(function(ready) NULL)
      session$setInputs(chat_history_browser_token = "tok")
      wait_for(session, function() owner$ready())
      # The decision did not replay the append it dropped.
      expect_length(store$puts, 0L)

      # After ready, a complete append lands on a durable inputless root.
      sync(chat_append("chat", "seeded by ready", session = session))
      wait_for(session, function() length(store$puts) >= 1L)
      root <- store$puts[[1]]
      expect_identical(root$active_leaf, "n_0000")
      expect_null(root$nodes$n_0000$input)
      expect_identical(
        ready_display(root$nodes$n_0000),
        "assistant: seeded by ready"
      )

      # A root stream started after ready is recorded when it ends.
      sync(chat_append(
        "chat",
        coro::generator(function() {
          for (chunk in c("streamed ", "seed")) {
            yield(promises::promise_resolve(chunk))
          }
        })(),
        session = session
      ))
      wait_for(session, function() length(store$puts) >= 2L)
      record <- store$puts[[length(store$puts)]]
      expect_identical(
        ready_display(record$nodes[[record$active_leaf]]),
        "assistant: streamed seed"
      )
    }
  )
})
