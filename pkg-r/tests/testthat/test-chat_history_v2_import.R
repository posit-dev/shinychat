# U7-B2: the owner's one read gate. Every stored record read by
# HistoryOwnerV2 -- boot restore, the browser/url restore effect,
# switch_to, rename's write_title, and stored_unresolved -- passes through
# read_raw(), which lazily imports a v1 record into a detached v2 plain
# list in memory (Python's _get_record): a released conversation restores,
# continues, saves, and re-opens through the already tested v2 flow. Reads
# never write; the first write is the upgrade (the scenarios B2-1..B2-6 of
# shinychat#jvr6; the Python reference is test_history_controller.py's
# lazy-conversion and lossy-warning cases).

# The released-writer fixture matrix (A1), and the fixture's three files
# written into a temp FileConversationStore directory in the store's own
# on-disk layout -- pinned to the u1 scope with_v2_chat() boots its owner
# with. A1's helpers are file-local to test-chat_history_v1_import.R, so
# the small ones this file needs are re-created here.

b2_matrix <- jsonlite::fromJSON(
  test_path("fixtures", "history-v1-import-matrix.json"),
  simplifyVector = FALSE
)

b2_case <- function(name) {
  Filter(function(case) identical(case$name, name), b2_matrix)[[1]]
}

b2_v1_fixture <- function(case, dir, id = NULL, scope = "u1") {
  record_json <- case$files[["record.json"]]
  if (is.null(id)) {
    id <- jsonlite::fromJSON(record_json)$id
  } else {
    original <- jsonlite::fromJSON(record_json)$id
    record_json <- gsub(original, id, record_json, fixed = TRUE)
  }
  cdir <- file.path(
    dir,
    sanitize_scope("chat"),
    sanitize_scope(scope),
    id
  )
  dir.create(cdir, recursive = TRUE, showWarnings = FALSE)
  writeLines(record_json, file.path(cdir, "record.json"))
  for (name in c("turns.jsonl", "ui.jsonl")) {
    writeLines(case$files[[name]], file.path(cdir, name))
  }
  list(
    store = FileConversationStore$new(dir = dir),
    partition = conversation_partition("chat", scope),
    id = id,
    cdir = cdir
  )
}

# The fixture's recorded turns, decoded the way the R store does
# (jsonlite serializeJSON payloads keyed by seq). A1's v1_fixture_turns.
b2_recorded <- function(case) {
  lines <- strsplit(case$files[["turns.jsonl"]], "\n", fixed = TRUE)[[1]]
  entries <- lapply(
    Filter(nzchar, lines),
    function(line) jsonlite::fromJSON(line, simplifyVector = FALSE)
  )
  entries <- entries[order(vapply(entries, function(e) e$seq, numeric(1)))]
  lapply(entries, function(e) jsonlite::unserializeJSON(e$data))
}

b2_canon <- function(turns) lapply(turns, v2_canonical_turn_json)

# The display the client receives for restored history, as role/content
# pairs (the shape of the matrix's expected display).
b2_display <- function(spy) {
  lapply(
    Filter(
      function(action) identical(action$type, "message"),
      wire_actions(spy)
    ),
    function(action) {
      list(
        role = action$message$role,
        content = paste(
          vapply(
            action$message$segments,
            function(segment) segment$content %||% "",
            character(1)
          ),
          collapse = ""
        )
      )
    }
  )
}

b2_expected_display <- function(case) {
  lapply(case$expect$display, function(expected) {
    list(role = expected$role, content = expected$content)
  })
}

# The exchange-tree display projection, straight off the record,
# mirroring the owner's replay_display: an exchange's captured messages
# (which, under the R-native shape -- router decision on shinychat#jvr6
# -- lead with the input row as an identity copy), plus the input itself
# only for a not-sent row, whose messages are empty.
b2_projection <- function(record) {
  projected <- list()
  for (nid in v2_path_node_ids(record)) {
    node <- record@nodes[[nid]]
    if (v2_node_not_sent(node)) {
      projected[[length(projected) + 1L]] <- b2_project_message(
        node@input@role,
        node@input@segments,
        node@input@attachments
      )
    }
    for (message in node@messages) {
      projected[[length(projected) + 1L]] <- b2_project_message(
        message@role,
        message@segments,
        message@attachments
      )
    }
  }
  projected
}

b2_project_message <- function(role, segments, attachments) {
  content <- paste(
    vapply(segments, function(segment) segment$content %||% "", character(1)),
    collapse = ""
  )
  list(
    role = role,
    content = content,
    attachments = lapply(attachments %||% list(), function(attachment) {
      list(mime = attachment$mime, name = attachment$name)
    })
  )
}

# Byte-level snapshot of a conversation directory's files, so a test can
# prove a read path left every byte alone.
b2_bytes <- function(
  cdir,
  names = c("record.json", "turns.jsonl", "ui.jsonl")
) {
  setNames(
    lapply(names, function(name) {
      file <- file.path(cdir, name)
      readBin(file, "raw", n = file.info(file)$size)
    }),
    names
  )
}

# Collect shinychat_lossy_import warnings raised while `code()` runs.
# Every warning is matched by class before it is muffled, and the
# collected conditions are handed back for message assertions.
b2_collect_lossy_warnings <- function(code) {
  collected <- list()
  withCallingHandlers(
    code(),
    shinychat_lossy_import = function(w) {
      collected[[length(collected) + 1L]] <<- w
      invokeRestart("muffleWarning")
    }
  )
  collected
}

b2_expect_no_lossy_warnings <- function(code) {
  expect_length(b2_collect_lossy_warnings(code), 0L)
}

b2_private <- function(owner) owner$.__enclos_env__$private

# --- synthetic v1 plain lists (A1's builder shapes) ----------------------
#
# A minimal recorded text turn in the v1 recorded shape (the exact JSON a
# released R writer serialized into turns.jsonl), so a synthetic record's
# turns decode and replay through the real paths.

b2_recorded_text_turn <- function(role, text) {
  turn_class <- switch(
    role,
    user = "ellmer::UserTurn",
    assistant = "ellmer::AssistantTurn"
  )
  list(
    class = turn_class,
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

b2_versioned_ui <- function(role, content) {
  list(
    version = 1L,
    role = role,
    segments = list(list(content = content, content_type = "markdown"))
  )
}

b2_unversioned_ui <- function(role, content) {
  list(
    role = role,
    segments = list(list(content = content, content_type = "markdown"))
  )
}

b2_v1_node <- function(parent, children, turns, ui, selected_child = NULL) {
  list(
    parent = parent,
    children = as.list(children),
    turns = turns,
    ui = ui,
    selected_child = selected_child
  )
}

b2_v1_record <- function(
  nodes,
  id,
  title,
  current_leaf = "n_0002",
  response_count = 1L,
  values = list()
) {
  list(
    schema_version = 1L,
    id = id,
    title = title,
    title_source = NULL,
    response_count = response_count,
    created_at = "2026-10-15T12:00:00Z",
    updated_at = "2026-10-15T12:01:00Z",
    client_info = list(),
    current_leaf = current_leaf,
    nodes = nodes,
    values = values,
    bookmark_state_id = NULL
  )
}

# One linear exchange -- n_0001 (user "Hello") -> n_0002 (assistant
# "Hi there") -- with versioned UI and decodable turns: imports and
# replays losslessly.
b2_v1_text_record <- function(id, title, values = list()) {
  b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = "n_0002",
        turns = list(b2_recorded_text_turn("user", "Hello")),
        ui = list(b2_versioned_ui("user", "Hello")),
        selected_child = "n_0002"
      ),
      n_0002 = b2_v1_node(
        parent = "n_0001",
        children = character(0),
        turns = list(b2_recorded_text_turn("assistant", "Hi there")),
        ui = list(b2_versioned_ui("assistant", "Hi there")),
        selected_child = NULL
      )
    ),
    id = id,
    title = title,
    values = values
  )
}

# The same exchange carrying two unversioned UI messages per node
# (Python's _lossy_v1_record): each node's import is genuinely lossy, so
# the read gate warns once per conversation.
b2_lossy_v1_record <- function(id) {
  b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = "n_0002",
        turns = list(b2_recorded_text_turn("user", "Hello")),
        ui = list(
          b2_unversioned_ui("user", "Hello"),
          b2_unversioned_ui("user", "Hello again")
        ),
        selected_child = "n_0002"
      ),
      n_0002 = b2_v1_node(
        parent = "n_0001",
        children = character(0),
        turns = list(b2_recorded_text_turn("assistant", "Hi there")),
        ui = list(
          b2_unversioned_ui("assistant", "Hi there"),
          b2_unversioned_ui("assistant", "Hi again")
        ),
        selected_child = NULL
      )
    ),
    id = id,
    title = "Lossy"
  )
}

# A record a future shinychat wrote: reading it fails with the unsupported
# schema version error, before anything is mutated or written.
b2_future_json <- paste0(
  '{"schema_version":3,"id":"c_future","title":"From the future",',
  '"title_source":null,"response_count":0,',
  '"created_at":"2026-10-15T13:15:45Z",',
  '"updated_at":"2026-10-15T13:15:45Z","client_info":{},',
  '"current_leaf":null,"nodes":{},"values":{},',
  '"bookmark_state_id":null}'
)

# A custom ConversationStore holding plain JSON round-tripped lists
# (B2-5): get() may return a v1-shaped plain list -- the framework
# upgrades it on read -- while put() must only ever receive detached
# schema-2 plain lists. The round trip uses the same serialization a
# JSON-backed store's bytes go through.
B2PlainListStore <- R6::R6Class(
  "B2PlainListStore",
  inherit = ConversationStore,
  public = list(
    records = NULL,
    puts = NULL,
    initialize = function(record = NULL) {
      self$records <- new.env(parent = emptyenv())
      self$puts <- list()
      if (!is.null(record)) {
        self$records[[record$id]] <- self$roundtrip(record)
      }
      invisible(self)
    },
    roundtrip = function(record) {
      jsonlite::fromJSON(history_json(record), simplifyVector = FALSE)
    },
    list = function(partition) {
      lapply(sort(ls(self$records)), function(id) {
        raw <- self$records[[id]]
        list(
          id = raw$id,
          title = raw$title,
          created_at = raw$created_at,
          updated_at = raw$updated_at,
          size_bytes = 0
        )
      })
    },
    get = function(partition, id) {
      self$records[[id]]
    },
    put = function(partition, record) {
      self$puts[[length(self$puts) + 1L]] <- record
      self$records[[record$id]] <- self$roundtrip(record)
      invisible(NULL)
    },
    delete = function(partition, id) {
      if (!is.null(self$records[[id]])) {
        rm(list = id, envir = self$records)
      }
      invisible(NULL)
    }
  )
)

# --- B2-1 ----------------------------------------------------------------

test_that("B2-1 a released v1 conversation restores, continues, and re-opens", {
  skip_if_not_installed("ellmer")
  case <- b2_case("r_0_5_0")
  dir <- withr::local_tempdir()
  fx <- b2_v1_fixture(case, dir)
  expect_identical(fx$store$get(fx$partition, fx$id)$schema_version, 1L)

  seen <- NULL
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    seen <<- b2_canon(get_turns_recorded(client))
    paste0("echo: ", prompt[[1]])
  })
  restored_values <- NULL

  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(client, fx$store, restore_id = fx$id, {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@id, fx$id)

      # The recorded display restores through the gate.
      expect_identical(b2_display(spy), b2_expected_display(case))
      # The live client holds the recorded turns.
      expect_identical(
        b2_canon(get_turns_recorded(client)),
        b2_canon(b2_recorded(case))
      )

      # Values flow through on_restore. The boot restore's dispatch
      # settled on with_v2_chat()'s first flush, before this block could
      # register a callback, so observe the values on a restore the block
      # controls.
      chat$history$on_restore(function(values) restored_values <<- values)
      owner$restore(fx$id)
      session$flushReact()
      expect_identical(restored_values, list(theme = "dark"))

      # Reads never wrote: still v1 on disk, side files intact.
      expect_identical(fx$store$get(partition, fx$id)$schema_version, 1L)
      expect_setequal(
        list.files(fx$cdir),
        c("record.json", "turns.jsonl", "ui.jsonl")
      )

      # Continue the conversation: the provider call receives the full
      # prior context (the recorded turns, before the new exchange).
      submit_chat_input(session, "one more")
      wait_for(session, function() {
        identical(owner$record@response_count, 3L)
      })
      expect_identical(seen, b2_canon(b2_recorded(case)))
    })
  })

  # The continuation published schema 2 over the v1 directory.
  expected_turns <- get_turns_recorded(client)
  reader <- FileConversationStore$new(dir)
  raw <- reader$get(fx$partition, fx$id)
  expect_identical(raw$schema_version, 2L)
  expect_setequal(list.files(fx$cdir), "record.json")

  # A fresh store instance and a fresh owner restore the continuation,
  # with no import warning (the record is v2 now).
  expected_display <- c(
    b2_expected_display(case),
    list(
      list(role = "user", content = "one more"),
      list(role = "assistant", content = "echo: one more")
    )
  )
  restored_values <- NULL
  fresh <- deterministic_chat()
  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(fresh, reader, restore_id = fx$id, {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(b2_display(spy), expected_display)
      expect_identical(
        b2_canon(get_turns_recorded(fresh)),
        b2_canon(expected_turns)
      )
      chat$history$on_restore(function(values) restored_values <<- values)
      owner$restore(fx$id)
      session$flushReact()
      expect_identical(restored_values, list(theme = "dark"))
    })
  })
})

# --- B2-2 ----------------------------------------------------------------

test_that("B2-2 reads never rewrite the v1 directory", {
  skip_if_not_installed("ellmer")
  case <- b2_case("r_0_5_0")
  dir <- withr::local_tempdir()
  fx <- b2_v1_fixture(case, dir)
  partition <- conversation_partition("chat", "u1")
  live <- v2_detach_record(new_v2_record("Live"))
  fx$store$put(partition, live)
  live_dir <- file.path(
    dir,
    sanitize_scope("chat"),
    sanitize_scope("u1"),
    live$id
  )

  before <- b2_bytes(fx$cdir)
  live_before <- b2_bytes(live_dir, "record.json")
  client <- deterministic_chat()

  with_v2_chat(
    client,
    fx$store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")

      # Restore through the browser's restore effect reads the v1 record.
      session$setInputs(chat_history_current_id = fx$id)
      expect_identical(b2_display(spy), b2_expected_display(case))
      expect_identical(
        b2_canon(get_turns_recorded(client)),
        b2_canon(b2_recorded(case))
      )
      expect_identical(b2_bytes(fx$cdir), before)
      expect_identical(b2_bytes(live_dir, "record.json"), live_before)

      # switch_to between the v1 and the v2 conversation, both
      # directions: the outgoing capture finds the live model unchanged,
      # so neither conversation is written. A switch installs a queued
      # restore dispatch, so flush between transitions (the harness
      # pattern from B2-1) or check_lifecycle rejects the next one as
      # unavailable while the previous dispatch is still queued.
      owner$switch_to(live$id)
      session$flushReact()
      expect_identical(owner$record@id, live$id)
      expect_identical(b2_bytes(fx$cdir), before)
      expect_identical(b2_bytes(live_dir, "record.json"), live_before)

      spy$messages <- list()
      owner$switch_to(fx$id)
      session$flushReact()
      expect_identical(owner$record@id, fx$id)
      expect_identical(b2_display(spy), b2_expected_display(case))
      expect_identical(b2_bytes(fx$cdir), before)
      expect_identical(b2_bytes(live_dir, "record.json"), live_before)

      # Browse: the imported tree is a single path with no regenerate
      # siblings, so browsing finds no destination and writes nothing.
      expect_error(
        owner$navigate(0L, "prev", "browse"),
        "target",
        class = "shinychat_history_rejected"
      )
      expect_error(
        owner$navigate(1L, "next", "browse"),
        "target",
        class = "shinychat_history_rejected"
      )
      expect_identical(b2_bytes(fx$cdir), before)

      # A failed restore: a record from a future schema version fails in
      # the read, before anything is mutated or written -- through
      # restore, switch_to, and rename alike.
      bad_dir <- file.path(
        dir,
        sanitize_scope("chat"),
        sanitize_scope("u1"),
        "c_future"
      )
      dir.create(bad_dir, recursive = TRUE, showWarnings = FALSE)
      writeLines(b2_future_json, file.path(bad_dir, "record.json"))
      bad_before <- b2_bytes(bad_dir, "record.json")

      expect_error(
        owner$restore("c_future"),
        class = "shinychat_error_unsupported_schema_version"
      )
      expect_error(
        owner$switch_to("c_future"),
        class = "shinychat_error_unsupported_schema_version"
      )
      expect_error(
        owner$rename("c_future", "never"),
        class = "shinychat_error_unsupported_schema_version"
      )
      expect_error(owner$restore("missing"), "not found")

      expect_identical(b2_bytes(fx$cdir), before)
      expect_identical(b2_bytes(bad_dir, "record.json"), bad_before)
      expect_identical(b2_bytes(live_dir, "record.json"), live_before)
      expect_identical(fx$store$get(partition, fx$id)$schema_version, 1L)
    }
  )
})

# --- B2-3 ----------------------------------------------------------------

test_that("B2-3 lossy imports warn once per conversation per owner", {
  skip_if_not_installed("ellmer")
  store <- InMemoryConversationStore$new()
  partition <- conversation_partition("chat", "u1")
  store$put(partition, b2_lossy_v1_record("c_lossy"))
  store$put(partition, b2_lossy_v1_record("c_lossy_2"))

  caught <- b2_collect_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_lossy", {
      owner <- resolve_history_owner(session, "chat")
      # The lossy display still restores: one re-derived message per node.
      expect_identical(
        b2_display(spy),
        list(
          list(role = "user", content = "Hello"),
          list(role = "assistant", content = "Hi there")
        )
      )
      # A second restore of the same conversation is quiet.
      owner$restore("c_lossy")
      session$flushReact()
      # Per conversation, not per owner: a second lossy conversation
      # still warns.
      owner$restore("c_lossy_2")
      session$flushReact()
    })
  })
  expect_length(caught, 2L)
  expect_true(all(vapply(
    caught,
    function(w) inherits(w, "shinychat_lossy_import"),
    logical(1)
  )))
  expect_match(conditionMessage(caught[[1]]), "node 'n_0001'", fixed = TRUE)
  expect_match(conditionMessage(caught[[1]]), "node 'n_0002'", fixed = TRUE)
  expect_match(
    conditionMessage(caught[[2]]),
    "conversation c_lossy_2",
    fixed = TRUE
  )
  expect_match(conditionMessage(caught[[2]]), "node 'n_0002'", fixed = TRUE)

  # Per owner, not once ever: a fresh owner over the same store warns
  # again for the same conversation.
  fresh <- b2_collect_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_lossy", {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@id, "c_lossy")
    })
  })
  expect_length(fresh, 1L)
  expect_true(inherits(fresh[[1]], "shinychat_lossy_import"))
  expect_match(
    conditionMessage(fresh[[1]]),
    "conversation c_lossy:",
    fixed = TRUE
  )
})

# --- B2-4 ----------------------------------------------------------------

test_that("B2-4 rename, delete, and list treat v1 conversations like v2", {
  skip_if_not_installed("ellmer")
  case <- b2_case("r_0_5_0")
  dir <- withr::local_tempdir()
  primary <- b2_v1_fixture(case, dir)
  second <- b2_v1_fixture(case, dir, id = "c_second")
  store <- FileConversationStore$new(dir)

  with_v2_chat(deterministic_chat(), store, {
    ids <- sort(vapply(
      store$list(partition),
      function(meta) meta$id,
      character(1)
    ))
    expect_identical(ids, sort(c(primary$id, second$id)))

    owner <- resolve_history_owner(session, "chat")

    # Inactive rename: the gate reads the v1 record in memory, and the
    # store$put inside write_title is the upgrade write.
    owner$rename(primary$id, "Renamed")
    ids <- sort(vapply(
      store$list(partition),
      function(meta) meta$id,
      character(1)
    ))
    expect_identical(ids, sort(c(primary$id, second$id)))
    raw <- store$get(partition, primary$id)
    expect_identical(raw$schema_version, 2L)
    expect_identical(raw$title, "Renamed")
    expect_identical(raw$title_source, "user")
    expect_setequal(list.files(primary$cdir), "record.json")

    # The upgraded record kept the recorded display and turns.
    record <- v2_record_from_list(raw)
    expect_identical(b2_projection(record), case$expect$display)
    expect_identical(
      b2_canon(v2_resolve_turns(record, record@active_leaf)),
      b2_canon(b2_recorded(case))
    )

    # delete() of a still-v1 conversation removes its directory.
    owner$delete(second$id)
    expect_false(dir.exists(second$cdir))
    expect_null(store$get(partition, second$id))
    ids <- sort(vapply(
      store$list(partition),
      function(meta) meta$id,
      character(1)
    ))
    expect_identical(ids, primary$id)
  })
})

# --- B2-5 ----------------------------------------------------------------

test_that("B2-5 a custom plain-list store upgrades on read and receives only v2", {
  skip_if_not_installed("ellmer")
  partition <- conversation_partition("chat", "u1")
  v1 <- b2_v1_text_record("c_custom", "Custom", values = list(setting = "kept"))
  store <- B2PlainListStore$new(v1)
  expect_identical(store$get(partition, "c_custom")$schema_version, 1L)

  seen <- NULL
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    seen <<- b2_canon(get_turns_recorded(client))
    paste0("echo: ", prompt[[1]])
  })
  restored_values <- NULL

  with_v2_chat(client, store, restore_id = "c_custom", {
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@id, "c_custom")
    expected_display <- list(
      list(role = "user", content = "Hello"),
      list(role = "assistant", content = "Hi there")
    )
    expect_identical(b2_display(spy), expected_display)

    raw <- store$get(partition, "c_custom")
    # The synthetic record's serialized turn lists are not a released
    # writer's bytes (missing ellmer props, different key order), so build
    # the expected turns through the same decode-replay-record round trip
    # the owner's model_turns + get_turns_recorded use, and compare
    # canonical forms of the real turns on both sides.
    stored_turns <- c(raw$nodes$n_0001$turns, raw$nodes$n_0002$turns)
    expected_turns <- b2_canon(lapply(
      lapply(
        lapply(stored_turns, ellmer_record_from_json),
        ellmer::contents_replay,
        tools = list()
      ),
      ellmer::contents_record
    ))
    expect_identical(b2_canon(get_turns_recorded(client)), expected_turns)

    chat$history$on_restore(function(values) restored_values <<- values)
    owner$restore("c_custom")
    session$flushReact()
    expect_identical(restored_values, list(setting = "kept"))

    # Continue: the provider call receives the full prior context, and
    # the continuation publishes schema 2 back into the custom store.
    submit_chat_input(session, "follow-up")
    wait_for(session, function() {
      identical(owner$record@response_count, 2L)
    })
    expect_identical(seen, expected_turns)
    expect_identical(
      store$get(partition, "c_custom")$schema_version,
      2L
    )
  })

  # put() only ever received detached schema-2 plain lists.
  expect_true(all(vapply(store$puts, is.list, logical(1))))
  expect_true(all(vapply(
    store$puts,
    function(record) identical(record$schema_version, 2L),
    logical(1)
  )))
  expect_gte(length(store$puts), 2L)

  # A fresh owner over the same store restores the continuation (B2-1's
  # chain against a custom backend).
  expected_turns <- get_turns_recorded(client)
  restored_values <- NULL
  fresh <- deterministic_chat()
  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(fresh, store, restore_id = "c_custom", {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(
        b2_display(spy),
        list(
          list(role = "user", content = "Hello"),
          list(role = "assistant", content = "Hi there"),
          list(role = "user", content = "follow-up"),
          list(role = "assistant", content = "echo: follow-up")
        )
      )
      expect_identical(
        b2_canon(get_turns_recorded(fresh)),
        b2_canon(expected_turns)
      )
      chat$history$on_restore(function(values) restored_values <<- values)
      owner$restore("c_custom")
      session$flushReact()
      expect_identical(restored_values, list(setting = "kept"))
    })
  })
})

# --- B2-6 ----------------------------------------------------------------

test_that("B2-6 an imported v1 record is an ordinary resolved record", {
  skip_if_not_installed("ellmer")
  case <- b2_case("r_0_5_0")
  dir <- withr::local_tempdir()
  fx <- b2_v1_fixture(case, dir)
  bad_dir <- file.path(
    dir,
    sanitize_scope("chat"),
    sanitize_scope("u1"),
    "c_future"
  )
  dir.create(bad_dir, recursive = TRUE, showWarnings = FALSE)
  writeLines(b2_future_json, file.path(bad_dir, "record.json"))
  before <- b2_bytes(fx$cdir)

  # C: through public registration the owner is correlated, so the boot
  # restore and the delete each send a navigation update that lists the
  # partition, and the schema-3 fixture is skipped with the designed
  # warning each time (an incompatible conversation never hides the
  # others). The read gate still reports it as NULL, never unresolved.
  expect_warning(
    with_v2_chat(deterministic_chat(), fx$store, restore_id = fx$id, {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@id, fx$id)

      # stored_unresolved reads through the gate: an imported record is
      # never unresolved, and a record whose read errors is not unresolved
      # either (the existing rule -- the error surfaces as NULL).
      expect_false(b2_private(owner)$stored_unresolved(fx$id))
      expect_false(b2_private(owner)$stored_unresolved("c_future"))
      expect_identical(b2_bytes(fx$cdir), before)

      # Writable like any resolved record: the first write is the upgrade.
      expect_true(owner$save())
      expect_identical(fx$store$get(partition, fx$id)$schema_version, 2L)
      expect_setequal(list.files(fx$cdir), "record.json")

      # Deletable like any resolved record: its directory is removed. The
      # reset's navigation update lists the partition again, so the
      # schema-3 fixture warns once more (muffled by its own expectation;
      # the outer one covers the boot restore's list).
      expect_warning(
        owner$delete(fx$id),
        "Skipping unreadable conversation c_future"
      )
      expect_false(dir.exists(fx$cdir))
      expect_null(owner$record)
      expect_null(fx$store$get(partition, fx$id))
    }),
    "Skipping unreadable conversation c_future"
  )
})

# --- 7npj ports: replay fidelity of imported records ----------------------
#
# Ports of the retired test-chat_history.R replay_ui() fidelity tests,
# against the v2 read gate's import (the public restore path) instead of
# the v1 controller's replay_ui(). The v1 records are built with this
# file's plain-list builders (the b2_v1_record family) and stored through
# the real InMemoryConversationStore, so the read gate upgrades on read.

# Recorded tool contents, in the exact shape a released R writer
# serialized (b2_recorded_text_turn's sibling for tool calls).
b2_recorded_text_content <- function(text) {
  list(
    class = "ellmer::ContentText",
    version = 1,
    props = list(text = text)
  )
}

b2_recorded_tool_request <- function(id = "t1", name = "get_weather") {
  list(
    class = "ellmer::ContentToolRequest",
    version = 1,
    props = list(id = id, name = name, arguments = list(), extra = list())
  )
}

b2_recorded_tool_result <- function(
  id = "t1",
  name = "get_weather",
  value = "Sunny, 75F"
) {
  list(
    class = "ellmer::ContentToolResult",
    version = 1,
    props = list(
      value = value,
      extra = list(),
      request = b2_recorded_tool_request(id, name)
    )
  )
}

b2_recorded_turn <- function(class, contents) {
  list(class = class, version = 1, props = list(contents = contents))
}

# One user turn plus a tool request, its result, and the final answer --
# the recorded turns whose re-derived display interleaves structured
# blocks with text segments.
b2_tool_recorded_turns <- function() {
  list(
    b2_recorded_turn(
      "ellmer::UserTurn",
      list(
        b2_recorded_text_content("what's the weather?")
      )
    ),
    b2_recorded_turn(
      "ellmer::AssistantTurn",
      list(
        b2_recorded_text_content("Let me check."),
        b2_recorded_tool_request()
      )
    ),
    b2_recorded_turn(
      "ellmer::UserTurn",
      list(
        b2_recorded_tool_result()
      )
    ),
    b2_recorded_turn(
      "ellmer::AssistantTurn",
      list(
        b2_recorded_text_content("It's sunny and 75F!")
      )
    )
  )
}

test_that("an imported record keeps cleaned user text matching a PDF filename", {
  skip_if_not_installed("ellmer")
  pdf_attachment <- list(
    mime = "application/pdf",
    name = "report.pdf",
    size = 4L,
    data_url = "data:application/pdf;base64,JVBERg=="
  )
  # The user typed exactly the attachment's filename; the recorded turn
  # also carries the PDF content the model saw. A released writer's stored
  # UI carries the stripped text (attachment_content_stripped) with the
  # attachment riding along.
  pdf_user_turn <- b2_recorded_turn(
    "ellmer::UserTurn",
    list(
      b2_recorded_text_content("report.pdf"),
      list(
        class = "ellmer::ContentPDF",
        version = 1,
        props = list(
          type = "application/pdf",
          data = "JVBERg==",
          filename = "report.pdf"
        )
      )
    )
  )
  record <- b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = "n_0002",
        turns = list(pdf_user_turn),
        ui = list(list(
          version = 1L,
          role = "user",
          segments = list(list(
            content = "report.pdf",
            content_type = "markdown"
          )),
          attachments = list(pdf_attachment),
          attachment_content_stripped = TRUE
        )),
        selected_child = "n_0002"
      ),
      n_0002 = b2_v1_node(
        parent = "n_0001",
        children = character(0),
        turns = list(b2_recorded_text_turn("assistant", "Here is my report.")),
        ui = list(b2_versioned_ui("assistant", "Here is my report.")),
        selected_child = NULL
      )
    ),
    id = "c_pdf",
    title = "report.pdf"
  )
  partition <- conversation_partition("chat", "u1")
  store <- InMemoryConversationStore$new()
  store$put(partition, record)

  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_pdf", {
      expect_identical(
        resolve_history_owner(session, "chat")$record@id,
        "c_pdf"
      )
      message_actions <- Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      )
      expect_length(message_actions, 2L)
      # The displayed user text is still the cleaned filename: the strip
      # that guards stored attachment content kept it.
      expect_identical(
        message_actions[[1]]$message$segments,
        list(list(content = "report.pdf", content_type = "markdown"))
      )
      # The attachment rides along as a chip, never as body text.
      expect_equal(
        message_actions[[1]]$message$attachments,
        list(pdf_attachment)
      )
      expect_identical(
        message_actions[[2]]$message$segments,
        list(list(content = "Here is my report.", content_type = "markdown"))
      )
    })
  })
})

test_that("an imported record discards old-format stored UI and re-derives from turns", {
  skip_if_not_installed("ellmer")
  turns <- b2_tool_recorded_turns()
  record <- b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = "n_0002",
        turns = list(turns[[1]]),
        ui = list(b2_unversioned_ui("user", "stale user UI")),
        selected_child = "n_0002"
      ),
      n_0002 = b2_v1_node(
        parent = "n_0001",
        children = character(0),
        turns = turns[2:4],
        ui = list(b2_unversioned_ui(
          "assistant",
          "Let me check. [tool card] It's sunny!"
        )),
        selected_child = NULL
      )
    ),
    id = "c_old_ui",
    title = "Old UI"
  )
  partition <- conversation_partition("chat", "u1")
  store <- InMemoryConversationStore$new()
  store$put(partition, record)

  # Unversioned UI is discarded silently when the turns can re-derive it:
  # the import is not lossy.
  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_old_ui", {
      expect_identical(
        resolve_history_owner(session, "chat")$record@id,
        "c_old_ui"
      )
      message_actions <- Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      )
      expect_length(message_actions, 2L)
      # The stale UI never shows; the display is re-derived from the
      # recorded turns, with the tool blocks inline in order.
      expect_identical(
        message_actions[[1]]$message$segments,
        list(list(content = "what's the weather?", content_type = "markdown"))
      )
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
      expect_identical(segments[[4]]$content, "It's sunny and 75F!")
    })
  })
})

test_that("an imported record replays current-version stored UI verbatim", {
  skip_if_not_installed("ellmer")
  record <- b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = character(0),
        turns = list(b2_recorded_text_turn(
          "assistant",
          "turn text that should NOT be replayed"
        )),
        ui = list(b2_versioned_ui("assistant", "stored UI replayed verbatim")),
        selected_child = NULL
      )
    ),
    id = "c_verbatim",
    title = "Verbatim",
    current_leaf = "n_0001",
    response_count = 0L
  )
  partition <- conversation_partition("chat", "u1")
  store <- InMemoryConversationStore$new()
  store$put(partition, record)

  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_verbatim", {
      expect_identical(
        resolve_history_owner(session, "chat")$record@id,
        "c_verbatim"
      )
      message_actions <- Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      )
      expect_length(message_actions, 1L)
      # Versioned UI replays verbatim; the node's turns are never
      # re-derived for display.
      expect_identical(
        message_actions[[1]]$message$segments,
        list(list(
          content = "stored UI replayed verbatim",
          content_type = "markdown"
        ))
      )
    })
  })
})

test_that("an imported record displays a node with neither UI nor turns as text-only", {
  skip_if_not_installed("ellmer")
  record <- b2_v1_record(
    nodes = list(
      n_0001 = b2_v1_node(
        parent = NULL,
        children = character(0),
        turns = list(),
        ui = NULL,
        selected_child = NULL
      )
    ),
    id = "c_bare",
    title = "Bare",
    current_leaf = "n_0001",
    response_count = 0L
  )
  partition <- conversation_partition("chat", "u1")
  store <- InMemoryConversationStore$new()
  store$put(partition, record)

  # No stored UI to lose and no turns to re-derive: the fallback is a
  # text-only message, not a lossy import.
  b2_expect_no_lossy_warnings(function() {
    with_v2_chat(deterministic_chat(), store, restore_id = "c_bare", {
      expect_identical(
        resolve_history_owner(session, "chat")$record@id,
        "c_bare"
      )
      message_actions <- Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      )
      expect_length(message_actions, 1L)
      expect_identical(
        message_actions[[1]]$message$segments,
        list(list(content = "", content_type = "markdown"))
      )
    })
  })
})
