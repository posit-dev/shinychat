# A store that logs every put (detached copy of what the owner handed over)
# so tests can assert admission and completion writes separately.
LoggingStore <- R6::R6Class(
  "LoggingStore",
  inherit = InMemoryConversationStore,
  public = list(
    puts = NULL,
    initialize = function() {
      super$initialize()
      self$puts <- list()
    },
    put = function(partition, record) {
      self$puts[[length(self$puts) + 1L]] <- record
      super$put(partition, record)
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
  restore_mode = "none"
) {
  code <- rlang::enquo(code)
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
        restore_mode = restore_mode
      )
      if (!is.null(on_save)) {
        chat$history$on_save(on_save)
      }
    },
    {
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
    }
  )
}

wire_actions <- function(spy) {
  lapply(spy$messages, function(message) message$message$action)
}
