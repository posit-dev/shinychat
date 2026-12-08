test_that("v2 S7 enums require exact scalar strings", {
  expect_error(
    HistV2StateEntry(mode = c("delta", "snapshot")),
    "mode must be one of:"
  )
  expect_error(
    HistV2ExchangeNode(status = NA_character_),
    "status must be one of:"
  )
  node <- HistV2ExchangeNode()
  expect_error(node@checkpoint <- "val", "checkpoint must be one of:")
})

test_that("v2 record construction selects an empty valid root", {
  timestamp <- "2026-11-30T00:00:00Z"
  record <- HistV2Record(
    id = "c_saved",
    title = "Saved",
    created_at = timestamp
  )
  raw <- hist_v2_detach_record(record)

  expect_identical(record@schema_version, 2L)
  expect_identical(raw$response_count, 0L)
  expect_identical(raw$updated_at, timestamp)
  expect_identical(raw$next_node_seq, 1L)
  expect_identical(names(raw$nodes), "n_0000")
  expect_identical(raw$active_leaf, "n_0000")
  root <- raw$nodes$n_0000
  expect_match(root$created_at, "^[0-9]{4}-[0-9]{2}-[0-9]{2}T")
  expect_identical(
    root,
    list(
      children = list(),
      created_at = root$created_at,
      status = "pending",
      messages = list(),
      state = structure(list(), names = character()),
      checkpoint = "valid"
    )
  )
})

test_that("v2 hydration does not assume a root id or add a missing selection", {
  raw <- hist_v2_detach_record(new_hist_v2_record("Saved"))
  names(raw$nodes) <- "imported_root"
  raw$active_leaf <- NULL

  expect_identical(hist_v2_detach_record(hist_v2_record_from_list(raw)), raw)
})

test_that("v2 reader rejects corrupt parent chains on inactive branches", {
  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  record <- hist_v2_open_exchange(new_hist_v2_record("Saved"))
  record <- hist_v2_open_exchange(record, parent_id = "n_0000")
  raw <- hist_v2_detach_record(record)
  expect_identical(raw$active_leaf, "n_0002")

  raw$nodes$n_0001$parent_id <- "n_9999"
  store$put(partition, raw)
  error <- expect_error(
    hist_v2_record_from_list(store$get(partition, raw$id)),
    "Dangling parent reference at n_9999",
    class = "shinychat_error_invalid_record"
  )
  expect_null(error$parent)

  raw$nodes$n_0001$parent_id <- "n_0001"
  store$put(partition, raw)
  expect_error(
    hist_v2_record_from_list(store$get(partition, raw$id)),
    "Cycle detected.*n_0001",
    class = "shinychat_error_invalid_record"
  )
})

test_that("v2 reader retains an S7 validation error as the malformed-record cause", {
  raw <- hist_v2_detach_record(new_hist_v2_record("Saved"))
  raw$nodes$n_0000$status <- "bad"

  error <- expect_error(
    hist_v2_record_from_list(raw),
    class = "shinychat_error_invalid_record"
  )

  expect_identical(error$message, "Malformed conversation record.")
  expect_s3_class(error$parent, "error")
  expect_match(conditionMessage(error$parent), "status must be one of:")
})

# The record envelope's `schema_version` is the effective version of the whole
# v2 message contract. A stored message carries no version of its own; a
# legacy `version` marker (v1-cached UI, older R builds) is preserved data.
rrax_message <- function(...) {
  c(
    list(
      role = "user",
      segments = list(list(content = "hi", content_type = "markdown"))
    ),
    list(...)
  )
}

test_that("a Python-shaped v2 input without `version` parses and stays unversioned", {
  message <- hist_v2_stored_message_from_list(rrax_message())

  expect_null(message@version)
  expect_identical(message@role, "user")
  # Reading invents no version, and writing the unversioned shape back
  # produces no marker.
  expect_identical(hist_v2_stored_message_to_list(message), rrax_message())
})

test_that("a null `version` reads the same as an absent one", {
  message <- hist_v2_stored_message_from_list(rrax_message(version = NULL))

  expect_null(message@version)
  expect_false("version" %in% names(hist_v2_stored_message_to_list(message)))
})

test_that("a legacy input `version` marker survives a round trip", {
  legacy <- rrax_message(version = 1L)
  message <- hist_v2_stored_message_from_list(legacy)

  expect_identical(message@version, 1L)
  expect_identical(
    hist_v2_stored_message_to_list(message)[c("version", "role", "segments")],
    legacy[c("version", "role", "segments")]
  )
  # A JSON-decoded marker arrives as a double and still reads as an integer.
  expect_identical(
    hist_v2_stored_message_from_list(rrax_message(version = 1))@version,
    1L
  )
})

test_that("a malformed legacy `version` marker is a malformed record, not NA", {
  for (bad in list("one", 1.5, NA_real_, c(1, 2), TRUE, 3e9, Inf)) {
    expect_error(
      hist_v2_stored_message_from_list(rrax_message(version = bad)),
      "StoredMessage version must be an integer",
      class = "shinychat_error_invalid_record"
    )
  }
})

test_that("fresh v2 input is captured without a message version", {
  message <- new_hist_v2_stored_message(
    role = "user",
    segments = list(list(content = "hi", content_type = "markdown"))
  )

  expect_null(message@version)
  expect_false("version" %in% names(hist_v2_stored_message_to_list(message)))
})

for (backend in c("memory", "file")) {
  test_that(
    paste(
      backend,
      "store round trip keeps unversioned input unversioned and a legacy marker intact"
    ),
    {
      partition <- conversation_partition("chat", "u1")
      dir <- withr::local_tempdir()
      store <- if (backend == "memory") {
        InMemoryConversationStore$new()
      } else {
        FileConversationStore$new(dir = dir)
      }
      fresh <- new_hist_v2_stored_message(
        "user",
        list(list(content = "fresh", content_type = "markdown"))
      )
      record <- hist_v2_open_exchange(new_hist_v2_record("Saved"), fresh)
      raw <- hist_v2_detach_record(record)
      raw$nodes$n_0001$status <- "ok"
      legacy <- hist_v2_open_exchange(
        hist_v2_record_from_list(raw),
        new_hist_v2_stored_message(
          "user",
          list(list(content = "legacy", content_type = "markdown"))
        ),
        parent_id = "n_0001"
      )
      raw <- hist_v2_detach_record(legacy)
      raw$nodes$n_0002$input$version <- 1L
      store$put(partition, raw)

      typed <- hist_v2_record_from_list(store$get(partition, raw$id))
      typed@title <- "Renamed"
      store$put(partition, hist_v2_detach_record(typed))

      reader <- if (backend == "file") {
        FileConversationStore$new(dir = dir)
      } else {
        store
      }
      persisted <- reader$get(partition, raw$id)$nodes
      expect_false("version" %in% names(persisted$n_0001$input))
      expect_identical(persisted$n_0002$input$version, 1L)
    }
  )
}

test_that("v2 state serialization drops only top-level unknown nulls", {
  entry <- HistV2StateEntry(
    kind = "opaque",
    version = 1L,
    mode = "snapshot",
    data = NULL,
    extra = list(
      future_null = NULL,
      future = list(nested = NULL),
      empty = list()
    )
  )

  expect_identical(
    hist_v2_state_entry_to_list(entry),
    list(
      kind = "opaque",
      version = 1L,
      mode = "snapshot",
      data = NULL,
      future = list(nested = NULL),
      empty = list()
    )
  )
})

for (backend in c("memory", "file")) {
  test_that(paste(backend, "v2 read-modify-write preserves untouched fields"), {
    partition <- conversation_partition("chat", "u1")
    dir <- withr::local_tempdir()
    store <- if (backend == "memory") {
      InMemoryConversationStore$new()
    } else {
      FileConversationStore$new(dir = dir)
    }
    record <- hist_v2_open_exchange(new_hist_v2_record("Saved"))
    raw <- hist_v2_detach_record(record)
    raw$nodes$n_0001$future_node <- list(enabled = FALSE)
    raw$nodes$n_0001[c("future_null", "selected_child")] <- list(NULL, NULL)
    raw$nodes$n_0001$messages <- list(list(
      role = "assistant",
      icon = NULL,
      segments = list(list(
        content_type = "markdown",
        content = "Answer",
        future_segment = list(rank = 0L),
        future_null = NULL
      ))
    ))
    raw$nodes$n_0001$state <- list(
      kept = list(
        kind = "kept",
        version = 1L,
        mode = "snapshot",
        data = NULL,
        future_entry = "keep me",
        future_null = NULL
      ),
      replaced = list(
        kind = "replaced",
        version = 1L,
        mode = "snapshot",
        data = "old",
        future_entry = "discard me"
      )
    )
    store$put(partition, raw)
    saved <- store$get(partition, raw$id)
    updated <- hist_v2_set_state_entry(
      hist_v2_record_from_list(saved),
      "n_0001",
      new_hist_v2_state_entry("replaced", 1L, "snapshot", "new")
    )
    snapshot <- hist_v2_detach_record(updated)
    updated@nodes$n_0001@messages[[1]]@segments[[1]]$content <- "edited"
    expect_identical(store$get(partition, raw$id), saved)
    store$put(partition, snapshot)

    reader <- if (backend == "file") {
      FileConversationStore$new(dir = dir)
    } else {
      store
    }
    persisted <- reader$get(partition, raw$id)$nodes$n_0001
    expect_identical(persisted$future_node, list(enabled = FALSE))
    expect_false(any(c("future_null", "selected_child") %in% names(persisted)))
    expect_false("icon" %in% names(persisted$messages[[1]]))
    expect_identical(
      persisted$messages[[1]]$segments[[1]],
      list(
        content_type = "markdown",
        content = "Answer",
        future_segment = list(rank = 0L)
      )
    )
    expect_identical(
      persisted$state$kept,
      list(
        kind = "kept",
        version = 1L,
        mode = "snapshot",
        data = NULL,
        future_entry = "keep me"
      )
    )
    expect_identical(
      persisted$state$replaced,
      list(
        kind = "replaced",
        version = 1L,
        mode = "snapshot",
        data = "new"
      )
    )
  })
}

test_that("v2 file serialization and rename failures leave the saved file intact", {
  dir <- withr::local_tempdir()
  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = dir)
  saved <- hist_v2_detach_record(new_hist_v2_record("Saved"))
  store$put(partition, saved)
  files <- list.files(dir, recursive = TRUE, full.names = TRUE)
  before <- readLines(files)

  update <- saved
  update$title <- "Unsaved"
  update$unsupported <- new.env()
  expect_error(store$put(partition, update), "No method.*environment")
  expect_identical(readLines(files), before)
  expect_identical(list.files(dir, recursive = TRUE, full.names = TRUE), files)

  update$unsupported <- NULL
  write_temp <- history_write_temp_record
  local_mocked_bindings(history_write_temp_record = function(json, path) {
    write_temp(json, path)
    unlink(path)
  })
  expect_error(store$put(partition, update), "Failed to write conversation")
  expect_identical(readLines(files), before)
  expect_identical(list.files(dir, recursive = TRUE, full.names = TRUE), files)
  expect_identical(
    FileConversationStore$new(dir = dir)$get(partition, saved$id),
    saved
  )
})

test_that("A failed publish leaves the same store instance's list() on the previous state", {
  dir <- withr::local_tempdir()
  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = dir)
  saved <- hist_v2_detach_record(new_hist_v2_record("Saved"))
  store$put(partition, saved)
  # Warm the instance's meta cache first: the pin below is about what the
  # same store reports after a failed publish, not a cold re-scan.
  before <- store$list(partition)
  expect_length(before, 1L)

  update <- saved
  update$title <- "Unsaved"
  update$unsupported <- new.env()
  expect_error(store$put(partition, update), "No method.*environment")

  after <- store$list(partition)
  expect_identical(after, before)
  expect_identical(after[[1]]$title, "Saved")
  expect_identical(after[[1]]$updated_at, saved$updated_at)
})

test_that("legacy pinned state snapshots resolve after file serialization", {
  turn <- function(text) {
    ellmer::contents_record(ellmer::Turn(
      "user",
      list(ellmer::ContentText(text))
    ))
  }
  old_turns <- list(turn("old prefix"))
  child_turns <- c(old_turns, list(turn("child suffix")))
  new_turns <- list(turn("new prefix"))

  record <- hist_v2_open_exchange(new_hist_v2_record("Saved"))
  root <- hist_v2_root_id(record)
  child <- record@active_leaf
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", old_turns)
  )
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "old prompt"
    )
  )
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry(
      "shinychat:values",
      1L,
      "snapshot",
      list(dataset = "west")
    )
  )

  # Legacy writers pinned the child's prior resolved state when a parent
  # changed. Keep one of those records readable without retaining pin logic.
  record <- hist_v2_set_state_entry(
    record,
    child,
    new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", child_turns)
  )
  record <- hist_v2_set_state_entry(
    record,
    child,
    new_hist_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "old prompt"
    )
  )
  record <- hist_v2_set_state_entry(
    record,
    child,
    new_hist_v2_state_entry(
      "shinychat:values",
      1L,
      "snapshot",
      list(dataset = "west")
    )
  )

  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", new_turns)
  )
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "new prompt"
    )
  )
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry(
      "shinychat:values",
      1L,
      "snapshot",
      list(dataset = "east")
    )
  )

  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  store$put(partition, hist_v2_detach_record(record))
  saved <- hist_v2_record_from_list(store$get(partition, record@id))

  expect_identical(
    lapply(hist_v2_resolve_turns(saved, child), hist_v2_canonical_turn_json),
    lapply(child_turns, hist_v2_canonical_turn_json)
  )
  expect_identical(
    lapply(hist_v2_resolve_turns(saved, root), hist_v2_canonical_turn_json),
    lapply(new_turns, hist_v2_canonical_turn_json)
  )
  expect_identical(hist_v2_resolve_system_prompt(saved, child), "old prompt")
  expect_identical(hist_v2_resolve_system_prompt(saved, root), "new prompt")
  expect_identical(
    hist_v2_resolve_values(saved, child),
    list(dataset = "west")
  )
  expect_identical(
    hist_v2_resolve_values(saved, root),
    list(dataset = "east")
  )
})

test_that("fresh inputless leaf captures prompt with a legacy missing root link", {
  store <- LoggingStore$new()
  id <- NULL
  with_hist_v2_chat(deterministic_chat("P0"), store, {
    sync(chat_append("chat", "first assistant note", session = session))
    sync(chat_append("chat", "second assistant note", session = session))
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0001")
    id <<- owner$record@id
  })

  partition <- conversation_partition("chat", "u1")
  raw <- only_record(store, partition)
  expect_true("children" %in% names(raw$nodes$n_0000))
  raw$nodes$n_0000$children <- NULL
  store$put(partition, raw)

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, code = {
    session$flushReact()
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0001")
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0001"),
      "P0"
    )

    client$set_system_prompt("P1")
    sync(chat_append("chat", "third assistant note", session = session))
    wait_for(session, function() {
      identical(owner$record@nodes[["n_0002"]]@checkpoint, "valid")
    })

    expect_identical(owner$record@nodes[["n_0002"]]@parent_id, "n_0001")
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0002"),
      "P1"
    )
    expect_identical(
      hist_v2_resolve_system_prompt(owner$record, "n_0001"),
      "P0"
    )
  })
})

# #452's deepest levels: a newer writer may add fields INSIDE a stored
# input's attachments and inside a message segment's sources. Both live in
# plain lists the typed reader and writer never rewrite, so a file
# read-modify-write (here: a rename) carries them through untouched. The
# record, node, message, error, input and state-entry levels, and the
# null-as-absent rule, are pinned above and in the store-breadth
# unknown-fields cases.
test_that("a file read-modify-write keeps unknown fields inside attachments and sources", {
  partition <- conversation_partition("chat", "u1")
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  input <- new_hist_v2_stored_message(
    "user",
    list(list(content = "see attached", content_type = "markdown")),
    attachments = list(list(
      mime = "text/plain",
      name = "a.txt",
      size = 1L,
      data_url = "data:text/plain;base64,YQ=="
    ))
  )
  record <- hist_v2_open_exchange(new_hist_v2_record("Saved"), input)
  raw <- hist_v2_detach_record(record)
  raw$nodes$n_0001$input$attachments[[1]]$future_attachment <- "kept"
  raw$nodes$n_0001$input$segments[[1]]$future_segment <- list(rank = 0L)
  raw$nodes$n_0001$messages <- list(list(
    role = "assistant",
    segments = list(list(
      type = "web_search_results",
      version = 1L,
      sources = list(list(url = "https://x.test", future_source = "kept"))
    ))
  ))
  store$put(partition, raw)
  saved <- store$get(partition, raw$id)

  # A whole-record read-modify-write through the typed reader/writer.
  typed <- hist_v2_record_from_list(saved)
  typed@title <- "Renamed"
  store$put(partition, hist_v2_detach_record(typed))

  persisted <- FileConversationStore$new(dir = dir)$get(partition, raw$id)
  expect_identical(persisted$title, "Renamed")
  stored_input <- persisted$nodes$n_0001$input
  expect_identical(
    stored_input$attachments[[1]]$future_attachment,
    "kept"
  )
  expect_identical(stored_input$segments[[1]]$future_segment, list(rank = 0L))
  block <- persisted$nodes$n_0001$messages[[1]]$segments[[1]]
  expect_identical(block$sources[[1]]$future_source, "kept")
})

# #452's sparse-capture rule: a values capture matching the parent's
# resolved values drops the child's own entry, and the entry's unknown
# fields (a newer writer's) never keep it alive. The typed reader keeps
# them in `extra`; the drop decision (hist_v2_sparse_values_entry) consults only
# the values JSON, so the whole entry goes.
test_that("a parent-matching values capture drops a child entry with unknown fields", {
  record <- new_hist_v2_record("Values")
  root <- hist_v2_root_id(record)
  record <- hist_v2_sparse_values_entry(record, root, list(dataset = "west"))
  record <- hist_v2_open_exchange(record)
  child <- record@active_leaf
  # The child starts with its own diverging entry; a newer writer's
  # unknown fields ride on it.
  record <- hist_v2_sparse_values_entry(record, child, list(dataset = "south"))
  raw <- hist_v2_detach_record(record)
  raw$nodes[[child]]$state[["shinychat:values"]]$future_note <- "kept"
  record <- hist_v2_record_from_list(raw)
  entry <- record@nodes[[child]]@state[["shinychat:values"]]
  expect_identical(entry@extra, list(future_note = "kept"))

  # The live app now matches the root's value, so sparse capture inherits
  # and drops the child's entry; its unknown fields do not keep it alive.
  recaptured <- hist_v2_sparse_values_entry(
    record,
    child,
    list(dataset = "west")
  )
  expect_null(recaptured@nodes[[child]]@state[["shinychat:values"]])
  expect_identical(
    hist_v2_resolve_values(recaptured, child),
    list(dataset = "west")
  )
})
