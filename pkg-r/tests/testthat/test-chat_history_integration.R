# A v1-shaped record as a plain-list literal, replacing the
# v1_record() helper deleted with the v1 runtime.
v1_record <- function(
  title,
  id = new_conversation_id(),
  now = utcnow_iso()
) {
  list(
    schema_version = 1L,
    id = id,
    title = title,
    title_source = NULL,
    response_count = 0L,
    created_at = now,
    updated_at = now,
    client_info = list(),
    nodes = list(),
    current_leaf = NULL,
    values = list(),
    bookmark_state_id = NULL
  )
}

test_that("history_options() creates config with max_store_mb", {
  config <- history_options(store = "memory", max_store_mb = 50)
  expect_s3_class(config, "chat_history_config")
  expect_equal(config$max_store_mb, 50)
})

test_that("history_options() defaults include max_store_mb = 100", {
  config <- history_options()
  expect_equal(config$store, "auto")
  expect_null(config$scope)
  expect_equal(config$title, "auto")
  expect_equal(config$max_store_mb, 100)
})

test_that("chat_server() accepts history = TRUE", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = TRUE,
        session = session
      )
    },
    {
      expect_true(is.environment(chat_module$history))
      expect_identical(chat_module$history$save(), FALSE)
    }
  )
})

test_that("chat_server() accepts history = FALSE", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = FALSE,
        session = session
      )
    },
    {
      expect_true(is.environment(chat_module$history))
      expect_identical(chat_module$history$save(), FALSE)
    }
  )
})

test_that("history-off chat_server() sends one disabled history_update at startup", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()

  shiny::testServer(
    function(input, output, session) {
      session$sendCustomMessage <- function(type, message) {
        spy$messages[[length(spy$messages) + 1L]] <<- list(
          type = type,
          message = message
        )
      }
      chat_server("chat", client, history = FALSE, session = session)
    },
    {
      history_updates <- Filter(
        function(x) identical(x$message$action$type, "history_update"),
        spy$messages
      )
      expect_length(history_updates, 1)
      expect_false(history_updates[[1]]$message$action$enabled)
      expect_identical(history_updates[[1]]$message$action$active_id, NULL)
      expect_identical(
        history_updates[[1]]$message$action$conversations,
        list()
      )
    }
  )
})

test_that("a string scope announces enabled history once at startup", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()

  shiny::testServer(
    function(input, output, session) {
      session$sendCustomMessage <- function(type, message) {
        spy$messages[[length(spy$messages) + 1L]] <<- list(
          type = type,
          message = message
        )
      }
      chat_server(
        "chat",
        client,
        history = history_options(
          store = "memory",
          scope = "u1",
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      history_updates <- Filter(
        function(x) identical(x$message$action$type, "history_update"),
        spy$messages
      )
      expect_length(history_updates, 1)
      expect_true(history_updates[[1]]$message$action$enabled)
      expect_identical(history_updates[[1]]$message$action$active_id, NULL)
      expect_identical(
        history_updates[[1]]$message$action$conversations,
        list()
      )
    }
  )
})

test_that("history-enabled chat_server() sends no disabled history_update at startup", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()

  shiny::testServer(
    function(input, output, session) {
      session$sendCustomMessage <- function(type, message) {
        spy$messages[[length(spy$messages) + 1L]] <<- list(
          type = type,
          message = message
        )
      }
      chat_server(
        "chat",
        client,
        history = history_options(store = "memory", title = NULL),
        session = session
      )
    },
    {
      disabled_updates <- Filter(
        function(x) {
          identical(x$message$action$type, "history_update") &&
            identical(x$message$action$enabled, FALSE)
        },
        spy$messages
      )
      expect_length(disabled_updates, 0)
    }
  )
})

test_that("chat_server new_chat saves and separates history conversations", {
  skip_if_not_installed("ellmer")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(
          store = store,
          scope = "clear-test",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      partition <- resolve_history_owner(session, "chat")$partition

      submit_chat_input(session, "first")
      wait_for(session, function() length(client$get_turns()) == 2L)
      first_id <- shiny::isolate(chat_module$history$conversation_id())
      expect_length(store$list(partition), 1)
      first_record <- store$get(partition, first_id)

      chat_module$new_chat()

      expect_null(shiny::isolate(chat_module$history$conversation_id()))
      expect_length(client$get_turns(), 0)
      # The finished conversation stays in the store, untouched.
      expect_identical(store$get(partition, first_id), first_record)

      submit_chat_input(session, "second")
      wait_for(session, function() length(client$get_turns()) == 2L)
      second_id <- shiny::isolate(chat_module$history$conversation_id())

      expect_false(identical(second_id, first_id))
      expect_identical(store$get(partition, first_id), first_record)
      expect_length(store$list(partition), 2)
    }
  )
})

test_that("chat_server new_chat rejects an in-flight response", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL
  resolve_stream <- NULL
  client$stream_async <- function(...) {
    promises::promise(function(resolve, reject) {
      resolve_stream <<- resolve
    })
  }

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(
          store = "memory",
          title = NULL,
          restore_mode = "none",
          scope = "inflight"
        ),
        session = session
      )
    },
    {
      submit_chat_input(session, "first")
      session$flushReact()

      expect_identical(shiny::isolate(chat_module$status()), "streaming")
      expect_error(
        chat_module$new_chat(),
        "Can't start a new chat while a response is still being generated"
      )

      resolve_stream("reply")
      deadline <- Sys.time() + 5
      while (
        shiny::isolate(chat_module$status()) != "idle" &&
          Sys.time() < deadline
      ) {
        later::run_now(0.05)
        session$flushReact()
      }
      expect_identical(shiny::isolate(chat_module$status()), "idle")
    }
  )
})

test_that("chat_server new_chat(greeting = TRUE) forwards greeting clearing", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()

  shiny::testServer(
    function(input, output, session) {
      session$sendCustomMessage <- function(type, message) {
        spy$messages[[length(spy$messages) + 1L]] <<- list(
          type = type,
          message = message
        )
      }
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(
          store = "memory",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      # new_chat() waits for history's initial decision; the browser
      # token resolves the scope and restore_mode = "none" settles it.
      session$setInputs(chat_history_browser_token = "browser-token")
      chat_module$new_chat(greeting = TRUE)

      clear_messages <- Filter(
        function(x) identical(x$message$action$type, "clear"),
        spy$messages
      )
      expect_length(clear_messages, 1)
      expect_true(clear_messages[[1]]$message$action$greeting)
    }
  )
})

test_that("history-enabled chat_server clear directs callers to new_chat", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(store = "memory", title = NULL),
        session = session
      )
    },
    {
      expect_error(
        chat_module$clear(),
        "Use `chat\\$new_chat\\(\\)`"
      )
      expect_error(
        chat_module$clear(
          messages = list(list(role = "assistant", content = "seed"))
        ),
        "Use `chat\\$new_chat\\(\\)`"
      )
      expect_error(
        chat_module$clear(client_history = "set"),
        "Use `chat\\$new_chat\\(\\)`"
      )
      expect_error(
        chat_module$clear(client_history = "append"),
        "Use `chat\\$new_chat\\(\\)`"
      )
      expect_error(
        chat_module$clear(client_history = "keep"),
        "Use `chat\\$new_chat\\(\\)`"
      )
    }
  )
})

test_that("history-disabled chat_server new_chat errors", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = FALSE,
        session = session
      )
    },
    {
      expect_error(
        chat_module$new_chat(),
        "without conversation history enabled"
      )
    }
  )
})

test_that("history-disabled chat_server clear keeps client-history modes", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client(turns = list("existing"))
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = FALSE,
        session = session
      )
    },
    {
      expect_no_error(chat_module$clear())
      expect_length(client$get_turns(), 0)

      expect_no_error(chat_module$clear(
        messages = list(list(role = "assistant", content = "seed")),
        client_history = "set"
      ))
      expect_length(client$get_turns(), 1)
    }
  )
})

test_that("chat_server() history save returns FALSE before a conversation exists", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = TRUE,
        session = session
      )
    },
    {
      expect_identical(chat_module$history$save(), FALSE)
    }
  )
})

test_that("chat_server() history save persists an active conversation", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  store <- InMemoryConversationStore$new()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(
          store = store,
          scope = "test-user",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      submit_chat_input(session, "hello", id = "chat")
      wait_for(session, function() length(client$get_turns()) == 2L)
      partition <- resolve_history_owner(session, "chat")$partition
      expect_false(is.null(partition))

      expect_identical(chat_module$history$save(), TRUE)
      id <- shiny::isolate(chat_module$history$conversation_id())
      expect_equal(
        store$get(partition, id)$title,
        shiny::isolate(chat_module$history$title())
      )
      expect_length(store$list(partition), 1)
    }
  )
})

test_that("chat_server() history save finds a non-default chat id", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  store <- InMemoryConversationStore$new()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "mychat",
        client,
        history = history_options(
          store = store,
          scope = "test-user",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      submit_chat_input(session, "hello", id = "mychat")
      wait_for(session, function() length(client$get_turns()) == 2L)
      partition <- resolve_history_owner(session, "mychat")$partition
      expect_false(is.null(partition))

      expect_identical(chat_module$history$save(), TRUE)
      id <- shiny::isolate(chat_module$history$conversation_id())
      expect_equal(
        store$get(partition, id)$title,
        shiny::isolate(chat_module$history$title())
      )
      expect_length(store$list(partition), 1)
    }
  )
})

test_that("chat_server() history save returns FALSE when history is disabled", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = FALSE,
        session = session
      )
    },
    {
      expect_identical(chat_module$history$save(), FALSE)
    }
  )
})

test_that("chat_server() accepts history = history_options() config", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  config <- history_options(store = "memory", max_store_mb = 10)
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = config,
        session = session
      )
    },
    {
      expect_true(is.environment(chat_module$history))
      expect_identical(chat_module$history$save(), FALSE)
    }
  )
})

test_that("chat_server() with a non-default module id wires on_save/on_restore to the live owner", {
  # Regression: chat_app.R used to look up the history owner under a
  # hardcoded chat id instead of the chat's own id, so on_save()/
  # on_restore() silently no-oped for any id != "chat".
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  saved <- 0L
  restored <- list()
  chat_module <- NULL

  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "mychat",
        client,
        history = history_options(
          store = "memory",
          scope = "u1",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
      chat_module$history$on_save(function(values) {
        saved <<- saved + 1L
        values$marker <- "saved"
        values
      })
      chat_module$history$on_restore(function(values) {
        restored[[length(restored) + 1L]] <<- values
      })
    },
    {
      submit_chat_input(session, "one", id = "mychat")
      wait_for(session, function() length(client$get_turns()) == 2L)
      expect_gte(saved, 1L)
      first_id <- shiny::isolate(chat_module$history$conversation_id())

      chat_module$new_chat()
      submit_chat_input(session, "two", id = "mychat")
      wait_for(session, function() length(client$get_turns()) == 2L)

      session$setInputs(mychat_history_select = list(id = first_id))
      expect_length(restored, 1L)
      expect_identical(restored[[1]]$marker, "saved")
    }
  )
})

test_that("same scope with different chat ids is isolated", {
  store <- InMemoryConversationStore$new()
  rec <- v1_record("chat a")
  store$put(conversation_partition("chat-a", "browser-1"), rec)

  expect_equal(
    store$get(conversation_partition("chat-a", "browser-1"), rec$id)$id,
    rec$id
  )
  expect_null(store$get(conversation_partition("chat-b", "browser-1"), rec$id))
  expect_length(store$list(conversation_partition("chat-b", "browser-1")), 0)
})

test_that("namespaced chat ids are distinct partitions", {
  store <- InMemoryConversationStore$new()
  rec <- v1_record("module one")
  ns1 <- conversation_partition("mod1-chat", "browser-1")
  ns2 <- conversation_partition("mod2-chat", "browser-1")

  store$put(ns1, rec)

  expect_equal(store$get(ns1, rec$id)$id, rec$id)
  expect_null(store$get(ns2, rec$id))
})

test_that("chat_enable_history uses resolved id for partition chat id", {
  skip_if_not_installed("ellmer")
  # chat_enable_history() is soft-deprecated; this test is about the
  # partition id, so keep the deprecation signal out of it.
  withr::local_options(lifecycle_verbosity = "quiet")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()

  shiny::testServer(
    function(input, output, session) {
      # chat_enable_history() needs chat_server() to register the chat.
      chat_server("mod-chat", client, history = FALSE, session = session)
      chat_enable_history(
        "mod-chat",
        client,
        options = history_options(
          store = store,
          scope = "browser-1",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      submit_chat_input(session, "hello", id = "mod-chat")
      wait_for(session, function() length(client$get_turns()) == 2L)

      partition <- conversation_partition(session$ns("mod-chat"), "browser-1")
      expect_length(store$list(partition), 1)
      expect_length(
        store$list(conversation_partition("chat", "browser-1")),
        0
      )
    }
  )
})

test_that("chat_enable_history uses module namespace in partition chat id", {
  skip_if_not_installed("ellmer")
  withr::local_options(lifecycle_verbosity = "quiet")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()

  chat_mod <- function(id) {
    shiny::moduleServer(id, function(input, output, session) {
      chat_server("chat", client, history = FALSE, session = session)
      chat_enable_history(
        "chat",
        client,
        options = history_options(
          store = store,
          scope = "browser-1",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    })
  }

  shiny::testServer(chat_mod, args = list(id = "mod1"), {
    submit_chat_input(session, "hello")
    wait_for(session, function() length(client$get_turns()) == 2L)

    partition <- conversation_partition(session$ns("chat"), "browser-1")
    expect_length(store$list(partition), 1)
    expect_length(store$list(conversation_partition("chat", "browser-1")), 0)
  })
})

test_that("deprecated bookmark_on_input warns", {
  skip_if_not_installed("ellmer")
  client <- mock_chat_client()

  expect_warning(
    shiny::testServer(
      function(input, output, session) {
        chat_server("chat", client, bookmark_on_input = TRUE, session = session)
      },
      {
        NULL
      }
    ),
    "deprecated"
  )
})

test_that("deprecated bookmark_on_response warns", {
  skip_if_not_installed("ellmer")
  client <- mock_chat_client()

  expect_warning(
    shiny::testServer(
      function(input, output, session) {
        chat_server(
          "chat",
          client,
          bookmark_on_response = TRUE,
          session = session
        )
      },
      {
        NULL
      }
    ),
    "deprecated"
  )
})

test_that("set_client rebinds legacy bookmarks without restoring the UI again", {
  withr::local_options(lifecycle_verbosity = "quiet")
  client <- deterministic_chat()
  replacement <- deterministic_chat()
  bindings <- list()
  cancelled <- 0L
  local_mocked_bindings(
    chat_restore = function(id, client, ..., restore_ui = TRUE) {
      bindings[[length(bindings) + 1L]] <<- list(client, restore_ui)
      function() cancelled <<- cancelled + 1L
    }
  )
  shiny::testServer(
    function(input, output, session) {
      chat <- chat_server(
        "chat",
        client,
        history = FALSE,
        bookmark_on_input = TRUE,
        session = session
      )
    },
    {
      chat$set_client(replacement, sync = FALSE)
      expect_identical(
        bindings,
        list(list(client, TRUE), list(replacement, FALSE))
      )
      expect_identical(cancelled, 1L)
    }
  )
})

test_that("max_store_mb large enough to overflow a 32-bit integer does not produce NA (regression)", {
  # as.integer(2048 * 1024 * 1024) overflows .Machine$integer.max and yields
  # NA, which previously broke the `total <= max_bytes` comparison. The v2
  # owner's boot does the same conversion the v1 controller did.
  owner <- HistoryOwnerV2$new(
    chat_id = "test",
    client = NULL,
    store = InMemoryConversationStore$new(),
    scope = "user1",
    session = shiny::MockShinySession$new(),
    max_store_mb = 2048
  )

  max_bytes <- owner$.__enclos_env__$private$max_store_bytes
  expect_false(is.na(max_bytes))
  expect_equal(max_bytes, 2048 * 1024 * 1024)
})

test_that("FileConversationStore$total_size() does not overflow a 32-bit integer (regression)", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  rec <- v1_record("big")
  partition <- conversation_partition("test", "user1")
  store$put(partition, rec)

  # as.integer(sum(file.size(files))) overflows past ~2GB and returns NA.
  # Stub file.size() to simulate a scope whose files exceed that threshold.
  testthat::local_mocked_bindings(
    file.size = function(...) 3e9,
    .package = "base"
  )

  total <- store$total_size(partition)
  expect_false(is.na(total))
  expect_equal(total, 9e9)
})

test_that("init waits for browser token when session$user is set (browser restore)", {
  # Regression: on Connect (or any authenticated Shiny deployment), session$user
  # is available immediately, so the scope used to resolve in the first
  # reactive flush -- before the browser sends _history_browser_token and
  # _history_current_id (which arrive only after Shiny's initializedPromise
  # resolves). The init decision would run with current_id = NULL and the
  # active conversation would never be restored.
  # v2 resolves the scope from session$user at once, but the initial
  # decision stays open until the restore input arrives (input-bound
  # restore), so the saved conversation is still restored.
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  session <- shiny::MockShinySession$new()
  session$user <- "testuser"
  store <- InMemoryConversationStore$new()
  rec_id <- seed_saved_conversation(
    store,
    conversation_partition(session$ns("chat"), "testuser")
  )
  chat_module <- NULL

  server <- function(input, output, session) {
    chat_module <<- chat_server(
      "chat",
      client,
      history = history_options(store = store, title = NULL),
      session = session
    )
  }

  shiny::testServer(server, session = session, {
    # First flush: the restore input has not arrived. The chat must still be
    # closed to history actions and nothing is restored.
    expect_null(shiny::isolate(chat_module$history$conversation_id()))
    expect_error(chat_module$new_chat(), "before conversation history")

    # The client sends token + current_id together (initializedPromise).
    session$setInputs(
      chat_history_browser_token = "tok-abc",
      chat_history_current_id = rec_id
    )

    expect_equal(shiny::isolate(chat_module$history$conversation_id()), rec_id)
    expect_length(client$get_turns(), 2L)
  })
})

test_that("bookmark startup restores history state after activating conversation", {
  skip_if_not_installed("ellmer")
  withr::local_options(lifecycle_verbosity = "quiet")

  old_bookmark_store <- shiny::getShinyOption("bookmarkStore", NULL)
  withr::defer(shiny::shinyOptions(bookmarkStore = old_bookmark_store))

  client <- deterministic_chat()
  session <- shiny::MockShinySession$new()
  store <- InMemoryConversationStore$new()
  rec_id <- seed_saved_conversation(
    store,
    conversation_partition(session$ns("chat"), "test-user"),
    on_save = function(values) c(values, list(marker = "from-history"))
  )
  session$restoreContext <- list(
    active = TRUE,
    values = list(chat_history_conversation_id = rec_id)
  )

  restored_marker <- NULL
  observed_id <- NULL
  chat_module <- NULL
  server <- function(input, output, session) {
    shiny::shinyOptions(bookmarkStore = "server")
    # chat_enable_history() needs chat_server() to register the chat.
    chat_module <<- chat_server(
      "chat",
      client,
      history = FALSE,
      session = session
    )
    chat_enable_history(
      "chat",
      client,
      on_restore = function(values) {
        restored_marker <<- values$marker
        observed_id <<- shiny::isolate(chat_module$history$conversation_id())
      },
      options = history_options(
        restore_mode = "bookmark",
        store = store,
        scope = "test-user",
        title = NULL
      )
    )
  }

  shiny::testServer(server, session = session, {
    session$flushReact()

    expect_identical(restored_marker, "from-history")
    expect_identical(observed_id, rec_id)
  })
})

test_that("bookmark startup restores history state in a module (namespaced stamp)", {
  skip_if_not_installed("ellmer")
  withr::local_options(lifecycle_verbosity = "quiet")

  old_bookmark_store <- shiny::getShinyOption("bookmarkStore", NULL)
  withr::defer(shiny::shinyOptions(bookmarkStore = old_bookmark_store))

  client <- deterministic_chat()
  root_session <- shiny::MockShinySession$new()
  mod_session <- root_session$makeScope("mod")
  store <- InMemoryConversationStore$new()
  partition <- conversation_partition(mod_session$ns("chat"), "test-user")
  rec_id <- seed_saved_conversation(
    store,
    partition,
    on_save = function(values) c(values, list(marker = "from-history"))
  )
  # Module onBookmark values are namespaced with session$ns() on write, and
  # the restore context is the root context, so the stamp key arrives
  # namespaced.
  root_session$restoreContext <- list(
    active = TRUE,
    values = stats::setNames(
      list(rec_id),
      mod_session$ns("chat_history_conversation_id")
    )
  )

  restored_marker <- NULL
  observed_id <- NULL
  chat_module <- NULL
  server <- function(input, output, session) {
    shiny::shinyOptions(bookmarkStore = "server")
    chat_module <<- chat_server(
      "chat",
      client,
      history = FALSE,
      session = mod_session
    )
    chat_enable_history(
      "chat",
      client,
      on_restore = function(values) {
        restored_marker <<- values$marker
        observed_id <<- shiny::isolate(chat_module$history$conversation_id())
      },
      options = history_options(
        restore_mode = "bookmark",
        store = store,
        scope = "test-user",
        title = NULL
      ),
      session = mod_session
    )
  }

  shiny::testServer(server, session = root_session, {
    session$flushReact()

    expect_identical(restored_marker, "from-history")
    expect_identical(observed_id, rec_id)
  })
})

test_that("set_client() does not re-render the UI or double-fire on_restore (regression)", {
  # Regression: chat_enable_history() was re-run from scratch on every
  # set_client() swap, spinning up a fresh controller/init effect with no
  # equivalent of chat_restore()'s restore_ui = FALSE. The new init effect
  # read the unchanged browser-localStorage current_id, found the
  # already-active conversation, and called replay_ui() (clearing +
  # re-rendering the chat) plus restore_after_first_flush() (re-firing
  # on_restore) a second time -- on every swap, not just an edge case.
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()
  session$user <- "testuser"
  store <- InMemoryConversationStore$new()
  rec <- v1_record("Prior conversation")
  store$put(conversation_partition(session$ns("chat"), "testuser"), rec)

  restore_count <- 0
  mod_ref <- NULL

  server <- function(input, output, session) {
    mod <- chat_server(
      "chat",
      client,
      history = history_options(store = store, title = NULL),
      session = session
    )
    mod$history$on_restore(function(values) {
      restore_count <<- restore_count + 1
      values
    })
    mod_ref <<- mod
    mod
  }

  shiny::testServer(server, session = session, {
    session$setInputs(
      chat_history_browser_token = "tok-abc",
      chat_history_current_id = rec$id
    )
    expect_equal(restore_count, 1)

    mod_ref$set_client(mock_chat_client())

    # Trigger the next flush, where a re-registered restore_after_first_flush()
    # would fire if the swap re-ran the restore path.
    session$setInputs(chat_history_browser_token = "tok-abc")
    expect_equal(restore_count, 1)
  })
})

test_that("file-backed turns survive restore, continuation, and a second restore", {
  skip_if_not_installed("ellmer")

  dir <- withr::local_tempdir()
  turn_texts <- function(client) {
    vapply(
      client$get_turns(),
      function(turn) turn@contents[[1]]@text,
      character(1)
    )
  }

  # One app session over the file store: restore `saved_id` (when given),
  # then send each of `texts` and wait for its reply to settle.
  run_session <- function(saved_id = NULL, texts = character(), check) {
    client <- deterministic_chat()
    session <- shiny::MockShinySession$new()
    session$user <- "testuser"
    chat_module <- NULL
    server <- function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        client,
        history = history_options(
          store = FileConversationStore$new(dir = dir),
          title = NULL
        ),
        session = session
      )
    }
    shiny::testServer(server, session = session, {
      session$setInputs(
        chat_history_browser_token = "tok-abc",
        chat_history_current_id = saved_id %||% ""
      )
      if (!is.null(saved_id)) {
        expect_equal(
          shiny::isolate(chat_module$history$conversation_id()),
          saved_id
        )
      }
      expected <- length(client$get_turns())
      for (text in texts) {
        submit_chat_input(session, text)
        expected <- expected + 2L
        wait_for(session, function() length(client$get_turns()) == expected)
      }
      check(client, shiny::isolate(chat_module$history$conversation_id()))
    })
  }

  saved_id <- NULL
  run_session(texts = "hi", check = function(client, id) {
    saved_id <<- id
  })
  expect_false(is.null(saved_id))

  run_session(
    saved_id,
    texts = "again",
    check = function(client, id) {
      expect_identical(id, saved_id)
      expect_identical(
        turn_texts(client),
        c("hi", "echo: hi", "again", "echo: again")
      )
    }
  )

  run_session(saved_id, check = function(client, id) {
    turns <- client$get_turns()
    expect_length(turns, 4)
    expect_true(S7::S7_inherits(turns[[1]], ellmer::UserTurn))
    expect_true(S7::S7_inherits(turns[[2]], ellmer::AssistantTurn))
    expect_identical(
      turn_texts(client),
      c("hi", "echo: hi", "again", "echo: again")
    )
  })
})
