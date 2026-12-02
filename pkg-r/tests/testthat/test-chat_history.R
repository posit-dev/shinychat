history_mock_session_with_spy <- function() {
  sess <- shiny::MockShinySession$new()
  spy_env <- new.env(parent = emptyenv())
  spy_env$messages <- list()
  sess$sendCustomMessage <- function(type, msg) {
    spy_env$messages[[length(spy_env$messages) + 1L]] <- list(
      type = type,
      message = msg
    )
  }
  list(session = sess, spy_env = spy_env)
}

history_spy_messages <- function(spy) spy$spy_env$messages

test_that("notify_settled() calls on_settled hook", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )

  calls <- list()
  ctrl$on_settled <- function(restored) {
    calls[[length(calls) + 1]] <<- restored
  }

  ctrl$notify_settled(TRUE)
  ctrl$notify_settled(FALSE)

  expect_equal(calls, list(TRUE, FALSE))
})

test_that("notify_settled() is a no-op when on_settled is unset", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )

  expect_no_error(ctrl$notify_settled(TRUE))
})

test_that("new_chat() notifies on_settled with FALSE", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  calls <- list()
  ctrl$on_settled <- function(restored) {
    calls[[length(calls) + 1]] <<- restored
  }

  ctrl$new_chat()

  expect_equal(calls, list(FALSE))
})

test_that("replay_ui() clears the greeting", {
  spy <- history_mock_session_with_spy()
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  record <- new_conversation_record(title = "t")
  ctrl$replay_ui(record)

  messages <- history_spy_messages(spy)
  types <- vapply(
    messages,
    function(m) m$message$action$type,
    character(1)
  )
  expect_true("greeting_clear" %in% types)
})

test_that("replay_ui() repairs attachment content in existing records", {
  spy <- history_mock_session_with_spy()
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )

  attachment <- list(
    mime = "image/png",
    name = "plot.png",
    size = 3L,
    data_url = "data:image/png;base64,QUJD"
  )
  record <- new_conversation_record(title = "t")
  record$nodes$n_0001 <- list(
    parent = NULL,
    children = list(),
    turns = list(),
    ui = list(list(
      version = STORED_UI_VERSION,
      role = "user",
      segments = list(list(
        content = paste0(
          "See attached\n\n",
          "<img src=\"data:image/png;base64,QUJD\">"
        ),
        content_type = "html"
      )),
      attachments = list(attachment)
    ))
  )
  record$current_leaf <- "n_0001"

  ctrl$replay_ui(record)

  message_actions <- Filter(
    function(message) identical(message$message$action$type, "message"),
    history_spy_messages(spy)
  )
  restored <- message_actions[[1]]$message$action$message
  expect_equal(restored$attachments, list(attachment))
  expect_equal(
    restored$segments,
    list(list(
      content = "See attached",
      content_type = "html"
    ))
  )
})

test_that("replay_ui() preserves cleaned text matching a PDF filename", {
  spy <- history_mock_session_with_spy()
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )

  attachment <- list(
    mime = "application/pdf",
    name = "report.pdf",
    size = 4L,
    data_url = "data:application/pdf;base64,JVBERg=="
  )
  contents <- list(
    ellmer::ContentText("report.pdf"),
    content_from_attachment(attachment)
  )
  turns <- list(ellmer::contents_record(ellmer::UserTurn(contents)))
  record <- extend_record_linear(
    new_conversation_record("test"),
    turns,
    tools = list(),
    attachments = list(attachment)
  )
  expect_true(
    record$nodes$n_0001$ui[[1]]$attachment_content_stripped
  )

  ctrl$replay_ui(record)
  ctrl$replay_ui(record)

  message_actions <- Filter(
    function(message) identical(message$message$action$type, "message"),
    history_spy_messages(spy)
  )
  restored <- lapply(
    message_actions,
    function(action) action$message$action$message$segments
  )
  expect_equal(
    restored,
    rep(
      list(list(list(
        content = "report.pdf",
        content_type = "markdown"
      ))),
      2L
    )
  )
})

test_that("HistoryController$on_response() creates record on first save", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  # Simulate a user turn + assistant turn
  user_turn <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Hello")
        )
      )
    )
  )
  asst_turn <- list(
    class = "ellmer::AssistantTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Hi there")
        )
      )
    )
  )

  ctrl$on_response(list(user_turn, asst_turn))

  expect_false(is.null(ctrl$record))
  expect_equal(ctrl$record$title, "Hello")
  expect_equal(length(ctrl$record$nodes), 2)
  expect_length(store$list(conversation_partition("chat", "test-user")), 1)
})

test_that("HistoryController$on_response() extends existing record", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  turn1 <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Hi")
        )
      )
    )
  )
  turn2 <- list(
    class = "ellmer::AssistantTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Hello")
        )
      )
    )
  )

  ctrl$on_response(list(turn1, turn2))
  expect_equal(length(ctrl$record$nodes), 2)

  turn3 <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "More")
        )
      )
    )
  )
  turn4 <- list(
    class = "ellmer::AssistantTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Sure")
        )
      )
    )
  )

  ctrl$on_response(list(turn1, turn2, turn3, turn4))
  expect_equal(length(ctrl$record$nodes), 4)
})

test_that("HistoryController suppresses saves during replay", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")
  ctrl$is_replaying <- TRUE

  turn1 <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = "Hi")
        )
      )
    )
  )
  ctrl$on_response(list(turn1))

  expect_null(ctrl$record)
  expect_length(store$list(conversation_partition("chat", "test-user")), 0)
})

make_turns <- function(user_text = "Hi", asst_text = "Hello") {
  list(
    list(
      class = "ellmer::UserTurn",
      version = 1,
      props = list(
        contents = list(
          list(
            class = "ellmer::ContentText",
            version = 1,
            props = list(text = user_text)
          )
        )
      )
    ),
    list(
      class = "ellmer::AssistantTurn",
      version = 1,
      props = list(
        contents = list(
          list(
            class = "ellmer::ContentText",
            version = 1,
            props = list(text = asst_text)
          )
        )
      )
    )
  )
}

wait_for_history_title <- function(ctrl, title, source, timeout = 5) {
  wait_until(
    function() {
      identical(ctrl$record$title, title) &&
        identical(ctrl$record$title_source, source)
    },
    timeout = timeout,
    description = sprintf("history title %s to be applied", dQuote(title))
  )
}

test_that("title stays fallback after first response", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(
      store = store,
      title = function(recorded_turns) "Generated Title"
    ),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  ctrl$on_response(make_turns("Hi", "Hello"))

  expect_equal(ctrl$record$response_count, 1L)
  expect_null(ctrl$record$title_source)
})

test_that("titling fires after the second response, exactly once", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(
      store = store,
      title = function(recorded_turns) "Generated Title"
    ),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  ctrl$on_response(make_turns("Hi", "Hello"))
  turns <- c(make_turns("Hi", "Hello"), make_turns("More", "Sure"))
  ctrl$on_response(turns)

  expect_equal(ctrl$record$response_count, 2L)
  wait_for_history_title(ctrl, "Generated Title", "llm")
  expect_equal(ctrl$record$title, "Generated Title")
  expect_equal(ctrl$record$title_source, "llm")
})

test_that("rename between the first and second response blocks auto-titling", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()
  title_promise <- promises::promise_resolve("Generated Title")
  local_mocked_bindings(
    generate_title = function(...) title_promise
  )

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(
      store = store,
      title = function(recorded_turns) "Generated Title"
    ),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  captures <- 0L
  ctrl$add_save_callback(function(values) {
    captures <<- captures + 1L
    values
  })
  ctrl$on_response(make_turns("Hi", "Hello"))
  expect_identical(captures, 1L)
  ctrl$rename(ctrl$record$id, "My Title")
  expect_identical(captures, 1L)

  turns <- c(make_turns("Hi", "Hello"), make_turns("More", "Sure"))
  ctrl$on_response(turns)
  title_callback_finished <- FALSE
  promises::then(title_promise, function(...) {
    title_callback_finished <<- TRUE
  })
  wait_until(
    function() title_callback_finished,
    description = "automatic title callback to finish"
  )

  expect_equal(ctrl$record$title, "My Title")
  expect_equal(ctrl$record$title_source, "user")
})

test_that("titling fires on the second response across sessions", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()

  ctrl1 <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(
      store = store,
      title = function(recorded_turns) "Generated Title"
    ),
    session = shiny::MockShinySession$new()
  )
  ctrl1$partition <- conversation_partition("chat", "test-user")
  ctrl1$on_response(make_turns("Hi", "Hello"))
  conv_id <- ctrl1$record$id

  # Simulate a brand-new session: fresh controller, same backing store,
  # loads the persisted (1-response) conversation before continuing it.
  ctrl2 <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(
      store = store,
      title = function(recorded_turns) "Generated Title"
    ),
    session = shiny::MockShinySession$new()
  )
  ctrl2$partition <- conversation_partition("chat", "test-user")
  ctrl2$record <- store$get(
    conversation_partition("chat", "test-user"),
    conv_id
  )

  turns <- c(make_turns("Hi", "Hello"), make_turns("More", "Sure"))
  captures <- 0L
  ctrl2$add_save_callback(function(values) {
    captures <<- captures + 1L
    values
  })
  ctrl2$on_response(turns)
  expect_identical(captures, 1L)
  wait_for_history_title(ctrl2, "Generated Title", "llm")
  expect_identical(captures, 1L)

  expect_equal(ctrl2$record$title, "Generated Title")
  expect_equal(ctrl2$record$title_source, "llm")
})

test_that("on_response defaults a missing response_count to 0 before incrementing", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")
  ctrl$on_response(make_turns("Hi", "Hello"))
  ctrl$record$response_count <- NULL # simulate a pre-existing record on disk

  turns <- c(make_turns("Hi", "Hello"), make_turns("More", "Sure"))
  ctrl$on_response(turns)

  expect_equal(ctrl$record$response_count, 1L)
})

test_that("on_response_saved fires on every response", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  fired_ids <- character(0)
  ctrl$on_response_saved <- function(record) {
    fired_ids <<- c(fired_ids, record$id)
  }

  ctrl$on_response(make_turns("Hello", "Hi"))
  expect_length(fired_ids, 1)

  all_turns <- c(make_turns("Hello", "Hi"), make_turns("More", "Sure"))
  ctrl$on_response(all_turns)
  expect_length(fired_ids, 2)
  expect_equal(fired_ids[[1]], fired_ids[[2]])
})

test_that("on_pre_switch returning TRUE skips the in-session swap", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  # Create two conversations
  ctrl$on_response(make_turns("A", "B"))
  first_id <- ctrl$record$id

  ctrl$new_chat()
  ctrl$on_response(make_turns("C", "D"))
  second_id <- ctrl$record$id

  pre_switch_targets <- list()
  ctrl$on_pre_switch <- function(target) {
    pre_switch_targets[[length(pre_switch_targets) + 1]] <<- target
    TRUE # signal to skip the swap
  }

  ctrl$switch_to(first_id)

  # Hook fired
  expect_length(pre_switch_targets, 1)
  expect_equal(pre_switch_targets[[1]]$id, first_id)
  # Record was NOT updated because hook returned TRUE
  expect_equal(ctrl$record$id, second_id)
})

test_that("on_pre_switch returning FALSE allows the in-session swap", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  ctrl$on_response(make_turns("A", "B"))
  first_id <- ctrl$record$id

  ctrl$new_chat()
  ctrl$on_response(make_turns("C", "D"))
  second_id <- ctrl$record$id

  ctrl$on_pre_switch <- function(target) FALSE

  ctrl$switch_to(first_id)

  expect_equal(ctrl$record$id, first_id)
})

test_that("switch_to() raises on a nonexistent conversation id", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  expect_error(ctrl$switch_to("does-not-exist"), "Conversation not found")
})

test_that("HistoryController$switch_to() rejects an unsupported schema_version from a custom store", {
  BadSchemaStore <- R6::R6Class(
    "BadSchemaStore",
    inherit = ConversationStore,
    public = list(
      list = function(partition) {
        list(new_conversation_meta(
          id = "bad-id",
          title = "bad",
          created_at = "2026-01-01T00:00:00Z",
          updated_at = "2026-01-01T00:00:00Z",
          size_bytes = 0
        ))
      },
      get = function(partition, id) {
        rec <- new_conversation_record("bad")
        rec$id <- id
        rec$schema_version <- 99L
        rec
      },
      put = function(partition, record) invisible(NULL),
      delete = function(partition, id) invisible(NULL)
    )
  )

  store <- BadSchemaStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  expect_error(
    ctrl$switch_to("bad-id"),
    class = "shinychat_error_unsupported_schema_version"
  )
})

test_that("HistoryController$rename() rejects an unsupported schema_version before writing", {
  # The controller must check schema_version on every write, not just every
  # read -- a custom store's put() should never see an incompatible record
  # (issue #322).
  RecordingStore <- R6::R6Class(
    "RecordingStore",
    inherit = ConversationStore,
    public = list(
      put_calls = list(),
      list = function(partition) list(),
      get = function(partition, id) NULL,
      put = function(partition, record) {
        self$put_calls[[length(self$put_calls) + 1L]] <- record
        invisible(NULL)
      },
      delete = function(partition, id) invisible(NULL)
    )
  )

  store <- RecordingStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")
  ctrl$record <- new_conversation_record("bad")
  ctrl$record$schema_version <- 99L

  expect_error(
    ctrl$rename(ctrl$record$id, "new title"),
    class = "shinychat_error_unsupported_schema_version"
  )
  expect_length(store$put_calls, 0L)
})

test_that("bookmark mode pre-switch emits reload navigation", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  old_bookmark_store <- shiny::getShinyOption("bookmarkStore", NULL)
  shiny::shinyOptions(bookmarkStore = "server")
  withr::defer(shiny::shinyOptions(bookmarkStore = old_bookmark_store))

  chat_enable_history(
    "chat",
    client,
    options = history_options(
      store = store,
      scope = "test-user",
      restore_mode = "bookmark",
      title = NULL
    ),
    session = spy$session
  )

  ctrl <- get_session_chat_bookmark_info(spy$session, "chat.history-controller")
  target <- new_conversation_record("target")
  target$bookmark_state_id <- "state123"

  expect_true(ctrl$on_pre_switch(target))

  messages <- history_spy_messages(spy)
  nav <- Filter(
    function(m) {
      identical(m$type, "shinyChatMessage") &&
        identical(m$message$action$type, "history_navigate")
    },
    messages
  )

  expect_length(nav, 1)
  expect_equal(nav[[1]]$message$action$url, "?_state_id_=state123")
  expect_equal(nav[[1]]$message$action$active_id, target$id)
  expect_true(nav[[1]]$message$action$reload)
})

test_that("bookmark mode on_response_saved works from a module session", {
  # Shiny's module session proxy forbids onBookmarked():
  #   stop("onBookmarked() can't be used in a module.")
  # (shiny/R/shiny.R, in makeScope()). MockShinySession$makeScope() doesn't
  # emulate that restriction, so build a faithful proxy by hand.
  root <- shiny::MockShinySession$new()

  registered_on <- NULL
  # MockShinySession$onBookmarked() is a noop returning NULL; give it a
  # realistic cancel-function return value and record which session the
  # callback was registered on.
  root$onBookmarked <- function(fun) {
    registered_on <<- "root"
    function() invisible(NULL)
  }

  mod_session <- shiny:::createSessionProxy(
    root,
    ns = shiny::NS("mod"),
    onBookmarked = function(fun) {
      stop("onBookmarked() can't be used in a module.")
    }
  )

  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  old_bookmark_store <- shiny::getShinyOption("bookmarkStore", NULL)
  shiny::shinyOptions(bookmarkStore = "server")
  withr::defer(shiny::shinyOptions(bookmarkStore = old_bookmark_store))

  chat_enable_history(
    "chat",
    client,
    options = history_options(
      store = store,
      scope = "test-user",
      restore_mode = "bookmark",
      title = NULL
    ),
    session = mod_session
  )

  ctrl <- get_session_chat_bookmark_info(mod_session, "chat.history-controller")
  record <- new_conversation_record("conv1")

  expect_no_error(ctrl$on_response_saved(record))
  expect_identical(registered_on, "root")
})

test_that("delete_bookmark_state removes Shiny appDir server bookmark state", {
  old_app_dir <- shiny::getShinyOption("appDir", NULL)
  old_bookmark_save_dir <- shiny::getShinyOption("bookmarkSaveDir", NULL)
  withr::defer(shiny::shinyOptions(appDir = old_app_dir))
  withr::defer(shiny::shinyOptions(bookmarkSaveDir = old_bookmark_save_dir))

  app_dir <- withr::local_tempdir()
  state_dir <- file.path(app_dir, "shiny_bookmarks", "state123")
  dir.create(state_dir, recursive = TRUE)
  writeLines("saved", file.path(state_dir, "input.rds"))

  shiny::shinyOptions(appDir = app_dir)
  shiny::shinyOptions(bookmarkSaveDir = NULL)

  delete_bookmark_state("state123")

  expect_false(dir.exists(state_dir))
})

test_that("on_evict fires before store$delete in evict_one and delete", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  ctrl$on_response(make_turns("A", "B"))
  conv_id <- ctrl$record$id

  evict_saw_record_in_store <- NULL
  ctrl$on_evict <- function(id) {
    evict_saw_record_in_store <<- !is.null(
      store$get(conversation_partition("chat", "test-user"), id)
    )
  }

  ctrl$delete(conv_id)

  expect_true(evict_saw_record_in_store)
  expect_null(store$get(conversation_partition("chat", "test-user"), conv_id))
})

test_that("send_sibling_metadata() sends update_siblings with 0-based index/total for a branched path", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list("n_0002"),
      ui = list(list(role = "user"))
    ),
    n_0002 = list(
      parent = "n_0001",
      children = list(),
      ui = list(list(role = "assistant"))
    ),
    n_0003 = list(
      parent = NULL,
      children = list("n_0004"),
      ui = list(list(role = "user"))
    ),
    n_0004 = list(
      parent = "n_0003",
      children = list(),
      ui = list(list(role = "assistant"))
    )
  )
  rec$current_leaf <- "n_0004"
  ctrl$record <- rec

  ctrl$send_sibling_metadata()

  sent <- history_spy_messages(spy)
  update_siblings_msgs <- Filter(
    function(m) identical(m$message$action$type, "update_siblings"),
    sent
  )
  expect_length(update_siblings_msgs, 1)
  data <- update_siblings_msgs[[1]]$message$action$data
  expect_equal(data[["0"]]$index, 1L)
  expect_equal(data[["0"]]$total, 2L)
})

test_that("send_sibling_metadata() sends nothing when no path node has siblings", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      ui = list(list(role = "user"))
    )
  )
  rec$current_leaf <- "n_0001"
  ctrl$record <- rec

  ctrl$send_sibling_metadata()

  sent <- history_spy_messages(spy)
  update_siblings_msgs <- Filter(
    function(m) identical(m$message$action$type, "update_siblings"),
    sent
  )
  expect_length(update_siblings_msgs, 0)
})

test_that("handle_navigate() steps to the previous sibling branch and replays it", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  make_turn <- function(role, text) {
    class_name <- if (role == "user") {
      "ellmer::UserTurn"
    } else {
      "ellmer::AssistantTurn"
    }
    list(
      class = class_name,
      version = 1,
      props = list(
        contents = list(
          list(
            class = "ellmer::ContentText",
            version = 1,
            props = list(text = text)
          )
        )
      )
    )
  }
  # First branch: "Hi" / "Hello"
  ctrl$on_response(list(
    make_turn("user", "Hi"),
    make_turn("assistant", "Hello")
  ))
  first_leaf <- ctrl$record$current_leaf
  first_root <- ctrl$record$nodes[[first_leaf]]$parent

  # Fork at the root by editing message 0 ("Hi"), then simulate the resubmit's
  # on_response with new turns "Hi again" / "New reply" -- this creates a
  # second root-level sibling. handle_edit()'s replay_ui() sets is_replaying
  # and only clears it on the session's next reactive flush, so on_response()
  # would otherwise no-op here.
  ctrl$handle_edit(0, "Hi again", NULL)
  spy$session$flushReact()
  ctrl$on_response(list(
    make_turn("user", "Hi again"),
    make_turn("assistant", "New reply")
  ))
  second_leaf <- ctrl$record$current_leaf
  second_root <- ctrl$record$nodes[[second_leaf]]$parent

  expect_false(identical(first_root, second_root))
  expect_equal(ctrl$record$current_leaf, second_leaf)

  ctrl$handle_navigate(0, "prev")

  expect_equal(ctrl$record$current_leaf, first_leaf)
  expect_equal(
    record_path_turns(ctrl$record)[[1]]$props$contents[[1]]$props$text,
    "Hi"
  )
})

test_that("handle_navigate() is a no-op past the first/last sibling", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(list(
        class = "ellmer::UserTurn",
        version = 1,
        props = list(
          contents = list(list(
            class = "ellmer::ContentText",
            version = 1,
            props = list(text = "Hi")
          ))
        )
      )),
      ui = list(list(
        role = "user",
        segments = list(list(content = "Hi", content_type = "markdown"))
      ))
    )
  )
  rec$current_leaf <- "n_0001"
  ctrl$record <- rec

  ctrl$handle_navigate(0, "prev")
  expect_equal(ctrl$record$current_leaf, "n_0001")

  ctrl$handle_navigate(0, "next")
  expect_equal(ctrl$record$current_leaf, "n_0001")
})

test_that("handle_edit() truncates current_leaf to the fork parent and resubmits via update_chat_user_input", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  make_turn <- function(role, text) {
    class_name <- if (role == "user") {
      "ellmer::UserTurn"
    } else {
      "ellmer::AssistantTurn"
    }
    list(
      class = class_name,
      version = 1,
      props = list(
        contents = list(
          list(
            class = "ellmer::ContentText",
            version = 1,
            props = list(text = text)
          )
        )
      )
    )
  }
  ctrl$on_response(list(
    make_turn("user", "Hi"),
    make_turn("assistant", "Hello")
  ))

  user_node_id <- record_node_id_for_message_index(ctrl$record, 0)
  expect_null(ctrl$record$nodes[[user_node_id]]$parent)

  ctrl$handle_edit(0, "Hi again", NULL)

  # Truncated to the fork parent (root's parent is NULL here).
  expect_null(ctrl$record$current_leaf)

  sent <- history_spy_messages(spy)
  update_input_msgs <- Filter(
    function(m) identical(m$message$action$type, "update_input"),
    sent
  )
  expect_length(update_input_msgs, 1)
  expect_equal(update_input_msgs[[1]]$message$action$value, "Hi again")
  expect_true(isTRUE(update_input_msgs[[1]]$message$action$submit))
})

test_that("handle_edit() revalidates and forwards attachments with attachment_mode = set", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  make_turn <- function(role, text) {
    class_name <- if (role == "user") {
      "ellmer::UserTurn"
    } else {
      "ellmer::AssistantTurn"
    }
    list(
      class = class_name,
      version = 1,
      props = list(
        contents = list(list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = text)
        ))
      )
    )
  }
  ctrl$on_response(list(
    make_turn("user", "Hi"),
    make_turn("assistant", "Hello")
  ))

  attachments <- list(list(
    mime = "image/png",
    name = "a.png",
    size = 1L,
    data_url = "data:image/png;base64,AA=="
  ))

  ctrl$handle_edit(0, "see attached", attachments)

  sent <- history_spy_messages(spy)
  update_input_msgs <- Filter(
    function(m) identical(m$message$action$type, "update_input"),
    sent
  )
  expect_length(update_input_msgs, 1)
  expect_equal(
    update_input_msgs[[1]]$message$action$attachments[[1]]$name,
    "a.png"
  )
  expect_equal(update_input_msgs[[1]]$message$action$attachment_mode, "set")
})

test_that("handle_edit() forces attachment_mode = set for an empty-but-present attachments list", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  make_turn <- function(role, text) {
    class_name <- if (role == "user") {
      "ellmer::UserTurn"
    } else {
      "ellmer::AssistantTurn"
    }
    list(
      class = class_name,
      version = 1,
      props = list(
        contents = list(list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = text)
        ))
      )
    )
  }
  ctrl$on_response(list(
    make_turn("user", "Hi"),
    make_turn("assistant", "Hello")
  ))

  # Wire-realistic case: sendMessageEdit() always sends `attachments`,
  # defaulting to `[]`, which jsonlite deserializes to a non-NULL, length-0
  # list() -- not NULL.
  ctrl$handle_edit(0, "some content", list())

  sent <- history_spy_messages(spy)
  update_input_msgs <- Filter(
    function(m) identical(m$message$action$type, "update_input"),
    sent
  )
  expect_length(update_input_msgs, 1)
  expect_equal(update_input_msgs[[1]]$message$action$attachment_mode, "set")
  expect_equal(update_input_msgs[[1]]$message$action$attachments, list())
})

test_that("handle_edit() rejects unsupported attachment MIME types before resubmitting", {
  spy <- history_mock_session_with_spy()
  client <- mock_chat_client()
  store <- InMemoryConversationStore$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  make_turn <- function(role, text) {
    class_name <- if (role == "user") {
      "ellmer::UserTurn"
    } else {
      "ellmer::AssistantTurn"
    }
    list(
      class = class_name,
      version = 1,
      props = list(
        contents = list(list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = text)
        ))
      )
    )
  }
  ctrl$on_response(list(
    make_turn("user", "Hi"),
    make_turn("assistant", "Hello")
  ))

  bad_attachments <- list(list(
    mime = "application/octet-stream",
    name = "x.bin",
    size = 1L,
    data_url = "data:application/octet-stream;base64,AA=="
  ))

  expect_error(
    ctrl$handle_edit(0, "see attached", bad_attachments),
    "unsupported MIME type"
  )
})


make_tool_turns <- function(
  user_text = "what's the weather?",
  asst_text = "Let me check.",
  result_value = "Sunny, 75F",
  final_text = "It's sunny and 75F!"
) {
  user_turn <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = user_text)
        )
      )
    )
  )
  tool_request_turn <- list(
    class = "ellmer::AssistantTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = asst_text)
        ),
        list(
          class = "ellmer::ContentToolRequest",
          version = 1,
          props = list(
            id = "t1",
            name = "get_weather",
            arguments = list(),
            extra = list()
          )
        )
      )
    )
  )
  tool_result_turn <- list(
    class = "ellmer::UserTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentToolResult",
          version = 1,
          props = list(
            value = result_value,
            extra = list(),
            request = list(
              class = "ellmer::ContentToolRequest",
              version = 1,
              props = list(
                id = "t1",
                name = "get_weather",
                arguments = list(),
                extra = list()
              )
            )
          )
        )
      )
    )
  )
  final_turn <- list(
    class = "ellmer::AssistantTurn",
    version = 1,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = final_text)
        )
      )
    )
  )
  list(user_turn, tool_request_turn, tool_result_turn, final_turn)
}

test_that("saving after a tool request+result stores UI with interleaved blocks", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  turns <- make_tool_turns()
  ctrl$on_response(turns)

  expect_equal(ctrl$record$nodes$n_0001$ui[[1]]$version, STORED_UI_VERSION)
  expect_equal(ctrl$record$nodes$n_0001$ui[[1]]$role, "user")
  expect_equal(
    ctrl$record$nodes$n_0001$ui[[1]]$segments[[1]]$content,
    "what's the weather?"
  )

  derived <- ctrl$record$nodes$n_0002$ui[[1]]
  expect_equal(derived$version, STORED_UI_VERSION)
  expect_equal(derived$role, "assistant")
  # Blocks live inline in segments now; the parallel fields are gone.
  expect_null(derived$blocks)
  expect_null(derived$block_positions)

  # Segments are interleaved: blocks inline at their positions.
  block_segs <- Filter(function(s) "type" %in% names(s), derived$segments)
  expect_true(length(block_segs) >= 2)
  block_types <- vapply(block_segs, function(s) s$type, character(1))
  expect_true("tool_request" %in% block_types)
  expect_true("tool_result" %in% block_types)

  req_block <- block_segs[[which(block_types == "tool_request")[1]]]
  expect_equal(req_block$request_id, "t1")
  expect_equal(req_block$tool_name, "get_weather")
  expect_equal(req_block$version, 1L)

  res_block <- block_segs[[which(block_types == "tool_result")[1]]]
  expect_equal(res_block$request_id, "t1")
  expect_equal(res_block$tool_name, "get_weather")
  expect_equal(res_block$status, "success")
  expect_equal(res_block$version, 1L)

  # String segments interleave with the blocks in order.
  string_segs <- Filter(function(s) !"type" %in% names(s), derived$segments)
  expect_true(length(string_segs) >= 1)
})

test_that("replay emits message actions with structured blocks inline in segments", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  session <- shiny::MockShinySession$new()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  turns <- make_tool_turns()
  ctrl$on_response(turns)

  spy <- history_mock_session_with_spy()
  ctrl2 <- HistoryController$new(
    chat_id = "chat",
    client = mock_chat_client(),
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl2$partition <- conversation_partition("chat", "test-user")
  ctrl2$replay_ui(ctrl$record)

  sent <- history_spy_messages(spy)
  message_actions <- Filter(
    function(m) identical(m$message$action$type, "message"),
    sent
  )
  expect_length(message_actions, 2)

  asst_segments <- message_actions[[2]]$message$action$message$segments
  block_segs <- Filter(function(s) "type" %in% names(s), asst_segments)
  expect_true(length(block_segs) >= 2)
  block_types <- vapply(block_segs, function(s) s$type, character(1))
  expect_true("tool_request" %in% block_types)
  expect_true("tool_result" %in% block_types)

  string_segs <- Filter(function(s) !"type" %in% names(s), asst_segments)
  seg_contents <- vapply(string_segs, function(s) s$content, character(1))
  expect_true("It's sunny and 75F!" %in% seg_contents)
})

test_that("old-format stored UI (no version marker) is discarded and re-derived from turns", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  spy <- history_mock_session_with_spy()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  turns <- make_tool_turns()
  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list("n_0002"),
      turns = list(turns[[1]]),
      ui = list(list(
        role = "user",
        segments = list(list(
          content = "what's the weather?",
          content_type = "markdown"
        ))
      ))
    ),
    n_0002 = list(
      parent = "n_0001",
      children = list(),
      turns = turns[2:4],
      ui = list(list(
        role = "assistant",
        segments = list(list(
          content = "Let me check. [tool card] It's sunny!",
          content_type = "markdown"
        ))
      ))
    )
  )
  rec$current_leaf <- "n_0002"

  ctrl$replay_ui(rec)

  sent <- history_spy_messages(spy)
  message_actions <- Filter(
    function(m) identical(m$message$action$type, "message"),
    sent
  )
  expect_length(message_actions, 2)

  asst_segments <- message_actions[[2]]$message$action$message$segments
  block_segs <- Filter(function(s) "type" %in% names(s), asst_segments)
  expect_true(length(block_segs) >= 2)
  block_types <- vapply(block_segs, function(s) s$type, character(1))
  expect_true("tool_request" %in% block_types)
  expect_true("tool_result" %in% block_types)
})


test_that("current-version stored UI replays verbatim (no turns re-derivation)", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  spy <- history_mock_session_with_spy()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(
        list(
          class = "ellmer::AssistantTurn",
          version = 1,
          props = list(
            contents = list(
              list(
                class = "ellmer::ContentText",
                version = 1,
                props = list(text = "turn text that should NOT be replayed")
              )
            )
          )
        )
      ),
      ui = list(list(
        version = STORED_UI_VERSION,
        role = "assistant",
        segments = list(list(
          content = "stored UI replayed verbatim",
          content_type = "markdown"
        ))
      ))
    )
  )
  rec$current_leaf <- "n_0001"

  ctrl$replay_ui(rec)

  sent <- history_spy_messages(spy)
  message_actions <- Filter(
    function(m) identical(m$message$action$type, "message"),
    sent
  )
  expect_length(message_actions, 1)
  expect_equal(
    message_actions[[1]]$message$action$message$segments[[1]]$content,
    "stored UI replayed verbatim"
  )
})

test_that("node with neither usable UI nor turns falls back to text-only", {
  store <- InMemoryConversationStore$new()
  client <- mock_chat_client()
  spy <- history_mock_session_with_spy()

  ctrl <- HistoryController$new(
    chat_id = "chat",
    client = client,
    options = history_options(store = store, title = NULL),
    session = spy$session
  )
  ctrl$partition <- conversation_partition("chat", "test-user")

  rec <- new_conversation_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(),
      ui = NULL
    )
  )
  rec$current_leaf <- "n_0001"

  ctrl$replay_ui(rec)

  sent <- history_spy_messages(spy)
  message_actions <- Filter(
    function(m) identical(m$message$action$type, "message"),
    sent
  )
  expect_length(message_actions, 1)
  expect_equal(
    message_actions[[1]]$message$action$message$segments[[1]]$content,
    ""
  )
})

test_that("chat_history_on_response() saves the response and passes through its value", {
  session <- shiny::MockShinySession$new()
  notified <- NULL
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )

  saved <- NULL
  fake_client <- list(get_turns = function() list(), get_tools = function() {
    list()
  })
  controller <- list(
    is_replaying = FALSE,
    get_client = function() fake_client,
    on_response = function(turns) saved <<- turns
  )
  set_session_chat_bookmark_info(session, "chat.history-controller", controller)

  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value"),
    session = session
  )
  expect_equal(sync(p), "stream-value")
  expect_equal(saved, list())
  expect_null(notified)
})

test_that("chat_history_on_response() resolves with the stream value when saving fails", {
  session <- shiny::MockShinySession$new()
  notified <- NULL
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )

  fake_client <- list(get_turns = function() list(), get_tools = function() {
    list()
  })
  controller <- list(
    is_replaying = FALSE,
    get_client = function() fake_client,
    on_response = function(turns) stop("simulated save failure")
  )
  set_session_chat_bookmark_info(session, "chat.history-controller", controller)

  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value"),
    session = session
  )
  expect_equal(sync(p), "stream-value")
  expect_equal(notified, "Could not save conversation")
})

test_that("chat_history_on_response() propagates stream errors without saving or notifying", {
  session <- shiny::MockShinySession$new()
  notified <- NULL
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )

  saved <- FALSE
  fake_client <- list(get_turns = function() list(), get_tools = function() {
    list()
  })
  controller <- list(
    is_replaying = FALSE,
    get_client = function() fake_client,
    on_response = function(turns) saved <<- TRUE
  )
  set_session_chat_bookmark_info(session, "chat.history-controller", controller)

  p <- chat_history_on_response(
    "chat",
    promises::promise_reject("model exploded"),
    session = session
  )
  expect_error(sync(p), "model exploded")
  expect_false(saved)
  expect_null(notified)
})
