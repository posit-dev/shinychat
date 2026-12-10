# Bookmark pointers: the parser reads a bookmark's stamp values
# strictly, `bookmark_pointer()` snapshots the live position (never from an
# isolated viewer), the boot registers the stamp under `bookmarkStore =
# "server"`, and `restore(id, raw, node_id)` restores a record with a chosen
# node selected — persisting the moved selection only for a writable source.
# The initial restore is decided from a stamp at boot: the pointed
# conversation opens before any input arrives, in every restore_mode,
# superseding the browser/url inputs; invalid or unusable stamps fail
# loudly with no fallback.

CountingFileStore <- R6::R6Class(
  "CountingFileStore",
  inherit = FileConversationStore,
  public = list(
    puts = 0L,
    put = function(partition, record) {
      self$puts <- self$puts + 1L
      super$put(partition, record)
    }
  )
)

bk_client <- function(fx) {
  deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      paste0("echo: ", prompt[[1]])
    },
    tail_for = function(seq) {
      if (isTRUE(fx$hold)) {
        promises::promise(function(resolve, reject) fx$release <- resolve)
      } else {
        ""
      }
    }
  )
}

bk_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

bk_displayed <- function(spy) {
  vapply(
    Filter(
      function(x) identical(x$type, "message"),
      wire_actions(spy)
    ),
    function(x) x$message$segments[[1]]$content,
    ""
  )
}

bk_file <- function(fx, id, partition = NULL) {
  files <- list.files(
    fx$dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  files <- files[grepl(id, files, fixed = TRUE)]
  if (!is.null(partition)) {
    # The store lays partitions out under
    # <dir>/<sanitize_scope(chat_id)>/<sanitize_scope(scope)>, the same
    # path production's partition_dir() computes; a fixture re-seeded into
    # a second partition holds a copy with the same id.
    subpath <- file.path(
      shinychat:::sanitize_scope(partition$chat_id),
      shinychat:::sanitize_scope(partition$scope)
    )
    files <- files[grepl(subpath, files, fixed = TRUE)]
  }
  stopifnot(length(files) == 1L)
  files
}

bk_parsed <- function(fx, id, partition = NULL) {
  hist_v2_record_from_list(
    jsonlite::fromJSON(bk_file(fx, id, partition), simplifyVector = FALSE)
  )
}

bk_bytes <- function(fx, id) {
  file <- bk_file(fx, id)
  readBin(file, "raw", n = file.info(file)$size)
}

# Write the shapes the bookmark tests restore over, the way a real producer
# session would (so turns, display and values entries are all real):
# - "branch": X (n_0001, values "one"), B (n_0002, "two"), then an edit of
#   B producing C (n_0003, "three") — n_0002 and n_0003 are sibling
#   positions under n_0001, stored leaf n_0003.
# - "stopped": X, B and a held D (n_0003) that never settles — an
#   interrupted record whose coherent view is n_0002.
# With `stamp = TRUE` (branch only) the producer then walks to the
# non-latest sibling n_0002, stamps its pointer into `fx$stamp` the way a
# real onBookmark would, and walks back to n_0003: the stamp stays frozen
# at n_0002 while the stored leaf is n_0003 — the bookmark a user saved
# before chatting on.
bk_produce <- function(
  shape = c("branch", "stopped"),
  store = NULL,
  stamp = FALSE
) {
  shape <- match.arg(shape)
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- store %||% CountingFileStore$new(dir = fx$dir)
  fx$hold <- FALSE
  fx$release <- NULL
  fx$setting <- shiny::reactiveVal("initial")
  fx$client <- bk_client(fx)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = function(values) {
      list(setting = fx$setting())
    },
    {
      owner <- resolve_history_owner(session, "chat")
      fx$setting("one")
      bk_send(owner, session, "X", 1L)
      fx$setting("two")
      bk_send(owner, session, "B", 2L)
      if (identical(shape, "branch")) {
        fx$setting("three")
        session$setInputs(
          chat_message_edit = list(
            index = 2L,
            content = "C",
            requestId = "edit-c",
            exchange_id = "n_0002"
          )
        )
        wait_for(session, function() {
          identical(owner$record@response_count, 3L)
        })
      } else {
        fx$hold <- TRUE
        owner$on_user_input("D")
        session$setInputs(chat_user_input = "D")
        session$flushReact()
      }
      if (identical(shape, "branch") && stamp) {
        owner$navigate(2L, "prev", "nav-back")
        fx$stamp <- bk_stamp_state()
        hist_v2_stamp_bookmark_pointer(
          owner,
          "chat_history_exchange_pointer",
          fx$stamp
        )
        owner$navigate(2L, "next", "nav-fwd")
      }
      fx$id <- owner$record@id
    }
  )
  if (is.null(store)) {
    fx$store$puts <- 0L
  }
  fx$client <- bk_client(fx)
  fx
}

# A MockShinySession whose `onBookmark` records what the boot registers
# (the stock mock's is a no-op) and can be cancelled the way real Shiny
# cancels a registration. `bk_session()` takes `server` to also expose
# `bookmarkStore = "server"` through `getShinyOption()`.
bk_session <- function(server = FALSE) {
  calls <- new.env(parent = emptyenv())
  calls$funs <- list()
  session <- shiny::MockShinySession$new()
  if (server) {
    opts <- session$options
    if (is.null(opts)) {
      opts <- list()
    }
    opts$bookmarkStore <- "server"
    session$options <- opts
  }
  assign(
    "onBookmark",
    function(fun) {
      calls$funs <- c(calls$funs, list(fun))
      function() {
        calls$funs <- calls$funs[-length(calls$funs)]
      }
    },
    envir = session
  )
  list(session = session, calls = calls)
}

bk_stamp_state <- function() {
  state <- new.env(parent = emptyenv())
  state$values <- list()
  state
}

test_that("the bookmark pointer parser covers every stamp case", {
  stamp <- "chat_history_exchange_pointer"
  legacy <- "chat_history_conversation_id"
  cases <- list(
    list(
      name = "valid v2 pointer",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "c1",
          node_id = "n_0001"
        )
      ),
      pointer = list(conversation_id = "c1", node_id = "n_0001"),
      invalid = FALSE
    ),
    list(
      name = "v2 pointer missing a field",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "c1"
        )
      ),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "v2 pointer with an extra field",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "c1",
          node_id = "n_0001",
          extra = "x"
        )
      ),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "v2 pointer with an empty string",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "c1",
          node_id = ""
        )
      ),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "v2 pointer with a non-string",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "c1",
          node_id = 1
        )
      ),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "v2 invalid while a valid legacy value exists stays invalid",
      values = list(
        chat_history_exchange_pointer = "not a pointer",
        chat_history_conversation_id = "c1"
      ),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "valid legacy string",
      values = list(chat_history_conversation_id = "c1"),
      pointer = list(conversation_id = "c1", node_id = NULL),
      invalid = FALSE
    ),
    list(
      name = "empty legacy string",
      values = list(chat_history_conversation_id = ""),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "non-string legacy value",
      values = list(chat_history_conversation_id = 1),
      pointer = NULL,
      invalid = TRUE
    ),
    list(
      name = "both keys absent",
      values = list(),
      pointer = NULL,
      invalid = FALSE
    ),
    list(
      name = "a NULL v2 stamp reads as absent and falls back",
      values = list(
        chat_history_exchange_pointer = NULL,
        chat_history_conversation_id = "c1"
      ),
      pointer = list(conversation_id = "c1", node_id = NULL),
      invalid = FALSE
    ),
    list(
      name = "v2 pointer names in reverse order",
      values = list(
        chat_history_exchange_pointer = list(
          node_id = "n_0001",
          conversation_id = "c1"
        )
      ),
      pointer = list(conversation_id = "c1", node_id = "n_0001"),
      invalid = FALSE
    )
  )
  for (case in cases) {
    parsed <- hist_v2_parse_bookmark_pointer(
      case$values[[stamp]],
      case$values[[legacy]]
    )
    expect_identical(parsed$pointer, case$pointer, label = case$name)
    expect_identical(parsed$invalid, case$invalid, label = case$name)
    expect_false(!is.null(parsed$pointer) && isTRUE(parsed$invalid))
  }
})

# --- bookmark_pointer() ---------------------------------------------------

test_that("bookmark_pointer() snapshots the record and its leaf", {
  store <- InMemoryConversationStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$bookmark_pointer())

      bk_send(owner, session, "X", 1L)
      expect_identical(
        owner$bookmark_pointer(),
        list(conversation_id = owner$record@id, node_id = "n_0001")
      )

      bk_send(owner, session, "B", 2L)
      session$setInputs(
        chat_message_edit = list(
          index = 2L,
          content = "C",
          requestId = "edit-c",
          exchange_id = "n_0002"
        )
      )
      wait_for(session, function() {
        identical(owner$record@response_count, 3L)
      })
      expect_identical(
        owner$bookmark_pointer()$node_id,
        "n_0003"
      )

      # The leaf follows sibling navigation, so the stamp tracks it.
      expect_true(owner$navigate(2L, "prev", "nav"))
      expect_identical(
        owner$bookmark_pointer(),
        list(conversation_id = owner$record@id, node_id = "n_0002")
      )
    }
  )
})

test_that("an interrupted viewer never exposes a stamp pointer", {
  fx <- bk_produce("stopped")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_id = fx$id,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_null(owner$bookmark_pointer())
    }
  )
})

# --- Stamping -------------------------------------------------------------

test_that("hist_v2_stamp_bookmark_pointer() writes the pointer and only that", {
  store <- InMemoryConversationStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    {
      owner <- resolve_history_owner(session, "chat")
      state <- bk_stamp_state()
      # No record yet: nothing is written, and an existing key is untouched.
      state$values$chat_history_exchange_pointer <- "stale"
      hist_v2_stamp_bookmark_pointer(
        owner,
        "chat_history_exchange_pointer",
        state
      )
      expect_identical(state$values$chat_history_exchange_pointer, "stale")

      bk_send(owner, session, "X", 1L)
      hist_v2_stamp_bookmark_pointer(
        owner,
        "chat_history_exchange_pointer",
        state
      )
      expect_identical(
        state$values$chat_history_exchange_pointer,
        list(conversation_id = owner$record@id, node_id = "n_0001")
      )
      expect_setequal(
        names(state$values),
        "chat_history_exchange_pointer"
      )
    }
  )
})

test_that("boot registers the stamp only under bookmarkStore = 'server'", {
  store <- InMemoryConversationStore$new()
  bm <- bk_session(server = TRUE)
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    session = bm$session,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_length(bm$calls$funs, 1L)
      bk_send(owner, session, "X", 1L)
      state <- bk_stamp_state()
      for (fun in bm$calls$funs) {
        fun(state)
      }
      expect_identical(
        state$values$chat_history_exchange_pointer,
        list(conversation_id = owner$record@id, node_id = "n_0001")
      )
    }
  )
  # The stamp registration is cancelled in the same cleanup that removes
  # the owner registration, so it dies with the session.
  expect_length(bm$calls$funs, 0L)

  unset <- bk_session()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    session = unset$session,
    {
      expect_length(unset$calls$funs, 0L)
    }
  )
})

test_that("a viewer never stamps a bookmark pointer", {
  fx <- bk_produce("stopped")
  bm <- bk_session(server = TRUE)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_id = fx$id,
    session = bm$session,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$bookmark_pointer())
      state <- bk_stamp_state()
      for (fun in bm$calls$funs) {
        fun(state)
      }
      expect_identical(state$values, list())
    }
  )
})

# --- restore(id, raw, node_id) --------------------------------------------

test_that("restore() selects a sibling position and persists it once", {
  fx <- bk_produce("branch")
  partition <- conversation_partition("chat", "u1")
  before <- hist_v2_record_from_list(fx$store$get(partition, fx$id))
  restored <- new.env(parent = emptyenv())
  restored$values <- NULL
  with_hist_v2_chat(
    fx$client,
    fx$store,
    {
      chat$history$on_restore(function(values) {
        restored$values <<- values
      })
      owner <- resolve_history_owner(session, "chat")
      owner$restore(fx$id, node_id = "n_0002")
      session$flushReact()

      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(
        bk_displayed(spy),
        c("X", "echo: X", "B", "echo: B")
      )
      expect_identical(
        lapply(
          get_turns_recorded(owner$get_client()),
          hist_v2_canonical_turn_json
        ),
        lapply(
          hist_v2_resolve_turns(before, "n_0002"),
          hist_v2_canonical_turn_json
        )
      )
      expect_identical(restored$values, list(setting = "two"))
      # The moved selection is persisted exactly once, and the published
      # record shows the new active leaf.
      expect_identical(fx$store$puts, 1L)
      expect_identical(bk_parsed(fx, fx$id)@active_leaf, "n_0002")
    }
  )
})

test_that("restore() at the stored leaf persists nothing", {
  fx <- bk_produce("branch")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$restore(fx$id, node_id = "n_0003")
      session$flushReact()
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_parsed(fx, fx$id)@active_leaf, "n_0003")
    }
  )
})

test_that("restore() refuses a missing or non-position node without writing", {
  fx <- bk_produce("branch")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_error(
        owner$restore(fx$id, node_id = "n_9999"),
        class = "shinychat_error_invalid_record"
      )
      expect_null(owner$record)
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_displayed(spy), character(0))

      # A node that exists but is neither a valid checkpoint, a known
      # not-sent position nor a finished invalid input leaf is never
      # selectable, even mid-record.
      record <- hist_v2_record_from_list(fx$store$get(partition, fx$id))
      record <- hist_v2_finish_exchange(
        record,
        "n_0002",
        "error",
        HIST_V2_ERROR_GENERIC
      )
      record@nodes$n_0002@checkpoint <- "candidate"
      fx$store$put(partition, hist_v2_detach_record(record))
      fx$store$puts <- 0L
      expect_error(
        owner$restore(fx$id, node_id = "n_0002"),
        class = "shinychat_error_invalid_record"
      )
      expect_identical(fx$store$puts, 0L)
    }
  )
})

test_that("an interrupted viewer selects in memory and never persists", {
  fx <- bk_produce("stopped")
  bytes <- bk_bytes(fx, fx$id)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_id = fx$id,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0002")
      spy$messages <- list()
      owner$restore(fx$id, node_id = "n_0001")
      session$flushReact()
      expect_identical(owner$record@active_leaf, "n_0001")
      expect_identical(bk_displayed(spy), c("X", "echo: X"))
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)

      # A node outside the coherent view is not selectable by a viewer
      # either; the pending node is gone from the isolated record.
      expect_error(
        owner$restore(fx$id, node_id = "n_0003"),
        class = "shinychat_error_invalid_record"
      )
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)
    }
  )
})

test_that("a failed publish of the moved selection fails loudly", {
  fx <- bk_produce("branch", store = LoggingStore$new())
  partition <- conversation_partition("chat", "u1")
  restored <- new.env(parent = emptyenv())
  restored$values <- NULL
  with_hist_v2_chat(
    fx$client,
    fx$store,
    {
      chat$history$on_restore(function(values) restored$values <<- values)
      owner <- resolve_history_owner(session, "chat")
      fx$store$fail_put <- fx$id
      expect_error(
        owner$restore(fx$id, node_id = "n_0002"),
        "injected put failure"
      )
      # The specified ordering (persisted after a successful
      # restore) means the selection applied in memory and the restore
      # aborted before the app values dispatched; the stored record keeps
      # its leaf and the failure surfaces to the caller's error path.
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_null(restored$values)
      expect_identical(
        hist_v2_record_from_list(fx$store$get(partition, fx$id))@active_leaf,
        "n_0003"
      )
    }
  )
})

# --- The boot decision from a bookmark stamp ------------------------------

# A MockShinySession whose restore context is active with the given
# bookmark values -- the shape a real server-bookmark restore presents to
# the server function, before any input arrives. `server = TRUE` also
# exposes `bookmarkStore = "server"` and records `onBookmark`
# registrations (bk_session's machinery) so a boot can stamp back.
bk_restore_session <- function(values, server = FALSE) {
  calls <- new.env(parent = emptyenv())
  calls$funs <- list()
  session <- shiny::MockShinySession$new()
  if (server) {
    opts <- session$options
    if (is.null(opts)) {
      opts <- list()
    }
    opts$bookmarkStore <- "server"
    session$options <- opts
  }
  assign(
    "onBookmark",
    function(fun) {
      calls$funs <- c(calls$funs, list(fun))
      function() {
        calls$funs <- calls$funs[-length(calls$funs)]
      }
    },
    envir = session
  )
  session$restoreContext <- list(active = TRUE, values = values)
  list(session = session, calls = calls)
}

bk_reply <- function(prompt, seq) paste0("echo: ", prompt[[1]])

# A client that records the turns the provider call sees, so a test can
# prove a restored node's context reaches the next request.
bk_seen_client <- function(seen) {
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    seen$turns <<- lapply(
      get_turns_recorded(client),
      hist_v2_canonical_turn_json
    )
    bk_reply(prompt, seq)
  })
  client
}

# Python: test_history_node_first_review.py
# test_failed_bookmark_restores_selected_display_without_admission pins the
# same seam: a pointer to a known terminal failure is a display position.
test_that("a bookmark pointer to a not-sent node restores its display without admission", {
  fx <- bk_produce("branch")
  partition <- conversation_partition("chat", "u1")
  # A failed edit of B: a not-sent sibling under the same parent as B,
  # stored as the selected leaf the way a real failed edit leaves it.
  record <- hist_v2_record_from_list(fx$store$get(partition, fx$id))
  record <- hist_v2_open_exchange(
    record,
    new_hist_v2_stored_message(
      "user",
      list(list(content = "B prime", content_type = "markdown"))
    ),
    parent_id = "n_0001"
  )
  failed <- record@active_leaf
  record <- hist_v2_finish_exchange(
    record,
    failed,
    "error",
    HIST_V2_ERROR_NOT_SENT
  )
  record@nodes[[failed]]@checkpoint <- "invalid"
  record@nodes[[failed]]@not_sent <- TRUE
  record <- hist_v2_set_active_leaf(record, failed)
  fx$store$put(partition, hist_v2_detach_record(record))
  fx$store$puts <- 0L
  bytes <- bk_bytes(fx, fx$id)

  seen <- new.env(parent = emptyenv())
  restored_values <- NULL
  boot <- bk_restore_session(list(
    chat_history_exchange_pointer = list(
      conversation_id = fx$id,
      node_id = failed
    )
  ))
  with_hist_v2_chat(
    bk_seen_client(seen),
    fx$store,
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      chat$history$on_restore(function(values) {
        restored_values <<- values
      })
      session$flushReact()

      # The pointed not-sent node is the selected display position.
      expect_identical(owner$record@active_leaf, failed)
      expect_identical(bk_displayed(spy), c("X", "echo: X", "B prime"))
      # A not-sent position is display-only for app state: on_restore
      # never fires and nothing admits the attempted input.
      expect_null(restored_values)
      expect_error(owner$on_user_input("blocked"), "Cannot continue")
      # Restoring at the stored leaf persists nothing.
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)

      # The wire tells the truth about the position: selection-derived
      # read-only without a restriction, and the fixed not-sent metadata.
      actions <- wire_actions(spy)
      last <- function(type) {
        hits <- Filter(function(x) identical(x$type, type), actions)
        hits[[length(hits)]]
      }
      update <- last("history_update")
      expect_true(update$active_read_only)
      expect_null(update$active_read_only_reason)
      metadata <- last("update_exchange_metadata")$data[["2"]]
      expect_true(metadata$preparation_failed)
      expect_identical(metadata$error_message, "Message not sent.")
    }
  )
})

# The released-writer v1 fixture matrix, pinned to the u1 scope
# with_hist_v2_chat() boots its owner with -- the small file-local fixture
# helper (the import tests re-create the same ones).
d2_matrix <- jsonlite::fromJSON(
  test_path("fixtures", "history-v1-import-matrix.json"),
  simplifyVector = FALSE
)

d2_case <- function(name) {
  Filter(function(case) identical(case$name, name), d2_matrix)[[1]]
}

d2_v1_fixture <- function(case, dir) {
  conv_id <- jsonlite::fromJSON(case$files$record.json)$id
  cdir <- file.path(
    dir,
    sanitize_scope("chat"),
    sanitize_scope("u1"),
    conv_id
  )
  dir.create(cdir, recursive = TRUE, showWarnings = FALSE)
  for (name in names(case$files)) {
    writeLines(case$files[[name]], file.path(cdir, name))
  }
  list(
    store = FileConversationStore$new(dir = dir),
    partition = conversation_partition("chat", "u1"),
    id = conv_id,
    cdir = cdir
  )
}

d2_expected_display <- function(case) {
  vapply(
    case$expect$display,
    function(expected) expected$content,
    character(1)
  )
}

d2_collect_lossy_warnings <- function(code) {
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

d2_expect_no_lossy_warnings <- function(code) {
  expect_length(d2_collect_lossy_warnings(code), 0L)
}

test_that("A bookmark pointer restores its node at boot in every mode", {
  # Each restore mode boots from a fresh producer session: a boot's
  # continuation and teardown writes land in the shared store directory,
  # so the iterations must not see each other's conversations.
  for (mode in c("none", "browser", "url")) {
    fx <- bk_produce("branch", stamp = TRUE)
    # The stamp froze the non-latest sibling while the stored leaf moved
    # on.
    expect_identical(
      fx$stamp$values$chat_history_exchange_pointer,
      list(conversation_id = fx$id, node_id = "n_0002")
    )
    before <- bk_parsed(fx, fx$id)
    expect_identical(before@active_leaf, "n_0003")
    expected_context <- lapply(
      hist_v2_resolve_turns(before, "n_0002"),
      hist_v2_canonical_turn_json
    )
    fx$store$puts <- 0L
    restored_values <- NULL
    seen <- new.env(parent = emptyenv())
    boot <- bk_restore_session(fx$stamp$values)
    with_hist_v2_chat(
      bk_seen_client(seen),
      fx$store,
      restore_mode = mode,
      session = boot$session,
      {
        owner <- resolve_history_owner(session, "chat")
        # The values dispatch of the boot restore is still queued:
        # register before the first flush, then let it fire.
        chat$history$on_restore(function(values) {
          restored_values <<- values
        })
        if (mode == "browser") {
          session$setInputs(chat_history_current_id = "decoy-id")
        } else if (mode == "url") {
          session$setInputs(chat_history_url_id = "decoy-id")
        } else {
          session$flushReact()
        }

        # Same conversation, same selected node; the browser/url input
        # value never ran (the pointer supersedes it).
        expect_identical(owner$record@id, fx$id)
        expect_identical(owner$record@active_leaf, "n_0002")
        expect_identical(
          bk_displayed(spy),
          c("X", "echo: X", "B", "echo: B")
        )
        expect_identical(restored_values, list(setting = "two"))
        expect_identical(
          lapply(
            get_turns_recorded(owner$get_client()),
            hist_v2_canonical_turn_json
          ),
          expected_context
        )
        # The moved selection is persisted once, after the restore.
        expect_identical(fx$store$puts, 1L)
        expect_identical(bk_parsed(fx, fx$id)@active_leaf, "n_0002")

        # A following provider call sees the restored node's context.
        spy$messages <- list()
        seen$turns <- NULL
        bk_send(owner, session, "after restore", 4L)
        expect_identical(seen$turns, expected_context)
      }
    )
  }
})

test_that("A namespaced stamp restores its node in a module", {
  fx <- bk_produce("branch", stamp = TRUE)
  # The module boot namespaces its chat id, so the fixture's record
  # must also exist under the module's partition for the module's owner to
  # find it. (The `puts` counter below is reset, so this copy is not part
  # of the test's write assertions.)
  fx$store$put(
    conversation_partition("mod-chat", "u1"),
    fx$store$get(conversation_partition("chat", "u1"), fx$id)
  )
  client <- deterministic_chat(reply_for = bk_reply)
  root_session <- shiny::MockShinySession$new()
  mod_session <- root_session$makeScope("mod")
  # Module onBookmark values are namespaced with session$ns() on write, and
  # restoreContext is the root context, so the stamp key arrives namespaced.
  root_session$restoreContext <- list(
    active = TRUE,
    values = stats::setNames(
      list(fx$stamp$values$chat_history_exchange_pointer),
      mod_session$ns("chat_history_exchange_pointer")
    )
  )
  # bk_displayed() reads spy$messages, so the capture is the same
  # env-based shape with_hist_v2_chat() uses.
  spy <- new.env(parent = emptyenv())
  spy$messages <- list()
  server <- function(input, output, session) {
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
        store = fx$store,
        scope = "u1",
        title = NULL,
        restore_mode = "browser"
      ),
      session = mod_session
    )
  }
  fx$store$puts <- 0L
  shiny::testServer(server, session = root_session, {
    session$flushReact()
    owner <- resolve_history_owner(mod_session, "chat")
    expect_identical(owner$record@id, fx$id)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(
      bk_displayed(spy),
      c("X", "echo: X", "B", "echo: B")
    )
    # The restored node's turns are on the module's client. The fixture
    # holds two on-disk copies of the record (the module re-seed), so read
    # the module's partition.
    expect_identical(
      lapply(get_turns_recorded(client), hist_v2_canonical_turn_json),
      lapply(
        hist_v2_resolve_turns(
          bk_parsed(
            fx,
            fx$id,
            partition = conversation_partition("mod-chat", "u1")
          ),
          "n_0002"
        ),
        hist_v2_canonical_turn_json
      )
    )
    expect_identical(fx$store$puts, 1L)
  })
})

test_that("A legacy stamp opens a v1 record at its active leaf", {
  case <- d2_case("r_0_5_0")
  dir <- withr::local_tempdir()
  fx <- d2_v1_fixture(case, dir)
  expect_identical(fx$store$get(fx$partition, fx$id)$schema_version, 1L)

  restored_values <- NULL
  boot <- bk_restore_session(list(chat_history_conversation_id = fx$id))
  stamp <- bk_stamp_state()
  d2_expect_no_lossy_warnings(function() {
    with_hist_v2_chat(
      deterministic_chat(reply_for = bk_reply),
      fx$store,
      restore_mode = "none",
      session = boot$session,
      {
        owner <- resolve_history_owner(session, "chat")
        # The legacy stamp carries no node: the imported record's active
        # leaf decides.
        expect_identical(owner$record@id, fx$id)
        expect_identical(owner$record@active_leaf, "n_0004")
        expect_identical(
          bk_displayed(spy),
          d2_expected_display(case)
        )
        chat$history$on_restore(function(values) {
          restored_values <<- values
        })
        session$flushReact()
        expect_identical(restored_values, list(theme = "dark"))

        # The read upgraded in memory only: nothing is written yet.
        expect_identical(
          fx$store$get(fx$partition, fx$id)$schema_version,
          1L
        )
        expect_setequal(
          list.files(fx$cdir),
          c("record.json", "turns.jsonl", "ui.jsonl")
        )

        # Continue: the publish upgrades the directory to schema 2.
        bk_send(owner, session, "one more", 3L)
        expect_identical(
          fx$store$get(fx$partition, fx$id)$schema_version,
          2L
        )
        expect_setequal(list.files(fx$cdir), "record.json")

        # This session stamps a v2 pointer now (the record is v2 and this
        # view is writable).
        hist_v2_stamp_bookmark_pointer(
          owner,
          "chat_history_exchange_pointer",
          stamp
        )
        expect_identical(
          stamp$values$chat_history_exchange_pointer$conversation_id,
          fx$id
        )
        expect_identical(
          stamp$values$chat_history_exchange_pointer$node_id,
          owner$record@active_leaf
        )
      }
    )
  })

  # Reopen in a fresh session from that v2 stamp: the continuation is
  # there and the import warning cannot fire (the record is v2 now).
  reopened <- bk_restore_session(stamp$values)
  expected_display <- c(
    d2_expected_display(case),
    "one more",
    "echo: one more"
  )
  d2_expect_no_lossy_warnings(function() {
    with_hist_v2_chat(
      deterministic_chat(reply_for = bk_reply),
      FileConversationStore$new(dir = dir),
      restore_mode = "none",
      session = reopened$session,
      {
        owner <- resolve_history_owner(session, "chat")
        expect_identical(owner$record@id, fx$id)
        expect_identical(
          owner$record@active_leaf,
          stamp$values$chat_history_exchange_pointer$node_id
        )
        expect_identical(bk_displayed(spy), expected_display)
      }
    )
  })
})

# --- Invalid or unusable stamps fail loudly, no fallback ------------------

test_that("A malformed stamp fails loudly with no fallback", {
  fx <- bk_produce("branch")
  partition <- conversation_partition("chat", "u1")
  # A valid decoy conversation the browser input offers: a fallback bug
  # would restore it instead of leaving the chat empty.
  decoy <- hist_v2_detach_record(new_hist_v2_record("Live"))
  fx$store$put(partition, decoy)

  cases <- list(
    list(
      name = "malformed v2 pointer",
      values = list(
        chat_history_exchange_pointer = list(conversation_id = fx$id)
      ),
      message = "Bookmark pointer is invalid."
    ),
    list(
      name = "malformed legacy stamp",
      values = list(chat_history_conversation_id = 1),
      message = "Bookmark pointer is invalid."
    ),
    list(
      name = "invalid v2 pointer wins over a valid legacy stamp",
      values = list(
        chat_history_exchange_pointer = "not a pointer",
        chat_history_conversation_id = fx$id
      ),
      message = "Bookmark pointer is invalid."
    ),
    list(
      name = "unknown conversation id",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = "missing-conversation",
          node_id = "n_0001"
        )
      ),
      message = "Bookmark conversation is unavailable."
    ),
    list(
      name = "unknown node",
      values = list(
        chat_history_exchange_pointer = list(
          conversation_id = fx$id,
          node_id = "n_9999"
        )
      ),
      message = paste0(
        "The saved conversation position 'n_9999' does not exist or is ",
        "not a restorable position."
      )
    )
  )

  for (case in cases) {
    notifications <- list()
    local_mocked_bindings(notify_error = function(title, condition) {
      notifications[[length(notifications) + 1L]] <<- list(
        title = title,
        message = conditionMessage(condition)
      )
    })
    fx$store$puts <- 0L
    boot <- bk_restore_session(case$values)
    with_hist_v2_chat(
      fx$client,
      fx$store,
      restore_mode = "browser",
      session = boot$session,
      {
        owner <- resolve_history_owner(session, "chat")
        # Exactly one error notification, an empty chat.
        expect_identical(length(notifications), 1L, label = case$name)
        expect_identical(
          notifications[[1]]$title,
          "Could not load conversation",
          label = case$name
        )
        expect_identical(
          notifications[[1]]$message,
          case$message,
          label = case$name
        )
        expect_null(owner$record, label = case$name)
        # The browser input is ignored: the bookmark decision superseded
        # it, so its effect never ran and nothing was restored or written.
        session$setInputs(chat_history_current_id = decoy$id)
        expect_null(owner$record, label = case$name)
        expect_identical(length(notifications), 1L, label = case$name)
        expect_identical(fx$store$puts, 0L, label = case$name)
        expect_identical(bk_displayed(spy), character(0), label = case$name)
      }
    )
    # The failed boot left every stored byte alone.
    expect_identical(
      hist_v2_record_from_list(fx$store$get(partition, fx$id))@active_leaf,
      "n_0003",
      label = case$name
    )
    expect_identical(
      hist_v2_record_from_list(fx$store$get(partition, decoy$id))@id,
      decoy$id,
      label = case$name
    )
  }
})

test_that("A node that is not a position fails loudly at boot", {
  fx <- bk_produce("branch")
  partition <- conversation_partition("chat", "u1")
  # A node that exists but is neither a valid checkpoint nor a known
  # not-sent position is never selectable.
  record <- hist_v2_record_from_list(fx$store$get(partition, fx$id))
  record <- hist_v2_finish_exchange(
    record,
    "n_0002",
    "error",
    HIST_V2_ERROR_GENERIC
  )
  record@nodes$n_0002@checkpoint <- "candidate"
  fx$store$put(partition, hist_v2_detach_record(record))
  fx$store$puts <- 0L

  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications[[length(notifications) + 1L]] <<- list(
      title = title,
      message = conditionMessage(condition)
    )
  })
  boot <- bk_restore_session(list(
    chat_history_exchange_pointer = list(
      conversation_id = fx$id,
      node_id = "n_0002"
    )
  ))
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "browser",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_length(notifications, 1L)
      expect_identical(notifications[[1]]$title, "Could not load conversation")
      expect_identical(
        notifications[[1]]$message,
        paste0(
          "The saved conversation position 'n_0002' does not exist or ",
          "is not a restorable position."
        )
      )
      expect_null(owner$record)
      session$setInputs(chat_history_current_id = fx$id)
      expect_null(owner$record)
      expect_identical(fx$store$puts, 0L)
      # The chat is writable: a new conversation starts on input.
      bk_send(owner, session, "fresh", 1L)
      expect_false(identical(owner$record@id, fx$id))
      expect_identical(owner$record@active_leaf, "n_0001")
    }
  )
})

# A custom ConversationStore holding one plain list (the bytes a
# JSON-backed custom store would persist), whose put() always fails and
# counts every attempt -- the failing ones too -- so a test can prove a
# recovery never asks the still-failing store for another write.
BkV1FailStore <- R6::R6Class(
  "BkV1FailStore",
  inherit = ConversationStore,
  public = list(
    record = NULL,
    puts = 0L,
    initialize = function(record) {
      self$record <- record
      invisible(self)
    },
    list = function(partition) {
      list(list(
        id = self$record$id,
        title = as.character(self$record$title %||% self$record$id),
        created_at = as.character(self$record$created_at %||% ""),
        updated_at = as.character(self$record$updated_at %||% ""),
        size_bytes = 0
      ))
    },
    get = function(partition, id) {
      if (identical(id, self$record$id)) self$record
    },
    put = function(partition, record) {
      self$puts <- self$puts + 1L
      rlang::abort("injected put failure")
    },
    delete = function(partition, id) invisible(NULL)
  )
)

# A released v1 regenerate record (one input, two response siblings),
# the plain list a custom store's get() hands back -- imported on read, so
# the imported tree is n_0000 with sibling pair exchanges n_0002 ("First
# try") and n_0003 ("Regenerated"), stored leaf n_0003. The v1 record
# carries no system prompt.
bk_v1_regenerate <- function(id = "c_v1") {
  text_turn <- function(role, content) {
    list(
      class = if (identical(role, "user")) {
        "ellmer::UserTurn"
      } else {
        "ellmer::AssistantTurn"
      },
      version = 1,
      props = list(
        contents = list(list(
          class = "ellmer::ContentText",
          version = 1,
          props = list(text = content)
        ))
      )
    )
  }
  versioned_ui <- function(role, content) {
    list(
      version = 1L,
      role = role,
      segments = list(list(content = content, content_type = "markdown"))
    )
  }
  node <- function(parent, children, role, content, selected_child = NULL) {
    list(
      parent = parent,
      children = as.list(children),
      turns = list(text_turn(role, content)),
      ui = list(versioned_ui(role, content)),
      selected_child = selected_child
    )
  }
  list(
    schema_version = 1L,
    id = id,
    title = "Regenerated",
    title_source = NULL,
    response_count = 2L,
    created_at = "2026-10-15T12:00:00Z",
    updated_at = "2026-10-15T12:01:00Z",
    client_info = list(),
    current_leaf = "n_0003",
    nodes = list(
      n_0001 = node(
        NULL,
        c("n_0002", "n_0003"),
        "user",
        "Hello",
        selected_child = "n_0003"
      ),
      n_0002 = node("n_0001", character(0), "assistant", "First try"),
      n_0003 = node("n_0001", character(0), "assistant", "Regenerated")
    ),
    values = list(),
    bookmark_state_id = NULL
  )
}

test_that("A failed publish of the boot selection resets the chat", {
  # A one-shot put failure: the boot restore applies the moved selection
  # in memory and on screen, and only its publish fails (a restore that
  # fails late, unlike the early validation failures above).
  store <- R6::R6Class(
    "FailOnceStore",
    inherit = InMemoryConversationStore,
    public = list(
      fail_once = FALSE,
      put = function(partition, record) {
        if (isTRUE(self$fail_once)) {
          self$fail_once <- FALSE
          rlang::abort("injected put failure")
        }
        super$put(partition, record)
      }
    )
  )$new()
  fx <- bk_produce("branch", stamp = TRUE, store = store)
  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications[[length(notifications) + 1L]] <<- list(
      title = title,
      message = conditionMessage(condition)
    )
  })
  boot <- bk_restore_session(fx$stamp$values)
  store$fail_once <- TRUE
  with_hist_v2_chat(
    deterministic_chat(reply_for = bk_reply),
    store,
    restore_mode = "browser",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      # Exactly one notification for the failed publish.
      expect_length(notifications, 1L)
      expect_identical(
        notifications[[1]]$title,
        "Could not load conversation"
      )
      expect_identical(notifications[[1]]$message, "injected put failure")
      # The handler reset the already-applied record: an empty writable
      # chat, cleared on screen, and the browser input never ran.
      expect_null(owner$record)
      cleared <- vapply(
        wire_actions(spy),
        function(action) identical(action$type, "clear"),
        logical(1)
      )
      expect_true(any(cleared))
      session$setInputs(chat_history_current_id = fx$id)
      expect_null(owner$record)
      expect_length(notifications, 1L)
      # Writable: a new conversation starts on input.
      bk_send(owner, session, "fresh", 1L)
      expect_identical(owner$record@active_leaf, "n_0001")
    }
  )
})

test_that("A still-failing store never keeps the failed restore", {
  # The other side of the one-shot failure: a store whose put() keeps
  # failing. The record is a released v1 conversation (a regenerate: two
  # sibling responses share one input) opened by a v2 pointer at the
  # sibling that is not the stored leaf, so the restore's moved-selection
  # publish fails late -- the record is already in memory and on screen.
  # The v1 import carries no system prompt entry, so the app's own prompt
  # makes the live capture differ from the record: a recovery routed
  # through a save (new_chat()) would ask the still-failing store for a
  # second put, swallow that error, and keep the record in memory while
  # the client is told there is no active conversation. The recovery
  # resets without saving.
  store <- BkV1FailStore$new(bk_v1_regenerate())
  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications[[length(notifications) + 1L]] <<- list(
      title = title,
      message = conditionMessage(condition)
    )
  })
  boot <- bk_restore_session(list(
    chat_history_exchange_pointer = list(
      conversation_id = "c_v1",
      node_id = "n_0002"
    )
  ))
  with_hist_v2_chat(
    deterministic_chat(
      system_prompt = "You are a test assistant.",
      reply_for = bk_reply
    ),
    store,
    restore_mode = "browser",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      # One notification for the failed publish, and only that.
      expect_length(notifications, 1L)
      expect_identical(
        notifications[[1]]$title,
        "Could not load conversation"
      )
      expect_identical(notifications[[1]]$message, "injected put failure")
      # The applied record was discarded: an empty chat, cleared on
      # screen, and the browser input superseded.
      expect_null(owner$record)
      cleared <- vapply(
        wire_actions(spy),
        function(action) identical(action$type, "clear"),
        logical(1)
      )
      expect_true(any(cleared))
      session$setInputs(chat_history_current_id = "c_v1")
      expect_null(owner$record)
      expect_length(notifications, 1L)
      # The recovery never asked the store for another write: only the
      # restore's own publish was attempted, and the v1 record is still
      # the stored bytes.
      expect_identical(store$puts, 1L)
      expect_identical(store$record$schema_version, 1L)
    }
  )
})

test_that("An interrupted record opened by pointer stays a read-only view", {
  fx <- bk_produce("stopped")
  bytes <- bk_bytes(fx, fx$id)
  # A stamp taken while the producer was healthy at its earlier position,
  # before the exchange that never settled: the pointer names a parent
  # position, so the boot restore really reaches the moved-selection
  # publish path, which must stay blocked for a viewer.
  boot <- bk_restore_session(
    list(
      chat_history_exchange_pointer = list(
        conversation_id = fx$id,
        node_id = "n_0001"
      )
    ),
    server = TRUE
  )
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "browser",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      # The unresolved record opens as an isolated read-only view at the
      # pointed position.
      expect_identical(owner$record@id, fx$id)
      expect_identical(owner$record@active_leaf, "n_0001")
      expect_identical(bk_displayed(spy), c("X", "echo: X"))

      # A bookmark taken from this viewer carries no pointer.
      state <- bk_stamp_state()
      for (fun in boot$calls$funs) {
        fun(state)
      }
      expect_identical(state$values, list())

      # The pointer is never persisted and the source stays untouched.
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)
      expect_error(
        owner$rename(fx$id, "renamed"),
        class = "shinychat_history_rejected"
      )
      expect_error(
        owner$delete(fx$id),
        class = "shinychat_history_rejected"
      )
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)

      # The browser input stays superseded even for a viewer.
      session$setInputs(chat_history_current_id = fx$id)
      expect_identical(owner$record@active_leaf, "n_0001")
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)
    }
  )
})

# --- No bookmark decision means the input path is unchanged ---------------

test_that("Without a stamp the browser input still decides", {
  fx <- bk_produce("branch")
  boot <- bk_restore_session(list(unrelated_key = "x"))
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "browser",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$record)
      # An active restore context without this chat's keys leaves the
      # input-bound restore effect in place.
      session$setInputs(chat_history_current_id = fx$id)
      expect_identical(owner$record@id, fx$id)
      expect_identical(owner$record@active_leaf, "n_0003")
    }
  )
})

test_that("A legacy stamp on an interrupted record opens the read-only view", {
  fx <- bk_produce("stopped")
  bytes <- bk_bytes(fx, fx$id)
  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications[[length(notifications) + 1L]] <<- title
  })
  boot <- bk_restore_session(list(chat_history_conversation_id = fx$id))
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "none",
    session = boot$session,
    {
      owner <- resolve_history_owner(session, "chat")
      # The legacy stamp carries no node, so the interrupted record opens
      # at its isolated view's coherent leaf -- the same read-only view
      # the browser/url input path opens, not an error.
      expect_length(notifications, 0L)
      expect_identical(owner$record@id, fx$id)
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(bk_displayed(spy), c("X", "echo: X", "B", "echo: B"))
      # The viewer gate holds as for a pointer.
      expect_null(owner$bookmark_pointer())
      expect_identical(fx$store$puts, 0L)
      expect_identical(bk_bytes(fx, fx$id), bytes)
    }
  )
})

# --- Server bookmark state-directory cleanup -------------------------------

# Moved from test-chat_history.R with delete_bookmark_state() itself:
# the state directories a settled v2 bookmark mints are removed
# the same way, under the Shiny appDir and a legacy bookmarkSaveDir.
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
