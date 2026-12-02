test_that("switching captures only the model and restore dispatches saved values", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  saved <- list()
  state <- new.env()
  state$value <- "saved A"

  with_hist_v2_chat(
    client,
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      chat$history$on_restore(function(values) state$restored <- values)
      submit_chat_input(session, "A")
      wait_for(session, function() length(saved) >= 2L)
      a <- chat$history$conversation_id()
      expect_identical(chat$history$title(), "A")
      a_turns <- client$get_turns()
      owner$new_chat()
      expect_null(chat$history$conversation_id())
      expect_null(chat$history$title())
      expect_length(client$get_turns(), 0L)
      expect_null(owner$record)

      state$value <- "saved B"
      submit_chat_input(session, "B")
      wait_for(session, function() length(saved) == 4L)
      b <- chat$history$conversation_id()
      b_turns <- client$get_turns()
      owner$switch_to(a)
      session$flushReact()
      expect_identical(chat$history$conversation_id(), a)
      expect_identical(client$get_turns(), a_turns)
      expect_identical(state$restored, list(value = "saved A"))

      client$set_system_prompt("Live A prompt")
      state$value <- "unsaved A"
      before <- store$puts
      expect_error(owner$switch_to("missing"), "not found")
      expect_identical(store$puts, before)
      expect_identical(chat$history$conversation_id(), a)
      owner$switch_to(b)
      session$flushReact()
      expect_identical(client$get_turns(), b_turns)
      expect_identical(state$restored, list(value = "saved B"))
      owner$switch_to(a)
      session$flushReact()
      expect_identical(client$get_system_prompt(), "Live A prompt")
      expect_identical(state$restored, list(value = "saved A"))
      expect_length(saved, 4L)

      owner$delete(b)
      expect_identical(chat$history$conversation_id(), a)
      expect_null(store$get(partition, b))
      owner$delete(a)
      expect_null(chat$history$conversation_id())
      expect_length(client$get_turns(), 0L)
      expect_null(store$get(partition, a))
    },
    on_save = function(values) {
      saved[[length(saved) + 1L]] <<- state$value
      list(value = state$value)
    }
  )
})

test_that("restore dispatches saved app values despite a failed history list read", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  state <- new.env()

  with_hist_v2_chat(
    client,
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "hello")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      id <- chat$history$conversation_id()
      owner$new_chat()
      chat$history$on_restore(function(values) state$restored <- values)
      store$fail_list <- TRUE

      warning <- expect_warning(
        owner$restore(id),
        "Could not send history navigation update"
      )
      session$flushReact()

      expect_identical(
        conditionMessage(warning$parent),
        "injected list failure"
      )
      expect_identical(chat$history$conversation_id(), id)
      expect_identical(state$restored, list(value = "saved"))
    },
    on_save = function(values) list(value = "saved")
  )
})

test_that("generated titles and rename only change metadata", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  saves <- 0L
  with_hist_v2_chat(
    client,
    store,
    {
      submit_chat_input(session, "first")
      wait_for(session, function() {
        identical(chat$history$title(), "Custom title")
      })
      owner <- resolve_history_owner(session, "chat")
      id <- chat$history$conversation_id()
      record <- store$get(partition, id)
      previous <- store$puts[[length(store$puts) - 1L]]
      expect_identical(record$nodes, previous$nodes)
      expect_identical(record$response_count, previous$response_count)
      expect_identical(saves, 2L)
      owner$rename(id, "  New   title  ")
      expect_identical(chat$history$title(), "New title")
      renamed <- store$get(partition, id)
      expect_identical(renamed$nodes, record$nodes)
      expect_identical(renamed$title_source, "user")
      expect_identical(saves, 2L)
    },
    title = function(turns) "Custom title",
    on_save = function(values) {
      saves <<- saves + 1L
      list()
    }
  )
})

test_that("rename collapses Unicode whitespace like Python's str.split()", {
  # Python's rename joins title.split(), which splits every Unicode
  # whitespace character; the old [[:space:]]+ pattern was NBSP-blind, so
  # an NBSP between words survived where Python stores a plain space.
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      submit_chat_input(session, "first")
      wait_for(session, function() {
        identical(chat$history$title(), "Custom title")
      })
      owner <- resolve_history_owner(session, "chat")
      id <- chat$history$conversation_id()
      owner$rename(id, "a\u00a0b")
      expect_identical(chat$history$title(), "a b")
      renamed <- store$get(partition, id)
      expect_identical(renamed$title, "a b")
      expect_identical(renamed$title_source, "user")
    },
    title = function(turns) "Custom title"
  )
})

test_that("a rename of only NBSP is a noop, like a blank rename", {
  # Python's rename returns early when the collapsed title has no words
  # left; the NBSP-blind pattern stored a whitespace title instead.
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      submit_chat_input(session, "first")
      wait_for(session, function() {
        identical(chat$history$title(), "Custom title")
      })
      owner <- resolve_history_owner(session, "chat")
      id <- chat$history$conversation_id()
      before <- store$get(partition, id)
      puts_before <- store$puts
      owner$rename(id, "\u00a0")
      owner$rename(id, " \u00a0\u2003 ")
      expect_identical(chat$history$title(), "Custom title")
      expect_identical(store$get(partition, id), before)
      expect_identical(store$puts, puts_before)
    },
    title = function(turns) "Custom title"
  )
})

test_that("a generated title longer than 80 characters is cut flat at the call site", {
  # Python's generate_title() cuts `" ".join(title.split())[:80]` with no
  # ellipsis; the cut must apply to what the owner stores, not just to
  # `normalize_title()` in isolation.
  store <- LoggingStore$new()
  long_title <- paste(rep("word", 30L), collapse = " ")
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      submit_chat_input(session, "first")
      wait_for(session, function() nchar(chat$history$title()) > 50L)
      stored <- store$get(partition, chat$history$conversation_id())
      expected <- strrep("word ", 16L)
      expect_identical(nchar(expected), 80L)
      expect_identical(chat$history$title(), expected)
      expect_identical(stored$title, expected)
      expect_identical(stored$title_source, "llm")
    },
    title = function(turns) long_title
  )
})

test_that("auto titling uses a cloned model and the stream is stamped before work", {
  store <- LoggingStore$new()
  state <- new.env()
  titled_client <- R6::R6Class(
    inherit = DeterministicChat,
    public = list(chat_async = function(excerpt) {
      state$title_prompt <- self$get_system_prompt()
      state$excerpt <- excerpt
      promises::promise_resolve("  Auto   title  ")
    })
  )
  client <- titled_client$new("Live prompt", reply_for = function(prompt, seq) {
    state$provider_id <- state$stamped_id
    "reply"
  })
  with_mocked_bindings(
    with_hist_v2_chat(
      client,
      store,
      {
        submit_chat_input(session, "question")
        wait_for(session, function() {
          identical(chat$history$title(), "Auto title")
        })
        expect_identical(state$provider_id, chat$history$conversation_id())
        expect_identical(state$title_prompt, TITLE_SYSTEM_PROMPT)
        expect_identical(state$excerpt, "user: question\n\nassistant: reply")
        expect_identical(client$get_system_prompt(), "Live prompt")
        expect_length(client$get_turns(), 2L)
      },
      title = "auto"
    ),
    set_client_conversation_id = function(client, id) {
      state$stamped_id <- id
    }
  )
})

test_that("rename does not settle a pending response or capture app values", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  state <- new.env()
  state$saves <- 0L
  with_hist_v2_chat(
    client,
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("pending")
      id <- chat$history$conversation_id()
      pending <- store$get(partition, id)
      saves <- state$saves
      owner$rename(id, "Named while pending")
      renamed <- store$get(partition, id)
      expect_identical(renamed$nodes, pending$nodes)
      expect_identical(renamed$response_count, 0L)
      expect_identical(state$saves, saves)
      session$setInputs(chat_user_input = "pending")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      expect_identical(chat$history$title(), "Named while pending")
    },
    on_save = function(values) {
      state$saves <- state$saves + 1L
      values
    }
  )
})


test_that("New chat retains the saved record when outgoing model capture fails", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "saved question")
    owner <- resolve_history_owner(session, "chat")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    before <- store$puts
    with_mocked_bindings(
      expect_warning(owner$new_chat(), "before New chat"),
      get_turns_recorded = function(client) stop("Model getter failed")
    )
    expect_identical(store$puts, before)
    expect_null(owner$record)
    expect_length(client$get_turns(), 0L)
  })
})

test_that("busy New chat emits its fixed refusal and completes the request", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("pending")
      id <- owner$conversation_id()
      spy$messages <- list()
      expect_warning(
        session$setInputs(chat_history_new = list(requestId = "new")),
        "Could not start a new chat"
      )
      actions <- wire_actions(spy)
      expect_identical(
        actions[[1L]],
        list(
          type = "history_transition_rejected",
          requestId = "new",
          reason = "This conversation action is unavailable right now. Please try again."
        )
      )
      expect_identical(
        tail(actions, 1L)[[1L]],
        list(
          type = "history_transition_complete",
          requestId = "new"
        )
      )
      expect_identical(owner$conversation_id(), id)
      session$setInputs(chat_user_input = "pending")
      wait_for(session, function() identical(owner$record@response_count, 1L))
    }
  )
})

test_that("an empty generated title is not retried on subsequent responses", {
  calls <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    LoggingStore$new(),
    {
      owner <- resolve_history_owner(session, "chat")
      for (i in 1:2) {
        submit_chat_input(session, paste("question", i))
        wait_for(session, function() identical(owner$record@response_count, i))
      }
      expect_identical(calls, 1L)
      expect_identical(chat$history$title(), "question 1")
    },
    title = function(turns) {
      calls <<- calls + 1L
      NULL
    }
  )
})

test_that("leaving a cancelled draft through New chat clears reactive history identity", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("draft")
    expect_identical(chat$history$conversation_id(), owner$record@id)
    expect_identical(chat$history$title(), "draft")
    owner$cancel_stream()
    chat$new_chat()
    expect_null(chat$history$conversation_id())
    expect_null(chat$history$title())
    expect_null(owner$record)
    # Stop saved the draft as a cancelled terminal, never as a checkpoint,
    # and New chat writes nothing more.
    expect_length(store$puts, 2L)
    expect_identical(store$puts[[2]]$nodes$n_0001$status, "cancelled")
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "invalid")
  })
})

test_that("wire input waits for the initial browser history decision", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      expect_warning(
        expect_null(owner$admit_wire_input(
          list(client_message_id = "early"),
          function(files) "early"
        )),
        "Could not send message"
      )
      expect_null(owner$record)
      expect_length(store$puts, 0L)
      session$setInputs(chat_history_current_id = "")
      owner$on_user_input("after decision", source = "slash")
      owner$dispatch_slash(function() {
        chat$append("answer")
        list()
      })
      session$flushReact()
      expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
    }
  )
})
