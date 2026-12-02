# A store that logs every put (detached copy of what the owner handed over)
# so tests can assert admission and completion writes separately. For
# eviction work it also logs successful deletes, lets a test pin a record's
# reported `size_bytes` by ID, and can fail deletes and puts by ID.
LoggingStore <- R6::R6Class(
  "LoggingStore",
  inherit = InMemoryConversationStore,
  public = list(
    puts = NULL,
    deletes = NULL,
    # Named list: record ID -> the size_bytes its list() metas report.
    sizes = NULL,
    # Record IDs whose delete() fails (the record stays stored).
    fail_delete = NULL,
    # Record IDs whose put() fails before anything is stored or logged.
    fail_put = NULL,
    # When TRUE, list() fails outright (an unreadable partition).
    fail_list = FALSE,
    initialize = function() {
      super$initialize()
      self$puts <- list()
      self$deletes <- list()
      self$sizes <- list()
      self$fail_delete <- character(0)
      self$fail_put <- character(0)
    },
    list = function(partition) {
      if (isTRUE(self$fail_list)) {
        rlang::abort("injected list failure")
      }
      metas <- super$list(partition)
      for (i in seq_along(metas)) {
        size <- self$sizes[[metas[[i]]$id]]
        if (!is.null(size)) {
          metas[[i]]$size_bytes <- size
        }
      }
      metas
    },
    put = function(partition, record) {
      if (record$id %in% self$fail_put) {
        rlang::abort(paste0("injected put failure for ", record$id))
      }
      self$puts[[length(self$puts) + 1L]] <- record
      super$put(partition, record)
    },
    delete = function(partition, id) {
      if (id %in% self$fail_delete) {
        rlang::abort(paste0("injected delete failure for ", id))
      }
      super$delete(partition, id)
      self$deletes[[length(self$deletes) + 1L]] <- id
    }
  )
)

wait_for <- function(session, predicate, timeout = 5) {
  deadline <- Sys.time() + timeout
  while (!predicate() && Sys.time() < deadline) {
    later::run_now(0.02)
    session$flushReact()
  }
  expect_true(predicate())
  # Drain trailing promise callbacks (ExtendedTask status updates) so they
  # do not run after the test session is torn down.
  for (i in 1:5) {
    later::run_now(0.02)
    session$flushReact()
  }
}

only_record <- function(store, partition) {
  metas <- store$list(partition)
  expect_length(metas, 1L)
  store$get(partition, metas[[1]]$id)
}

# Run `code` in a testServer where chat_server() (history disabled) and the
# explicit v2 owner boot are both registered, as an isolated app would.
with_v2_chat <- function(
  client,
  store,
  code,
  greeting = NULL,
  restore_id = NULL,
  correlated_input = FALSE,
  on_save = NULL,
  title = NULL,
  restore_mode = "none",
  max_store_mb = NULL,
  session = NULL
) {
  code <- rlang::enquo(code)
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  server <- function(input, output, session) {
    session$sendCustomMessage <- function(type, message) {
      spy$messages[[length(spy$messages) + 1L]] <<- list(
        type = type,
        message = message
      )
    }
    chat <- chat_server(
      "chat",
      client,
      greeting = greeting,
      history = FALSE,
      session = session
    )
    boot_history_owner_v2(
      "chat",
      client,
      store,
      scope = "u1",
      session = session,
      restore_id = restore_id,
      correlated_input = correlated_input,
      title = title,
      restore_mode = restore_mode,
      max_store_mb = max_store_mb
    )
    if (!is.null(on_save)) {
      chat$history$on_save(on_save)
    }
  }
  # A caller-provided session (for instance one whose `onBookmark` records
  # its registrations instead of Shiny's no-op) takes the place of the
  # default `MockShinySession`.
  test_expr <- quote({
    partition <- conversation_partition("chat", "u1")
    if (!is.null(restore_id)) {
      session$flushReact()
    }
    rlang::eval_tidy(
      code,
      data = list(
        session = session,
        partition = partition,
        spy = spy,
        chat = chat
      )
    )
  })
  rlang::inject({
    if (is.null(session)) {
      shiny::testServer(server, !!test_expr)
    } else {
      shiny::testServer(server, !!test_expr, session = session)
    }
  })
}

wire_actions <- function(spy) {
  lapply(spy$messages, function(message) message$message$action)
}
