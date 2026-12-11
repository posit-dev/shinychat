# Public history boot: chat_server() (and chat_enable_history() after
# chat_server(history = FALSE)) registers the v2 owner. Every test runs
# through the real public entry points, with a wire spy on the session.

# Run `code` inside a testServer whose session records every custom message
# in `spy$messages`. `server` receives the (spied) session and must return the
# `chat_server()` module; `code` sees `chat`, `session` and `spy`. With
# `id = NULL` the server runs at the root; otherwise it runs inside a module
# of that name (its session is the module's, `chat` is the inner module).
with_public_chat <- function(server, code, ...) {
  code <- rlang::enquo(code)
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  chat <- NULL
  shiny::testServer(
    function(input, output, session) {
      # MockShinySession prefixes `ns()` where a real root session does not;
      # reset it so chat ids match production (module scopes keep theirs).
      if (inherits(session, "MockShinySession")) {
        session$.__enclos_env__$private$nsPrefix <- NULL
      }
      session$sendCustomMessage <- function(type, message) {
        spy$messages[[length(spy$messages) + 1L]] <<- list(
          type = type,
          message = message
        )
      }
      chat <<- server(session)
    },
    rlang::eval_tidy(
      code,
      data = list(session = session, spy = spy, chat = chat)
    ),
    ...
  )
}

actions_of_type <- function(spy, type) {
  Filter(function(action) identical(action$type, type), wire_actions(spy))
}

history_updates <- function(spy) actions_of_type(spy, "history_update")

owner_store <- function(owner) {
  owner$.__enclos_env__$private$store
}

quiet_history_options <- function(
  store = "memory",
  scope = "s",
  restore_mode = "none",
  title = NULL,
  ...
) {
  history_options(
    store = store,
    scope = scope,
    restore_mode = restore_mode,
    title = title,
    ...
  )
}

test_that("chat_server() registers exactly one v2 owner", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        client,
        history = history_options(store = "memory", scope = "s"),
        session = session
      )
    },
    {
      userdata <- session$userData$shinychat
      owner_keys <- grep("\\.history-owner$", names(userdata), value = TRUE)
      expect_identical(owner_keys, "chat.history-owner")
      expect_s3_class(userdata[["chat.history-owner"]], "HistoryOwnerV2")

      # The default browser restore waits for the client's pointer; once it
      # arrives (nothing stored), the history owner announces itself.
      expect_length(history_updates(spy), 0L)
      session$setInputs(chat_history_current_id = "")
      updates <- history_updates(spy)
      expect_gte(length(updates), 1L)
      expect_false("transition_protocol" %in% names(updates[[1]]))
      expect_true(updates[[1]]$enabled)
    }
  )
})

test_that("store = 'memory' / 'file' / an instance resolve to the right store", {
  skip_if_not_installed("ellmer")

  boot_store <- function(store) {
    out <- NULL
    with_public_chat(
      function(session) {
        chat_server(
          "chat",
          deterministic_chat(),
          history = quiet_history_options(store = store),
          session = session
        )
      },
      out <<- owner_store(resolve_history_owner(session, "chat"))
    )
    out
  }

  expect_s3_class(boot_store("memory"), "InMemoryConversationStore")

  dir <- withr::local_tempdir()
  withr::local_envvar(CONNECT_CONTENT_DATA_DIR = dir)
  file_store <- boot_store("file")
  expect_s3_class(file_store, "FileConversationStore")
  # The directory comes from the existing history-dir resolution.
  expect_identical(
    resolve_history_dir(),
    file.path(dir, HISTORY_BOOKMARK_ID)
  )
  client <- deterministic_chat()
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        client,
        history = quiet_history_options(store = "file"),
        session = session
      )
    },
    {
      submit_chat_input(session, "to disk")
      wait_for(session, function() length(client$get_turns()) == 2L)
    }
  )
  expect_true(
    length(list.files(
      file.path(dir, HISTORY_BOOKMARK_ID),
      recursive = TRUE
    )) >
      0L
  )

  instance <- InMemoryConversationStore$new()
  expect_identical(boot_store(instance), instance)
})

test_that("on_save and on_restore run on a settled response and a browser restore", {
  skip_if_not_installed("ellmer")
  withr::local_options(lifecycle_verbosity = "quiet")

  # (a) registered on the module: chat$history$on_save() / on_restore().
  saved <- 0L
  restored <- list()
  client <- deterministic_chat()
  store <- InMemoryConversationStore$new()
  rec_id <- NULL
  with_public_chat(
    function(session) {
      chat <- chat_server(
        "chat",
        client,
        history = quiet_history_options(
          store = store,
          scope = "s",
          restore_mode = "browser"
        ),
        session = session
      )
      chat$history$on_save(function(values) {
        saved <<- saved + 1L
        values$marker <- "module"
        values
      })
      chat$history$on_restore(function(values) {
        restored[[length(restored) + 1L]] <<- values
      })
      chat
    },
    {
      session$setInputs(
        chat_history_browser_token = "tok",
        chat_history_current_id = ""
      )
      submit_chat_input(session, "hello")
      wait_for(session, function() length(client$get_turns()) == 2L)
      expect_gte(saved, 1L)
      expect_length(restored, 0L)
      rec_id <<- shiny::isolate(chat$history$conversation_id())
    }
  )

  # A fresh session restores that conversation from the browser pointer.
  client2 <- deterministic_chat()
  restored2 <- list()
  with_public_chat(
    function(session) {
      chat <- chat_server(
        "chat",
        client2,
        history = quiet_history_options(
          store = store,
          scope = "s",
          restore_mode = "browser"
        ),
        session = session
      )
      chat$history$on_restore(function(values) {
        restored2[[length(restored2) + 1L]] <<- values
      })
      chat
    },
    {
      session$setInputs(
        chat_history_browser_token = "tok",
        chat_history_current_id = rec_id
      )
      expect_length(restored2, 1L)
      expect_identical(restored2[[1]]$marker, "module")
      expect_identical(
        shiny::isolate(chat$history$conversation_id()),
        rec_id
      )
    }
  )

  # (b) registered through chat_enable_history(on_save = , on_restore = )
  # after chat_server(history = FALSE).
  saved3 <- 0L
  restored3 <- list()
  client3 <- deterministic_chat()
  store3 <- InMemoryConversationStore$new()
  rec_id3 <- NULL
  enable_server <- function(client) {
    function(session) {
      chat <- chat_server("chat", client, history = FALSE, session = session)
      chat_enable_history(
        "chat",
        client,
        on_save = function(values) {
          saved3 <<- saved3 + 1L
          values$marker <- "enabled"
          values
        },
        on_restore = function(values) {
          restored3[[length(restored3) + 1L]] <<- values
        },
        options = quiet_history_options(
          store = store3,
          scope = "s",
          restore_mode = "browser"
        ),
        session = session
      )
      chat
    }
  }
  with_public_chat(
    enable_server(client3),
    {
      session$setInputs(
        chat_history_browser_token = "tok",
        chat_history_current_id = ""
      )
      submit_chat_input(session, "hello")
      wait_for(session, function() length(client3$get_turns()) == 2L)
      expect_gte(saved3, 1L)
      rec_id3 <<- shiny::isolate(chat$history$conversation_id())
    }
  )
  client4 <- deterministic_chat()
  with_public_chat(
    enable_server(client4),
    {
      session$setInputs(
        chat_history_browser_token = "tok",
        chat_history_current_id = rec_id3
      )
      expect_length(restored3, 1L)
      expect_identical(restored3[[1]]$marker, "enabled")
    }
  )
})

test_that("The ten history inputs are excluded from bookmarks", {
  skip_if_not_installed("ellmer")

  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        deterministic_chat(),
        history = quiet_history_options(),
        session = session
      )
    },
    {
      expected <- paste0(
        "chat",
        c(
          "_history_browser_token",
          "_history_current_id",
          "_history_url_id",
          "_history_select",
          "_history_new",
          "_history_rename",
          "_history_delete",
          "_message_edit",
          "_message_navigate",
          "_message_resubmit"
        )
      )
      expect_length(expected, 10L)
      expect_true(all(expected %in% session$getBookmarkExclude()))
    }
  )
})

test_that("cancel() withdraws history and later input is not admitted by an owner", {
  skip_if_not_installed("ellmer")
  withr::local_options(lifecycle_verbosity = "quiet")

  client <- deterministic_chat()
  store <- LoggingStore$new()
  cancel <- NULL
  with_public_chat(
    function(session) {
      chat <- chat_server("chat", client, history = FALSE, session = session)
      cancel <<- chat_enable_history(
        "chat",
        client,
        options = quiet_history_options(store = store),
        session = session
      )
      chat
    },
    {
      expect_s3_class(
        resolve_history_owner(session, "chat"),
        "HistoryOwnerV2"
      )
      submit_chat_input(session, "before cancel")
      wait_for(session, function() length(client$get_turns()) == 2L)
      expect_length(actions_of_type(spy, "input_received"), 1L)
      puts <- length(store$puts)
      expect_gt(puts, 0L)
      n_before <- length(history_updates(spy))

      cancel()

      updates <- history_updates(spy)
      expect_length(updates, n_before + 1L)
      last <- updates[[length(updates)]]
      expect_false(last$enabled)
      expect_identical(last$conversations, list())
      expect_null(last$active_id)
      # The owner key is cleared.
      expect_null(resolve_history_owner(session, "chat"))

      # With no owner there is no admission acknowledgement and no write.
      submit_chat_input(session, "after cancel")
      # The history-off chat still answers; let that response finish.
      wait_for(session, function() length(client$get_turns()) == 4L)
      expect_length(actions_of_type(spy, "input_received"), 1L)
      expect_length(store$puts, puts)
    }
  )
})

test_that("The greeting follows the settled hook, once per empty chat", {
  skip_if_not_installed("ellmer")

  greeted <- 0L
  greeting <- function() {
    greeted <<- greeted + 1L
    "## Hello"
  }
  store <- InMemoryConversationStore$new()

  # A fresh `none` chat greets once; the client trigger adds nothing; New chat
  # greets again.
  client <- deterministic_chat()
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        client,
        greeting = greeting,
        history = quiet_history_options(store = store),
        session = session
      )
    },
    {
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 1L)

      session$setInputs(chat_greeting_requested = 1L)
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 1L)

      session$setInputs(chat_greeting_requested = 2L)
      session$flushReact()
      expect_identical(greeted, 1L)

      chat$new_chat()
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 2L)

      session$setInputs(chat_greeting_requested = 3L)
      session$flushReact()
      expect_identical(greeted, 2L)
    }
  )

  # A browser restore of a stored conversation does not greet.
  greeted <- 0L
  restore_session <- shiny::MockShinySession$new()
  rec_id <- seed_saved_conversation(
    store,
    conversation_partition(restore_session$ns("chat"), "s")
  )
  client2 <- deterministic_chat()
  shiny::testServer(
    function(input, output, session) {
      chat_server(
        "chat",
        client2,
        greeting = greeting,
        history = quiet_history_options(
          store = store,
          restore_mode = "browser"
        ),
        session = session
      )
    },
    session = restore_session,
    {
      session$setInputs(
        chat_history_browser_token = "tok",
        chat_history_current_id = rec_id
      )
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 0L)
      expect_length(client2$get_turns(), 2L)
    }
  )
})

test_that("Deleting the active conversation is a fresh chat that greets again; an inactive delete does not", {
  skip_if_not_installed("ellmer")

  greeted <- 0L
  greeting <- function() {
    greeted <<- greeted + 1L
    "## Hello"
  }
  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        client,
        greeting = greeting,
        history = quiet_history_options(store = store),
        session = session
      )
    },
    {
      owner <- resolve_history_owner(session, "chat")
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 1L)

      submit_chat_input(session, "first question")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      first_id <- chat$history$conversation_id()

      chat$new_chat()
      session$flushReact()
      later::run_now(0.02)
      expect_identical(greeted, 2L)

      submit_chat_input(session, "second question")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      second_id <- chat$history$conversation_id()
      expect_false(identical(first_id, second_id))
      turns <- length(client$get_turns())

      # Deleting an inactive conversation leaves the active chat alone.
      session$setInputs(
        chat_history_delete = list(requestId = "d1", id = first_id)
      )
      session$flushReact()
      later::run_now(0.02)
      expect_identical(chat$history$conversation_id(), second_id)
      expect_length(client$get_turns(), turns)
      expect_identical(greeted, 2L)

      # Deleting the active conversation is a fresh chat: it resets and
      # greets again, exactly as New chat does.
      session$setInputs(
        chat_history_delete = list(requestId = "d2", id = second_id)
      )
      session$flushReact()
      later::run_now(0.02)
      expect_null(chat$history$conversation_id())
      expect_length(client$get_turns(), 0L)
      expect_identical(greeted, 3L)
    }
  )
})

test_that("clear() always errors with history on; new_chat() waits for the decision", {
  skip_if_not_installed("ellmer")

  # clear() refuses even on an empty chat whose history has loaded.
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        deterministic_chat(),
        history = quiet_history_options(),
        session = session
      )
    },
    {
      expect_true(resolve_history_owner(session, "chat")$ready())
      expect_error(chat$clear(), "conversation history enabled")
      expect_error(chat$clear(client_history = "keep"), "new_chat")
    }
  )

  # new_chat() before the history decision (token scope, no token yet).
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        deterministic_chat(),
        history = history_options(
          store = "memory",
          scope = NULL,
          restore_mode = "none",
          title = NULL
        ),
        session = session
      )
    },
    {
      expect_false(resolve_history_owner(session, "chat")$ready())
      expect_error(chat$new_chat(), "before conversation history has loaded")

      session$setInputs(chat_history_browser_token = "tok")
      expect_no_error(chat$new_chat(greeting = TRUE))
      clear_actions <- actions_of_type(spy, "clear")
      expect_length(clear_actions, 1L)
      expect_true(clear_actions[[1]]$greeting)
    }
  )

  # The soft-deprecated chat_server(history = FALSE) + chat_enable_history()
  # path registers the same owner, so clear() refuses there too
  # (regression: the owner-based refusal was dropped together with the
  # can_clear() exception and clear() wiped the client under the owner's
  # live record).
  withr::local_options(lifecycle_verbosity = "quiet")
  enabled_client <- mock_chat_client(turns = list("existing"))
  with_public_chat(
    function(session) {
      chat <- chat_server(
        "chat",
        enabled_client,
        history = FALSE,
        session = session
      )
      chat_enable_history(
        "chat",
        enabled_client,
        options = quiet_history_options(),
        session = session
      )
      chat
    },
    {
      expect_error(chat$clear(), "conversation history enabled")
      expect_length(enabled_client$get_turns(), 1L)
    }
  )
})

test_that("set_client() keeps the conversation and writes nothing", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()
  restored <- 0L
  with_public_chat(
    function(session) {
      chat <- chat_server(
        "chat",
        client,
        history = quiet_history_options(store = store),
        session = session
      )
      chat$history$on_restore(function(values) restored <<- restored + 1L)
      chat
    },
    {
      partition <- resolve_history_owner(session, "chat")$partition
      submit_chat_input(session, "hi")
      wait_for(session, function() length(client$get_turns()) == 2L)
      id <- shiny::isolate(chat$history$conversation_id())
      title <- shiny::isolate(chat$history$title())
      puts <- length(store$puts)
      n_messages <- length(spy$messages)

      # sync = TRUE: the new model continues the same conversation.
      synced <- deterministic_chat()
      chat$set_client(synced)
      session$flushReact()
      expect_identical(shiny::isolate(chat$history$conversation_id()), id)
      expect_identical(shiny::isolate(chat$history$title()), title)
      expect_length(synced$get_turns(), 2L)
      expect_identical(restored, 0L)
      expect_length(store$puts, puts)
      # No UI replay: nothing but history state reaches the wire.
      new_types <- vapply(
        spy$messages[seq_len(length(spy$messages) - n_messages) + n_messages],
        function(m) m$message$action$type %||% "",
        character(1)
      )
      expect_false(any(new_types %in% c("clear", "message")))

      # sync = FALSE: the swap still keeps the active conversation, detaches
      # the unsynced model (so it can't be saved over the record), and
      # writes nothing.
      unsynced <- deterministic_chat()
      chat$set_client(unsynced, sync = FALSE)
      session$flushReact()
      expect_identical(shiny::isolate(chat$history$conversation_id()), id)
      expect_identical(shiny::isolate(chat$history$title()), title)
      expect_length(unsynced$get_turns(), 0L)
      expect_false(chat$history$save())
      expect_length(store$puts, puts)
      expect_identical(restored, 0L)
    }
  )
})

test_that("set_client() waits for a running response to end", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  resolve_stream <- NULL
  client$stream_async <- function(...) {
    promises::promise(function(resolve, reject) {
      resolve_stream <<- resolve
    })
  }
  replacement <- mock_chat_client()
  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        client,
        history = quiet_history_options(),
        session = session
      )
    },
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "first")
      session$flushReact()
      expect_identical(shiny::isolate(chat$status()), "streaming")

      chat$set_client(replacement)
      session$flushReact()
      # Still the original client while streaming.
      expect_identical(
        owner$.__enclos_env__$private$client,
        client
      )
      expect_identical(chat$client, client)

      resolve_stream("reply")
      wait_for(session, function() shiny::isolate(chat$status()) == "idle")
      expect_identical(chat$client, replacement)
      expect_identical(
        owner$.__enclos_env__$private$client,
        replacement
      )
    }
  )
})

test_that("chat_server() in a module stores under the namespaced chat id", {
  skip_if_not_installed("ellmer")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()
  server <- function(id) {
    shiny::moduleServer(id, function(input, output, session) {
      chat_server(
        "chat",
        client,
        history = quiet_history_options(store = store, scope = "u1"),
        session = session
      )
    })
  }
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  root <- shiny::MockShinySession$new()
  root$.__enclos_env__$private$nsPrefix <- NULL
  root$sendCustomMessage <- function(type, message) {
    spy$messages[[length(spy$messages) + 1L]] <<- list(
      type = type,
      message = message
    )
  }
  shiny::testServer(
    server,
    args = list(id = "mod"),
    {
      expect_identical(session$ns("chat"), "mod-chat")
      submit_chat_input(session, "hello")
      wait_for(session, function() length(client$get_turns()) == 2L)

      expect_length(store$list(conversation_partition("mod-chat", "u1")), 1L)
      expect_length(store$list(conversation_partition("chat", "u1")), 0L)
    },
    session = root
  )
})

test_that("A history-enabled chat_server() never announces history as disabled", {
  skip_if_not_installed("ellmer")

  with_public_chat(
    function(session) {
      chat_server(
        "chat",
        deterministic_chat(),
        history = quiet_history_options(),
        session = session
      )
    },
    {
      updates <- history_updates(spy)
      expect_gte(length(updates), 1L)
      expect_false(any(vapply(
        updates,
        function(u) identical(u$enabled, FALSE),
        logical(1)
      )))
      expect_false("transition_protocol" %in% names(updates[[1]]))
    }
  )
})

test_that("chat_enable_history() requires chat_server() and soft-deprecates", {
  skip_if_not_installed("ellmer")

  # No chat_server(): aborts with the requires-chat-server class.
  client <- deterministic_chat()
  shiny::testServer(
    function(input, output, session) {
      withr::local_options(lifecycle_verbosity = "quiet")
      expect_error(
        chat_enable_history(
          "chat",
          client,
          options = quiet_history_options(),
          session = session
        ),
        class = "shinychat_error_history_requires_chat_server"
      )
      expect_null(resolve_history_owner(session, "chat"))
    },
    {}
  )

  # After chat_server(history = FALSE): boots one owner and warns once.
  withr::local_options(lifecycle_verbosity = "warning")
  rlang::reset_warning_verbosity("chat_enable_history()")
  warnings <- list()
  with_public_chat(
    function(session) {
      chat <- chat_server("chat", client, history = FALSE, session = session)
      withCallingHandlers(
        {
          chat_enable_history(
            "chat",
            client,
            options = quiet_history_options(),
            session = session
          )
        },
        warning = function(w) {
          warnings[[length(warnings) + 1L]] <<- w
          invokeRestart("muffleWarning")
        }
      )
      chat
    },
    {
      expect_s3_class(
        resolve_history_owner(session, "chat"),
        "HistoryOwnerV2"
      )
      keys <- grep(
        "history-owner",
        names(session$userData$shinychat),
        value = TRUE
      )
      expect_identical(keys, "chat.history-owner")
    }
  )
  deprecations <- Filter(
    function(w) inherits(w, "lifecycle_warning_deprecated"),
    warnings
  )
  expect_length(deprecations, 1L)
  expect_match(conditionMessage(deprecations[[1]]), "chat_enable_history")
})

test_that("a failed chat_server() attachment does not start a response", {
  store <- LoggingStore$new()
  store$fail_list <- TRUE
  calls <- 0L
  client <- deterministic_chat(before_stream = function(...) {
    calls <<- calls + 1L
  })
  shiny::testServer(function(input, output, session) {}, {
    expect_error(
      chat_server(
        "chat",
        client,
        history = history_options(
          store = store,
          scope = "test",
          restore_mode = "none"
        ),
        session = session
      ),
      "injected list failure"
    )
    session$setInputs(chat_user_input = "unsolicited input")
    expect_identical(calls, 0L)
  })
})

test_that("chat_enable_history() can edit after attaching past the first flush", {
  withr::local_options(lifecycle_verbosity = "quiet")
  client <- deterministic_chat()
  shiny::testServer(
    function(input, output, session) {
      chat_server("chat", client, history = FALSE, session = session)
    },
    {
      session$flushReact()
      chat_enable_history(
        "chat",
        client,
        options = history_options(
          store = "memory",
          scope = "test",
          restore_mode = "none",
          title = NULL
        ),
        session = session
      )
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "original")
      wait_for(session, function() identical(owner$record@response_count, 1L))

      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "edited",
          requestId = "edit",
          exchange_id = owner$record@active_leaf
        )
      )
      wait_for(session, function() identical(owner$record@response_count, 2L))
      expect_identical(client$last_turn()@contents[[1]]@text, "echo: edited")
    }
  )
})

test_that("Supplying restore_ui warns", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  withr::local_options(lifecycle_verbosity = "warning")
  rlang::reset_warning_verbosity("chat_enable_history(restore_ui)")
  seen <- NULL
  with_public_chat(
    function(session) {
      chat <- chat_server("chat", client, history = FALSE, session = session)
      withCallingHandlers(
        chat_enable_history(
          "chat",
          client,
          options = quiet_history_options(),
          restore_ui = FALSE,
          session = session
        ),
        warning = function(w) {
          if (grepl("restore_ui", conditionMessage(w), fixed = TRUE)) {
            seen <<- w
          }
          invokeRestart("muffleWarning")
        }
      )
      chat
    },
    {}
  )
  expect_s3_class(seen, "lifecycle_warning_deprecated")
  expect_match(conditionMessage(seen), "restore_ui")
})

# --- Retired v1 history behaviors on the public path ----------------------
#
# Ports of the retired test-chat_history.R / test-chat-history-hooks.R
# behaviors that have no covering v2 test yet. Each runs through the real
# public entry points: with_hist_v2_chat() registers the v2 owner via
# chat_server(history = history_options(...)), input goes through
# submit_chat_input(), and rename drives the wire input.

# A store whose put() starts failing only once a test says so, so a
# conversation can be admitted and saved normally before the failure is
# injected (a put() that fails from the start would refuse the admission
# itself and leave no active conversation to save).
FailingPutStore <- R6::R6Class(
  "FailingPutStore",
  inherit = InMemoryConversationStore,
  public = list(
    fail = FALSE,
    put = function(partition, record) {
      if (isTRUE(self$fail)) {
        rlang::abort("disk full")
      }
      super$put(partition, record)
    }
  )
)

test_that("rename between the first and second response blocks auto-titling", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  state <- new.env(parent = emptyenv())
  # Auto titling through a cloned model whose title promise the test
  # controls: the generated title stays in flight until the test resolves
  # it, so the rename lands first and the \"llm\" write must be refused.
  titled_client <- R6::R6Class(
    inherit = DeterministicChat,
    public = list(chat_async = function(excerpt) {
      state$calls <- (state$calls %||% 0L) + 1L
      promises::promise(function(resolve, reject) state$resolve <<- resolve)
    })
  )
  client <- titled_client$new(
    "Live prompt",
    reply_for = function(prompt, seq) "reply"
  )
  with_hist_v2_chat(
    client,
    store,
    title = "auto",
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "first question")
      # The first exchange settled and titling started (the model was
      # asked), but the generated title is still pending.
      wait_for(session, function() {
        identical(owner$record@response_count, 1L) &&
          !is.null(state$resolve)
      })
      id <- chat$history$conversation_id()

      # The user renames between the first response and the second, with
      # the generated title still in flight.
      session$setInputs(chat_history_rename = list(id = id, title = "My Title"))
      expect_identical(chat$history$title(), "My Title")

      # The generated title lands: the user title wins.
      state$resolve("  Generated   Title  ")
      later::run_now(0.05)
      session$flushReact()
      expect_identical(chat$history$title(), "My Title")

      submit_chat_input(session, "second question")
      wait_for(session, function() {
        identical(owner$record@response_count, 2L)
      })
      later::run_now(0.05)
      session$flushReact()

      expect_identical(chat$history$title(), "My Title")
      stored <- store$get(partition, id)
      expect_identical(stored$title, "My Title")
      expect_identical(stored$title_source, "user")
      # Titling ran once (at the first response) and the second response
      # never asks the model for a title again.
      expect_identical(state$calls, 1L)
    }
  )
})

test_that("a saved titled conversation restores across sessions without retitling", {
  skip_if_not_installed("ellmer")

  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  id <- NULL
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      submit_chat_input(session, "Hi")
      wait_for(session, function() {
        identical(chat$history$title(), "Generated Title")
      })
      id <<- chat$history$conversation_id()
      stored <- store$get(partition, id)
      expect_identical(stored$title, "Generated Title")
      expect_identical(stored$title_source, "llm")
    },
    title = function(turns) "Generated Title"
  )

  # A brand-new session, a fresh client and a fresh store handle over the
  # same files: the saved, titled conversation restores with its persisted
  # title, and the next response does not retitle it.
  calls <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    FileConversationStore$new(dir = dir),
    restore_id = id,
    {
      expect_identical(chat$history$title(), "Generated Title")
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "More")
      wait_for(session, function() {
        identical(owner$record@response_count, 2L)
      })
      later::run_now(0.05)
      session$flushReact()
      expect_identical(chat$history$title(), "Generated Title")
      expect_identical(calls, 0L)
      stored <- store$get(partition, id)
      expect_identical(stored$title, "Generated Title")
      expect_identical(stored$title_source, "llm")
    },
    title = function(turns) {
      calls <<- calls + 1L
      "Regenerated Title"
    }
  )
})

test_that("replay emits message actions with structured blocks inline in segments", {
  skip_if_not_installed("ellmer")

  # A v2 record whose stored assistant message interleaves text segments
  # with tool call blocks, built through the same derivation a native
  # capture uses.
  request <- new_tool_request(id = "t1", name = "get_weather")
  req_block <- contents_shinychat(request)
  res_block <- contents_shinychat(
    new_tool_result(value = "Sunny, 75F", request = request)
  )
  expect_s3_class(req_block, "shinychat_block")
  expect_s3_class(res_block, "shinychat_block")
  stored <- build_stored_message_from_content(
    "assistant",
    list("Let me check.", req_block, res_block, "It's sunny and 75F!")
  )

  record <- new_hist_v2_record("Tool chat", id = "c_blocks")
  record <- hist_v2_open_exchange(
    record,
    input = new_hist_v2_stored_message(
      "user",
      list(list(
        content = "what's the weather?",
        content_type = "markdown"
      ))
    )
  )
  leaf <- record@active_leaf
  node <- record@nodes[[leaf]]
  node@status <- "ok"
  node@checkpoint <- "valid"
  # `input` owns the user's row; the captured messages hold only the reply.
  node@messages <- list(
    new_hist_v2_captured_message("assistant", stored$segments)
  )
  record@nodes[[leaf]] <- node
  record@response_count <- 1L
  partition <- conversation_partition("chat", "u1")
  store <- InMemoryConversationStore$new()
  store$put(partition, hist_v2_detach_record(record))

  with_hist_v2_chat(deterministic_chat(), store, restore_id = "c_blocks", {
    expect_identical(
      resolve_history_owner(session, "chat")$record@id,
      "c_blocks"
    )
    message_actions <- Filter(
      function(action) identical(action$type, "message"),
      wire_actions(spy)
    )
    # The user's input row, then the reply.
    expect_length(message_actions, 2L)
    # The replayed wire message action carries the block segments inline,
    # in order, between their surrounding text segments.
    segments <- message_actions[[2]]$message$segments
    expect_identical(
      vapply(segments, function(segment) segment$type %||% "", character(1)),
      c("", "tool_request", "tool_result", "")
    )
    expect_identical(segments[[1]]$content, "Let me check.")
    expect_identical(segments[[2]]$request_id, "t1")
    expect_identical(segments[[2]]$tool_name, "get_weather")
    expect_identical(segments[[3]]$request_id, "t1")
    expect_identical(segments[[3]]$tool_name, "get_weather")
    expect_identical(segments[[3]]$status, "success")
    expect_identical(segments[[4]]$content, "It's sunny and 75F!")
  })
})

test_that("on_restore does not fire on new_chat", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  restored <- NULL
  saves <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      chat$history$on_restore(function(values) restored <<- values)
      chat$history$on_save(function(values) {
        saves <<- saves + 1L
        values
      })
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "hello")
      wait_for(session, function() {
        identical(owner$record@response_count, 1L)
      })
      expect_null(restored)

      saves_before <- saves
      chat$new_chat()
      expect_null(owner$record)
      expect_null(chat$history$conversation_id())
      # New chat resets to an empty chat: it neither restores app values
      # nor captures them through the save callbacks.
      expect_null(restored)
      expect_identical(saves, saves_before)
    }
  )
})

test_that("save propagates store write errors", {
  skip_if_not_installed("ellmer")

  store <- FailingPutStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "hello")
      wait_for(session, function() {
        identical(owner$record@response_count, 1L)
      })
      store$fail <- TRUE
      expect_error(chat$history$save(), "disk full")
    }
  )
})

# --- Conversation-id ports ------------------------------------------------
#
# Ports of the retired direct-construction tests of test-conversation-id.R
# (the controller lifecycle and title sections) whose behaviors had no
# covering v2 test: identity and title survive an edit fork and sibling
# navigation, a rename of an inactive conversation never moves the active
# title, switching adopts the target title, and deleting the active
# conversation clears the public identity and title.

test_that("an edit and sibling navigation retain the conversation id", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original question")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    id <- chat$history$conversation_id()
    expect_false(is.null(id))

    # An edit forks the first exchange as a sibling and resubmits: the
    # conversation id must not move.
    session$setInputs(
      chat_message_edit = list(
        index = 0L,
        content = "edited question",
        requestId = "edit",
        exchange_id = owner$record@active_leaf
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 2L))
    expect_identical(chat$history$conversation_id(), id)

    # Navigating back to the previous sibling branch keeps it too.
    session$setInputs(
      chat_message_navigate = list(
        index = 0L,
        direction = "prev",
        requestId = "nav"
      )
    )
    expect_identical(owner$record@active_leaf, "n_0001")
    expect_identical(chat$history$conversation_id(), id)
  })
})

test_that("an inactive rename keeps the active title; switching adopts the target title", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "first question")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    first_id <- chat$history$conversation_id()
    expect_identical(chat$history$title(), "first question")

    chat$new_chat()
    expect_null(chat$history$conversation_id())
    submit_chat_input(session, "second question")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    second_id <- chat$history$conversation_id()
    expect_identical(chat$history$title(), "second question")

    # Renaming a non-active conversation updates the store, never the
    # active conversation's public title.
    session$setInputs(
      chat_history_rename = list(id = first_id, title = "Renamed from afar")
    )
    expect_identical(chat$history$title(), "second question")

    # Switching adopts the target conversation's (renamed) title.
    session$setInputs(chat_history_select = list(id = first_id))
    expect_identical(chat$history$conversation_id(), first_id)
    expect_identical(chat$history$title(), "Renamed from afar")
    expect_identical(store$get(partition, first_id)$title, "Renamed from afar")

    # Deleting the active conversation clears the public identity and title.
    session$setInputs(
      chat_history_delete = list(requestId = "d1", id = first_id)
    )
    expect_null(store$get(partition, first_id))
    expect_null(chat$history$conversation_id())
    expect_null(chat$history$title())
  })
})
