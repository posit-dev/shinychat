# The v2 owner capturing one exchange through the real public
# registration (chat_server(history = history_options(...))) and the
# correlated wire admission -> stream_async -> chat_append path with a
# deterministic ellmer client.

test_that("a wire-admitted exchange is captured as one admission and one coherent exchange node", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = "Be terse.")

  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "hello")
    wait_for(session, function() length(store$puts) >= 2L)

    # The client really ran natively: user + assistant turns recorded.
    live <- get_turns_recorded(client)
    expect_length(live, 2L)
    expect_identical(client$get_turns()[[1]]@role, "user")
    expect_identical(client$get_turns()[[2]]@role, "assistant")

    # Exactly two writes: admission (pending) then terminal capture.
    expect_length(store$puts, 2L)
    admitted <- store$puts[[1]]
    expect_identical(admitted$nodes$n_0001$status, "pending")
    expect_identical(admitted$response_count, 0L)
    # Starting context is captured at admission, before provider work.
    expect_identical(
      admitted$nodes$n_0000$state[["shinychat:turns"]]$data,
      list()
    )
    expect_identical(
      admitted$nodes$n_0000$state[["shinychat:system_prompt"]]$data,
      "Be terse."
    )
    expect_null(admitted$nodes$n_0001$state[["shinychat:turns"]])

    record <- only_record(store, partition)
    expect_identical(record$schema_version, 2L)
    expect_identical(record$response_count, 1L)
    expect_named(record$nodes, c("n_0000", "n_0001"))
    expect_identical(record$active_leaf, "n_0001")
    expect_identical(record$next_node_seq, 2L)
    expect_identical(record$title, "hello")

    root <- record$nodes$n_0000
    expect_null(root$parent_id)
    expect_identical(root$children, list("n_0001"))
    expect_identical(root$checkpoint, "valid")

    node <- record$nodes$n_0001
    expect_identical(node$parent_id, "n_0000")
    expect_identical(node$status, "ok")
    expect_identical(node$checkpoint, "valid")
    expect_identical(node$children, list())
    expect_identical(node$input$role, "user")
    expect_identical(node$input$segments[[1]]$content, "hello")
    # `input` owns the user's row; messages hold only what followed it.
    roles <- vapply(node$messages, function(m) m$role, character(1))
    expect_identical(roles, "assistant")
    expect_identical(node$messages[[1]]$segments[[1]]$content, "echo: hello")

    # Turn state is a delta against the root's (empty) snapshot, and the
    # resolved recorded turns match the live client exactly.
    expect_identical(node$state[["shinychat:turns"]]$mode, "delta")
    parsed <- hist_v2_record_from_list(record)
    resolved <- hist_v2_resolve_turns(parsed)
    expect_identical(
      lapply(resolved, hist_v2_canonical_turn_json),
      lapply(live, hist_v2_canonical_turn_json)
    )
    expect_identical(hist_v2_resolve_system_prompt(parsed), "Be terse.")
  })
})

test_that("a second exchange extends the exact-prefix delta chain", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "one")
    wait_for(session, function() length(store$puts) >= 2L)
    submit_chat_input(session, "two")
    wait_for(session, function() length(store$puts) >= 4L)

    record <- only_record(store, partition)
    expect_named(record$nodes, c("n_0000", "n_0001", "n_0002"))
    expect_identical(record$nodes$n_0002$parent_id, "n_0001")
    expect_identical(record$nodes$n_0001$children, list("n_0002"))
    expect_identical(record$response_count, 2L)
    expect_identical(record$active_leaf, "n_0002")

    # Only the new exchange's turns are stored on the second node.
    expect_length(record$nodes$n_0002$state[["shinychat:turns"]]$data, 2L)
    roles <- vapply(
      record$nodes$n_0002$messages,
      function(m) m$role,
      character(1)
    )
    expect_identical(roles, "assistant")
    # No system prompt effective: nothing recorded for it.
    expect_null(record$nodes$n_0000$state[["shinychat:system_prompt"]])

    resolved <- hist_v2_resolve_turns(hist_v2_record_from_list(record))
    expect_identical(
      lapply(resolved, hist_v2_canonical_turn_json),
      lapply(get_turns_recorded(client), hist_v2_canonical_turn_json)
    )
  })
})

test_that("an admitted first exchange announces the new conversation at admission", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    spy$messages <- list()
    submit_chat_input(session, "hello")
    wait_for(session, function() length(store$puts) >= 2L)

    # A newly created conversation is announced as soon as it is stored,
    # as Python does (accepted_input -> send_history_update), so a
    # browser-mode reload during the first response can already reopen it.
    id <- owner$record@id
    update <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )[[1]]
    expect_identical(update$active_id, id)
    expect_true(any(vapply(
      update$conversations,
      function(meta) identical(meta$id, id),
      logical(1)
    )))
    # The announcement belongs to admission: it precedes the exchange's
    # first terminal metadata.
    actions <- wire_actions(spy)
    first_type <- function(type) {
      match(type, vapply(actions, function(a) a$type %||% "", character(1)))
    }
    expect_true(
      first_type("history_update") < first_type("update_exchange_metadata")
    )

    # Admissions into an existing record announce nothing new: from the
    # moment the second exchange is submitted until its first terminal
    # metadata there is no history_update, and exactly one (the terminal
    # capture's) follows.
    spy$messages <- list()
    submit_chat_input(session, "again")
    wait_for(session, function() identical(owner$record@response_count, 2L))
    types <- vapply(wire_actions(spy), function(a) a$type %||% "", character(1))
    metadata_at <- match("update_exchange_metadata", types)
    expect_false(is.na(metadata_at))
    expect_false("history_update" %in% types[seq_len(metadata_at - 1L)])
    expect_identical(sum(types[-seq_len(metadata_at)] == "history_update"), 1L)
  })
})

test_that("a url-mode admission also navigates to the new conversation", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, restore_mode = "url", {
    owner <- resolve_history_owner(session, "chat")
    # The url-mode boot resolves its initial decision only when the url
    # input has been set (an empty id: an empty, writable chat with no
    # conversation to restore).
    session$setInputs(chat_history_url_id = "")
    session$flushReact()
    spy$messages <- list()
    submit_chat_input(session, "hello")
    wait_for(session, function() length(store$puts) >= 2L)

    # The admission-time announcement carries the url hook too
    # (Python's _publish_active_id), ahead of the terminal metadata.
    id <- owner$record@id
    actions <- wire_actions(spy)
    types <- vapply(actions, function(a) a$type %||% "", character(1))
    navigate_at <- match("history_navigate", types)
    expect_true(navigate_at < match("update_exchange_metadata", types))
    expect_identical(
      actions[[navigate_at]]$url,
      paste0("?shinychat_conversation_id=", id)
    )
    expect_identical(actions[[navigate_at]]$active_id, id)
    expect_true(
      match("history_update", types) < match("update_exchange_metadata", types)
    )
    update <- Filter(
      function(action) identical(action$type, "history_update"),
      actions
    )[[1]]
    expect_identical(update$active_id, id)
  })
})

test_that("an admission whose first store write fails announces the id once a write succeeds", {
  skip_if_not_installed("ellmer")

  store <- R6::R6Class(
    inherit = InMemoryConversationStore,
    public = list(put = function(partition, record) {
      if (identical(record$nodes$n_0001$status, "pending")) {
        stop("store unavailable")
      }
      super$put(partition, record)
    })
  )$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    spy$messages <- list()
    expect_warning(
      submit_chat_input(session, "hello"),
      "Could not save conversation"
    )
    id <- owner$record@id

    # The failed admission write announces nothing: a put() that throws
    # never reaches send_navigation_update(), and the store is still
    # empty, so no update can name the new conversation yet.
    admission_updates <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )
    expect_length(admission_updates, 0L)

    # Once the terminal capture's put() succeeds, the id is announced
    # (Python: test_v2_active_id_callback_retries_after_first_store_failure).
    wait_for(session, function() length(store$list(partition)) == 1L)
    updates <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )
    expect_true(any(vapply(
      updates,
      function(action) identical(action$active_id, id),
      logical(1)
    )))
  })
})

test_that("update_exchange_metadata entries carry only the declared fields", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "hello")
    wait_for(session, function() length(store$puts) >= 2L)
    submit_chat_input(session, "again")
    wait_for(session, function() {
      identical(
        resolve_history_owner(session, "chat")$record@response_count,
        2L
      )
    })

    # The wire shape matches js/src/transport/types.ts ExchangeMetadata
    # and Python's _send_exchange_metadata: status, parent_editable,
    # retryable, and the optional error_message/preparation_failed.
    entries <- unlist(
      lapply(
        Filter(
          function(action) {
            identical(action$type, "update_exchange_metadata")
          },
          wire_actions(spy)
        ),
        function(action) action$data
      ),
      recursive = FALSE
    )
    expect_gt(length(entries), 0L)
    for (entry in entries) {
      # Always present on a described exchange...
      expect_true(all(
        c("status", "parent_editable", "retryable") %in% names(entry)
      ))
      # ...and never a field outside the wire contract (`exchange_id` is
      # the entry's key, not a member).
      expect_false("exchange_id" %in% names(entry))
      expect_true(all(
        names(entry) %in%
          c(
            "status",
            "parent_editable",
            "retryable",
            "error_message",
            "preparation_failed"
          )
      ))
    }
  })
})

test_that("a failed admission-time announcement does not misreport the save", {
  skip_if_not_installed("ellmer")

  store <- R6::R6Class(
    inherit = LoggingStore,
    public = list(
      fail_next_list = FALSE,
      list = function(partition) {
        if (isTRUE(self$fail_next_list)) {
          self$fail_next_list <- FALSE
          rlang::abort("injected list failure")
        }
        super$list(partition)
      }
    )
  )$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    spy$messages <- list()
    store$fail_next_list <- TRUE
    # The announcement cannot read the store, but the admission and its
    # save succeeded: the only warning is the announcement's, never
    # "Could not save conversation".
    expect_warning(
      submit_chat_input(session, "hello", client_message_id = "announced"),
      "Could not announce the new conversation"
    )
    expect_identical(
      Filter(
        function(action) identical(action$type, "input_received"),
        wire_actions(spy)
      ),
      list(list(type = "input_received", id = "announced"))
    )
    id <- owner$record@id
    expect_identical(
      Filter(
        function(action) identical(action$type, "history_update"),
        wire_actions(spy)
      ),
      list()
    )

    # The terminal capture announces the id once list() works again.
    wait_for(session, function() length(store$puts) >= 2L)
    updates <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )
    expect_true(any(vapply(
      updates,
      function(action) identical(action$active_id, id),
      logical(1)
    )))
  })
})

test_that("a failed terminal announcement does not misreport the save", {
  skip_if_not_installed("ellmer")

  # A store whose puts succeed but whose list() fails at the post-persist
  # announce in conclude_exchange(): the exchange still concludes, the
  # failure warns only, and the successful terminal persist never surfaces
  # as a save failure. Mirrors the admission-time announcement test above
  # and the fail_staged() store-failure harness.
  store <- R6::R6Class(
    inherit = LoggingStore,
    public = list(
      fail_next_list = FALSE,
      list = function(partition) {
        if (isTRUE(self$fail_next_list)) {
          self$fail_next_list <- FALSE
          rlang::abort("injected list failure")
        }
        super$list(partition)
      }
    )
  )$new()
  client <- deterministic_chat()
  notifications <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notifications[[length(notifications) + 1L]] <<- ui
    },
    .package = "shiny"
  )

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    spy$messages <- list()
    submit_chat_input(session, "hello")
    # The admission announcement has already read the store; arm the
    # failure for the announce that follows the terminal persist.
    store$fail_next_list <- TRUE
    warnings <- character()
    withCallingHandlers(
      wait_for(session, function() length(store$puts) >= 2L),
      warning = function(w) {
        warnings <<- c(warnings, conditionMessage(w))
        invokeRestart("muffleWarning")
      }
    )
    # The terminal persist succeeded and the exchange concluded in store
    # and memory despite the unreadable drawer list.
    expect_length(store$puts, 2L)
    record <- only_record(store, partition)
    expect_identical(record$nodes$n_0001$status, "ok")
    expect_identical(record$response_count, 1L)
    expect_identical(owner$record@nodes$n_0001@status, "ok")
    # The failed announce warns and never reaches the client: the only
    # history_update is the admission announcement that succeeded.
    expect_true(any(
      grepl("Could not announce the concluded exchange", warnings)
    ))
    expect_false(any(grepl("Could not save conversation", warnings)))
    expect_length(notifications, 0L)
    updates <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )
    expect_length(updates, 1L)
  })
})

test_that("upload-mode input payloads are admitted and record only the text", {
  expect_identical(hist_v2_input_text("plain"), "plain")
  expect_identical(hist_v2_input_text(list("with text")), "with text")
  expect_identical(hist_v2_input_text(list()), "")
  expect_identical(
    hist_v2_input_text(list("see file", ellmer::ContentText("attached"))),
    "see file"
  )
  expect_identical(hist_v2_input_text(list(ellmer::ContentText("f"))), "")
  expect_error(hist_v2_input_text(1L), class = "shinychat_error_invalid_input")
})

test_that("a client with prior turns records them in the root snapshot", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()
  client$set_turns(list(
    ellmer::Turn("user", list(ellmer::ContentText("seeded question"))),
    ellmer::Turn("assistant", list(ellmer::ContentText("seeded answer")))
  ))

  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "follow up")
    wait_for(session, function() length(store$puts) >= 2L)

    record <- only_record(store, partition)
    root_entry <- record$nodes$n_0000$state[["shinychat:turns"]]
    expect_identical(root_entry$mode, "snapshot")
    expect_length(root_entry$data, 2L)
    # The exchange stores only what it added.
    expect_length(record$nodes$n_0001$state[["shinychat:turns"]]$data, 2L)
    expect_length(hist_v2_resolve_turns(hist_v2_record_from_list(record)), 4L)
  })
})

test_that("stored snapshots are detached plain lists, not the owner's record", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "one")
    wait_for(session, function() length(store$puts) >= 2L)

    owner <- get_session_chat_bookmark_info(session, "chat.history-owner")
    stored <- only_record(store, partition)
    expect_false(S7::S7_inherits(stored))
    expect_true(is.list(stored))
    expect_true(S7::S7_inherits(owner$record))

    # Mutating the owner's live record afterwards cannot reach the store.
    owner$record@title <- "tampered"
    owner$record@nodes$n_0001@messages <- list()
    after <- only_record(store, partition)
    expect_identical(after$title, "one")
    expect_length(after$nodes$n_0001$messages, 1L)

    # Admission and completion wrote distinct snapshots.
    expect_identical(store$puts[[1]]$nodes$n_0001$status, "pending")
    expect_identical(after$nodes$n_0001$status, "ok")
  })
})

test_that("replayed input neither admits nor captures", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  with_hist_v2_chat(client, store, {
    owner <- get_session_chat_bookmark_info(session, "chat.history-owner")
    expect_false(is.null(owner))
    owner$.__enclos_env__$private$phases$replaying <- TRUE
    submit_chat_input(session, "replayed")
    expect_length(client$get_turns(), 0L)

    expect_length(store$puts, 0L)
    expect_null(owner$record)
  })
})

test_that("history-disabled chat_server() without an owner writes nothing", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  shiny::testServer(
    function(input, output, session) {
      chat_server("chat", client, history = FALSE, session = session)
    },
    {
      session$setInputs(chat_user_input = "hello")
      wait_for(session, function() length(client$get_turns()) == 2L)
      expect_length(store$puts, 0L)
      expect_null(resolve_history_owner(session, "chat"))
    }
  )
})

test_that("an ambient greeting is still sent when a v2 owner is booted", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  client <- deterministic_chat()

  # through public registration the settled hook drives the greeting:
  # nothing was restored, so the greeting shows once and is never an
  # admitted exchange (no store puts). The restore case -- no greeting
  # over a restored conversation -- is covered by the greeting tests in
  # test-chat_history_public.R and test-greeting.R.
  with_hist_v2_chat(
    client,
    store,
    greeting = "Welcome!",
    {
      wait_for(session, function() {
        any(vapply(
          spy$messages,
          function(m) {
            grepl("Welcome!", jsonlite::toJSON(m$message, auto_unbox = TRUE))
          },
          logical(1)
        ))
      })
      # A greeting is not an admitted exchange.
      expect_length(store$puts, 0L)
    }
  )
})

test_that("hist_v2_attach_owner() enforces one owner per chat and valid inputs", {
  skip_if_not_installed("ellmer")

  store <- InMemoryConversationStore$new()
  client <- deterministic_chat()

  shiny::testServer(
    function(input, output, session) {},
    {
      hist_v2_attach_owner(
        "chat",
        client,
        store,
        scope = "u1",
        session = session
      )
      expect_error(
        hist_v2_attach_owner(
          "chat",
          client,
          store,
          scope = "u1",
          session = session
        ),
        class = "shinychat_error_owner_exists"
      )
      expect_error(
        hist_v2_attach_owner(
          "other",
          client,
          store = list(),
          scope = "u1",
          session = session
        ),
        "ConversationStore"
      )
      expect_error(
        hist_v2_attach_owner(
          "other",
          client,
          store,
          scope = 1,
          session = session
        ),
        class = "shinychat_error_invalid_input"
      )
      # `scope = NULL` (and a function) defers the partition instead of
      # erroring, so the boot stays valid while the scope is unresolved.
      hist_v2_attach_owner(
        "deferred",
        client,
        store,
        scope = NULL,
        session = session
      )
      expect_null(
        resolve_history_owner(session, "deferred")$partition
      )
    }
  )
})


# The v1 controller fallback is gone: with no owner booted the
# resolver returns NULL.
test_that("resolve_history_owner() returns NULL with no owner booted", {
  shiny::testServer(
    function(input, output, session) {},
    {
      expect_null(resolve_history_owner(session, "chat"))
    }
  )
})

test_that("detached v2 records use explicit null/empty representations", {
  record <- new_hist_v2_record(title = "t", client_info = list())
  root_id <- hist_v2_root_id(record)
  record <- hist_v2_set_state_entry(
    record,
    root_id,
    new_hist_v2_state_entry("test:null", 1L, "snapshot", NULL)
  )
  record <- hist_v2_open_exchange(
    record,
    input = new_hist_v2_stored_message(
      "user",
      list(list(content = "hi", content_type = "markdown"))
    )
  )

  detached <- hist_v2_detach_record(record)
  dir <- withr::local_tempdir()
  partition <- conversation_partition("chat", "u1")
  FileConversationStore$new(dir = dir)$put(partition, detached)
  files <- list.files(dir, recursive = TRUE, full.names = TRUE)
  json <- readLines(files[[1]])
  raw <- FileConversationStore$new(dir = dir)$get(partition, record@id)
  expect_identical(raw, detached)
  # Null state value is written explicitly, empty children are arrays,
  # empty client_info and empty state are objects.
  expect_match(json, '"data":null', fixed = TRUE)
  expect_match(json, '"children":[]', fixed = TRUE)
  expect_match(json, '"client_info":{}', fixed = TRUE)
  expect_match(json, '"state":{}', fixed = TRUE)
  # Absent optional fields are omitted rather than nulled.
  expect_false("selected_child" %in% names(detached$nodes$n_0001))

  parsed <- hist_v2_record_from_list(raw)
  expect_null(parsed@nodes[[root_id]]@state[["test:null"]]@data)
  expect_identical(
    hist_v2_detach_record(parsed),
    detached
  )
})

test_that("a corrupt v2 node graph fails loudly", {
  record <- new_hist_v2_record(title = "t")
  record <- hist_v2_open_exchange(record)

  dangling <- record
  dangling@nodes$n_0001@parent_id <- "n_9999"
  expect_error(
    hist_v2_resolve_turns(dangling, "n_0001"),
    class = "shinychat_error_invalid_record"
  )

  cyclic <- record
  cyclic@nodes$n_0000@parent_id <- "n_0001"
  expect_error(
    hist_v2_path_node_ids(cyclic, "n_0001"),
    class = "shinychat_error_invalid_record"
  )

  expect_error(
    hist_v2_record_from_list(list(schema_version = 2L, id = "c_x")),
    class = "shinychat_error_invalid_record"
  )
})

test_that("native capture restores display and ellmer context from a fresh file reader", {
  skip_if_not_installed("ellmer")
  dir <- withr::local_tempdir()
  writer <- FileConversationStore$new(dir = dir)
  client <- deterministic_chat(system_prompt = "Saved prompt")
  client$set_turns(list(
    ellmer::Turn("user", list(ellmer::ContentText("Starting question"))),
    ellmer::Turn("assistant", list(ellmer::ContentText("Starting answer")))
  ))

  with_hist_v2_chat(client, writer, {
    submit_chat_input(session, "hello")
    owner <- resolve_history_owner(session, "chat")
    wait_for(session, function() {
      identical(owner$record@nodes$n_0001@checkpoint, "valid")
    })
  })

  files <- list.files(dir, recursive = TRUE, full.names = TRUE)
  expect_identical(basename(files), "record.json")
  disk <- jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
  expect_identical(disk$schema_version, 2L)
  expect_identical(disk$active_leaf, "n_0001")
  expect_identical(disk$nodes$n_0001$input$segments[[1]]$content, "hello")
  expect_identical(disk$nodes$n_0001$checkpoint, "valid")
  expect_length(disk$nodes$n_0000$state[["shinychat:turns"]]$data, 2L)
  expect_identical(
    disk$nodes$n_0000$state[["shinychat:system_prompt"]]$data,
    "Saved prompt"
  )

  reader <- FileConversationStore$new(dir = dir)
  fresh <- deterministic_chat(system_prompt = "Fresh default")
  before <- readLines(files[[1]])
  expected_turns <- get_turns_recorded(client)
  with_hist_v2_chat(
    fresh,
    reader,
    {
      session$flushReact()
      wire <- paste(
        vapply(
          spy$messages,
          function(message) {
            as.character(jsonlite::toJSON(message$message, auto_unbox = TRUE))
          },
          character(1)
        ),
        collapse = "\n"
      )
      expect_length(
        regmatches(wire, gregexpr('"content":"hello"', wire))[[1]],
        1L
      )
      expect_length(
        regmatches(wire, gregexpr('"content":"echo: hello"', wire))[[1]],
        1L
      )
      expect_false(grepl("Starting question", wire, fixed = TRUE))
      expect_identical(fresh$get_system_prompt(), "Saved prompt")
      expect_identical(get_turns_recorded(fresh), expected_turns)
      expect_identical(only_record(reader, partition), disk)
      expect_identical(readLines(files[[1]]), before)
    },
    restore_id = disk$id
  )
})

test_that("a failed pre-commit capture does not publish correlated user input", {
  client <- deterministic_chat()
  store <- LoggingStore$new()
  error <- simpleError("capture failed")
  notifications <- list()
  test_env <- environment()
  with_hist_v2_chat(client, store, {
    local_mocked_bindings(
      hist_v2_detach_record = function(...) stop(error),
      notify_error = function(title, condition) {
        notifications[[length(notifications) + 1L]] <<- list(
          title = title,
          condition = condition,
          domain = shiny::getDefaultReactiveDomain(),
          actions = wire_actions(spy)
        )
      },
      .env = test_env
    )
    owner <- resolve_history_owner(session, "chat")
    spy$messages <- list()
    value <- user_input_contents(
      list(text = "hello", client_message_id = "refusal"),
      session,
      "chat_user_input"
    )
    expect_null(value)
    expect_null(owner$record)
    expect_length(store$puts, 0L)
    expect_length(client$get_turns(), 0L)
    rejected <- list(list(type = "input_rejected", id = "refusal"))
    expect_identical(wire_actions(spy), rejected)
    expect_identical(
      notifications,
      list(list(
        title = "Could not send message",
        condition = error,
        domain = session,
        actions = rejected
      ))
    )

    owner$.__enclos_env__$private$phases$replaying <- TRUE
    spy$messages <- list()
    expect_null(user_input_contents(
      list(text = "hello", client_message_id = "refusal"),
      session,
      "chat_user_input"
    ))
    expect_identical(wire_actions(spy), rejected)
    expect_length(notifications, 1L)
  })
})

test_that("a post-commit store failure still acknowledges ordinary input exactly once", {
  store <- R6::R6Class(
    inherit = InMemoryConversationStore,
    public = list(put = function(partition, record) stop("store unavailable"))
  )$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    spy$messages <- list()
    expect_warning(
      value <- user_input_contents(
        list(text = "hello", client_message_id = "committed"),
        session,
        "chat_user_input"
      ),
      "Could not save conversation"
    )
    expect_identical(value, list("hello"))
    expect_identical(
      wire_actions(spy),
      list(list(
        type = "input_received",
        id = "committed"
      ))
    )
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0001")
    expect_length(store$list(partition), 0L)
  })
})

test_that("ordinary input distinguishes rejected sends from committed save failures", {
  store <- R6::R6Class(
    inherit = InMemoryConversationStore,
    public = list(put = function(partition, record) {
      if (identical(record$nodes$n_0001$status, "pending")) {
        stop("store unavailable")
      }
      super$put(partition, record)
    })
  )$new()
  release <- NULL
  tail <- promises::promise(function(resolve, reject) release <<- resolve)
  client <- deterministic_chat(tail_for = function(seq) tail)
  with_hist_v2_chat(client, store, {
    # re-expressed through the correlated wire admission path
    # (user_input_contents / admit_wire_input): a post-commit store
    # failure is acknowledged (input_received) with the save warning; the
    # next send is refused before commit (input_rejected) with the send
    # warning, and the live record is left untouched.
    spy$messages <- list()
    expect_warning(
      submit_chat_input(session, "committed", client_message_id = "committed"),
      "Could not save conversation"
    )
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0001")
    admission_actions <- function(spy) {
      Filter(
        function(a) a$type %in% c("input_received", "input_rejected"),
        wire_actions(spy)
      )
    }
    expect_identical(
      admission_actions(spy),
      list(list(type = "input_received", id = "committed"))
    )
    spy$messages <- list()
    expect_warning(
      submit_chat_input(session, "rejected", client_message_id = "rejected"),
      "Could not send message"
    )
    expect_identical(
      admission_actions(spy),
      list(list(type = "input_rejected", id = "rejected"))
    )
    expect_identical(owner$record@active_leaf, "n_0001")
    expect_length(store$list(partition), 0L)
    release("tail")
    wait_for(session, function() length(store$list(partition)) == 1L)
  })
})

test_that("echoed slash dispatches only after correlated admission", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    calls <- list()
    chat$slash_command("echo", "Echo", function(content) {
      calls[[length(calls) + 1L]] <<- list(
        text = content@user_text,
        last_action = tail(wire_actions(spy), 1)[[1]]
      )
    })
    session$flushReact()
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_slash_command = list(
          command = "echo",
          userText = 42L,
          echo = TRUE,
          client_message_id = "no"
        )
      ),
      "Could not send message"
    )
    expect_identical(
      wire_actions(spy),
      list(list(type = "input_rejected", id = "no"))
    )
    expect_length(calls, 0L)
    expect_length(store$puts, 0L)

    spy$messages <- list()
    session$setInputs(
      chat_slash_command = list(
        command = "echo",
        userText = "hello",
        echo = TRUE,
        client_message_id = "yes"
      )
    )
    expect_identical(
      calls,
      list(list(
        text = "hello",
        last_action = list(type = "input_received", id = "yes")
      ))
    )
    expect_length(store$puts, 2L)
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "valid")
    expect_identical(
      store$puts[[1]]$nodes$n_0001$input$segments[[1]]$content,
      "/echo hello"
    )
  })
})

test_that("the browser can turn off echo without suppressing slash dispatch", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    calls <- character()
    chat$slash_command("echo", "Echo", function(content) {
      calls <<- c(calls, content@user_text)
    })
    session$flushReact()
    spy$messages <- list()
    session$setInputs(
      chat_slash_command = list(
        command = "echo",
        userText = "quiet",
        echo = FALSE
      )
    )
    expect_identical(calls, "quiet")
    expect_length(store$puts, 0L)
    expect_identical(wire_actions(spy), list(list(type = "remove_loading")))
  })
})

test_that("cancellation revokes a suspended stream before its next send", {
  release <- NULL
  tail <- promises::promise(function(resolve, reject) release <<- resolve)
  client <- deterministic_chat(tail_for = function(seq) {
    if (seq == 1L) tail else "fresh tail"
  })
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "held")
    wait_for(session, function() any(grepl("echo: held", unlist(spy$messages))))
    expect_length(store$puts, 1L)
    session$setInputs(chat_cancel = 1L)
    # Stop settles the exchange as cancelled, without a checkpoint; the
    # ordinary stream's final drain captures it later.
    expect_length(store$puts, 2L)
    expect_identical(store$puts[[2]]$nodes$n_0001$status, "cancelled")
    expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "invalid")
    chat_clear("chat", session = session)
    # through the wire admission path the refused send reports
    # input_rejected with the send warning (no unbound remove_loading).
    spy$messages <- list()
    expect_warning(
      user_input_contents(
        list(text = "unresolved source", client_message_id = "unresolved"),
        session,
        "chat_user_input"
      ),
      "Could not send message"
    )
    expect_identical(
      wire_actions(spy),
      list(list(type = "input_rejected", id = "unresolved"))
    )
    expect_length(client$get_turns(), 2L)
    expect_error(
      shiny::isolate(chat$clear()),
      "conversation history enabled"
    )
    release("late chunk")
    wait_for(session, function() {
      !identical(shiny::isolate(chat$status()), "streaming")
    })
    expect_false(any(grepl("late chunk", unlist(spy$messages))))
    # The drain wrote the captured checkpoint, and nothing from the late chunk.
    expect_length(store$puts, 3L)
    expect_identical(store$puts[[3]]$nodes$n_0001$checkpoint, "valid")
    # leaving the cancelled exchange goes through New chat (clear()
    # refuses whenever history is on, B); the cancelled exchange is never
    # saved as a new conversation's record.
    shiny::isolate(chat$new_chat())
    submit_chat_input(session, "fresh")
    wait_for(session, function() length(store$puts) == 5L)
    expect_true(any(grepl("fresh tail", unlist(spy$messages))))
    expect_false(identical(store$puts[[1]]$id, store$puts[[5]]$id))
    expect_identical(store$puts[[5]]$nodes$n_0001$checkpoint, "valid")
  })
})

test_that("a rewritten turn prefix that cannot be serialized leaves display unchanged", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  client$set_turns(list(ellmer::Turn("user", "starting context")))
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("question")
    receipt <- owner$bind_stream(client)
    pending <- store$puts[[1]]$nodes$n_0001
    client$set_turns(list(
      ellmer::Turn(
        "user",
        list(
          ellmer::ContentToolResult(value = new("externalptr"))
        )
      ),
      ellmer::Turn("user", "question"),
      ellmer::Turn("assistant", "answer")
    ))

    expect_error(
      owner$on_response(receipt),
      "Could not preserve a recorded turn for conversation history"
    )

    node <- store$puts[[2]]$nodes$n_0001
    expect_identical(node$status, "ok")
    expect_identical(node$checkpoint, "invalid")
    expect_identical(node$messages, pending$messages)
    expect_identical(node$state, pending$state)
  })
})

test_that("a failed terminal prompt capture preserves display but not partial state", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("question")
    receipt <- owner$bind_stream(client)
    receipt$note_emitted(list(
      role = "assistant",
      segments = list(list(content = "answer", content_type = "markdown")),
      deps = list(),
      icon = NULL
    ))
    client$set_turns(list(
      ellmer::Turn("user", "question"),
      ellmer::Turn("assistant", "answer")
    ))
    get_prompt <- client$get_system_prompt
    unlockBinding("get_system_prompt", client)
    withr::defer({
      client$get_system_prompt <- get_prompt
      lockBinding("get_system_prompt", client)
    })
    client$get_system_prompt <- function() stop("prompt unavailable")

    expect_error(owner$on_response(receipt), "prompt unavailable")

    record <- store$puts[[2]]
    node <- record$nodes$n_0001
    expect_identical(node$status, "ok")
    expect_identical(node$checkpoint, "invalid")
    expect_identical(
      node_display(node),
      c("user: question", "assistant: answer")
    )
    expect_null(node$state[["shinychat:turns"]])
    expect_identical(record$response_count, 1L)
    expect_false(receipt$current())
  })
})

test_that("failed terminal values capture retains the terminal model frame", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir)
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    captures <- 0L
    owner$add_save_callback(function(values) {
      captures <<- captures + 1L
      if (captures == 2L) {
        stop("capture failed")
      }
      list(selection = "initial")
    })
    submit_chat_input(session, "hello")
    path <- list.files(
      dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
    expect_length(path, 1L)
    read_record <- function() jsonlite::fromJSON(path, simplifyVector = FALSE)
    pending <- read_record()
    expect_identical(pending$nodes$n_0001$checkpoint, "candidate")
    expect_warning(
      wait_for(session, function() {
        identical(read_record()$nodes$n_0001$checkpoint, "invalid")
      }),
      "Could not capture settled conversation values"
    )
    expect_identical(captures, 2L)
    record <- read_record()
    expect_identical(record$nodes$n_0000, pending$nodes$n_0000)
    expect_identical(
      record$nodes$n_0000$state[["shinychat:values"]]$data,
      list(selection = "initial")
    )
    expect_identical(record$nodes$n_0001$checkpoint, "invalid")
    expect_false(is.null(record$nodes$n_0001$state[["shinychat:turns"]]))
    expect_identical(record$response_count, 1L)
    metadata <- Filter(
      function(action) identical(action$type, "update_exchange_metadata"),
      wire_actions(spy)
    )
    expect_identical(tail(metadata, 1L)[[1]]$data[["0"]]$parent_editable, TRUE)
    # the wire path reports the refused continuation as input_rejected.
    spy$messages <- list()
    expect_warning(
      user_input_contents(
        list(text = "not a valid parent", client_message_id = "invalid-parent"),
        session,
        "chat_user_input"
      ),
      "Could not send message"
    )
    expect_identical(
      wire_actions(spy),
      list(list(type = "input_rejected", id = "invalid-parent"))
    )
    expect_length(client$get_turns(), 2L)
    expect_identical(read_record(), record)
  })
})


test_that("failed first capture leaves an invalid parent and a usable terminal frame", {
  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = "seed prompt")
  client$set_turns(list(ellmer::Turn("user", "seed context")))
  with_hist_v2_chat(client, store, {
    calls <- 0L
    chat$history$on_save(function(values) {
      calls <<- calls + 1L
      if (calls == 1L) {
        stop("root failure")
      }
      list(position = calls)
    })
    expect_warning(
      submit_chat_input(session, "first"),
      "Could not capture starting conversation state"
    )
    wait_for(session, function() length(store$puts) >= 3L)
    record <- store$puts[[3]]
    expect_identical(record$nodes$n_0000$checkpoint, "invalid")
    expect_length(record$nodes$n_0000$state, 0L)
    expect_identical(record$nodes$n_0001$checkpoint, "valid")
    expect_equal(
      record$nodes$n_0001$state[["shinychat:values"]]$data$position,
      2
    )
    metadata <- Filter(
      function(action) {
        identical(action$type, "update_exchange_metadata")
      },
      wire_actions(spy)
    )
    expect_identical(
      tail(metadata, 1L)[[1]]$data[["0"]],
      list(
        status = "ok",
        parent_editable = FALSE,
        retryable = FALSE,
        error_message = NULL
      )
    )
    submit_chat_input(session, "next")
    wait_for(session, function() length(store$puts) >= 6L)
    expect_identical(store$puts[[6]]$nodes$n_0002$checkpoint, "valid")
  })
})

for (failure in c("prompt", "turns")) {
  test_that(
    paste(
      "a failed required model capture rejects a fresh first input:",
      failure
    ),
    {
      store <- LoggingStore$new()
      provider_calls <- 0L
      client <- deterministic_chat(
        system_prompt = "seed prompt",
        before_stream = function(contents) {
          provider_calls <<- provider_calls + 1L
        }
      )
      with_hist_v2_chat(client, store, {
        saves <- 0L
        chat$history$on_save(function(values) {
          saves <<- saves + 1L
          list(seen = TRUE)
        })
        owner <- resolve_history_owner(session, "chat")
        if (identical(failure, "prompt")) {
          unlockBinding("get_system_prompt", client)
          client$get_system_prompt <- function() stop("prompt unavailable")
        } else {
          unlockBinding("get_turns", client)
          client$get_turns <- function(include_system_prompt = FALSE) {
            stop("turns unavailable")
          }
        }
        spy$messages <- list()

        expect_warning(
          submit_chat_input(session, "first", client_message_id = "first"),
          "Could not send message"
        )
        later::run_now(0.05)
        session$flushReact()

        # Only the correlated rejection reached the browser: no acceptance,
        # navigation announcement, or response start.
        expect_identical(
          wire_actions(spy),
          list(list(type = "input_rejected", id = "first"))
        )
        expect_null(owner$record)
        expect_length(store$puts, 0L)
        expect_length(store$list(partition), 0L)
        expect_identical(saves, 0L)
        expect_identical(provider_calls, 0L)
        expect_identical(shiny::isolate(chat$status()), "idle")
      })
    }
  )
}

test_that("a failed required model capture rejects a first input at a childless existing start", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "welcome", role = "user", session = session))
    before <- owner$record
    writes <- length(store$puts)
    saves <- 0L
    owner$add_save_callback(function(values) {
      saves <<- saves + 1L
      values
    })
    unlockBinding("get_system_prompt", client)
    client$get_system_prompt <- function() 42L
    committed <- FALSE

    expect_error(
      owner$on_user_input("first", function() committed <<- TRUE),
      "Invalid model system prompt"
    )
    expect_false(committed)
    expect_identical(saves, 0L)
    expect_identical(owner$record, before)
    expect_length(store$puts, writes)
  })
})

test_that("a failed root recapture preserves the saved pair and a later recapture replaces it", {
  for (fail in c(TRUE, FALSE)) {
    store <- FileConversationStore$new(withr::local_tempdir())
    partition <- conversation_partition("chat", "u1")
    seed <- deterministic_chat(system_prompt = "saved prompt")
    seed$set_turns(list(ellmer::Turn("user", "saved context")))
    root <- new_hist_v2_record("saved")
    root_id <- hist_v2_root_id(root)
    for (entry in list(
      new_hist_v2_state_entry(
        "shinychat:turns",
        1L,
        "snapshot",
        as.list(get_turns_recorded(seed))
      ),
      new_hist_v2_state_entry(
        "shinychat:system_prompt",
        1L,
        "snapshot",
        "saved prompt"
      ),
      new_hist_v2_state_entry(
        "shinychat:values",
        1L,
        "snapshot",
        list(selection = "saved")
      )
    )) {
      root <- hist_v2_set_state_entry(root, root_id, entry)
    }
    prior <- hist_v2_detach_record(root)
    store$put(partition, prior)
    with_hist_v2_chat(seed, store, restore_id = root@id, {
      seed$set_system_prompt("live prompt")
      seed$set_turns(list(ellmer::Turn("user", "live context")))
      calls <- 0L
      chat$history$on_save(function(values) {
        calls <<- calls + 1L
        if (fail && calls == 1L) {
          stop("recapture failed")
        }
        list(selection = "live")
      })
      if (fail) {
        expect_warning(
          submit_chat_input(session, "hello"),
          "Could not capture starting"
        )
      } else {
        submit_chat_input(session, "hello")
      }
      wait_for(session, function() {
        identical(shiny::isolate(chat$status()), "idle")
      })
      saved <- store$get(partition, root@id)
      state <- saved$nodes[[root_id]]$state
      if (fail) {
        expect_equal(state, prior$nodes[[root_id]]$state)
      } else {
        expect_identical(state[["shinychat:values"]]$data$selection, "live")
        expect_identical(state[["shinychat:system_prompt"]]$data, "live prompt")
      }
      expect_identical(saved$nodes[[root_id]]$checkpoint, "valid")
      expect_identical(saved$nodes$n_0001$checkpoint, "valid")
      expect_identical(
        hist_v2_resolve_system_prompt(hist_v2_record_from_list(saved)),
        "live prompt"
      )
      metadata <- Filter(
        function(action) identical(action$type, "update_exchange_metadata"),
        wire_actions(spy)
      )
      expect_identical(
        tail(metadata, 1L)[[1]]$data[["0"]]$parent_editable,
        TRUE
      )
      expect_identical(tail(metadata, 1L)[[1]]$data[["0"]]$retryable, FALSE)
    })
  }
})

test_that("the next provider distinguishes explicit prompt clear from absence", {
  for (prompt in list("", NULL)) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(system_prompt = prompt), store, {
      submit_chat_input(session, "first")
      wait_for(session, function() length(store$puts) == 2L)
    })
    saved <- store$puts[[2]]
    expect_identical(
      saved$nodes$n_0000$state[["shinychat:system_prompt"]]$data,
      prompt
    )
    seen <- list()
    fresh <- deterministic_chat(
      system_prompt = "fresh default",
      reply_for = function(input, seq) {
        seen[[seq]] <<- list(prompt = fresh$get_system_prompt(), input = input)
        "second answer"
      }
    )
    with_hist_v2_chat(fresh, store, restore_id = saved$id, {
      expect_length(seen, 0L)
      submit_chat_input(session, "second")
      wait_for(session, function() length(store$puts) == 4L)
      expect_identical(
        seen,
        list(list(
          prompt = if (is.null(prompt)) "fresh default" else NULL,
          input = list("second")
        ))
      )
    })
  }
})

test_that("an owned provider error is a notification, not a live message, and records a valid checkpoint", {
  store <- LoggingStore$new()
  notices <- character()
  local_mocked_bindings(
    showNotification = function(ui, ...) {
      notices[[length(notices) + 1L]] <<- ui
      invisible()
    },
    .package = "shiny"
  )
  calls <- 0L
  client <- deterministic_chat(
    reply_for = function(input, seq) {
      calls <<- seq
      "partial reply"
    },
    tail_for = function(seq) stop("provider failed")
  )
  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "hello")
    expect_warning(
      expect_warning(
        wait_for(session, function() length(store$puts) == 2L),
        "ERROR: An error occurred in `chat_append_stream"
      ),
      "ERROR: An error occurred when invoking the ExtendedTask"
    )
    # The failure is reported by notification only: no inline error text
    # reaches the live message list, and the stream opens and closes once.
    expect_identical(notices, "provider failed")
    expect_false(any(grepl("provider failed", unlist(spy$messages))))
    expect_false(any(grepl("An error occurred", unlist(spy$messages))))
    types <- vapply(wire_actions(spy), function(a) a$type %||% "", "")
    streamed <- types[types %in% c("chunk_start", "chunk", "chunk_end")]
    expect_identical(sum(streamed == "chunk_start"), 1L)
    expect_identical(sum(streamed == "chunk_end"), 1L)
    expect_identical(streamed[[length(streamed)]], "chunk_end")
    expect_true("remove_loading" %in% types)
    record <- store$puts[[2]]
    expect_identical(record$nodes$n_0001$status, "error")
    expect_identical(record$nodes$n_0001$checkpoint, "valid")
    expect_identical(
      record$nodes$n_0001$error$message,
      "The response stream could not be completed."
    )
    # The input plus the partial reply the stream emitted before it failed.
    expect_identical(
      node_display(record$nodes$n_0001),
      c("user: hello", "assistant: partial reply")
    )
    expect_false(grepl("provider failed", jsonlite::toJSON(record)))
    # The turns the client holds are the checkpoint, so the chat continues.
    expect_length(record$nodes$n_0001$state[["shinychat:turns"]]$data, 2L)
    submit_chat_input(session, "next")
    expect_warning(
      expect_warning(
        wait_for(session, function() length(store$puts) == 4L),
        "ERROR: An error occurred in `chat_append_stream"
      ),
      "ERROR: An error occurred when invoking the ExtendedTask"
    )
    expect_identical(calls, 2L)
  })
})

# A deterministic client whose `stream_async()` appends the given complete
# messages through `chat_append()` before its reply stream opens, as an app
# does for a side-channel notice. `ctx$session` is set by the test body.
oob_chat <- function(ctx, notices, role = "assistant", ...) {
  deterministic_chat(
    before_stream = function(contents) {
      for (notice in notices) {
        sync(chat_append("chat", notice, role = role, session = ctx$session))
      }
    },
    ...
  )
}

test_that("an out-of-band notice is captured without settling the exchange", {
  release <- NULL
  tail <- promises::promise(function(resolve, reject) release <<- resolve)
  ctx <- new.env()
  client <- oob_chat(ctx, "side-channel notice", tail_for = function(seq) tail)
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "question")
    wait_for(session, function() {
      any(grepl("echo: question", unlist(spy$messages)))
    })
    # The notice reached the wire before the reply opened.
    shown <- unlist(lapply(spy$messages, function(m) {
      m$message$action$message$segments
    }))
    expect_true("side-channel notice" %in% shown)
    expect_lt(
      which(grepl("side-channel notice", unlist(spy$messages)))[[1]],
      which(grepl("echo: question", unlist(spy$messages)))[[1]]
    )

    # Capturing it left the exchange pending, wrote nothing, and kept the
    # notice out of the durable record: the admission put is the only write.
    node <- owner$record@nodes[["n_0001"]]
    expect_identical(node@status, "pending")
    expect_identical(node@checkpoint, "candidate")
    expect_identical(owner$record@response_count, 0L)
    expect_length(store$puts, 1L)
    expect_length(store$puts[[1]]$nodes$n_0001$messages, 0L)
    expect_false(grepl(
      "side-channel notice",
      jsonlite::toJSON(store$puts[[1]])
    ))

    # A complete append while the owned reply streams is refused by the
    # display reservation: it neither reaches the wire nor the exchange.
    shown <- length(spy$messages)
    rejected <- NULL
    expect_warning(
      {
        rejected <- chat_append("chat", "mid-stream", session = session)
        res <- tryCatch(sync(rejected), error = identity)
      },
      "was rejected"
    )
    expect_s3_class(res, "shinychat_stream_active")
    expect_length(spy$messages, shown)
    expect_length(store$puts, 1L)
    expect_identical(owner$record@nodes[["n_0001"]]@status, "pending")
    # The capture entry point itself declines once the reply has opened the
    # display, and never takes a stream or a promise.
    expect_null(owner$append_ui("direct", "assistant", NULL))
    expect_null(owner$append_ui(
      promises::promise_resolve("p"),
      "assistant",
      NULL
    ))
    expect_length(spy$messages, shown)

    release("")
    wait_for(session, function() length(store$puts) == 2L)
    # The receipt stayed authoritative: one terminal write, one response, the
    # exchange the input opened, and no sibling position for the notice.
    record <- store$puts[[2]]
    expect_identical(record$response_count, 1L)
    expect_named(record$nodes, c("n_0000", "n_0001"))
    expect_identical(record$nodes$n_0001$status, "ok")
    expect_identical(
      record$nodes$n_0001$input$segments[[1]]$content,
      "question"
    )
    expect_identical(
      node_display(record$nodes$n_0001),
      c(
        "user: question",
        "assistant: side-channel notice",
        "assistant: echo: question"
      )
    )
    expect_false(any(grepl("mid-stream", unlist(spy$messages))))
    # After settlement the same append is admitted again.
    expect_equal(sync(chat_append("chat", "after", session = session)), "after")
    expect_true(any(grepl("after", unlist(spy$messages))))
  })
})

test_that("several out-of-band notices keep their commit order between input and reply", {
  ctx <- new.env()
  client <- oob_chat(ctx, c("notice one", "notice two", "notice three"))
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    submit_chat_input(session, "question")
    wait_for(session, function() length(store$puts) == 2L)
    expect_identical(
      node_display(store$puts[[2]]$nodes$n_0001),
      c(
        "user: question",
        "assistant: notice one",
        "assistant: notice two",
        "assistant: notice three",
        "assistant: echo: question"
      )
    )
    # The next exchange keeps its own notices and leaves the first intact.
    submit_chat_input(session, "again")
    wait_for(session, function() length(store$puts) == 4L)
    expect_identical(
      node_display(store$puts[[4]]$nodes$n_0002),
      c(
        "user: again",
        "assistant: notice one",
        "assistant: notice two",
        "assistant: notice three",
        "assistant: echo: again"
      )
    )
    expect_identical(
      node_display(store$puts[[4]]$nodes$n_0001)[[2]],
      "assistant: notice one"
    )
    expect_length(store$puts[[4]]$nodes$n_0001$messages, 4L)
  })
})

test_that("out-of-band UI restores in order from a fresh file reader", {
  ctx <- new.env()
  client <- oob_chat(ctx, c("notice one", "notice two"))
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir)
  id <- NULL
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    submit_chat_input(session, "question")
    wait_for(session, function() {
      identical(
        resolve_history_owner(session, "chat")$record@response_count,
        1L
      )
    })
    id <<- resolve_history_owner(session, "chat")$record@id
  })
  restored <- NULL
  with_hist_v2_chat(
    deterministic_chat(),
    FileConversationStore$new(dir),
    restore_id = id,
    {
      session$flushReact()
      restored <<- Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      )
    }
  )
  texts <- vapply(
    restored,
    function(action) action$message$segments[[1]]$content,
    character(1)
  )
  expect_identical(
    texts,
    c("question", "notice one", "notice two", "echo: question")
  )
})

test_that("a user-role UI append is a captured message, never the accepted input", {
  ctx <- new.env()
  client <- oob_chat(ctx, "programmatic user text", role = "user")
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    submit_chat_input(session, "typed question")
    wait_for(session, function() length(store$puts) == 2L)
    node <- store$puts[[2]]$nodes$n_0001
    expect_identical(node$input$segments[[1]]$content, "typed question")
    expect_identical(
      node_display(node),
      c(
        "user: typed question",
        "user: programmatic user text",
        "assistant: echo: typed question"
      )
    )
    # The model never saw the UI-only user text.
    turns <- client$get_turns()
    expect_length(turns, 2L)
    expect_false(grepl("programmatic user text", jsonlite::toJSON(node$state)))
  })
})

test_that("provider failure keeps the out-of-band UI and only the emitted partial reply", {
  for (phase in c("start", "terminal")) {
    ctx <- new.env()
    client <- oob_chat(
      ctx,
      c("notice one", "notice two"),
      reply_for = function(prompt, seq) {
        if (identical(phase, "start")) {
          stop("provider refused")
        }
        "partial reply"
      },
      tail_for = function(seq) stop("provider failed")
    )
    store <- LoggingStore$new()
    with_hist_v2_chat(client, store, {
      ctx$session <- session
      submit_chat_input(session, "hello")
      suppressWarnings(
        wait_for(session, function() length(store$puts) == 2L)
      )
      node <- store$puts[[2]]$nodes$n_0001
      expect_identical(node$status, "error")
      # A failure before the first chunk has no reply to keep; one after it
      # keeps what the stream emitted, after the UI shown before it started.
      expect_identical(
        node_display(node),
        c(
          "user: hello",
          "assistant: notice one",
          "assistant: notice two",
          if (identical(phase, "terminal")) "assistant: partial reply"
        )
      )
      expect_false(grepl("provider (refused|failed)", jsonlite::toJSON(node)))
    })
  }
})

test_that("a slash handler's display is captured once and stays in handler order", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("notice", "Notice", function() {
      chat$append("first slash line")
      chat$append("second slash line")
    })
    session$flushReact()
    session$setInputs(
      chat_slash_command = list(
        command = "notice",
        userText = "",
        echo = TRUE,
        client_message_id = "one"
      )
    )
    wait_for(session, function() length(store$puts) == 2L)
    node <- store$puts[[2]]$nodes$n_0001
    expect_identical(
      node_display(node),
      c(
        "user: /notice",
        "assistant: first slash line",
        "assistant: second slash line"
      )
    )
    # Nothing waits to be composed into a later exchange.
    expect_null(owner$.__enclos_env__$private$pending_ui)
  })
})

test_that("a slash notice shown before a claimed stream is kept once, ahead of the reply", {
  client <- deterministic_chat()
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("claimed", "Claimed stream", function() {
      chat$append("slash notice")
      chat$append(client$stream_async("real stream"))
      invisible(NULL)
    })
    session$flushReact()
    session$setInputs(
      chat_slash_command = list(
        command = "claimed",
        userText = "",
        echo = TRUE,
        client_message_id = "one"
      )
    )
    wait_for(session, function() length(store$puts) == 2L)
    expect_identical(
      node_display(store$puts[[2]]$nodes$n_0001),
      c(
        "user: /claimed",
        "assistant: slash notice",
        "assistant: echo: real stream"
      )
    )
    expect_identical(store$puts[[2]]$response_count, 1L)
    expect_null(owner$.__enclos_env__$private$pending_ui)
  })
})

test_that("slash notice capture preserves the pending UI boundary", {
  for (mode in c("sync", "claim", "claim without slash append", "late claim")) {
    client <- deterministic_chat()
    store <- LoggingStore$new()
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("/notice", source = "slash")
      sync(chat_append("chat", "prior pending UI", session = session))
      release <- NULL
      deferred <- promises::promise(function(resolve, reject) {
        release <<- resolve
      })

      owner$dispatch_slash(function() {
        if (mode != "claim without slash append") {
          chat$append("slash notice")
        }
        if (mode == "late claim") {
          return(list(value = deferred))
        }
        if (startsWith(mode, "claim")) {
          chat$append(client$stream_async("native input"))
        }
        list()
      })
      if (mode == "late claim") {
        expect_length(store$puts, 1L)
        expect_identical(store$puts[[1]]$nodes$n_0001$checkpoint, "candidate")
        release("unowned result")
        later::run_now()
        session$flushReact()
        expect_length(store$puts, 1L)
        chat$append(client$stream_async("native input"))
      }
      wait_for(session, function() length(store$puts) == 2L)
      expected <- switch(
        mode,
        sync = c(
          "user: /notice",
          "assistant: prior pending UI",
          "assistant: slash notice"
        ),
        claim = c(
          "user: /notice",
          "assistant: prior pending UI",
          "assistant: slash notice",
          "assistant: echo: native input"
        ),
        c(
          "user: /notice",
          "assistant: prior pending UI",
          "assistant: echo: native input"
        )
      )
      saved <- store$puts[[2]]
      expect_identical(saved$active_leaf, "n_0001")
      expect_identical(saved$response_count, 1L)
      expect_identical(saved$nodes$n_0001$checkpoint, "valid")
      expect_identical(node_display(saved$nodes$n_0001), expected)
    })
  }
})

test_that("input during a captured app stream is refused at admission", {
  resolve <- NULL
  gate <- promises::promise(function(res, rej) resolve <<- res)
  client <- deterministic_chat(tail_for = function(seq) "tail")
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    # The app streams its own message; history holds it as an unfinished
    # position, so the chat cannot continue from it yet.
    app <- chat_append("chat", gate, session = session)
    expect_warning(
      contents <- submit_chat_input(session, "question"),
      "Could not send message"
    )
    expect_null(contents)
    expect_length(store$puts, 0L)
    expect_false(any(grepl("echo: question", unlist(spy$messages))))

    resolve("app done")
    expect_equal(sync(app), "app done")
    submit_chat_input(session, "again")
    wait_for(session, function() {
      any(grepl("echo: again", unlist(spy$messages)))
    })
  })
})

test_that("an owned stream refused by an active app stream settles its exchange", {
  resolve <- NULL
  gate <- promises::promise(function(res, rej) resolve <<- res)
  ctx <- new.env()
  app <- NULL
  client <- deterministic_chat(
    tail_for = function(seq) "tail",
    # The app's own stream opens inside the exchange, before the reply
    # streams, and is still running when the reply tries to open the display.
    before_stream = function(contents) {
      if (is.null(app)) {
        app <<- chat_append("chat", gate, session = ctx$session)
      }
    }
  )
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    owner <- resolve_history_owner(session, "chat")
    expect_warning(
      expect_warning(
        {
          submit_chat_input(session, "question")
          wait_for(session, function() {
            !identical(shiny::isolate(chat$status()), "streaming")
          })
        },
        "was rejected"
      ),
      "ExtendedTask"
    )
    expect_false(any(grepl("echo: question", unlist(spy$messages))))
    # The refused exchange is closed as a failed start, not left pending.
    expect_identical(
      store$puts[[length(store$puts)]]$nodes$n_0001$status,
      "error"
    )

    # The app stream outlived the exchange it was captured into: it ends
    # without writing into it and releases everything.
    puts <- length(store$puts)
    resolve("app done")
    expect_equal(sync(app), "app done")
    expect_length(store$puts, puts)
    expect_null(owner$.__enclos_env__$private$phases$ui_streaming)
    submit_chat_input(session, "again")
    wait_for(session, function() {
      any(grepl("echo: again", unlist(spy$messages)))
    })
  })
})

test_that("a slash display append is rejected while an app stream is active", {
  release <- NULL
  gate <- promises::promise(function(resolve, reject) release <<- resolve)
  client <- deterministic_chat(tail_for = function(seq) "tail")
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    refused <- NULL
    chat$slash_command("notice", "Notice", function() {
      chat$append(gate)
      refused <<- tryCatch(
        sync(chat_append("chat", "slash notice", session = session)),
        error = identity
      )
      invisible(NULL)
    })
    expect_warning(
      session$setInputs(
        chat_slash_command = list(
          command = "notice",
          userText = "",
          echo = TRUE,
          client_message_id = "one"
        )
      ),
      "was rejected"
    )
    expect_s3_class(refused, "shinychat_stream_active")
    expect_false(any(grepl("slash notice", unlist(spy$messages))))
    expect_length(store$puts, 1L)
    release("done")
    later::run_now()
    session$flushReact()
    expect_length(store$puts, 1L)
  })
})

test_that("a claimed slash stream holds admission until it settles", {
  release <- NULL
  pending <- promises::promise(function(resolve, reject) release <<- resolve)
  client <- deterministic_chat(tail_for = function(seq) pending)
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    refused <- NULL
    chat$slash_command("claimed", "Claimed stream", function() {
      chat$append(client$stream_async("real stream"))
      refused <<- tryCatch(
        sync(chat_append("chat", "mid-stream", session = session)),
        error = identity
      )
      invisible(NULL)
    })
    expect_warning(
      session$setInputs(
        chat_slash_command = list(
          command = "claimed",
          userText = "",
          echo = TRUE,
          client_message_id = "one"
        )
      ),
      "was rejected"
    )
    expect_s3_class(refused, "shinychat_stream_active")
    expect_false(any(grepl("mid-stream", unlist(spy$messages))))
    release("done")
    wait_for(session, function() length(store$puts) == 2L)
    expect_equal(sync(chat_append("chat", "after", session = session)), "after")
  })
})

test_that("slash handler return cannot settle claimed streams or known deferred work", {
  for (mode in c("claimed", "returned", "unowned")) {
    release <- NULL
    pending <- promises::promise(function(resolve, reject) release <<- resolve)
    client <- deterministic_chat(tail_for = function(seq) pending)
    store <- LoggingStore$new()
    with_hist_v2_chat(client, store, {
      chat$slash_command("deferred", "Deferred work", function() {
        switch(
          mode,
          claimed = chat$append(client$stream_async("real stream")),
          returned = return(pending),
          unowned = chat$append(pending)
        )
        invisible(NULL)
      })
      session$setInputs(
        chat_slash_command = list(
          command = "deferred",
          userText = "",
          echo = TRUE,
          client_message_id = "one"
        )
      )
      expect_length(store$puts, 1L)
      expect_identical(store$puts[[1]]$nodes$n_0001$status, "pending")
      release("done")
      if (mode == "claimed") {
        wait_for(session, function() length(store$puts) == 2L)
        expect_identical(store$puts[[2]]$response_count, 1L)
        expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "valid")
      } else {
        later::run_now()
        session$flushReact()
        expect_length(store$puts, 1L)
        expect_length(client$get_turns(), 0L)
      }
    })
  }
})

test_that("complete and streamed UI use the same history eligibility", {
  for (form in c("complete", "streamed")) {
    for (view in c(
      "pending",
      "bound",
      "after reply",
      "inputless",
      "replaying",
      "isolated"
    )) {
      client <- deterministic_chat()
      store <- LoggingStore$new()
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        private <- owner$.__enclos_env__$private
        receipt <- NULL
        responding <- view %in% c("pending", "bound", "after reply")
        if (responding) {
          owner$on_user_input("question")
          if (view != "pending") {
            receipt <- owner$bind_stream(client)
          }
          if (view == "after reply") {
            receipt$set_open(TRUE)
            receipt$set_open(FALSE)
          }
        } else if (view == "replaying") {
          private$phases$replaying <- TRUE
        } else if (view == "isolated") {
          private$isolated <- TRUE
        }
        info <- paste(form, view)
        notice <- paste("notice", info)
        response <- if (form == "complete") {
          notice
        } else {
          coro::generator(function() yield(notice))()
        }
        spy$messages <- list()
        expect_identical(
          sync(chat_append("chat", response, role = "user", session = session)),
          notice,
          info = info
        )
        expect_true(
          any(grepl(notice, unlist(spy$messages), fixed = TRUE)),
          info = info
        )
        if (responding) {
          expect_length(store$puts, 1L)
          expect_length(store$puts[[1]]$nodes$n_0001$messages, 0L)
          owner$on_response_error(ownership = receipt)
          expect_length(store$puts, 2L)
          expect_identical(
            node_display(store$puts[[2]]$nodes$n_0001),
            if (view == "after reply") {
              "user: question"
            } else {
              c("user: question", paste0("user: ", notice))
            },
            info = info
          )
        } else if (view == "inputless") {
          expect_length(store$puts, 1L)
          expect_identical(
            node_display(store$puts[[1]]$nodes$n_0000),
            paste0("user: ", notice),
            info = info
          )
          expect_null(store$puts[[1]]$nodes$n_0000$input)
        } else {
          expect_length(store$puts, 0L)
          expect_null(owner$record)
        }
      })
    }
  }
})

test_that("a bound slash scope still vetoes unowned streams before the reply starts", {
  client <- deterministic_chat()
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/notice", source = "slash")
    receipt <- NULL
    owner$dispatch_slash(function() {
      receipt <<- owner$bind_stream(client, source = "slash")
      # A complete append can use the generic pending route in this scope.
      sync(chat_append("chat", "keep me", session = session))
      stream <- coro::generator(function() yield("wire only"))()
      expect_identical(
        sync(chat_append("chat", stream, session = session)),
        "wire only"
      )
      list()
    })
    expect_true(any(grepl("wire only", unlist(spy$messages), fixed = TRUE)))
    expect_length(store$puts, 1L)
    owner$on_response_error(ownership = receipt)
    expect_length(store$puts, 2L)
    expect_identical(
      node_display(store$puts[[2]]$nodes$n_0001),
      c("user: /notice", "assistant: keep me")
    )
  })
})

test_that("only this dispatch's completed append promise counts as a synchronous return", {
  for (mode in c(
    "foreign promise",
    "prior promise",
    "bare generator",
    "ignored async"
  )) {
    client <- deterministic_chat()
    store <- LoggingStore$new()
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      tagged <- NULL
      owner$on_user_input("/first", source = "slash")
      owner$dispatch_slash(function() {
        tagged <<- chat$append("tagged result")
        list(value = tagged)
      })
      expect_identical(sync(tagged), "tagged result")
      expect_length(store$puts, 2L)
      expect_identical(
        node_display(store$puts[[2]]$nodes$n_0001),
        c("user: /first", "assistant: tagged result")
      )

      release <- NULL
      held <- promises::promise(function(resolve, reject) release <<- resolve)
      ran_generator <- FALSE
      generator <- coro::generator(function() {
        ran_generator <<- TRUE
        yield(held)
      })()
      unowned <- NULL
      owner$on_user_input("/deferred", source = "slash")
      owner$dispatch_slash(function() {
        chat$append("scoped display")
        switch(
          mode,
          "foreign promise" = list(value = held),
          "prior promise" = list(value = tagged),
          "bare generator" = list(value = generator),
          "ignored async" = {
            unowned <<- chat_append("chat", held, session = session)
            list(value = NULL)
          }
        )
      })
      admitted <- store$puts[[3]]
      expect_length(store$puts, 3L)
      expect_identical(admitted$active_leaf, "n_0002")
      expect_identical(admitted$response_count, 1L)
      expect_identical(admitted$nodes$n_0002$status, "pending")
      expect_identical(admitted$nodes$n_0002$checkpoint, "candidate")
      expect_length(admitted$nodes$n_0002$messages, 0L)
      expect_null(admitted$nodes$n_0002$state[["shinychat:turns"]])
      expect_null(owner$bind_stream(client$clone(), source = "slash"))
      expect_null(owner$bind_stream(client, source = "input"))

      release("released result")
      if (mode == "ignored async") {
        expect_identical(sync(unowned), "released result")
      }
      later::run_now()
      session$flushReact()
      expect_false(ran_generator)
      expect_length(store$puts, 3L)
      expect_identical(store$get(partition, admitted$id), admitted)

      # Ownership comes from a separate native claim, not from the return.
      # A completion after revocation must not write or recover the suffix.
      receipt <- owner$bind_stream(client, source = "slash")
      expect_true(receipt$current())
      if (mode == "ignored async") {
        expect_true(any(grepl(
          "released result",
          unlist(spy$messages),
          fixed = TRUE
        )))
        owner$on_response_error(ownership = receipt)
        expect_length(store$puts, 4L)
        expect_identical(
          node_display(store$puts[[4]]$nodes$n_0002),
          "user: /deferred"
        )
      } else {
        owner$cancel_stream()
        expect_false(receipt$current())
        # Stop settles the exchange; the revoked completion adds nothing.
        expect_length(store$puts, 4L)
        expect_identical(store$puts[[4]]$nodes$n_0002$status, "cancelled")
        expect_identical(store$puts[[4]]$nodes$n_0002$checkpoint, "invalid")
        expect_null(store$puts[[4]]$nodes$n_0002$state[["shinychat:turns"]])
        expect_identical(
          sync(chat_history_on_response(
            "chat",
            promises::promise_resolve("revoked"),
            ownership = receipt
          )),
          "revoked"
        )
        expect_length(store$puts, 4L)
      }
    })
  }
})

test_that("a synchronous slash dispatch uses echoed input independently of model turns", {
  client <- deterministic_chat()
  client$set_turns(list(
    ellmer::Turn("user", "original question"),
    ellmer::Turn("assistant", "original answer")
  ))
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/reset", source = "slash")
    owner$dispatch_slash(function() {
      client$set_turns(list())
      list(value = NULL)
    })
    expect_length(store$puts, 2L)
    reset <- store$puts[[2]]
    expect_identical(node_display(reset$nodes$n_0001), "user: /reset")
    expect_identical(reset$nodes$n_0001$checkpoint, "valid")
    expect_length(hist_v2_resolve_turns(hist_v2_record_from_list(reset)), 0L)

    owner$on_user_input("/mutate", source = "slash")
    owner$dispatch_slash(function() {
      client$set_turns(list(
        ellmer::Turn("user", "private model question"),
        ellmer::Turn("assistant", "private model answer")
      ))
      chat$append("app note")
      list()
    })
    expect_length(store$puts, 4L)
    mutated <- store$puts[[4]]
    expect_identical(
      node_display(mutated$nodes$n_0002),
      c("user: /mutate", "assistant: app note")
    )
    expect_identical(mutated$nodes$n_0002$checkpoint, "valid")
    expect_identical(
      lapply(
        hist_v2_resolve_turns(hist_v2_record_from_list(mutated)),
        hist_v2_canonical_turn_json
      ),
      lapply(get_turns_recorded(client), hist_v2_canonical_turn_json)
    )

    owner$on_user_input("/broken", source = "slash")
    handler_error <- simpleError("private handler details")
    dep <- htmltools::htmlDependency(
      "slash-rich",
      "1.0",
      src = c(href = "assets"),
      script = "rich.js"
    )
    result <- owner$dispatch_slash(function() {
      tryCatch(
        {
          client$set_turns(list())
          chat$append("user notice", role = "user")
          chat$append(htmltools::tagList(htmltools::div("rich notice"), dep))
          stop(handler_error)
        },
        error = function(e) list(error = e)
      )
    })
    expect_identical(result, handler_error)
    expect_length(store$puts, 6L)
    failed <- store$puts[[6L]]
    node <- failed$nodes$n_0003
    expect_identical(node$status, "error")
    expect_identical(node$checkpoint, "valid")
    expect_identical(node$error$message, HIST_V2_ERROR_GENERIC)
    expect_length(hist_v2_resolve_turns(hist_v2_record_from_list(failed)), 0L)
    expect_identical(
      vapply(node$messages, `[[`, "", "role"),
      c("user", "assistant")
    )
    expect_identical(
      node_display(node)[1:2],
      c("user: /broken", "user: user notice")
    )
    rich <- node$messages[[2]]$segments
    expect_length(rich, 2L)
    expect_identical(rich[[1]]$html_deps[[1]]$name, "slash-rich")
    expect_match(rich[[2]]$content, "rich notice", fixed = TRUE)

    spy$messages <- list()
    submit_chat_input(session, "next")
    wait_for(session, function() length(store$puts) == 8L)
    metadata <- Filter(
      function(action) identical(action$type, "update_exchange_metadata"),
      wire_actions(spy)
    )
    expect_named(tail(metadata, 1L)[[1]]$data, c("0", "1", "3", "6"))
    expect_identical(
      tail(metadata, 1L)[[1]]$data[["3"]]$error_message,
      HIST_V2_ERROR_GENERIC
    )
    expect_identical(tail(metadata, 1L)[[1]]$data[["6"]]$status, "ok")
  })
})

test_that("returning from a stale slash scope does not trim replacement pending UI", {
  client <- deterministic_chat()
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("/stale", source = "slash")
    old_id <- owner$record@id
    owner$dispatch_slash(function() {
      chat$append("stale scoped notice")
      owner$cancel_stream()
      owner$record <- NULL
      owner$on_user_input("/replacement", source = "slash")
      sync(chat_append("chat", "replacement notice", session = session))
      list(value = promises::promise_resolve("not a replacement response"))
    })
    # Stop settled the stale exchange with the notice it displayed.
    expect_length(store$puts, 3L)
    expect_identical(store$puts[[1]]$active_leaf, store$puts[[3]]$active_leaf)
    expect_false(identical(old_id, owner$record@id))
    expect_identical(store$get(partition, old_id), store$puts[[2]])
    expect_identical(store$puts[[2]]$nodes$n_0001$status, "cancelled")
    expect_identical(
      node_display(store$puts[[2]]$nodes$n_0001),
      c("user: /stale", "assistant: stale scoped notice")
    )
    chat$append(client$stream_async("fresh native input"))
    wait_for(session, function() length(store$puts) == 4L)
    expect_identical(
      node_display(store$puts[[4]]$nodes$n_0001),
      c(
        "user: /replacement",
        "assistant: replacement notice",
        "assistant: echo: fresh native input"
      )
    )
  })
})

test_that("disconnect saves only a client descended from the live checkpoint", {
  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = "Original prompt")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original input")
    wait_for(session, function() length(store$puts) == 2L)

    client$set_system_prompt("Attached edit")
    expect_true(owner$save_on_disconnect())
    expect_length(store$puts, 3L)
    saved <- store$puts[[3L]]
    expect_identical(
      hist_v2_resolve_system_prompt(hist_v2_record_from_list(saved)),
      "Attached edit"
    )

    replacement <- deterministic_chat(system_prompt = "Unrelated prompt")
    replacement$set_turns(list(ellmer::Turn("user", "unrelated context")))
    chat$set_client(replacement, sync = FALSE)
    expect_false(owner$save_on_disconnect())
    expect_length(store$puts, 3L)
    expect_identical(store$get(partition, saved$id), saved)

    synced <- deterministic_chat()
    chat$set_client(synced, sync = TRUE)
    expect_false(owner$save_on_disconnect())
    expect_length(store$puts, 3L)
    expect_identical(store$get(partition, saved$id), saved)

    submit_chat_input(session, "new checkpoint")
    wait_for(session, function() length(store$puts) == 5L)
    synced$set_system_prompt("New attached edit")
    expect_true(owner$save_on_disconnect())
    expect_length(store$puts, 6L)
    expect_identical(
      hist_v2_resolve_system_prompt(hist_v2_record_from_list(store$puts[[6L]])),
      "New attached edit"
    )
  })
})

test_that("a revoked slash swap cannot attach to another owner's same-numbered exchange", {
  release <- NULL
  held <- promises::promise(function(resolve, reject) release <<- resolve)
  next_release <- NULL
  next_held <- promises::promise(function(resolve, reject) {
    next_release <<- resolve
  })
  old_done <- FALSE
  client <- deterministic_chat(
    system_prompt = "Original prompt",
    terminal_turns = TRUE,
    tail_for = function(seq) if (seq == 1L) held else next_held
  )
  target <- deterministic_chat(system_prompt = "Replacement prompt")
  store <- LoggingStore$new()
  next_store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    chat$slash_command("held", "Hold a slash stream", function() {
      result <- chat$append(client$stream_async("stale input"))
      promises::then(result, function(value) old_done <<- TRUE)
      invisible(NULL)
    })
    session$setInputs(
      chat_slash_command = list(
        command = "held",
        userText = "",
        echo = TRUE,
        client_message_id = "old"
      )
    )
    wait_for(session, function() {
      any(grepl("echo: stale input", unlist(spy$messages)))
    })
    shiny::isolate(chat$set_client(target))
    expect_identical(chat$client, client)
    resolve_history_owner(session, "chat")$detach()
    hist_v2_attach_owner(
      "chat",
      client,
      next_store,
      scope = "replacement-owner",
      session = session
    )
    # The replacement owner admits input at wire ingress, like the public
    # registration it replaced, so the input goes through the harness
    # admission instead of a raw setInputs on the native input.
    submit_chat_input(session, "fresh input")
    wait_for(session, function() {
      any(grepl("echo: fresh input", unlist(spy$messages)))
    })
    expect_identical(
      next_store$puts[[1]]$active_leaf,
      store$puts[[1]]$active_leaf
    )
    release("late slash output")
    wait_for(session, function() old_done)
    expect_false(any(grepl("late slash output", unlist(spy$messages))))
    expect_length(store$puts, 1L)
    expect_length(next_store$puts, 1L)
    expect_identical(chat$client, client)
    expect_identical(target$get_system_prompt(), "Replacement prompt")
    expect_length(target$get_turns(), 0L)
    next_release("")
    wait_for(session, function() length(next_store$puts) == 2L)
    expect_identical(next_store$puts[[2]]$nodes$n_0001$checkpoint, "valid")
    expect_identical(chat$client, client)
  })
})

test_that("a client request during terminal persistence supersedes a held slash request", {
  release <- NULL
  held <- promises::promise(function(resolve, reject) release <<- resolve)
  client <- deterministic_chat(
    system_prompt = "Original prompt",
    terminal_turns = TRUE,
    tail_for = function(seq) held
  )
  earlier <- deterministic_chat(system_prompt = "Earlier prompt")
  latest <- deterministic_chat(system_prompt = "Latest prompt")
  on_terminal_put <- NULL
  store <- R6::R6Class(
    inherit = LoggingStore,
    public = list(put = function(partition, record) {
      if (identical(record$nodes$n_0001$status, "ok")) {
        on_terminal_put()
      }
      super$put(partition, record)
    })
  )$new()
  with_hist_v2_chat(client, store, {
    on_terminal_put <<- function() {
      shiny::isolate(chat$set_client(latest))
      expect_identical(chat$client, client)
      expect_length(latest$get_turns(), 0L)
    }
    chat$slash_command("held", "Hold a slash stream", function() {
      chat$append(client$stream_async("held input"))
    })
    session$setInputs(
      chat_slash_command = list(
        command = "held",
        userText = "",
        echo = TRUE,
        client_message_id = "one"
      )
    )
    wait_for(session, function() {
      any(grepl("echo: held input", unlist(spy$messages)))
    })
    shiny::isolate(chat$set_client(earlier))
    release("")
    wait_for(session, function() length(store$puts) == 2L)
    expect_identical(chat$client, latest)
    expect_identical(latest$get_system_prompt(), "Original prompt")
    expect_length(latest$get_turns(), 2L)
    expect_identical(earlier$get_system_prompt(), "Earlier prompt")
    expect_length(earlier$get_turns(), 0L)
  })
})

test_that("revoking a receipt releases its swap before producer settlement", {
  for (revoke in c("cancel_stream", "detach")) {
    client <- deterministic_chat()
    with_hist_v2_chat(client, LoggingStore$new(), {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("/echo held", source = "slash")
      receipt <- owner$bind_stream(client, source = "slash")
      old_identity <- owner$.__enclos_env__$private$stream_identity
      swaps <- 0L
      expect_true(owner$defer_slash_client_swap(function() {
        swaps <<- swaps + 1L
      }))
      expect_type(old_identity$swap, "closure")
      owner[[revoke]]()
      expect_null(old_identity$swap)
      expect_false(receipt$current())
      receipt$finish()
      expect_identical(swaps, 0L)
    })
  }
})

test_that("session end removes the history owner registration", {
  with_hist_v2_chat(deterministic_chat(), LoggingStore$new(), {
    expect_s3_class(resolve_history_owner(session, "chat"), "HistoryOwnerV2")
    session$close()
    expect_null(resolve_history_owner(session, "chat"))
  })
})

test_that("terminal publication precedes reactive values settlement", {
  store <- LoggingStore$new()
  events <- character()
  outcome <- shiny::reactiveVal(FALSE)
  dataset <- shiny::reactiveVal("sales")
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    events <<- c(events, "provider")
    "echo"
  })
  with_hist_v2_chat(client, store, {
    observer <- shiny::observe({
      if (outcome() && length(store$puts) == 2L) {
        events <<- c(events, "app consequence")
        dataset("east")
      }
    })
    withr::defer(observer$destroy())
    original_put <- store$put
    unlockBinding("put", store)
    store$put <- function(partition, record) {
      original_put(partition, record)
      node <- record$nodes$n_0001
      if (identical(node$status, "ok")) {
        events <<- c(events, node$checkpoint)
        if (identical(node$checkpoint, "candidate")) outcome(TRUE)
      }
    }
    chat$history$on_save(function(values) {
      selection <- dataset()
      events <<- c(events, paste("capture", selection))
      list(dataset = selection)
    })
    submit_chat_input(session, "use east")
    wait_for(session, function() length(store$puts) >= 3L)
    expect_identical(
      events,
      c(
        "capture sales",
        "provider",
        "candidate",
        "app consequence",
        "capture east",
        "valid"
      )
    )
    terminal <- store$puts[[2]]$nodes$n_0001
    expect_false(is.null(terminal$state[["shinychat:turns"]]))
    expect_null(terminal$state[["shinychat:values"]])
    expect_identical(store$puts[[3]]$response_count, 1L)
    expect_identical(
      store$puts[[3]]$nodes$n_0001$state[["shinychat:values"]]$data,
      list(dataset = "east")
    )
  })
})

test_that("values JSON retains fractional precision", {
  x <- list(a = 0.1, b = 1 / 3, c = 0.1 + 0.2)
  expect_equal(hist_v2_json_roundtrip(x), x, tolerance = 1e-16)
  expect_equal(
    jsonlite::unserializeJSON(hist_v2_canonical_turn_json(x)),
    x,
    tolerance = 1e-16
  )
  store <- FileConversationStore$new(withr::local_tempdir())
  with_hist_v2_chat(deterministic_chat(), store, {
    chat$history$on_save(function(values) x)
    submit_chat_input(session, "precision")
    wait_for(session, function() {
      ids <- store$list(partition)
      length(ids) &&
        identical(
          store$get(partition, ids[[1]]$id)$nodes$n_0001$checkpoint,
          "valid"
        )
    })
    record <- only_record(store, partition)
    expect_equal(
      hist_v2_resolve_values(hist_v2_record_from_list(record)),
      x,
      tolerance = 1e-16
    )
  })
})

test_that("restore validates values before mutating the display or model", {
  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = "live")
  with_hist_v2_chat(client, store, {
    record <- new_hist_v2_record("invalid values")
    record <- hist_v2_set_state_entry(
      record,
      hist_v2_root_id(record),
      new_hist_v2_state_entry(
        "shinychat:values",
        1L,
        "snapshot",
        list("not an object")
      )
    )
    store$put(partition, hist_v2_detach_record(record))
    messages <- spy$messages
    owner <- resolve_history_owner(session, "chat")
    expect_error(owner$restore(record@id), "Invalid shinychat:values")
    expect_identical(spy$messages, messages)
    expect_identical(client$get_system_prompt(), "live")
    expect_null(owner$record)
  })
})

test_that("restore failure keeps the model and file and refuses correlated input", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir)
  with_hist_v2_chat(deterministic_chat(), store, {
    submit_chat_input(session, "saved exchange")
    wait_for(session, function() {
      ids <- store$list(partition)
      length(ids) &&
        identical(
          store$get(partition, ids[[1]]$id)$nodes$n_0001$checkpoint,
          "valid"
        )
    })
  })
  partition <- conversation_partition("chat", "u1")
  record <- only_record(store, partition)
  file <- list.files(
    dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  bytes <- readBin(file, "raw", n = file.info(file)$size)
  client <- deterministic_chat(reply_for = function(...) {
    stop("provider must not run")
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    observed <- character()
    chat$history$on_restore(function(values) {
      observed <<- if (is.null(values$dataset)) "sales" else values$dataset
      stop("restore failed")
    })
    later_called <- FALSE
    chat$history$on_restore(function(values) {
      later_called <<- TRUE
    })
    owner$restore(record$id)
    expect_error(owner$on_user_input("early"), "before app values are restored")
    expect_warning(session$flushReact(), "on_restore")
    expect_true(any(vapply(
      wire_actions(spy),
      function(action) {
        identical(action$type, "history_update") &&
          isTRUE(action$active_read_only)
      },
      logical(1)
    )))
    expect_false(later_called)
    expect_identical(observed, "sales")
    expect_match(
      history_json(spy$messages),
      "echo: saved exchange",
      fixed = TRUE
    )
    expect_length(client$get_turns(), 2L)
    expect_error(
      owner$on_user_input("blocked"),
      "before app values are restored"
    )
    expect_warning(
      owner$admit_wire_input(
        list(client_message_id = "blocked"),
        function(attachments) "blocked"
      ),
      "Could not send message"
    )
    expect_identical(
      tail(wire_actions(spy), 1L)[[1]],
      list(
        type = "input_rejected",
        id = "blocked"
      )
    )
    expect_false(owner$save_on_disconnect())
    expect_identical(readBin(file, "raw", n = file.info(file)$size), bytes)
  })
})

test_that("a deferred settlement cannot write after its record or session is gone", {
  for (mode in c("record", "owner", "closed")) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      captures <- 0L
      chat$history$on_save(function(values) {
        captures <<- captures + 1L
        list(dataset = "sales")
      })
      put <- store$put
      unlockBinding("put", store)
      store$put <- function(partition, record) {
        put(partition, record)
        node <- record$nodes$n_0001
        if (!identical(node$status, "ok")) {
          return(invisible())
        }
        session$onFlushed(
          function() {
            switch(
              mode,
              record = {
                owner$record <- new_hist_v2_record("replacement")
              },
              owner = set_session_chat_bookmark_info(
                session,
                history_owner_key("chat"),
                NULL
              ),
              closed = session$close()
            )
          },
          once = TRUE
        )
      }
      # Synchronous slash completion gives us the same terminal settlement
      # seam without destroying an unrelated live ExtendedTask in this test.
      owner$on_user_input("/candidate", source = "slash")
      owner$dispatch_slash(function() {
        chat$append("candidate response")
        list()
      })
      session$flushReact()
      expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "candidate")
      expect_length(store$puts, 2L)
      expect_identical(captures, 1L)
    })
  }
})

test_that("a failed later admission capture warns and still settles", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    captures <- 0L
    chat$history$on_save(function(values) {
      captures <<- captures + 1L
      if (captures == 3L) {
        stop("admission failed")
      }
      list(dataset = "sales")
    })
    submit_chat_input(session, "first")
    wait_for(session, function() length(store$puts) >= 3L)
    expect_warning(
      submit_chat_input(session, "second"),
      "Could not capture conversation values at admission"
    )
    expect_null(store$puts[[4]]$nodes$n_0002$state[["shinychat:values"]])
    wait_for(session, function() length(store$puts) >= 6L)
    expect_identical(store$puts[[6]]$nodes$n_0002$checkpoint, "valid")
    expect_identical(captures, 4L)
  })
})


test_that("wire admission round-trips filtered attachments", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    attachment <- list(
      mime = "text/plain",
      data_url = "data:text/plain;base64,YQ==",
      name = "a.txt",
      size = 1L
    )
    invalid <- attachment
    invalid$mime <- "text/markdown"
    expect_warning(
      expect_null(owner$admit_wire_input(
        list(client_message_id = "invalid", attachments = list(invalid)),
        function(attachments) "see file"
      )),
      "Could not send message"
    )
    expect_length(store$list(partition), 0L)
    owner$admit_wire_input(
      list(
        client_message_id = "file",
        attachments = list(c(attachment, list(unknown = TRUE)))
      ),
      function(attachments) "see file"
    )
    record <- hist_v2_record_from_list(store$get(partition, owner$record@id))
    expect_identical(record@nodes$n_0001@input@attachments, list(attachment))
  })
})

test_that("post-staging refusal conditions do not reject held edits", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    session$flushReact()
    owner$on_user_input("original")
    owner$on_response(owner$bind_stream(client))
    spy$messages <- list()
    with_mocked_bindings(
      expect_warning(
        hist_v2_run_history_transition(
          "chat",
          session,
          list(requestId = "edit"),
          function(request_id) owner$edit(0L, "replacement", request_id),
          owner = owner
        ),
        "Could not edit the saved message"
      ),
      set_client_conversation_id = function(...) {
        hist_v2_reject_transition("target")
      }
    )
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_true("history_edit_projection" %in% types)
    expect_false("history_transition_rejected" %in% types)
    expect_identical(tail(types, 1), "history_transition_complete")
  })
})

test_that("edit requests before admission are refused and completed", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    session$flushReact()
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "replacement",
          requestId = "early"
        )
      ),
      "Could not edit the saved message"
    )
    expect_identical(
      wire_actions(spy),
      list(
        list(
          type = "history_transition_rejected",
          requestId = "early",
          reason = "This message cannot be resubmitted right now. Please try again."
        ),
        list(type = "history_transition_complete", requestId = "early")
      )
    )
    expect_length(store$puts, 0L)
  })
})

test_that("correlated wire decoding persists attachments", {
  # the public registration admits input only through the correlated
  # wire path, so the old native-vs-correlated comparison collapses to
  # the correlated case (its uncorrelated twin is deleted).
  attachment <- list(
    mime = "text/plain",
    data_url = "data:text/plain;base64,YQ==",
    name = "file.txt",
    size = 1L
  )
  store <- LoggingStore$new()
  client <- deterministic_chat(reply_for = function(prompt, seq) prompt[[1]])
  with_hist_v2_chat(client, store, {
    value <- user_input_contents(
      list(
        text = "original",
        attachments = list(attachment),
        client_message_id = "file"
      ),
      session,
      "chat_user_input"
    )
    expect_s3_class(value[[2]], "ellmer::ContentDocument")
    session$setInputs(chat_user_input = value)
    wait_for(session, function() length(store$puts) == 2L)
    expect_identical(
      store$puts[[1]]$nodes$n_0001$input$attachments,
      list(attachment)
    )
  })
})

test_that("terminal app settlement blocks destructive transitions", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$history$on_save(function(values) list(dataset = "sales"))
    owner$on_user_input("/candidate", source = "slash")
    id <- owner$record@id
    owner$dispatch_slash(function() {
      chat$append("candidate response")
      list()
    })
    expect_error(owner$delete(id), class = "shinychat_history_rejected")
    expect_error(
      owner$switch_to("another"),
      class = "shinychat_history_rejected"
    )
    expect_error(owner$new_chat(), class = "shinychat_history_rejected")
    expect_error(owner$navigate(0L, "prev", "browse"), "^unavailable$")
    expect_error(owner$edit(0L, "replacement", "edit"), "^unavailable$")

    session$flushReact()
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
    owner$new_chat()
    expect_null(owner$record)
  })
})

test_that("explicit save can capture a valid leaf before older settlement runs", {
  store <- LoggingStore$new()
  value <- 1L
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$history$on_save(function(values) list(value = value))
    owner$on_user_input("/candidate", source = "slash")
    owner$dispatch_slash(function() {
      chat$append("candidate response")
      list()
    })
    expect_false(owner$save())

    # A user append can leave the candidate before its flush. Its new leaf
    # is already valid, but the queued settlement still holds lifecycle work.
    sync(chat_append("chat", "user note", role = "user", session = session))
    expect_error(
      owner$new_chat(),
      "^unavailable$",
      class = "shinychat_history_rejected"
    )

    value <- 2L
    expect_true(owner$save())
    saved <- only_record(store, partition)
    expect_identical(saved$nodes$n_0001$checkpoint, "invalid")
    expect_identical(saved$active_leaf, "n_0002")
    expect_identical(
      saved$nodes$n_0002$state[["shinychat:values"]]$data,
      list(value = 2L)
    )
  })
})

# An explicitly saved empty pending draft root saves: the draft is a started
# exchange whose durability Python's explicit save permits
# (`save_current_locked()`). Restoring the stored draft materializes its root
# as the genuinely empty, idle pending draft root.
test_that("an explicit save persists a restored empty pending draft root", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  draft <- hist_v2_detach_record(new_hist_v2_record("started draft"))
  store$put(partition, draft)
  with_hist_v2_chat(deterministic_chat(), store, restore_id = draft$id, {
    owner <- resolve_history_owner(session, "chat")
    root_id <- hist_v2_root_id(owner$record)
    expect_identical(owner$record@active_leaf, root_id)
    expect_identical(owner$record@nodes[[root_id]]@status, "pending")
    expect_identical(owner$record@nodes[[root_id]]@checkpoint, "valid")
    expect_null(owner$record@nodes[[root_id]]@input)
    expect_length(owner$record@nodes[[root_id]]@messages, 0L)

    puts_before <- length(store$puts)
    expect_true(owner$save())
    expect_length(store$puts, puts_before + 1L)
    saved <- store$get(partition, draft$id)
    expect_identical(saved$nodes[[root_id]]$status, "pending")
    expect_identical(saved$nodes[[root_id]]$checkpoint, "valid")
    expect_null(saved$nodes[[root_id]]$input)
    expect_length(saved$nodes[[root_id]]$messages, 0L)

    # A draft root that streamed content is no longer genuinely empty: with
    # its checkpoint still valid, only the draft's emptiness can keep the
    # refusal that a streamed inputless root must keep.
    owner$record@nodes[[root_id]]@messages <- list(
      new_hist_v2_captured_message(
        "assistant",
        list(list(content = "streamed", content_type = "markdown"))
      )
    )
    expect_false(owner$save())
    expect_length(store$puts, puts_before + 1L)
  })
})

# A pending child keeps the refusal even when its stored checkpoint field
# says valid: only the root draft is eligible. Without the explicit
# checkpoint the validity gate alone would refuse, and the test would not pin
# the pending guard's own boundary.
test_that("a pending non-root leaf still refuses an explicit save", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  record <- new_hist_v2_record("open exchange")
  record <- hist_v2_open_exchange(
    record,
    input = new_hist_v2_stored_message(
      "user",
      list(list(content = "question", content_type = "markdown"))
    )
  )
  record@nodes[[record@active_leaf]]@checkpoint <- "valid"
  detached <- hist_v2_detach_record(record)
  store$put(partition, detached)
  with_hist_v2_chat(deterministic_chat(), store, restore_id = detached$id, {
    owner <- resolve_history_owner(session, "chat")
    expect_identical(
      owner$record@nodes[[owner$record@active_leaf]]@status,
      "pending"
    )
    expect_false(
      identical(owner$record@active_leaf, hist_v2_root_id(owner$record))
    )
    puts_before <- length(store$puts)
    expect_false(owner$save())
    expect_length(store$puts, puts_before)
  })
})

# --- chat_history_on_response(): the stream-completion capture seam --------
#
# The seam moved from the retired v1 runtime to chat_history_v2.R.
# With no ownership the stream passes through untouched; with ownership the
# v2 owner captures the completed exchange, a capture failure notifies the
# user without failing the stream, and a stream error propagates without
# capturing or notifying.

capture_owner <- function(on_response) {
  list(on_response = on_response)
}

test_that("chat_history_on_response() captures through the ownership and passes through its value", {
  captured <- NULL
  notified <- NULL
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )
  ownership <- list(
    owner = capture_owner(function(ownership) captured <<- ownership),
    current = function() TRUE
  )

  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value"),
    ownership = ownership
  )
  expect_equal(sync(p), "stream-value")
  expect_identical(captured, ownership)
  expect_null(notified)
})

test_that("a current stream completion does not capture during replay", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("question")
    receipt <- owner$bind_stream(client)
    expect_true(receipt$current())
    owner$.__enclos_env__$private$phases$replaying <- TRUE

    p <- chat_history_on_response(
      "chat",
      promises::promise_resolve("reply"),
      ownership = receipt
    )
    expect_identical(sync(p), "reply")
    expect_length(store$puts, 1L)
    expect_identical(owner$record@nodes$n_0001@status, "pending")
  })
})

test_that("chat_history_on_response() skips a stale ownership without capturing", {
  captured <- FALSE
  ownership <- list(
    owner = capture_owner(function(ownership) captured <<- TRUE),
    current = function() FALSE
  )

  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value"),
    ownership = ownership
  )
  expect_equal(sync(p), "stream-value")
  expect_false(captured)
})

test_that("chat_history_on_response() resolves with the stream value when saving fails", {
  notified <- NULL
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )
  ownership <- list(
    owner = capture_owner(function(ownership) {
      stop("simulated save failure")
    }),
    current = function() TRUE
  )

  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value"),
    ownership = ownership
  )
  expect_equal(sync(p), "stream-value")
  expect_equal(notified, "Could not save conversation")
})

test_that("chat_history_on_response() propagates stream errors without saving or notifying", {
  notified <- NULL
  captured <- FALSE
  testthat::local_mocked_bindings(
    notify_error = function(prefix, e) notified <<- prefix
  )
  ownership <- list(
    owner = capture_owner(function(ownership) captured <<- TRUE),
    current = function() TRUE
  )

  p <- chat_history_on_response(
    "chat",
    promises::promise_reject("model exploded"),
    ownership = ownership
  )
  expect_error(sync(p), "model exploded")
  expect_false(captured)
  expect_null(notified)
})

test_that("chat_history_on_response() returns an unowned stream unchanged", {
  p <- chat_history_on_response(
    "chat",
    promises::promise_resolve("stream-value")
  )
  expect_equal(sync(p), "stream-value")
})

# #460's reopen semantics: a first-input on_save failure invalidates the
# root (it has no prior frame to rewind to), but the recovered first
# exchange stays the writable landing position. A fresh session restores
# the seeded client from the first exchange's snapshot -- not an empty
# reset -- and the conversation continues.
test_that("a first-capture failure reopens writable at the recovered first exchange", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir)
  partition <- conversation_partition("chat", "u1")
  seed_client <- deterministic_chat(system_prompt = "seed prompt")
  seed_client$set_turns(list(ellmer::Turn("user", "seed context")))
  id <- NULL
  with_hist_v2_chat(seed_client, store, {
    owner <- resolve_history_owner(session, "chat")
    calls <- 0L
    chat$history$on_save(function(values) {
      calls <<- calls + 1L
      if (calls == 1L) {
        stop("root failure")
      }
      list(position = calls)
    })
    expect_warning(
      submit_chat_input(session, "first"),
      "Could not capture starting conversation state"
    )
    wait_for(session, function() identical(owner$record@response_count, 1L))
    id <<- owner$record@id
  })
  raw <- store$get(partition, id)
  expect_identical(raw$nodes$n_0000$checkpoint, "invalid")
  expect_identical(raw$nodes$n_0001$checkpoint, "valid")

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    # Writable landing at the recovered first exchange, not an interrupted
    # view and not an empty reset.
    expect_identical(owner$record@active_leaf, "n_0001")
    expect_null(owner$.__enclos_env__$private$restriction)
    expect_identical(owner$record@nodes$n_0000@checkpoint, "invalid")
    expect_identical(owner$record@nodes$n_0001@checkpoint, "valid")
    expect_equal(hist_v2_resolve_values(owner$record)$position, 2)
    turns <- client$get_turns()
    expect_length(turns, 3L)
    expect_identical(
      turns[[1]]@contents[[1]]@text,
      "seed context"
    )
    expect_identical(client$get_system_prompt(), "seed prompt")
    # The conversation continues from the branched position.
    submit_chat_input(session, "second")
    wait_for(session, function() identical(owner$record@response_count, 2L))
    expect_identical(owner$record@nodes$n_0002@checkpoint, "valid")
  })
})
