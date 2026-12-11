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

# Run `code` in a testServer with a public `chat_server()` registration.
# All input is correlated (correlated wire admission).
with_hist_v2_chat <- function(
  client,
  store,
  code,
  greeting = NULL,
  restore_id = NULL,
  on_save = NULL,
  title = NULL,
  restore_mode = "none",
  max_store_mb = NULL,
  session = NULL,
  scope = "u1"
) {
  if (!is.null(restore_id) && identical(restore_mode, "bookmark")) {
    stop(
      "with_hist_v2_chat(restore_id = , restore_mode = 'bookmark') is not ",
      "supported: bookmark mode has no input-bound restore. Give the test ",
      "a caller-provided session whose $restoreContext carries a ",
      "chat_history_exchange_pointer (pattern in test-chat_history_v2_bookmark.R)."
    )
  }
  # The harness's restore convenience goes through the public restore
  # input: "none" has no restore input at all, so a restore_id switches
  # the boot to "browser" and then sets that input.
  if (!is.null(restore_id) && identical(restore_mode, "none")) {
    restore_mode <- "browser"
  }
  code <- rlang::enquo(code)
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  server <- function(input, output, session) {
    # Harness normalization: MockShinySession prefixes `ns()` with
    # "mock-session-" where a real root ShinySession's `ns()` is identity,
    # so `resolve_id()` (and with it the v2 partition) would compute a
    # different chat id here than in production. Reset a plain mock to
    # identity; module scopes (SessionProxy) are left alone and keep their
    # module prefix.
    if (inherits(session, "MockShinySession")) {
      session$.__enclos_env__$private$nsPrefix <- NULL
    }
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
      history = history_options(
        store = store,
        scope = scope,
        restore_mode = restore_mode,
        title = title,
        max_store_mb = max_store_mb
      ),
      session = session
    )
    if (!is.null(on_save)) {
      chat$history$on_save(on_save)
    }
  }
  # A caller-provided session (for instance one whose `onBookmark` records
  # its registrations instead of Shiny's no-op) takes the place of the
  # default `MockShinySession`.
  test_expr <- quote({
    # The default scope's partition, computed here so ~30 call sites keep
    # using `partition` unchanged. With any other scope the owner has no
    # partition at boot and each test computes its own.
    partition <- if (identical(scope, "u1")) {
      conversation_partition("chat", "u1")
    }
    if (!is.null(restore_id)) {
      restore_input <- if (identical(restore_mode, "url")) {
        "chat_history_url_id"
      } else {
        "chat_history_current_id"
      }
      do.call(
        session$setInputs,
        stats::setNames(list(restore_id), restore_input)
      )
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

# Submit chat input the way the browser does: through the registered
# "shinychat.userInput" handler. `session$setInputs()` alone skips input
# handlers, so a history chat would never admit the message. The real
# admission handler runs first; only an admitted (non-NULL) value becomes
# `input$<id>_user_input`.
submit_chat_input <- function(
  session,
  text,
  id = "chat",
  client_message_id = NULL
) {
  value <- list(
    text = text,
    client_message_id = client_message_id %||%
      paste0("msg-", rlang::hash(list(text, Sys.time(), stats::runif(1))))
  )
  contents <- user_input_contents(
    value,
    session,
    paste0(id, "_user_input:shinychat.userInput")
  )
  if (!is.null(contents)) {
    args <- stats::setNames(list(contents), paste0(id, "_user_input"))
    do.call(session$setInputs, args)
  }
  invisible(contents)
}

# Run one real exchange in a throwaway session and file the stored
# conversation under `partition` of `store`. The deterministic client
# reply is `echo: <text>`.
seed_saved_conversation <- function(
  store,
  partition,
  text = "hello",
  on_save = NULL
) {
  seed_store <- InMemoryConversationStore$new()
  seed_client <- deterministic_chat()
  chat_module <- NULL
  id <- NULL
  shiny::testServer(
    function(input, output, session) {
      chat_module <<- chat_server(
        "chat",
        seed_client,
        history = history_options(
          store = seed_store,
          scope = "seed",
          title = NULL,
          restore_mode = "none"
        ),
        session = session
      )
    },
    {
      if (!is.null(on_save)) {
        chat_module$history$on_save(on_save)
      }
      submit_chat_input(session, text)
      wait_for(session, function() length(seed_client$get_turns()) == 2L)
      id <<- shiny::isolate(chat_module$history$conversation_id())
      store$put(
        partition,
        seed_store$get(resolve_history_owner(session, "chat")$partition, id)
      )
    }
  )
  id
}

# Reach a stored conversation from a browser page that has just opened
# (public url-mode restore). Paparazzi owns navigation and waits for the new
# Shiny session; callers assign the returned page context.
open_conversation <- function(page, id) {
  history_pz_open_conversation(page, id)
}

# The rows an exchange node displays, as `role: text` strings, in replay
# order: its `input` (the sole owner of the user's row), then its messages.
node_display <- function(node) {
  rows <- c(list(node$input), node$messages)
  vapply(
    Filter(Negate(is.null), rows),
    function(message) {
      paste0(message$role, ": ", message$segments[[1]]$content)
    },
    character(1)
  )
}

# Count how many times each conversation's record.json is parsed while
# `code` runs. Returns a named integer vector (conversation id -> parses);
# the parse sites all read `record.json` through jsonlite::fromJSON().
count_record_json_parses <- function(code) {
  counts <- integer(0)
  real <- jsonlite::fromJSON
  testthat::local_mocked_bindings(
    fromJSON = function(txt, ...) {
      if (is.character(txt) && identical(basename(txt), "record.json")) {
        id <- basename(dirname(txt))
        counts[id] <<- (if (is.na(counts[id])) 0L else counts[[id]]) + 1L
      }
      real(txt, ...)
    },
    .package = "jsonlite"
  )
  force(code)
  counts
}
