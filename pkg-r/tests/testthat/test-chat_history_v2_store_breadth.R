# Edge cases and breadth for the owner's read gate and the store
# seam. Every case feeds the
# owner something awkward a released v1 history, a custom store, a future
# writer or a failing disk can produce, and pins what the owner does with it:
# lost model context degrades to `model_unavailable`, reads never write,
# nothing aborts a boot except an explicit `restore_id`, and a failed
# publish leaves both the stored record and the in-memory view alone.

sb_matrix <- jsonlite::fromJSON(
  test_path("fixtures", "history-v1-import-matrix.json"),
  simplifyVector = FALSE
)

sb_case <- function(name) {
  Filter(function(case) identical(case$name, name), sb_matrix)[[1]]
}

sb_private <- function(owner) owner$.__enclos_env__$private

# The fixture's three files written into `dir` in FileConversationStore's own
# on-disk layout, pinned to the u1 scope with_hist_v2_chat() boots its
# owner with.
sb_v1_fixture <- function(case, dir, store_class = FileConversationStore) {
  id <- jsonlite::fromJSON(case$files[["record.json"]])$id
  cdir <- file.path(
    dir,
    sanitize_scope("chat"),
    sanitize_scope("u1"),
    id
  )
  dir.create(cdir, recursive = TRUE, showWarnings = FALSE)
  writeLines(case$files[["record.json"]], file.path(cdir, "record.json"))
  for (name in c("turns.jsonl", "ui.jsonl")) {
    writeLines(case$files[[name]], file.path(cdir, name))
  }
  list(
    store = store_class$new(dir = dir),
    partition = conversation_partition("chat", "u1"),
    id = id,
    cdir = cdir
  )
}

# Byte-level snapshot of every file under `dir`, so a test can prove a path
# left the store untouched.
sb_snapshot <- function(dir) {
  files <- sort(list.files(dir, recursive = TRUE, full.names = TRUE))
  setNames(
    lapply(files, function(f) readBin(f, "raw", n = file.size(f))),
    sub(paste0(dir, "/"), "", files, fixed = TRUE)
  )
}

# Run `code`, muffling and returning every warning's message alongside its
# value. Calling handlers see all of them (testthat's expect_warning only
# muffles the first match).
sb_warnings <- function(code) {
  messages <- character(0)
  value <- withCallingHandlers(
    code,
    warning = function(w) {
      messages <<- c(messages, conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )
  list(value = value, warnings = messages)
}

# Capture notify_error() calls (the user-facing failure notification every
# restore/switch/rename failure path ends in) instead of raising a toast.
sb_mock_notify <- function(env = parent.frame()) {
  seen <- new.env(parent = emptyenv())
  seen$calls <- list()
  testthat::local_mocked_bindings(
    notify_error = function(prefix, err) {
      seen$calls[[length(seen$calls) + 1L]] <- list(
        prefix = prefix,
        message = conditionMessage(err)
      )
    },
    .env = env
  )
  seen
}

sb_prefixes <- function(seen) {
  vapply(seen$calls, function(call) call$prefix, character(1))
}

# A custom ConversationStore holding JSON round-tripped plain lists (the
# bytes a JSON-backed custom store would persist), with put/delete failure
# toggles and a log of every list handed to put(). get() returns whatever
# plain list the test seeded -- a v1 shape, a malformed shape, a future
# schema -- and the framework alone decides what to do with it.
SbJsonStore <- R6::R6Class(
  "SbJsonStore",
  inherit = ConversationStore,
  public = list(
    records = NULL,
    puts = NULL,
    fail_put = FALSE,
    fail_delete = FALSE,
    initialize = function() {
      self$records <- new.env(parent = emptyenv())
      self$puts <- list()
      invisible(self)
    },
    seed = function(record) {
      self$records[[record$id]] <- jsonlite::fromJSON(
        jsonlite::toJSON(
          record,
          auto_unbox = TRUE,
          null = "null",
          digits = NA
        ),
        simplifyVector = FALSE
      )
      invisible(self)
    },
    list = function(partition) {
      lapply(sort(ls(self$records)), function(id) {
        raw <- self$records[[id]]
        list(
          id = id,
          title = as.character(raw$title %||% id),
          created_at = as.character(raw$created_at %||% ""),
          updated_at = as.character(raw$updated_at %||% ""),
          size_bytes = 0
        )
      })
    },
    get = function(partition, id) self$records[[id]],
    put = function(partition, record) {
      if (isTRUE(self$fail_put)) {
        rlang::abort("injected put failure")
      }
      self$puts[[length(self$puts) + 1L]] <- record
      self$seed(record)
    },
    delete = function(partition, id) {
      if (isTRUE(self$fail_delete)) {
        rlang::abort("injected delete failure")
      }
      if (!is.null(self$records[[id]])) {
        rm(list = id, envir = self$records)
      }
      invisible(NULL)
    }
  )
)

# A FileConversationStore whose put() can be made to fail, to prove a failed
# publish leaves the v1 directory byte-identical.
SbFailingFileStore <- R6::R6Class(
  "SbFailingFileStore",
  inherit = FileConversationStore,
  public = list(
    fail_put = FALSE,
    put = function(partition, record) {
      if (isTRUE(self$fail_put)) {
        rlang::abort("injected put failure")
      }
      super$put(partition, record)
    }
  )
)

sb_provider_counter <- function() {
  counter <- new.env(parent = emptyenv())
  counter$calls <- 0L
  counter$client <- deterministic_chat(reply_for = function(prompt, seq) {
    counter$calls <- counter$calls + 1L
    paste0("echo: ", prompt[[1]])
  })
  counter
}

sb_displayed <- function(spy) {
  unlist(lapply(
    Filter(
      function(action) identical(action$type, "message"),
      wire_actions(spy)
    ),
    function(action) {
      paste(
        vapply(
          action$message$segments,
          function(segment) segment$content %||% "",
          character(1)
        ),
        collapse = ""
      )
    }
  ))
}

sb_last_update <- function(spy) {
  updates <- Filter(
    function(action) identical(action$type, "history_update"),
    wire_actions(spy)
  )
  updates[[length(updates)]]
}

# The browser's remembered-conversation boot path: a correlated owner that
# restores the ID the client reports. A restore failure surfaces as
# notify_error() plus a New chat, never an abort.
sb_browser_boot <- function(client, store, code) {
  code <- rlang::enquo(code)
  with_hist_v2_chat(
    client,
    store,
    restore_mode = "browser",
    !!code
  )
}

# --- Lost turns -----------------------------------------------------------

# Assert the full lost-turns contract for a conversation `id` whose model
# context cannot be rebuilt: the display is shown, the model is
# unavailable, input is refused without a provider call, nothing is
# written while browsing, and New chat starts normally.
sb_expect_lost_turns <- function(fx, id, expected_display, files = NULL) {
  counter <- sb_provider_counter()
  before <- sb_snapshot(fx$dir)
  warned <- sb_warnings(
    sb_browser_boot(counter$client, fx$store, {
      owner <- resolve_history_owner(session, "chat")
      spy$messages <- list()
      session$setInputs(chat_history_current_id = id)
      expect_identical(owner$record@id, id)
      expect_identical(sb_displayed(spy), expected_display)
      expect_identical(sb_private(owner)$restriction, "model_unavailable")
      update <- sb_last_update(spy)
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "model_unavailable")
      # Never a silent empty context: the live client holds nothing.
      expect_length(counter$client$get_turns(), 0L)

      # input goes through the wire admission handler, which refuses it
      # (input_rejected) with no provider call.
      spy$messages <- list()
      expect_warning(
        expect_null(user_input_contents(
          list(text = "nope", client_message_id = "m1"),
          session,
          "chat_user_input"
        )),
        "Could not send message"
      )
      session$flushReact()
      expect_identical(
        wire_actions(spy),
        list(list(type = "input_rejected", id = "m1"))
      )
      expect_identical(counter$calls, 0L)
      expect_error(owner$on_user_input("blocked"), "Cannot continue")

      # No write path moves the store while browsing.
      expect_false(owner$save())
      expect_false(owner$save_on_disconnect())
      expect_identical(sb_snapshot(fx$dir), before)

      # New chat starts normally, and still leaves the old conversation
      # alone.
      owner$new_chat()
      expect_null(sb_private(owner)$restriction)
      owner$on_user_input("fresh")
      session$setInputs(chat_user_input = "fresh")
      wait_for(session, function() identical(counter$calls, 1L))
      expect_identical(counter$calls, 1L)
      expect_identical(
        sb_snapshot(fx$dir)[names(before)],
        before
      )
    })
  )
  warned$warnings
}

sb_python_fixture_dir <- function(env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  fx <- sb_v1_fixture(sb_case("py_0_7_0_versioned_ui"), dir)
  fx$dir <- dir
  fx
}

test_that("A Python-written v1 record restores display-only as model_unavailable", {
  skip_if_not_installed("ellmer")
  case <- sb_case("py_0_7_0_versioned_ui")
  fx <- sb_python_fixture_dir()
  expected <- vapply(
    case$expect$display,
    function(message) message$content,
    character(1)
  )

  warnings <- sb_expect_lost_turns(fx, fx$id, expected)

  # Developer-facing: the restore says why the conversation is read-only.
  expect_true(any(grepl("model context is unavailable", warnings)))
})

test_that("A R-written v1 record with a malformed turns.jsonl line degrades the same way", {
  skip_if_not_installed("ellmer")
  case <- sb_case("r_0_5_0")
  dir <- withr::local_tempdir()
  fx <- sb_v1_fixture(case, dir)
  fx$dir <- dir
  turns_file <- file.path(fx$cdir, "turns.jsonl")
  lines <- readLines(turns_file)
  lines[[2]] <- "{this line is not json"
  writeLines(lines, turns_file)
  expected <- vapply(
    case$expect$display,
    function(message) message$content,
    character(1)
  )

  warnings <- sb_expect_lost_turns(fx, fx$id, expected)

  expect_true(any(grepl("turns.jsonl:2", warnings, fixed = TRUE)))
  expect_true(any(grepl("model context is unavailable", warnings)))
})

# --- synthetic v1 plain lists --------------------------------------------
#
# The released shape a custom store may hand back: a node
# per turn, recorded turns in the jsonlite shape, versioned UI messages.

sb_recorded_turn <- function(role, text) {
  list(
    class = switch(
      role,
      user = "ellmer::UserTurn",
      assistant = "ellmer::AssistantTurn"
    ),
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

sb_v1_node <- function(parent, children, role, text, selected_child = NULL) {
  list(
    parent = parent,
    children = as.list(children),
    turns = list(sb_recorded_turn(role, text)),
    ui = list(list(
      version = 1L,
      role = role,
      segments = list(list(content = text, content_type = "markdown"))
    )),
    selected_child = selected_child
  )
}

sb_v1_record <- function(id, nodes, current_leaf, title = "Plain v1") {
  list(
    schema_version = 1L,
    id = id,
    title = title,
    title_source = NULL,
    response_count = 1L,
    created_at = "2026-10-15T12:00:00Z",
    updated_at = "2026-10-15T12:01:00Z",
    client_info = list(),
    current_leaf = current_leaf,
    nodes = nodes,
    values = list(),
    bookmark_state_id = NULL
  )
}

# Hello -> Hi there -> an unanswered "Second" (the v1 shape a stopped or
# crashed stream leaves behind): the leaf is a bare input node whose model
# context ends in a user turn.
sb_cancelled_leaf_record <- function(id = "c_cancelled") {
  sb_v1_record(
    id,
    list(
      n_0001 = sb_v1_node(NULL, "n_0002", "user", "Hello", "n_0002"),
      n_0002 = sb_v1_node(
        "n_0001",
        "n_0003",
        "assistant",
        "Hi there",
        "n_0003"
      ),
      n_0003 = sb_v1_node("n_0002", character(0), "user", "Second")
    ),
    current_leaf = "n_0003"
  )
}

# ellmer's set_turns() and contents_replay() accept a context that ends in
# an unanswered user turn (normalize_turns() checks only the turn class), so
# the cancelled leaf is a normal, continuable conversation rather than a
# model_unavailable one: the provider sees the unanswered turn followed by
# the new input. Python's test for the same shape
# (test_history_import_matrix.py: test_input_node_leaf_ends_path_at_its_
# bare_exchange) pins only the import structure -- the bare exchange is
# `cancelled`, the path stops there, turns fold up to that input -- and
# asserts no restore behavior, so this pins the R restore it implies.
test_that("A cancelled bare-exchange leaf restores and continues with the unanswered turn", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()$seed(sb_cancelled_leaf_record())
  seen <- NULL
  client <- NULL
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    seen <<- client$get_turns()
    paste0("echo: ", prompt[[1]])
  })
  turn_texts <- function(turns) {
    vapply(
      turns,
      function(turn) turn@contents[[1]]@text,
      character(1)
    )
  }
  with_hist_v2_chat(client, store, restore_id = "c_cancelled", {
    owner <- resolve_history_owner(session, "chat")
    expect_null(sb_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(owner$record@nodes$n_0003@status, "cancelled")
    expect_identical(sb_displayed(spy), c("Hello", "Hi there", "Second"))
    expect_length(store$puts, 0L)
    expect_identical(
      turn_texts(client$get_turns()),
      c("Hello", "Hi there", "Second")
    )

    submit_chat_input(session, "Third")
    wait_for(session, function() length(store$puts) >= 2L)
    # The provider saw the whole unanswered context before the new input.
    expect_identical(turn_texts(seen), c("Hello", "Hi there", "Second"))
    # The continuation hangs under the cancelled leaf.
    saved <- hist_v2_record_from_list(store$get(NULL, "c_cancelled"))
    expect_identical(saved@nodes[[saved@active_leaf]]@parent_id, "n_0003")
    expect_identical(saved@nodes$n_0003@status, "cancelled")
  })

  # Re-opens from the written v2 record through the ordinary path.
  fresh <- deterministic_chat()
  with_hist_v2_chat(fresh, store, restore_id = "c_cancelled", {
    expect_identical(
      sb_displayed(spy),
      c("Hello", "Hi there", "Second", "Third", "echo: Third")
    )
    expect_length(fresh$get_turns(), 5L)
  })
})

# --- Custom plain-list store, malformed v1 shapes -------------------------

sb_good_v1_record <- function(id = "c_good", title = "Good v1") {
  sb_v1_record(
    id,
    list(
      n_0001 = sb_v1_node(NULL, "n_0002", "user", "Hello", "n_0002"),
      n_0002 = sb_v1_node("n_0001", character(0), "assistant", "Hi there")
    ),
    current_leaf = "n_0002",
    title = title
  )
}

# Each malformed v1 shape a custom store could hand back, keyed by the id the
# test restores.
sb_malformed_v1_records <- function() {
  future <- sb_good_v1_record("c_v3")
  future$schema_version <- 3L

  bad_nodes <- sb_good_v1_record("c_bad_nodes")
  bad_nodes$nodes <- "not an object"

  unnamed_nodes <- sb_good_v1_record("c_unnamed_nodes")
  names(unnamed_nodes$nodes) <- NULL

  cycle <- sb_good_v1_record("c_cycle")
  cycle$nodes$n_0001$parent <- "n_0002"
  cycle$nodes$n_0001$children <- list("n_0002")
  cycle$nodes$n_0002$children <- list("n_0001")

  bad_turns <- sb_good_v1_record("c_bad_turns")
  bad_turns$nodes$n_0002$turns <- "not a list of turns"

  list(
    c_v3 = future,
    c_bad_nodes = bad_nodes,
    c_unnamed_nodes = unnamed_nodes,
    c_cycle = cycle,
    c_bad_turns = bad_turns
  )
}

sb_seed_malformed <- function(store) {
  store$seed(sb_good_v1_record())
  for (record in sb_malformed_v1_records()) {
    store$seed(record)
  }
  store
}

sb_store_state <- function(store) {
  mget(sort(ls(store$records)), envir = store$records)
}

# The two restore-failure paths every malformed record must take: the
# browser's remembered-conversation boot (notification + New chat) and an
# in-session switch (notification, the open conversation stays open). Both
# leave the store untouched and every other conversation listed.
sb_expect_boot_failure <- function(store, bad_id, good_id = "c_good") {
  before <- sb_store_state(store)
  seen <- sb_mock_notify(parent.frame())
  client <- deterministic_chat()
  sb_warnings(
    sb_browser_boot(client, store, {
      owner <- resolve_history_owner(session, "chat")
      session$setInputs(chat_history_current_id = bad_id)
      # The failure is a notification and a New chat, not an abort.
      expect_identical(sb_prefixes(seen), "Could not restore conversation")
      expect_null(owner$record)
      expect_null(sb_private(owner)$restriction)
      expect_length(client$get_turns(), 0L)
      expect_length(store$puts, 0L)
      expect_identical(sb_store_state(store), before)
      listed <- vapply(store$list(NULL), function(m) m$id, character(1))
      expect_true(good_id %in% listed)
      expect_true(bad_id %in% listed)
    })
  )
  seen
}

sb_expect_switch_failure <- function(store, bad_id, good_id = "c_good") {
  before <- sb_store_state(store)
  seen <- sb_mock_notify(parent.frame())
  client <- deterministic_chat()
  sb_warnings(
    sb_browser_boot(client, store, {
      owner <- resolve_history_owner(session, "chat")
      session$setInputs(chat_history_current_id = good_id)
      expect_identical(owner$record@id, good_id)
      session$setInputs(chat_history_select = list(id = bad_id))
      expect_identical(sb_prefixes(seen), "Could not open conversation")
      # The conversation being left stays open and healthy.
      expect_identical(owner$record@id, good_id)
      expect_null(sb_private(owner)$restriction)
      expect_length(store$puts, 0L)
      expect_identical(sb_store_state(store), before)
    })
  )
  seen
}

for (bad_id in names(sb_malformed_v1_records())) {
  test_that(
    paste0(
      "A malformed v1 record (",
      bad_id,
      ") fails restore through the boot path"
    ),
    {
      skip_if_not_installed("ellmer")
      store <- sb_seed_malformed(SbJsonStore$new())
      seen <- sb_expect_boot_failure(store, bad_id)
      if (identical(bad_id, "c_v3")) {
        expect_match(seen$calls[[1]]$message, "Unsupported conversation record")
      }
    }
  )

  test_that(
    paste0(
      "A malformed v1 record (",
      bad_id,
      ") fails a switch without leaving the active conversation"
    ),
    {
      skip_if_not_installed("ellmer")
      store <- sb_seed_malformed(SbJsonStore$new())
      sb_expect_switch_failure(store, bad_id)
    }
  )
}

# Python parity (ConversationRecordV1.nodes defaults to an empty dict): a v1
# record with no `nodes` is a valid, empty conversation, not a failure. It
# restores empty with one lossy-import warning and is never written by the
# read.
test_that("A v1 record without nodes imports as an empty conversation, unwritten", {
  skip_if_not_installed("ellmer")
  record <- sb_good_v1_record("c_empty")
  record$nodes <- NULL
  store <- SbJsonStore$new()$seed(record)
  before <- sb_store_state(store)
  seen <- sb_mock_notify()
  client <- deterministic_chat()
  lossy <- 0L
  withCallingHandlers(
    with_hist_v2_chat(client, store, restore_id = "c_empty", {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@id, "c_empty")
      expect_length(sb_displayed(spy), 0L)
      expect_null(sb_private(owner)$restriction)
      owner$restore("c_empty")
    }),
    shinychat_lossy_import = function(w) {
      lossy <<- lossy + 1L
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(lossy, 1L)
  expect_length(seen$calls, 0L)
  expect_length(store$puts, 0L)
  expect_identical(sb_store_state(store), before)
})

test_that("The importer rejects mistyped v1 containers as invalid records", {
  good <- sb_good_v1_record()
  expect_no_error(hist_v2_import_v1_record(good))
  mutate <- function(f) {
    record <- good
    f(record)
  }
  cases <- list(
    nodes_string = mutate(function(r) {
      r$nodes <- "x"
      r
    }),
    nodes_unnamed = mutate(function(r) {
      names(r$nodes) <- NULL
      r
    }),
    node_not_object = mutate(function(r) {
      r$nodes$n_0001 <- "x"
      r
    }),
    turns_string = mutate(function(r) {
      r$nodes$n_0001$turns <- "x"
      r
    }),
    ui_string = mutate(function(r) {
      r$nodes$n_0001$ui <- "x"
      r
    }),
    children_number = mutate(function(r) {
      r$nodes$n_0001$children <- 3
      r
    }),
    parent_list = mutate(function(r) {
      r$nodes$n_0002$parent <- list("n_0001")
      r
    }),
    leaf_number = mutate(function(r) {
      r$current_leaf <- 2
      r
    })
  )
  for (name in names(cases)) {
    expect_error(
      hist_v2_import_v1_record(cases[[name]]),
      class = "shinychat_error_invalid_record",
      label = name
    )
  }
})

# --- Malformed v2 reads ---------------------------------------------------

sb_text_segments <- function(text) {
  list(list(content = text, content_type = "markdown"))
}

# A well-formed schema-2 plain list: a root and one answered exchange, the
# JSON shape a store hands back.
sb_good_v2_list <- function(id = "c_good", title = "Good v2") {
  segments <- sb_text_segments("hi")
  record <- new_hist_v2_record(title, id = id)
  record <- hist_v2_set_state_entry(
    record,
    "n_0000",
    new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", list())
  )
  record <- hist_v2_open_exchange(
    record,
    new_hist_v2_stored_message("user", segments)
  )
  node <- record@nodes$n_0001
  node@messages <- list(
    new_hist_v2_captured_message("user", segments),
    new_hist_v2_captured_message("assistant", sb_text_segments("hello"))
  )
  node@status <- "ok"
  node@checkpoint <- "valid"
  record@nodes$n_0001 <- node
  record <- hist_v2_set_state_entry(
    record,
    "n_0001",
    new_hist_v2_state_entry("shinychat:turns", 1L, "delta", list())
  )
  # The constructors stamp utcnow_iso() defaults, so two builds of this
  # helper can straddle a second boundary and differ by 1s on every
  # timestamp. Pin them so builds are identical().
  stamp <- "2026-10-15T12:00:00Z"
  record@created_at <- stamp
  record@updated_at <- stamp
  for (node_id in names(record@nodes)) {
    record@nodes[[node_id]]@created_at <- stamp
  }
  hist_v2_detach_record(record)
}

sb_malformed_v2_lists <- function() {
  mutate <- function(id, f) {
    record <- sb_good_v2_list(id)
    f(record)
  }
  list(
    c_nodes_string = mutate("c_nodes_string", function(r) {
      r$nodes <- "not an object"
      r
    }),
    c_nodes_unnamed = mutate("c_nodes_unnamed", function(r) {
      names(r$nodes) <- NULL
      r
    }),
    c_bad_status = mutate("c_bad_status", function(r) {
      r$nodes$n_0001$status <- "finished"
      r
    }),
    c_bad_checkpoint = mutate("c_bad_checkpoint", function(r) {
      r$nodes$n_0001$checkpoint <- "maybe"
      r
    }),
    c_dangling_parent = mutate("c_dangling_parent", function(r) {
      r$nodes$n_0001$parent_id <- "n_9999"
      r
    }),
    c_two_roots = mutate("c_two_roots", function(r) {
      r$nodes$n_0001$parent_id <- NULL
      r
    }),
    c_id_number = mutate("c_id_number", function(r) {
      r$nodes$n_0001$parent_id <- 0L
      r
    }),
    c_leaf_number = mutate("c_leaf_number", function(r) {
      r$active_leaf <- 1L
      r
    }),
    c_leaf_dangling = mutate("c_leaf_dangling", function(r) {
      r$active_leaf <- "n_9999"
      r
    }),
    c_children_number = mutate("c_children_number", function(r) {
      r$nodes$n_0000$children <- list(1L)
      r
    }),
    c_state_string = mutate("c_state_string", function(r) {
      r$nodes$n_0001$state[["shinychat:turns"]] <- "not an object"
      r
    }),
    c_state_no_kind = mutate("c_state_no_kind", function(r) {
      r$nodes$n_0001$state[["shinychat:turns"]]$kind <- NULL
      r
    }),
    c_state_bad_mode = mutate("c_state_bad_mode", function(r) {
      r$nodes$n_0001$state[["shinychat:turns"]]$mode <- "patch"
      r
    }),
    c_state_version_string = mutate("c_state_version_string", function(r) {
      r$nodes$n_0001$state[["shinychat:turns"]]$version <- "one"
      r
    }),
    c_messages_string = mutate("c_messages_string", function(r) {
      r$nodes$n_0001$messages <- "not a list"
      r
    }),
    c_input_string = mutate("c_input_string", function(r) {
      r$nodes$n_0001$input <- "not an object"
      r
    }),
    c_error_string = mutate("c_error_string", function(r) {
      r$nodes$n_0001$error <- "not an object"
      r
    })
  )
}

test_that("A good v2 plain list is accepted by the typed reader", {
  record <- hist_v2_record_from_list(sb_good_v2_list())
  expect_identical(hist_v2_detach_record(record), sb_good_v2_list(record@id))
})

test_that("Every malformed v2 shape is an invalid record from the typed reader", {
  for (name in names(sb_malformed_v2_lists())) {
    expect_error(
      hist_v2_record_from_list(sb_malformed_v2_lists()[[name]]),
      class = "shinychat_error_invalid_record",
      label = name
    )
  }
  # A record from a newer writer keeps its own, distinct error.
  future <- sb_good_v2_list()
  future$schema_version <- 3L
  expect_error(
    hist_v2_record_from_list(future),
    class = "shinychat_error_unsupported_schema_version"
  )
})

sb_seed_malformed_v2 <- function(store) {
  store$seed(sb_good_v2_list())
  for (record in sb_malformed_v2_lists()) {
    store$seed(record)
  }
  store
}

for (bad_id in names(sb_malformed_v2_lists())) {
  test_that(
    paste0(
      "A malformed v2 record (",
      bad_id,
      ") fails restore through the boot path"
    ),
    {
      skip_if_not_installed("ellmer")
      sb_expect_boot_failure(sb_seed_malformed_v2(SbJsonStore$new()), bad_id)
    }
  )

  test_that(
    paste0(
      "A malformed v2 record (",
      bad_id,
      ") fails a switch without leaving the active conversation"
    ),
    {
      skip_if_not_installed("ellmer")
      sb_expect_switch_failure(sb_seed_malformed_v2(SbJsonStore$new()), bad_id)
    }
  )
}

test_that("List() skips an unreadable record with a warning and lists the rest", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  partition <- conversation_partition("chat", "u1")
  store$put(partition, sb_good_v2_list("c_good"))
  # An unparseable record.json and a record from a newer writer sit next to
  # the good one.
  pdir <- file.path(dir, sanitize_scope("chat"), sanitize_scope("u1"))
  for (id in c("c_garbage", "c_future")) {
    dir.create(file.path(pdir, id), recursive = TRUE)
  }
  writeLines("{not json", file.path(pdir, "c_garbage", "record.json"))
  future <- sb_good_v2_list("c_future")
  future$schema_version <- 3L
  writeLines(
    jsonlite::toJSON(future, auto_unbox = TRUE, null = "null"),
    file.path(pdir, "c_future", "record.json")
  )
  before <- sb_snapshot(dir)

  fresh <- FileConversationStore$new(dir = dir)
  listed <- sb_warnings(fresh$list(partition))
  expect_identical(
    vapply(listed$value, function(meta) meta$id, character(1)),
    "c_good"
  )
  expect_length(listed$warnings, 2L)
  expect_true(all(grepl("Skipping unreadable conversation", listed$warnings)))
  expect_true(any(grepl("c_garbage", listed$warnings)))
  expect_true(any(grepl("c_future", listed$warnings)))
  # Listing reads; it never writes.
  expect_identical(sb_snapshot(dir), before)
})

# --- Unknown fields through a JSON-round-tripping plain-list store --------

# What a newer writer might add: falsy values are state, not absent fields.
sb_future <- list(
  future_flag = FALSE,
  future_zero = 0L,
  future_empty = "",
  future_note = "kept"
)

sb_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

# Session one writes a real branching conversation through `store`: X -> B,
# and an edit of B (C) as B's sibling; active leaf n_0003. Returns its id.
sb_write_branching <- function(store) {
  id <- NULL
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    sb_send(owner, session, "X", 1L)
    sb_send(owner, session, "B", 2L)
    session$setInputs(
      chat_message_edit = list(
        index = 2L,
        content = "C",
        requestId = "edit-c",
        exchange_id = "n_0002"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 3L))
    id <<- owner$record@id
  })
  id
}

# Stamp the future fields onto every typed layer of the stored record: the
# record, each exchange node, a captured message, an error entry and a
# state entry. n_0002 (the inactive sibling) also carries an explicit-null
# unknown field and a state entry whose `data` is null.
sb_stamp_future <- function(store, id) {
  raw <- store$records[[id]]
  stamp <- function(x) c(x[setdiff(names(x), names(sb_future))], sb_future)
  raw <- stamp(raw)
  raw["future_null"] <- list(NULL)
  for (nid in names(raw$nodes)) {
    node <- stamp(raw$nodes[[nid]])
    if (!is.null(node$input)) {
      node$input <- stamp(node$input)
    }
    for (i in seq_along(node$messages)) {
      node$messages[[i]] <- stamp(node$messages[[i]])
    }
    for (kind in names(node$state)) {
      node$state[[kind]] <- stamp(node$state[[kind]])
    }
    raw$nodes[[nid]] <- node
  }
  sibling <- raw$nodes$n_0002
  sibling["future_null"] <- list(NULL)
  sibling$status <- "error"
  sibling$error <- stamp(list(message = "The response could not be completed."))
  sibling$state[["x:null_state"]] <- stamp(
    list(kind = "x:null_state", version = 1L, mode = "snapshot", data = NULL)
  )
  raw$nodes$n_0002 <- sibling
  store$seed(raw)
  store$records[[id]]
}

# `x` as the typed reader writes it back, in a canonical key order: the
# explicit-null unknown fields are dropped, nothing else changes. Key order
# is not part of the contract (the typed writer emits known fields first).
sb_without_nulls <- function(x) {
  if (!is.list(x)) {
    return(x)
  }
  if (!is.null(names(x))) {
    drop <- vapply(x, is.null, logical(1)) & names(x) == "future_null"
    x <- x[!drop]
    x <- x[order(names(x))]
  }
  lapply(x, sb_without_nulls)
}

test_that("An inactive rename keeps non-null unknown fields on every node", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()
  id <- sb_write_branching(store)
  stamped <- sb_stamp_future(store, id)
  expect_identical(stamped$nodes$n_0002$future_flag, FALSE)
  puts_before <- length(store$puts)

  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    expect_null(owner$record)
    owner$rename(id, "Renamed")
  })

  renamed <- store$get(NULL, id)
  expect_identical(renamed$title, "Renamed")
  expect_identical(renamed$title_source, "user")
  expect_false("future_null" %in% names(renamed))
  expect_false("future_null" %in% names(renamed$nodes$n_0002))
  # A title write uses the same null-as-absent rule as other record writes.
  # State data:null and non-null unknown fields must still be preserved.
  untouched <- c("title", "title_source")
  expect_identical(
    sb_without_nulls(renamed[setdiff(names(renamed), untouched)]),
    sb_without_nulls(stamped[setdiff(names(stamped), untouched)])
  )
  expect_length(store$puts, puts_before + 1L)
})

for (version in list(2L, 2)) {
  test_that(
    paste(
      "Delete cleans up the bookmark for a malformed v2 record with a",
      typeof(version),
      "version"
    ),
    {
      skip_if_not_installed("ellmer")
      store <- SbJsonStore$new()
      raw <- hist_v2_detach_record(new_hist_v2_record("Damaged"))
      raw$schema_version <- version
      raw$active_leaf <- "missing"
      raw$bookmark_state_id <- "old-bookmark"
      # Seed the plain list directly so JSON does not normalize the double.
      store$records[[raw$id]] <- raw
      deleted_bookmarks <- character()
      local_mocked_bindings(delete_bookmark_state = function(state_id) {
        deleted_bookmarks <<- c(deleted_bookmarks, state_id)
      })

      with_hist_v2_chat(deterministic_chat(), store, {
        owner <- resolve_history_owner(session, "chat")
        owner$delete(raw$id)
      })

      expect_null(store$get(NULL, raw$id))
      expect_identical(deleted_bookmarks, "old-bookmark")
    }
  )
}

# Every untouched node, as the typed writer re-emits it.
sb_expect_node_preserved <- function(after, before, nid) {
  expect_identical(
    sb_without_nulls(after$nodes[[nid]]),
    sb_without_nulls(before$nodes[[nid]]),
    label = nid
  )
}

test_that("Branching from an interior position preserves unknown fields", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()
  id <- sb_write_branching(store)
  stamped <- sb_stamp_future(store, id)

  client <- deterministic_chat()
  with_hist_v2_chat(
    client,
    store,
    restore_id = id,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$restore(id, node_id = "n_0001")
      session$flushReact()
      client$set_system_prompt("prompt for the new branch")
      sb_send(owner, session, "D", 4L)
    }
  )

  after <- store$get(NULL, id)
  expect_null(after$nodes$n_0001$state[["shinychat:system_prompt"]])
  expect_identical(
    after$nodes[[after$active_leaf]]$state[["shinychat:system_prompt"]]$data,
    "prompt for the new branch"
  )
  # Record-level unknown fields survive, falsy ones included, and the
  # explicit-null one is dropped.
  for (name in names(sb_future)) {
    expect_identical(after[[name]], sb_future[[name]], label = name)
  }
  expect_false("future_null" %in% names(after))

  # Every original exchange keeps its node, message, error, state-entry and
  # input fields (the continuation only appends a child).
  for (nid in c("n_0000", "n_0001", "n_0003")) {
    kept <- stamped$nodes[[nid]]
    kept$children <- after$nodes[[nid]]$children
    kept$selected_child <- after$nodes[[nid]]$selected_child
    expect_identical(
      sb_without_nulls(after$nodes[[nid]]),
      sb_without_nulls(kept),
      label = nid
    )
  }
  # The inactive sibling is rewritten only by dropping its null field; the
  # state entry whose `data` is null keeps that null.
  sibling <- after$nodes$n_0002
  expect_identical(
    sb_without_nulls(sibling),
    sb_without_nulls(stamped$nodes$n_0002)
  )
  expect_true("data" %in% names(sibling$state[["x:null_state"]]))
  expect_null(sibling$state[["x:null_state"]]$data)
  expect_identical(sibling$state[["x:null_state"]]$future_zero, 0L)
  expect_identical(sibling$error$future_empty, "")
  expect_identical(sibling$messages[[1]]$future_flag, FALSE)
  expect_identical(sibling$input$future_note, "kept")
})

test_that("A recaptured state entry is replaced whole", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()
  id <- sb_write_branching(store)
  stamped <- sb_stamp_future(store, id)
  entry_before <- stamped$nodes$n_0003$state[["shinychat:turns"]]
  expect_identical(entry_before$future_note, "kept")

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    # The live context drifted from the record (a rewritten last reply), so
    # the active leaf's turns entry is recaptured on save.
    turns <- client$get_turns()
    turns[[length(turns)]] <- ellmer::Turn(
      "assistant",
      list(ellmer::ContentText("a rewritten reply"))
    )
    client$set_turns(turns)
    expect_true(owner$save())
  })

  after <- store$get(NULL, id)
  recaptured <- after$nodes$n_0003$state[["shinychat:turns"]]
  expect_false(identical(recaptured$data, entry_before$data))
  # Old unknown fields described the old data: none carry to the new entry.
  expect_setequal(names(recaptured), c("kind", "version", "mode", "data"))
  # The node and the sibling branch keep theirs.
  expect_identical(after$nodes$n_0003$future_note, "kept")
  expect_identical(
    after$nodes$n_0003$messages[[1]]$future_flag,
    FALSE
  )
  sb_expect_node_preserved(after, stamped, "n_0002")
})

# Storage preserves an entry name this client does not know; only applying it
# (restore) fails closed. The stamp goes on an active-path node, so it is
# separate from `sb_stamp_future` (inactive n_0002, which the tests above
# rely on).
# Python: test_history_controller.py boot restore of an unknown state name.
test_that("An unknown entry on the active path round-trips but restore refuses it", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()
  id <- sb_write_branching(store)
  raw <- store$records[[id]]
  raw$nodes$n_0001$state[["x:future_entry"]] <- list(
    kind = "x:future_entry",
    version = 3L,
    mode = "snapshot",
    data = list(note = "kept", flag = FALSE),
    future_zero = 0L
  )
  store$seed(raw)
  stamped <- store$get(NULL, id)
  expect_true("x:future_entry" %in% names(stamped$nodes$n_0001$state))

  # A typed get/put round trip keeps the entry byte-identical.
  store$put(
    sb_partition(),
    hist_v2_record_to_list(hist_v2_record_from_list(stamped))
  )
  after_put <- store$get(NULL, id)
  expect_identical(
    after_put$nodes$n_0001$state[["x:future_entry"]],
    stamped$nodes$n_0001$state[["x:future_entry"]]
  )
  puts <- length(store$puts)

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    expect_error(
      owner$restore(id),
      "Unsupported restore state entry 'x:future_entry'",
      class = "shinychat_error_unknown_state_entry"
    )
    expect_null(owner$record)
    expect_length(client$get_turns(), 0L)
  })
  expect_length(store$puts, puts)
  expect_identical(store$get(NULL, id), after_put)
})

test_that("Editing an earlier message keeps the original descendants' fields", {
  skip_if_not_installed("ellmer")
  store <- SbJsonStore$new()
  id <- sb_write_branching(store)
  stamped <- sb_stamp_future(store, id)

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = id,
    {
      owner <- resolve_history_owner(session, "chat")
      # `index` is the message offset of the edited input: X opens the path.
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "X edited",
          requestId = "edit-x",
          exchange_id = "n_0001"
        )
      )
      wait_for(session, function() identical(owner$record@response_count, 4L))
      expect_false(owner$record@active_leaf %in% names(stamped$nodes))
    }
  )

  after <- store$get(NULL, id)
  expect_length(after$nodes, length(stamped$nodes) + 1L)
  # The original branch (X -> B / C) is untouched: the edit adds a sibling
  # of X under the root and rewrites none of X's descendants.
  for (nid in c("n_0001", "n_0002", "n_0003")) {
    kept <- stamped$nodes[[nid]]
    kept$selected_child <- after$nodes[[nid]]$selected_child
    expect_identical(
      sb_without_nulls(after$nodes[[nid]]),
      sb_without_nulls(kept),
      label = nid
    )
  }
  expect_identical(after$nodes$n_0000$future_note, "kept")
  expect_identical(
    after$nodes$n_0000$state[["shinychat:turns"]]$future_zero,
    0L
  )
  expect_identical(after$future_note, "kept")
})

# --- Publication failures -------------------------------------------------
#
# A failed put/delete must leave the stored record unchanged, the owner's
# in-memory view consistent with it, and surface the existing notification
# (or warning) -- never a half state.

sb_partition <- function() conversation_partition("chat", "u1")

sb_logging_seed <- function(...) {
  store <- LoggingStore$new()
  for (record in list(...)) {
    store$put(sb_partition(), record)
  }
  store$puts <- list()
  store
}

test_that("A failed rename of a v2 record leaves the store and the open view alone", {
  skip_if_not_installed("ellmer")
  store <- sb_logging_seed(sb_good_v2_list("c_a", "Title A"))
  before <- store$get(sb_partition(), "c_a")
  store$fail_put <- "c_a"
  seen <- sb_mock_notify()

  # Inactive: no open conversation. The ready() gate keeps transitions
  # out until the initial decision settles, so settle it with an
  # empty selection first: the rename then fails on its own.
  sb_warnings(sb_browser_boot(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    session$setInputs(chat_history_current_id = "")
    session$setInputs(
      chat_history_rename = list(id = "c_a", title = "New title")
    )
    expect_identical(sb_prefixes(seen), "Could not rename conversation")
    expect_null(owner$record)
    expect_identical(store$get(sb_partition(), "c_a"), before)
  }))

  # Active: the open conversation keeps its title in memory and on disk.
  seen$calls <- list()
  sb_warnings(sb_browser_boot(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    session$setInputs(chat_history_current_id = "c_a")
    open <- owner$record
    session$setInputs(
      chat_history_rename = list(id = "c_a", title = "New title")
    )
    expect_identical(sb_prefixes(seen), "Could not rename conversation")
    expect_identical(owner$record, open)
    expect_identical(owner$record@title, "Title A")
    expect_identical(store$get(sb_partition(), "c_a"), before)
    expect_length(store$puts, 0L)
  }))
})

test_that("A failed rename of a v1 record leaves the v1 directory byte-identical", {
  skip_if_not_installed("ellmer")
  dir <- withr::local_tempdir()
  fx <- sb_v1_fixture(sb_case("r_0_5_0"), dir, store_class = SbFailingFileStore)
  fx$store$fail_put <- TRUE
  before <- sb_snapshot(dir)
  seen <- sb_mock_notify()

  sb_warnings(sb_browser_boot(deterministic_chat(), fx$store, {
    owner <- resolve_history_owner(session, "chat")
    session$setInputs(chat_history_current_id = fx$id)
    open <- owner$record
    session$setInputs(
      chat_history_rename = list(id = fx$id, title = "New title")
    )
    expect_identical(sb_prefixes(seen), "Could not rename conversation")
    # Still the imported view, still not upgraded.
    expect_identical(owner$record, open)
    expect_identical(sb_snapshot(dir), before)
    expect_identical(fx$store$get(fx$partition, fx$id)$schema_version, 1L)
  }))
})

test_that("A failing eviction delete never fails the save or leaves the view behind", {
  skip_if_not_installed("ellmer")
  other <- function(id, days) {
    stamp <- format(
      as.POSIXct("2024-01-01", tz = "UTC") + days * 86400,
      "%Y-%m-%dT%H:%M:%SZ",
      tz = "UTC"
    )
    list(
      id = id,
      schema_version = 2L,
      title = id,
      created_at = stamp,
      updated_at = stamp,
      nodes = list(),
      active_leaf = NULL
    )
  }
  store <- sb_logging_seed(other("o_old", 0), other("o_new", 1))
  store$sizes <- list(o_old = 3 * 1024^2, o_new = 64 * 1024)
  store$fail_delete <- "o_old"
  client <- deterministic_chat()
  warned <- sb_warnings(
    with_hist_v2_chat(client, store, max_store_mb = 1, {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "hello")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      # The save went through and the in-memory record is what was stored.
      stored <- store$get(sb_partition(), owner$record@id)
      expect_identical(hist_v2_detach_record(owner$record), stored)
      # The undeletable record is still there, untouched.
      expect_identical(store$get(sb_partition(), "o_old")$title, "o_old")
      expect_length(store$deletes, 0L)
    })
  )
  expect_true(any(grepl("Could not evict conversation o_old", warned$warnings)))
})

test_that("A failed outgoing save keeps the switch from half-happening", {
  skip_if_not_installed("ellmer")
  store <- sb_logging_seed(
    sb_good_v2_list("c_a", "Title A"),
    sb_good_v2_list("c_b", "Title B")
  )
  before_a <- store$get(sb_partition(), "c_a")
  before_b <- store$get(sb_partition(), "c_b")
  seen <- sb_mock_notify()
  client <- deterministic_chat()

  sb_warnings(sb_browser_boot(client, store, {
    owner <- resolve_history_owner(session, "chat")
    session$setInputs(chat_history_current_id = "c_a")
    open <- owner$record
    # Live state the record does not hold: the outgoing capture must write.
    client$set_system_prompt("changed while open")
    store$fail_put <- "c_a"
    session$setInputs(chat_history_select = list(id = "c_b"))

    expect_identical(sb_prefixes(seen), "Could not open conversation")
    # No switch: still on c_a, in memory exactly as before.
    expect_identical(owner$record, open)
    expect_identical(owner$record@id, "c_a")
    expect_null(sb_private(owner)$restriction)
    # Neither record was written.
    expect_identical(store$get(sb_partition(), "c_a"), before_a)
    expect_identical(store$get(sb_partition(), "c_b"), before_b)
    expect_length(store$puts, 0L)
  }))
})

# --- Store-seam read and rewrite gaps -------------------------------------

# Reading a released v1 record is lazy conversion: get() builds the
# v1-shaped list in memory and must never rewrite a byte on disk.
test_that("Get() of a released v1 record changes nothing on disk", {
  dir <- withr::local_tempdir()
  fx <- sb_v1_fixture(sb_case("r_0_5_0"), dir)
  files <- sort(list.files(dir, recursive = TRUE))
  full <- file.path(dir, files)
  info <- file.info(full)[, c("size", "mtime")]
  bytes <- sb_snapshot(dir)

  record <- fx$store$get(fx$partition, fx$id)
  expect_identical(record$schema_version, 1L)
  expect_identical(record$id, fx$id)

  expect_identical(sort(list.files(dir, recursive = TRUE)), files)
  expect_identical(file.info(full)[, c("size", "mtime")], info)
  expect_identical(sb_snapshot(dir), bytes)
})

# A future writer's unknown non-null top-level record field survives a
# get() -> put() cycle through the file store (record-level forward
# compatibility; the node, message and state-entry levels are pinned by
# the unknown-fields cases above).
test_that("An unknown non-null top-level record field survives get() and put()", {
  partition <- conversation_partition("chat", "u1")
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  raw <- hist_v2_detach_record(hist_v2_open_exchange(new_hist_v2_record(
    "Saved"
  )))
  raw$future_note <- "kept by a newer writer"
  store$put(partition, raw)

  saved <- store$get(partition, raw$id)
  expect_identical(saved$future_note, "kept by a newer writer")
  store$put(partition, saved)

  expect_identical(
    FileConversationStore$new(dir = dir)$get(partition, raw$id)$future_note,
    "kept by a newer writer"
  )
})
