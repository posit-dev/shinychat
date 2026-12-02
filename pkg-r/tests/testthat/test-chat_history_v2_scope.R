# Leaf C-A (R3, R4, R5): the scope resolves late, the settled decision is
# reported once, and the partition is module-namespaced.
#
# Every test here boots through `with_v2_chat()`, which registers the
# chat publicly (`chat_server(history = history_options(...))`, whose
# `scope = ` feeds the owner boot). A deferred scope (`NULL` or a
# function) keeps the owner without a partition until the one
# `history_v2_scope` observer resolves it: a function form first, then a
# signed-in user, then the browser token input.

skip_if_not_installed("ellmer")

# Produce one settled exchange under ("chat", "tok") so restore, bookmark
# and delete tests have a record in the partition a token scope resolves
# to. Returns its id and stored leaf.
#
# MockShinySession never applies the shinychat.userInput input handler
# (admission runs there in production), so a correlated testServer boot
# admits through the direct owner call, as the bookmark tests' bk_send()
# does; the setInputs() after it drives the wire path.
scope_produce <- function(store) {
  # testServer() (and so with_v2_chat()) returns invisible NULL: capture
  # the fixture through the closure instead of a return value.
  fx <- NULL
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = "tok",
    {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("A")
      session$setInputs(chat_user_input = "A")
      wait_for(session, function() {
        identical(owner$record@response_count, 1L)
      })
      fx <<- list(id = owner$record@id, leaf = owner$record@active_leaf)
    }
  )
  fx
}

test_that("A-1 a token scope defers the partition and rejects transitions until it resolves", {
  store <- LoggingStore$new()
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    {
      owner <- resolve_history_owner(session, "chat")
      session$flushReact()
      expect_null(owner$partition)
      expect_false(owner$ready())
      expect_length(
        Filter(
          function(action) identical(action$type, "history_update"),
          wire_actions(spy)
        ),
        0L
      )
      expect_error(owner$on_user_input("hi"), "before history initialization")

      spy$messages <- list()
      expect_warning(
        session$setInputs(chat_history_new = list(requestId = "r1")),
        "Could not start a new chat"
      )
      actions <- wire_actions(spy)
      expect_identical(
        actions[[1L]],
        list(
          type = "history_transition_rejected",
          requestId = "r1",
          reason = "This conversation action is unavailable right now. Please try again."
        )
      )
      expect_identical(
        tail(actions, 1L)[[1L]],
        list(type = "history_transition_complete", requestId = "r1")
      )

      # The token resolves the scope: the partition appears, the empty
      # history is announced exactly once, and the chat opens.
      session$setInputs(chat_history_browser_token = "tok")
      expect_identical(owner$partition, conversation_partition("chat", "tok"))
      expect_true(owner$ready())
      updates <- Filter(
        function(action) identical(action$type, "history_update"),
        wire_actions(spy)
      )
      expect_length(updates, 1L)
      expect_identical(updates[[1L]]$enabled, TRUE)
      expect_null(updates[[1L]]$active_id)
      expect_identical(updates[[1L]]$transition_protocol, "completion-v2")

      # An admitted exchange stores under the resolved partition.
      # MockShinySession does not run the shinychat.userInput handler, so
      # admission is the direct owner call (bk_send() pattern).
      owner$on_user_input("hi")
      session$setInputs(chat_user_input = "hi")
      wait_for(session, function() {
        identical(owner$record@response_count, 1L)
      })
      expect_length(store$list(conversation_partition("chat", "tok")), 1L)
    }
  )
})

test_that("A-2 a deferred scope resolves from the signed-in user", {
  session <- shiny::MockShinySession$new()
  session$user <- "ann"
  with_v2_chat(
    deterministic_chat(),
    LoggingStore$new(),
    scope = NULL,
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$partition)
      session$flushReact()
      expect_identical(owner$partition, conversation_partition("chat", "ann"))
      expect_true(owner$ready())
    }
  )
})

test_that("A-3 a function scope resolves at the first flush", {
  with_v2_chat(
    deterministic_chat(),
    LoggingStore$new(),
    scope = function(session) "team",
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$partition)
      session$flushReact()
      expect_identical(owner$partition, conversation_partition("chat", "team"))
      expect_true(owner$ready())
    }
  )
})

test_that("A-4 a browser restore with a token scope restores when the current id arrives first", {
  store <- LoggingStore$new()
  fx <- scope_produce(store)
  settled <- logical()
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      owner$set_settled_hook(function(restored) {
        settled <<- c(settled, restored)
      })
      session$setInputs(chat_history_current_id = fx$id)
      expect_null(owner$record)
      expect_length(settled, 0L)
      session$setInputs(chat_history_browser_token = "tok")
      expect_identical(owner$partition, conversation_partition("chat", "tok"))
      expect_identical(owner$record@id, fx$id)
      expect_true(owner$ready())
      expect_identical(settled, TRUE)
    }
  )
})

test_that("A-4 a browser restore with a token scope restores from one setInputs call", {
  store <- LoggingStore$new()
  fx <- scope_produce(store)
  settled <- logical()
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      owner$set_settled_hook(function(restored) {
        settled <<- c(settled, restored)
      })
      session$setInputs(
        chat_history_current_id = fx$id,
        chat_history_browser_token = "tok"
      )
      expect_identical(owner$partition, conversation_partition("chat", "tok"))
      expect_identical(owner$record@id, fx$id)
      expect_true(owner$ready())
      expect_identical(settled, TRUE)
    }
  )
})

test_that("A-5 a bookmark pointer with a token scope restores only after the token", {
  store <- LoggingStore$new()
  fx <- scope_produce(store)
  boot <- shiny::MockShinySession$new()
  boot$restoreContext <- list(
    active = TRUE,
    values = list(
      chat_history_exchange_pointer = list(
        conversation_id = fx$id,
        node_id = fx$leaf
      )
    )
  )
  settled <- logical()
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    session = boot,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$set_settled_hook(function(restored) {
        settled <<- c(settled, restored)
      })
      session$flushReact()
      expect_null(owner$partition)
      expect_null(owner$record)
      expect_length(settled, 0L)
      session$setInputs(chat_history_browser_token = "tok")
      expect_identical(owner$partition, conversation_partition("chat", "tok"))
      expect_identical(owner$record@id, fx$id)
      expect_identical(owner$record@active_leaf, fx$leaf)
      expect_identical(settled, TRUE)
    }
  )
})

test_that("A-6 a string scope reports the initial decision once and again on New chat", {
  with_v2_chat(
    deterministic_chat(),
    LoggingStore$new(),
    {
      owner <- resolve_history_owner(session, "chat")
      settled <- logical()
      expect_error(
        owner$set_settled_hook(1),
        class = "shinychat_error_invalid_input"
      )
      owner$set_settled_hook(function(restored) {
        settled <<- c(settled, restored)
      })
      # The initial decision already ran at boot: the report is latched.
      expect_identical(settled, FALSE)
      owner$new_chat()
      expect_identical(settled, c(FALSE, FALSE))
    }
  )
})

test_that("A-6 a browser-mode boot with a missing conversation id reports exactly one failure", {
  seen <- new.env(parent = emptyenv())
  seen$text <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) {
      seen$text[[length(seen$text) + 1L]] <- ui
    },
    .package = "shiny",
    .env = environment()
  )
  with_v2_chat(
    deterministic_chat(),
    LoggingStore$new(),
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      settled <- logical()
      owner$set_settled_hook(function(restored) {
        settled <<- c(settled, restored)
      })
      expect_warning(
        session$setInputs(chat_history_current_id = "missing-id"),
        "Could not restore conversation"
      )
      # One error notification, and one settled report: the New-chat
      # recovery inside the initial decision does not report twice.
      expect_length(seen$text, 1L)
      expect_identical(settled, FALSE)
      expect_null(owner$record)
      expect_true(owner$ready())
    }
  )
})

test_that("A-7 the partition uses the module-namespaced chat id", {
  store <- LoggingStore$new()
  fx <- NULL
  with_v2_chat(
    deterministic_chat(),
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      # Direct admission: MockShinySession does not run the input handler.
      owner$on_user_input("A")
      session$setInputs(chat_user_input = "A")
      wait_for(session, function() {
        identical(owner$record@response_count, 1L)
      })
      # with_v2_chat() returns invisible NULL (testServer): capture via
      # the closure.
      fx <<- owner$record@id
    }
  )
  # A record put under the module's partition restores into the module.
  store$put(
    conversation_partition("mod-chat", "u1"),
    store$get(conversation_partition("chat", "u1"), fx)
  )
  client <- deterministic_chat()
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  root_session <- shiny::MockShinySession$new()
  mod_session <- root_session$makeScope("mod")
  server <- function(input, output, session) {
    session$sendCustomMessage <- function(type, message) {
      spy$messages[[length(spy$messages) + 1L]] <<- list(
        type = type,
        message = message
      )
    }
    chat_server(
      "chat",
      client,
      greeting = NULL,
      history = FALSE,
      session = mod_session
    )
    boot_history_owner_v2(
      "chat",
      client,
      store,
      scope = "u1",
      session = mod_session,
      restore_mode = "browser"
    )
  }
  shiny::testServer(server, session = root_session, {
    # The boot-time restore proof argument is gone: the public browser
    # input carries the conversation id, namespaced to the module
    # (mod-chat_history_current_id).
    session$setInputs(`mod-chat_history_current_id` = fx)
    owner <- resolve_history_owner(mod_session, "chat")
    expect_identical(owner$partition$chat_id, "mod-chat")
    expect_identical(owner$partition$scope, "u1")
    expect_identical(owner$record@id, fx)
  })
})

test_that("A-8 delete is rejected before the partition and proceeds once it is set", {
  store <- LoggingStore$new()
  fx <- scope_produce(store)
  with_v2_chat(
    deterministic_chat(),
    store,
    scope = NULL,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      spy$messages <- list()
      expect_warning(
        session$setInputs(
          chat_history_delete = list(requestId = "d1", id = fx$id)
        ),
        "Could not delete conversation"
      )
      actions <- wire_actions(spy)
      expect_identical(
        actions[[1L]],
        list(
          type = "history_transition_rejected",
          requestId = "d1",
          reason = "This conversation action is unavailable right now. Please try again."
        )
      )
      expect_identical(
        tail(actions, 1L)[[1L]],
        list(type = "history_transition_complete", requestId = "d1")
      )
      expect_length(store$deletes, 0L)

      # The token sets the partition; the browser decision is still
      # pending, but delete only needs the partition.
      session$setInputs(chat_history_browser_token = "tok")
      expect_identical(owner$partition, conversation_partition("chat", "tok"))
      expect_false(owner$ready())
      spy$messages <- list()
      session$setInputs(
        chat_history_delete = list(requestId = "d2", id = fx$id)
      )
      expect_length(store$deletes, 1L)
      expect_null(store$get(conversation_partition("chat", "tok"), fx$id))
      d2 <- Filter(
        function(action) identical(action$requestId, "d2"),
        wire_actions(spy)
      )
      expect_identical(
        d2,
        list(list(type = "history_transition_complete", requestId = "d2"))
      )
    }
  )
})
