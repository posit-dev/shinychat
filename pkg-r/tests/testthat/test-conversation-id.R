# A store whose writes can be made to fail, to exercise failure ordering
# in the kept chat_server() tests below.
CidFlakyStore <- R6::R6Class(
  "CidFlakyStore",
  inherit = InMemoryConversationStore,
  public = list(
    fail_puts = FALSE,
    put = function(partition, record) {
      if (self$fail_puts) {
        stop("store unavailable")
      }
      super$put(partition, record)
    }
  )
)

# Drain pending async work and reactive flushes for a MockShinySession.
cid_pump <- function(session, n = 10) {
  for (i in seq_len(n)) {
    later::run_now(0.05)
    session$flushReact()
  }
}

# Pump until the response task settles. Async stream consumption is scheduled
# over many event-loop ticks, so a fixed handful of pumps is not enough.
cid_wait_idle <- function(session, mod, timeout = 5) {
  deadline <- Sys.time() + timeout
  while (shiny::isolate(mod$status()) != "idle" && Sys.time() < deadline) {
    later::run_now(0.05)
    session$flushReact()
  }
  cid_pump(session)
}

# history_options() for the chat_server() tests below: a string scope and no
# restore decision, so the chat admits input from the first flush (v2 owner).
cid_history_options <- function(store = "memory", ...) {
  history_options(
    store = store,
    scope = "test-user",
    title = NULL,
    restore_mode = "none",
    ...
  )
}

# Send one message and wait until the exchange settles: the client holds the
# user and assistant turns and the response task is idle again.
cid_exchange <- function(session, mod, client, text, turns = 2L) {
  submit_chat_input(session, text)
  wait_for(session, function() {
    length(client$get_turns()) == turns &&
      identical(shiny::isolate(mod$status()), "idle")
  })
}

# --- chat_server() integration ----------------------------------------------

test_that("conversation_id() is NULL initially and allocated before the first model call", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  mod <- NULL
  id_seen_by_client <- NULL
  binding_seen_by_client <- NULL
  client$stream_async <- function(...) {
    # The managed model call must already observe a non-NULL ID, both via
    # the public reactive and via its own `conversation_id` binding.
    id_seen_by_client <<- shiny::isolate(mod$history$conversation_id())
    binding_seen_by_client <<- client$conversation_id
    "response"
  }

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(),
        session = session
      )
    },
    {
      expect_null(shiny::isolate(mod$history$conversation_id()))
      expect_null(client$conversation_id)

      submit_chat_input(session, "hi")
      cid_pump(session)

      expect_false(is.null(id_seen_by_client))
      expect_identical(
        shiny::isolate(mod$history$conversation_id()),
        id_seen_by_client
      )
      expect_identical(binding_seen_by_client, id_seen_by_client)
      expect_identical(client$conversation_id, id_seen_by_client)
    }
  )
})

test_that("the public reactive and the stored record report the same ID", {
  skip_if_not_installed("ellmer")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(store = store),
        session = session
      )
    },
    {
      submit_chat_input(session, "hi")
      cid_wait_idle(session, mod)

      stored <- store$list(resolve_history_owner(session, "chat")$partition)
      expect_length(stored, 1)
      expect_identical(
        stored[[1]]$id,
        shiny::isolate(mod$history$conversation_id())
      )
    }
  )
})

test_that("failed and retried calls report the same conversation ID", {
  skip_if_not_installed("ellmer")

  session <- shiny::MockShinySession$new()
  client <- mock_chat_client()
  mod <- NULL
  attempts <- 0
  ids_seen <- character(0)
  client$stream_async <- function(...) {
    attempts <<- attempts + 1
    ids_seen <<- c(ids_seen, shiny::isolate(mod$history$conversation_id()))
    if (attempts == 1) {
      stop("boom")
    }
    "recovered"
  }

  # Driven against a session we keep open, since settling an ExtendedTask and
  # then letting testServer() tear its session down leaks an unhandled
  # rejection.
  mod <- shiny::withReactiveDomain(session, {
    chat_server(
      "chat",
      client,
      history = cid_history_options(),
      session = session
    )
  })

  shiny::withReactiveDomain(session, {
    session$setInputs(chat_history_browser_token = "tok")
    session$flushReact()

    # The failed call surfaces as warnings from the response task.
    suppressWarnings({
      submit_chat_input(session, "hi")
      deadline <- Sys.time() + 5
      while (
        is.null(shiny::isolate(mod$last_error())) && Sys.time() < deadline
      ) {
        later::run_now(0.05)
        session$flushReact()
      }
    })
    expect_false(is.null(shiny::isolate(mod$last_error())))

    submit_chat_input(session, "retry")
    deadline <- Sys.time() + 5
    while (
      (!is.null(shiny::isolate(mod$last_error())) ||
        shiny::isolate(mod$status()) != "idle") &&
        Sys.time() < deadline
    ) {
      later::run_now(0.05)
      session$flushReact()
    }
    later::run_now(0.05)
    session$flushReact()

    expect_equal(attempts, 2)
    expect_length(ids_seen, 2)
    expect_identical(ids_seen[[1]], ids_seen[[2]])
  })
})

test_that("restore and switch update the public conversation_id() reactive", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(),
        session = session
      )
    },
    {
      cid_exchange(session, mod, client, "one")
      id1 <- shiny::isolate(mod$history$conversation_id())

      mod$new_chat()
      expect_null(shiny::isolate(mod$history$conversation_id()))

      cid_exchange(session, mod, client, "two")
      id2 <- shiny::isolate(mod$history$conversation_id())
      expect_false(identical(id1, id2))

      session$setInputs(chat_history_select = list(id = id1))
      expect_identical(shiny::isolate(mod$history$conversation_id()), id1)
    }
  )
})

test_that("set_client() preserves the conversation ID", {
  skip_if_not_installed("ellmer")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(store = store),
        session = session
      )
    },
    {
      cid_exchange(session, mod, client, "hi")
      id <- shiny::isolate(mod$history$conversation_id())
      expect_false(is.null(id))

      new_client <- deterministic_chat()
      mod$set_client(new_client)
      cid_pump(session)
      expect_identical(shiny::isolate(mod$history$conversation_id()), id)

      # The swap never reallocates the ID: the next exchange continues the
      # same stored conversation.
      cid_exchange(session, mod, new_client, "again", turns = 4L)
      expect_identical(shiny::isolate(mod$history$conversation_id()), id)
      expect_length(
        store$list(resolve_history_owner(session, "chat")$partition),
        1
      )
    }
  )
})

test_that("with history = FALSE the conversation_id() reactive stays NULL", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  mod <- NULL
  client$stream_async <- function(...) "response"

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server("chat", client, history = FALSE, session = session)
    },
    {
      session$setInputs(chat_user_input = "hi")
      cid_pump(session)
      expect_null(shiny::isolate(mod$history$conversation_id()))
      expect_null(client$conversation_id)
    }
  )
})

test_that("set_client(sync = FALSE) leaves the saved conversation untouched", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(store = store),
        session = session
      )
    },
    {
      partition <- resolve_history_owner(session, "chat")$partition
      cid_exchange(session, mod, client, "hi")
      saved_id <- shiny::isolate(mod$history$conversation_id())
      saved_record <- store$get(partition, saved_id)
      puts_before <- length(store$puts)
      expect_false(is.null(saved_id))

      new_client <- deterministic_chat()
      mod$set_client(new_client, sync = FALSE)
      cid_pump(session)

      # C: v2 keeps the active conversation across a swap (R10) instead of
      # starting a fresh controller; the unsynced client is detached, so it
      # is never saved over the stored record.
      expect_identical(shiny::isolate(mod$history$conversation_id()), saved_id)
      expect_false(mod$history$save())

      # The swap itself writes nothing, and the saved record is untouched.
      expect_length(store$puts, puts_before)
      expect_identical(store$get(partition, saved_id), saved_record)
      expect_length(store$list(partition), 1)
    }
  )
})

# Regression: the greeting block in chat_server() used to assign a plain
# local over the `history_controller` reactiveVal, breaking every
# submission (and conversation_id()) whenever `greeting` was set.
test_that("submission and conversation_id() work when greeting is set", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  mod <- NULL
  client$stream_async <- function(...) "response"

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        greeting = "Hello!",
        history = cid_history_options(),
        session = session
      )
    },
    {
      submit_chat_input(session, "hi")
      cid_wait_idle(session, mod)

      expect_identical(shiny::isolate(mod$status()), "idle")
      expect_match(shiny::isolate(mod$history$conversation_id()), "^c_")
    }
  )
})

# --- Client telemetry handoff -------------------------------------------------

test_that("a managed response still works for clients without the binding", {
  skip_if_not_installed("ellmer")

  client <- .make_test_client()
  client$last_turn <- function() NULL
  stream_called <- FALSE
  client$stream_async <- function(...) {
    stream_called <<- TRUE
    "response"
  }

  shiny::testServer(
    function(input, output, session) {
      chat_server(
        "chat",
        client,
        history = cid_history_options(),
        session = session
      )
    },
    {
      submit_chat_input(session, "hi")
      cid_pump(session)

      # The response runs and no member is added: identity features keep
      # working, only the telemetry handoff is skipped.
      expect_true(stream_called)
      expect_false("conversation_id" %in% names(client))
    }
  )
})


test_that("chat$history$title() follows the submission and response lifecycle", {
  skip_if_not_installed("ellmer")

  mod <- NULL
  title_during_call <- "unset"
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    title_during_call <<- shiny::isolate(mod$history$title())
    "response"
  })

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(),
        session = session
      )
    },
    {
      expect_null(shiny::isolate(mod$history$title()))

      cid_exchange(session, mod, client, "hi there")
      # C: v2 persists the conversation at admission, so the fallback title
      # is already published when the model is called.
      expect_false(is.null(title_during_call))
      expect_identical(shiny::isolate(mod$history$title()), title_during_call)

      id <- shiny::isolate(mod$history$conversation_id())
      session$setInputs(chat_history_rename = list(id = id, title = "Renamed"))
      expect_identical(shiny::isolate(mod$history$title()), "Renamed")

      mod$new_chat()
      expect_null(shiny::isolate(mod$history$title()))
    }
  )
})

test_that("with history = FALSE chat$history$title() stays NULL", {
  skip_if_not_installed("ellmer")

  client <- mock_chat_client()
  mod <- NULL
  client$stream_async <- function(...) "response"

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server("chat", client, history = FALSE, session = session)
    },
    {
      submit_chat_input(session, "hi")
      cid_pump(session)
      expect_null(shiny::isolate(mod$history$title()))
    }
  )
})

test_that("set_client() preserves the active saved title", {
  skip_if_not_installed("ellmer")

  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(),
        session = session
      )
    },
    {
      cid_exchange(session, mod, client, "hi there")
      id <- shiny::isolate(mod$history$conversation_id())
      session$setInputs(
        chat_history_rename = list(id = id, title = "Kept title")
      )

      mod$set_client(deterministic_chat())
      cid_pump(session)

      expect_identical(shiny::isolate(mod$history$title()), "Kept title")
    }
  )
})

test_that("set_client() keeps the title of a conversation whose first write failed", {
  skip_if_not_installed("ellmer")

  store <- CidFlakyStore$new()
  client <- deterministic_chat()
  mod <- NULL

  shiny::testServer(
    function(input, output, session) {
      mod <<- chat_server(
        "chat",
        client,
        history = cid_history_options(store = store),
        session = session
      )
    },
    {
      # C: v2 keeps the admitted conversation live in memory when its first
      # write fails (a warning, not a refusal), so `title()` follows the live
      # record rather than waiting for a successful save (v1 withheld it).
      store$fail_puts <- TRUE
      suppressWarnings({
        submit_chat_input(session, "hi there")
        cid_wait_idle(session, mod)
      })
      partition <- resolve_history_owner(session, "chat")$partition
      expect_length(store$list(partition), 0)
      id <- shiny::isolate(mod$history$conversation_id())
      title <- shiny::isolate(mod$history$title())
      expect_false(is.null(id))
      expect_false(is.null(title))

      store$fail_puts <- FALSE
      mod$set_client(deterministic_chat())
      cid_pump(session)
      expect_identical(shiny::isolate(mod$history$conversation_id()), id)
      expect_identical(shiny::isolate(mod$history$title()), title)

      # Once the store recovers, save() persists that same record.
      expect_true(mod$history$save())
      expect_identical(store$get(partition, id)$title, title)
    }
  )
})
