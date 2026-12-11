# Interrupted sources: a record whose active leaf is neither a valid
# checkpoint, a not-sent position nor a finished (`ok` or `error`) exchange
# whose capture failed (a Stop, a crash, a producer still running elsewhere) is
# shown through an in-memory view at its coherent ancestor, and no path of this session writes it back. Every
# scenario starts from a record a real producer session wrote to a real
# FileConversationStore and asserts on the parsed file.

CountingStore <- R6::R6Class(
  "CountingStore",
  inherit = FileConversationStore,
  public = list(
    puts = 0L,
    deletes = 0L,
    put = function(partition, record) {
      self$puts <- self$puts + 1L
      super$put(partition, record)
    },
    delete = function(partition, id) {
      self$deletes <- self$deletes + 1L
      super$delete(partition, id)
    }
  )
)

# `hold` makes the next stream wait for `release`, `fail_provider` makes the
# stream fail after its reply, `fail_save` makes `on_save`
# raise (`fail_after` raises only once `on_save` has run that many times), and
# `label` is the value `on_save` records.
ri_fixture <- function() {
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- CountingStore$new(dir = fx$dir)
  fx$provider <- 0L
  fx$hold <- FALSE
  fx$release <- NULL
  fx$label <- "x"
  fx$fail_save <- FALSE
  fx$fail_provider <- FALSE
  fx$fail_after <- NULL
  fx$saves <- 0L
  fx$restore_calls <- 0L
  fx$values <- NULL
  fx$client <- ri_client(fx)
  fx
}

ri_client <- function(fx) {
  deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      paste0("echo: ", prompt[[1]])
    },
    tail_for = function(seq) {
      if (isTRUE(fx$fail_provider)) {
        stop("provider failed")
      } else if (isTRUE(fx$hold)) {
        promises::promise(function(resolve, reject) fx$release <- resolve)
      } else {
        ""
      }
    }
  )
}

ri_callbacks <- function(fx, chat) {
  chat$history$on_restore(function(values) {
    fx$restore_calls <- fx$restore_calls + 1L
    fx$values <- values
  })
  chat$history$on_save(function(values) {
    fx$saves <- fx$saves + 1L
    if (
      isTRUE(fx$fail_save) ||
        (!is.null(fx$fail_after) && fx$saves > fx$fail_after)
    ) {
      stop("save boom")
    }
    list(label = fx$label)
  })
}

ri_private <- function(owner) owner$.__enclos_env__$private

ri_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

ri_actions <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

ri_last <- function(spy, type) tail(ri_actions(spy, type), 1L)[[1]]

ri_displayed <- function(spy) {
  vapply(
    ri_actions(spy, "message"),
    function(x) x$message$segments[[1]]$content,
    ""
  )
}

ri_file <- function(fx, id) {
  files <- list.files(
    fx$dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  files <- files[grepl(id, files, fixed = TRUE)]
  stopifnot(length(files) == 1L)
  files
}

ri_bytes <- function(fx, id) {
  file <- ri_file(fx, id)
  readBin(file, "raw", n = file.info(file)$size)
}

ri_parsed <- function(fx, id) {
  hist_v2_record_from_list(
    jsonlite::fromJSON(ri_file(fx, id), simplifyVector = FALSE)
  )
}

ri_ids <- function(fx) {
  vapply(fx$store$list(conversation_partition("chat", "u1")), `[[`, "", "id")
}

ri_all_bytes <- function(fx) {
  lapply(rlang::set_names(ri_ids(fx)), function(id) ri_bytes(fx, id))
}

# Everything a viewer must leave alone: every file's bytes and the store's
# write and delete counts.
ri_snapshot <- function(fx) {
  list(
    files = ri_all_bytes(fx),
    puts = fx$store$puts,
    deletes = fx$store$deletes
  )
}

ri_quiet <- function(code) {
  withCallingHandlers(
    code,
    warning = function(w) invokeRestart("muffleWarning")
  )
}

ri_notifications <- function(env = parent.frame()) {
  seen <- new.env(parent = emptyenv())
  seen$text <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) {
      seen$text[[length(seen$text) + 1L]] <- ui
    },
    .package = "shiny",
    .env = env
  )
  seen
}

# Session one plays the producer and leaves the file behind:
# - "stopped": X (n_0001), B (n_0002) and a third input D (n_0003) whose
#   stream never finishes, so D stays pending.
# - "branch": X, B, an Edit of B (C, n_0003) and a held D (n_0004) under C.
# - "invalid": X, then B (n_0002) whose settlement `on_save` raises. With
#   `status = "error"` B's stream also fails after its partial reply.
# - "invalid_first": a first input B (n_0001) whose own settlement `on_save`
#   raises (and, for `status = "error"`, whose stream fails after its partial
#   reply); the empty root stays valid.
# - "root": a first input whose capture fails and whose stream never finishes.
# Returns the conversation ID.
ri_write <- function(fx, shape = "stopped", status = "ok") {
  id <- NULL
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    ri_quiet({
      if (shape == "invalid_first") {
        # Only B's own capture fails: an earlier root capture stays valid.
        fx$fail_after <- fx$saves + 1L
        fx$fail_provider <- identical(status, "error")
        owner$on_user_input("B")
        session$setInputs(chat_user_input = "B")
        wait_for(session, function() {
          identical(owner$record@nodes$n_0001@checkpoint, "invalid")
        })
        fx$fail_after <- NULL
        fx$fail_provider <- FALSE
      } else if (shape == "root") {
        fx$fail_save <- TRUE
        fx$hold <- TRUE
        owner$on_user_input("first")
        session$setInputs(chat_user_input = "first")
      } else {
        fx$label <- "x"
        ri_send(owner, session, "X", 1L)
        if (shape == "invalid") {
          fx$fail_save <- TRUE
          fx$fail_provider <- identical(status, "error")
          owner$on_user_input("B")
          session$setInputs(chat_user_input = "B")
          wait_for(session, function() {
            identical(owner$record@nodes$n_0002@checkpoint, "invalid")
          })
          fx$fail_provider <- FALSE
        } else {
          fx$label <- "b"
          ri_send(owner, session, "B", 2L)
          if (shape == "branch") {
            fx$label <- "c"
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
          }
          fx$label <- "d"
          fx$hold <- TRUE
          owner$on_user_input("D")
          session$setInputs(chat_user_input = "D")
          session$flushReact()
        }
      }
    })
    fx$hold <- FALSE
    id <<- owner$record@id
  })
  fx$provider <- 0L
  fx$fail_save <- FALSE
  fx$fail_provider <- FALSE
  fx$fail_after <- NULL
  fx$restore_calls <- 0L
  fx$values <- NULL
  fx$client <- ri_client(fx)
  id
}

# A fresh session over the same file. `code` runs with `owner` bound.
ri_session <- function(fx, code, ...) {
  code <- rlang::enquo(code)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    {
      ri_callbacks(fx, chat)
      owner <- resolve_history_owner(session, "chat")
      rlang::eval_tidy(
        code,
        data = list(
          session = session,
          spy = spy,
          chat = chat,
          owner = owner,
          partition = partition
        )
      )
    },
    ...
  )
}

ri_restore <- function(owner, session, id) {
  owner$restore(id)
  session$flushReact()
}

ri_edit <- function(session, id = "e1", index = 2L) {
  session$setInputs(
    chat_message_edit = list(
      index = index,
      content = "E",
      requestId = id,
      exchange_id = "n_0002"
    )
  )
}

ri_resubmit <- function(session, id = "r1", index = 2L, kind = "retry") {
  session$setInputs(
    chat_message_resubmit = list(index = index, kind = kind, requestId = id)
  )
}

# The correlated wire path: refused inputs answer `input_rejected` by ID.
ri_input <- function(owner, text, id) {
  owner$admit_wire_input(
    list(text = text, client_message_id = id),
    function(files) text
  )
}

# --- Pure helpers ---------------------------------------------------------

ri_node <- function(
  record,
  parent,
  status = "ok",
  checkpoint = "valid",
  text = "q"
) {
  record <- hist_v2_open_exchange(
    record,
    new_hist_v2_stored_message(
      "user",
      list(list(content = text, content_type = "markdown"))
    ),
    parent
  )
  id <- record@active_leaf
  node <- record@nodes[[id]]
  node@status <- status
  node@checkpoint <- checkpoint
  node@messages <- list(new_hist_v2_captured_message(
    "user",
    node@input@segments
  ))
  record@nodes[[id]] <- node
  record
}

test_that("the unresolved predicate, coherent leaf and isolated view are pure", {
  record <- new_hist_v2_record("t")
  root <- hist_v2_root_id(record)
  record <- ri_node(record, root) # n_0001 valid
  record <- ri_node(record, "n_0001") # n_0002 valid
  record <- ri_node(record, "n_0001", "pending", "candidate") # n_0003
  record <- ri_node(record, "n_0003") # n_0004 valid under a pending parent
  record <- ri_node(record, "n_0002", "pending", "candidate") # n_0005
  record <- ri_node(record, "n_0002", "error", "invalid") # n_0006
  record@nodes$n_0006@not_sent <- TRUE
  record <- ri_node(record, "n_0002", "ok", "invalid") # n_0007
  record <- ri_node(record, "n_0002", "error", "invalid") # n_0008
  record <- ri_node(record, "n_0002", "error", "invalid") # n_0009, inputless
  record@nodes$n_0009@input <- NULL

  expect_false(hist_v2_record_requires_isolation(hist_v2_set_active_leaf(
    record,
    "n_0002"
  )))
  expect_false(hist_v2_record_requires_isolation(hist_v2_set_active_leaf(
    record,
    "n_0006"
  )))
  # A finished `ok` or `error` leaf with input whose capture failed is
  # selectable (shinychat#5c5j, #wsxa).
  for (leaf in c("n_0007", "n_0008")) {
    expect_false(hist_v2_record_requires_isolation(hist_v2_set_active_leaf(
      record,
      leaf
    )))
  }
  # Pending, candidate and inputless invalid leaves still isolate.
  for (leaf in c("n_0003", "n_0005", "n_0009")) {
    expect_true(hist_v2_record_requires_isolation(hist_v2_set_active_leaf(
      record,
      leaf
    )))
  }
  expect_identical(hist_v2_nearest_restorable(record, "n_0005"), "n_0002")
  expect_identical(hist_v2_nearest_restorable(record, "n_0006"), "n_0006")
  expect_identical(hist_v2_nearest_restorable(record, "n_0003"), "n_0001")

  record <- hist_v2_set_active_leaf(record, "n_0005")
  before <- hist_v2_record_to_list(record)
  view <- hist_v2_isolated_view(record)
  # The source is untouched; only the view is pruned.
  expect_identical(hist_v2_record_to_list(record), before)
  expect_setequal(
    names(view@nodes),
    c(root, "n_0001", "n_0002", "n_0003", "n_0004", "n_0006")
  )
  expect_identical(view@active_leaf, "n_0002")
  expect_identical(view@nodes$n_0002@children, "n_0006")
  expect_null(view@nodes$n_0002@selected_child)
  # A pending ancestor of a kept position stays structural, without messages.
  expect_length(view@nodes$n_0003@messages, 0L)
  expect_length(record@nodes$n_0003@messages, 1L)
  expect_identical(view@nodes$n_0001@children, c("n_0002", "n_0003"))
  expect_identical(
    names(hist_v2_checkpoint_siblings(view, "n_0002")),
    c("n_0002", "n_0003")
  )

  # A record with nothing coherent restores the root alone.
  only_root <- new_hist_v2_record("t")
  only_root <- ri_node(only_root, root, "pending", "candidate")
  only_root@nodes[[root]]@checkpoint <- "invalid"
  expect_true(hist_v2_record_requires_isolation(only_root))
  empty <- hist_v2_isolated_view(only_root)
  expect_identical(names(empty@nodes), root)
  expect_identical(empty@active_leaf, root)
  expect_length(empty@nodes[[root]]@children, 0L)
})

test_that("A stopped stream reloads as an interrupted viewer at its checkpoint", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  stored <- ri_parsed(fx, id)
  expect_identical(stored@nodes$n_0004@status, "pending")
  expect_true(hist_v2_record_requires_isolation(stored))
  before <- ri_snapshot(fx)
  seen <- ri_notifications()

  ri_session(fx, {
    spy$messages <- list()
    ri_restore(owner, session, id)

    # The earlier checkpoint is shown, not the stopped exchange.
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(ri_displayed(spy), c("X", "echo: X", "C", "echo: C"))
    update <- ri_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "interrupted")
    expect_false(update$active_can_resubmit)
    expect_identical(fx$restore_calls, 1L)
    expect_identical(fx$values, list(label = "c"))
    metadata <- ri_last(spy, "update_exchange_metadata")$data
    expect_identical(metadata[["2"]]$status, "ok")
    expect_true(metadata[["2"]]$parent_editable)
    expect_false(metadata[["2"]]$retryable)
    expect_equal(
      ri_last(spy, "update_siblings")$data[["2"]],
      list(index = 1L, total = 2L)
    )

    # Input is refused before any provider call.
    expect_error(owner$on_user_input("follow up"), "interrupted conversation")
    spy$messages <- list()
    expect_warning(
      expect_null(ri_input(owner, "follow up", "m1")),
      "Could not send"
    )
    expect_identical(
      ri_actions(spy, "input_rejected"),
      list(list(type = "input_rejected", id = "m1"))
    )
    expect_length(ri_actions(spy, "input_received"), 0L)
    expect_identical(fx$provider, 0L)

    # Edit and Retry are refused read_only before staging anything.
    spy$messages <- list()
    expect_warning(
      ri_edit(session, "e1"),
      "Could not edit the saved message"
    )
    expect_warning(
      ri_resubmit(session, "r1"),
      "Could not retry the saved message"
    )
    rejected <- ri_actions(spy, "history_transition_rejected")
    expect_length(rejected, 2L)
    for (action in rejected) {
      expect_match(action$reason, "read-only")
    }
    expect_identical(fx$provider, 0L)
    expect_identical(owner$record@active_leaf, "n_0003")

    # Sibling browsing among kept positions is display-only.
    puts <- fx$store$puts
    expect_true(owner$navigate(2L, "prev", "p1"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(tail(ri_displayed(spy), 2L), c("B", "echo: B"))
    expect_true(ri_private(owner)$isolated)
    expect_equal(
      ri_last(spy, "update_siblings")$data[["2"]],
      list(index = 0L, total = 2L)
    )
    expect_true(owner$navigate(2L, "next", "p2"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(fx$store$puts, puts)
    expect_identical(fx$restore_calls, 3L)

    owner$save()
    owner$save_on_disconnect()
    expect_identical(ri_snapshot(fx), before)
  })
  # The session has ended (disconnect included): nothing was ever written.
  expect_identical(ri_snapshot(fx), before)
  expect_identical(ri_bytes(fx, id), before$files[[id]])
  expect_identical(fx$provider, 0L)
})

test_that("An interrupted record with no checkpoint restores an empty view", {
  fx <- ri_fixture()
  id <- ri_write(fx, "root")
  stored <- ri_parsed(fx, id)
  expect_identical(stored@active_leaf, "n_0001")
  expect_true(hist_v2_record_requires_isolation(stored))
  before <- ri_snapshot(fx)

  ri_session(fx, {
    spy$messages <- list()
    ri_restore(owner, session, id)
    expect_identical(owner$record@active_leaf, "n_0000")
    expect_length(ri_actions(spy, "message"), 0L)
    update <- ri_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "interrupted")
    expect_false(update$active_can_resubmit)
    expect_error(owner$on_user_input("again"), "interrupted conversation")
  })
  expect_identical(ri_snapshot(fx), before)
})

# A finished `ok` or `error` exchange whose capture failed is a selectable
# position, like a not-sent one (shinychat#5c5j, #wsxa): it reloads selected and
# visible, without isolation or `on_restore`, denies typed follow-up and offers
# Retry through its valid parent. Mirrors Python's
# test_stored_invalid_leaf_restores_selectable_and_retries_from_parent.
for (status in c("ok", "error")) {
  for (shape in c("invalid", "invalid_first")) {
    local({
      status <- status
      shape <- shape
      test_that(
        paste0(
          "A stored ",
          status,
          " + invalid leaf reloads selectable and retries (",
          shape,
          ")"
        ),
        {
          fx <- ri_fixture()
          seen <- ri_notifications()
          id <- ri_write(fx, shape, status)
          leaf <- if (shape == "invalid") "n_0002" else "n_0001"
          parent <- if (shape == "invalid") "n_0001" else NULL
          index <- if (shape == "invalid") 2L else 0L
          stored <- ri_parsed(fx, id)
          expect_identical(stored@active_leaf, leaf)
          expect_identical(stored@nodes[[leaf]]@checkpoint, "invalid")
          expect_identical(stored@nodes[[leaf]]@status, status)
          expect_null(stored@nodes[[leaf]]@not_sent)
          root <- hist_v2_root_id(stored)
          expect_identical(stored@nodes[[root]]@checkpoint, "valid")
          denied <- stored@nodes[[leaf]]

          ri_session(fx, {
            spy$messages <- list()
            ri_restore(owner, session, id)
            expect_identical(owner$record@active_leaf, leaf)
            expect_false(ri_private(owner)$isolated)
            expect_null(ri_private(owner)$restriction)
            displayed <- if (shape == "invalid") {
              c("X", "echo: X", "B", "echo: B")
            } else {
              c("B", "echo: B")
            }
            expect_identical(ri_displayed(spy), displayed)
            # Restoring the invalid leaf never runs `on_restore`.
            session$flushReact()
            expect_identical(fx$restore_calls, 0L)
            update <- ri_last(spy, "history_update")
            expect_true(update$active_read_only)
            expect_null(update$active_read_only_reason)
            expect_true(update$active_can_resubmit)
            row <- ri_last(spy, "update_exchange_metadata")$data[[as.character(
              index
            )]]
            expect_true(row$follow_up_denied)
            expect_true(row$retryable)
            expect_true(row$parent_editable)

            # Ordinary typed follow-up from the restored leaf is refused.
            expect_error(owner$on_user_input("follow up"), "Cannot continue")
            expect_identical(fx$provider, 0L)

            ri_resubmit(session, "retry-fresh", index = index)
            wait_for(session, function() {
              !identical(owner$record@active_leaf, leaf) &&
                identical(
                  owner$record@nodes[[owner$record@active_leaf]]@status,
                  "ok"
                )
            })
            expect_identical(fx$provider, 1L)
            attempt <- owner$record@nodes[[owner$record@active_leaf]]
            expect_identical(attempt@parent_id, parent %||% root)
            expect_identical(attempt@checkpoint, "valid")
            expect_identical(owner$record@nodes[[leaf]], denied)
            expect_false(ri_last(spy, "history_update")$active_read_only)
          })
          # The source now holds both siblings; the denied branch is kept.
          stored <- ri_parsed(fx, id)
          expect_identical(stored@nodes[[leaf]], denied)
          expect_false(identical(stored@active_leaf, leaf))
        }
      )
    })
  }
}

for (status in c("ok", "error")) {
  local({
    status <- status
    test_that(
      paste0(
        "A bookmark pointer may select a stored ",
        status,
        " + invalid leaf"
      ),
      {
        fx <- ri_fixture()
        id <- ri_write(fx, "invalid", status)
        ri_session(fx, {
          owner$restore_pointer(id, "n_0002")
          session$flushReact()
          expect_identical(owner$record@active_leaf, "n_0002")
          expect_false(ri_private(owner)$isolated)
          expect_identical(fx$restore_calls, 0L)
        })
      }
    )
  })
}

# Mirrors Python's test_bookmark_to_denied_leaf_in_unresolved_record_is_refused
# (roborev 2802): the isolated view of an unresolved source drops invalid-only
# branches, so a pointer naming one aborts rather than landing elsewhere. This
# also holds when the denied leaf survives in the view as the ancestor of a
# checkpoint.
for (status in c("ok", "error")) {
  for (with_child in c(FALSE, TRUE)) {
    local({
      status <- status
      with_child <- with_child
      test_that(
        paste0(
          "A bookmark to a stored ",
          status,
          " + invalid leaf in an unresolved record is refused",
          if (with_child) " (ancestor of a checkpoint)"
        ),
        {
          fx <- ri_fixture()
          id <- ri_write(fx, "invalid", status)
          partition <- conversation_partition("chat", "u1")
          raw <- fx$store$get(partition, id)
          # A pending sibling of the denied leaf, selected: the source is
          # unresolved while n_0002 stays a stored invalid input leaf.
          sibling <- raw$nodes$n_0002
          sibling$status <- "pending"
          sibling$checkpoint <- "candidate"
          sibling$state <- structure(list(), names = character())
          raw$nodes$n_0003 <- sibling
          raw$nodes$n_0001$children <- c(raw$nodes$n_0001$children, "n_0003")
          raw$nodes$n_0001$selected_child <- "n_0003"
          raw$active_leaf <- "n_0003"
          raw$next_node_seq <- 4L
          if (with_child) {
            # A valid child keeps the denied node in the isolated view.
            child <- raw$nodes$n_0001
            child$parent_id <- "n_0002"
            child$children <- list()
            child$selected_child <- NULL
            raw$nodes$n_0004 <- child
            raw$nodes$n_0002$children <- list("n_0004")
            raw$next_node_seq <- 5L
          }
          fx$store$put(partition, raw)
          before <- ri_snapshot(fx)
          ri_session(fx, {
            expect_error(
              owner$restore_pointer(id, "n_0002"),
              class = "shinychat_error_invalid_record"
            )
          })
          expect_identical(ri_snapshot(fx), before)
        }
      )
    })
  }
}

test_that("New chat from an interrupted root-only view starts a normal chat", {
  fx <- ri_fixture()
  id <- ri_write(fx, "root")
  before <- ri_snapshot(fx)
  ri_session(fx, {
    ri_restore(owner, session, id)
    expect_true(ri_private(owner)$isolated)
    owner$new_chat()
    expect_null(owner$record)
    expect_false(ri_private(owner)$isolated)
    expect_identical(ri_snapshot(fx), before)

    ri_send(owner, session, "fresh", 1L)
    expect_identical(fx$provider, 1L)
    expect_false(identical(owner$record@id, id))
    update <- ri_last(spy, "history_update")
    expect_false(update$active_read_only)
    expect_null(update$active_read_only_reason)
  })
  expect_identical(ri_bytes(fx, id), before$files[[id]])
  expect_length(ri_ids(fx), 2L)
})

test_that("an interrupted record whose coherent context is unusable stays interrupted", {
  fx <- ri_fixture()
  id <- ri_write(fx, "stopped")
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  for (node in names(raw$nodes)) {
    if (!is.null(raw$nodes[[node]]$state[["shinychat:turns"]])) {
      raw$nodes[[node]]$state[["shinychat:turns"]]$version <- 2L
    }
  }
  fx$store$put(conversation_partition("chat", "u1"), raw)
  before <- ri_snapshot(fx)
  ri_session(fx, {
    expect_warning(
      ri_restore(owner, session, id),
      "model context is unavailable"
    )
    # The source is isolated and the model is unavailable, but isolation
    # takes precedence in the wire reason.
    expect_true(ri_private(owner)$isolated)
    expect_identical(ri_private(owner)$restriction, "model_unavailable")
    expect_identical(
      ri_last(spy, "history_update")$active_read_only_reason,
      "interrupted"
    )
    expect_length(fx$client$get_turns(), 0L)
    owner$save_on_disconnect()
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("Completing model recovery after browsing never clears isolation", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  partition <- conversation_partition("chat", "u1")
  raw <- fx$store$get(partition, id)
  raw$nodes$n_0003$state[["shinychat:turns"]]$version <- 2L
  fx$store$put(partition, raw)
  before <- ri_snapshot(fx)

  ri_session(fx, {
    expect_warning(
      ri_restore(owner, session, id),
      "model context is unavailable"
    )
    private <- ri_private(owner)
    expect_true(owner$navigate(2L, "prev", "to-compatible"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(fx$values, list(label = "b"))
    expect_length(fx$client$get_turns(), 0L)
    expect_identical(private$restriction, "model_unavailable")

    # Isolated browsing never rewinds the model. Exercise recovery directly
    # to verify that even clearing the restriction cannot authorize writes.
    private$apply_model(owner$record, "n_0002")
    expect_true(private$finish_recovery())
    expect_null(private$restriction)
    private$send_navigation_update()
    update <- ri_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "interrupted")
    expect_null(owner$bookmark_pointer())
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("an interrupted record can restore at a not-sent position", {
  fx <- ri_fixture()
  id <- ri_write(fx, "stopped")
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  # A not-sent sibling of B beneath X, then the stopped D left selected.
  sibling <- raw$nodes$n_0002
  sibling$checkpoint <- "invalid"
  sibling$status <- "error"
  sibling$not_sent <- TRUE
  sibling$error <- list(message = "Message not sent.")
  sibling$state <- structure(list(), names = character())
  raw$nodes$n_0004 <- sibling
  raw$nodes$n_0001$children <- c(raw$nodes$n_0001$children, "n_0004")
  raw$next_node_seq <- 5L
  fx$store$put(conversation_partition("chat", "u1"), raw)
  before <- ri_snapshot(fx)
  ri_session(fx, {
    spy$messages <- list()
    ri_restore(owner, session, id)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_true(ri_private(owner)$isolated)
    expect_true(owner$navigate(2L, "next", "to-not-sent"))
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_false(ri_last(spy, "history_update")$active_can_resubmit)
    expect_warning(
      ri_resubmit(session, "retry-not-sent"),
      "Could not retry the saved message"
    )
    expect_identical(fx$provider, 0L)
  })
  expect_identical(ri_snapshot(fx), before)
})

# A viewer on the same store as a live producer. Nested testServer() calls are
# not allowed, so the viewer is a second owner in the producer's session, with
# its own client and registration, reading the producer's partition.
ri_viewer <- function(fx, session, store, partition) {
  viewer <- HistoryOwnerV2$new(
    chat_id = "viewer",
    client = ri_client(fx),
    store = store,
    scope = "u1",
    session = session
  )
  viewer$partition <- partition
  set_session_chat_bookmark_info(
    session,
    history_owner_key("viewer"),
    viewer
  )
  viewer
}

test_that("A viewer never overwrites a producer that is still streaming", {
  fx <- ri_fixture()
  seen <- ri_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    producer <- resolve_history_owner(session, "chat")
    fx$label <- "x"
    ri_send(producer, session, "X", 1L)
    fx$label <- "held"
    fx$hold <- TRUE
    producer$on_user_input("held")
    session$setInputs(chat_user_input = "held")
    session$flushReact()
    id <- producer$record@id
    mid_stream <- ri_snapshot(fx)
    expect_identical(
      ri_parsed(fx, id)@nodes$n_0002@status,
      "pending"
    )

    viewer <- ri_viewer(fx, session, fx$store, producer$partition)
    viewer$restore(id)
    session$flushReact()
    viewer_private <- ri_private(viewer)
    expect_true(viewer_private$isolated)
    expect_identical(viewer$record@active_leaf, "n_0001")
    # The app changes the viewer's live model after the restore, so an
    # unguarded capture would have something to write over the producer.
    viewer$get_client()$set_system_prompt("tweaked by the app")

    # Explicit save, disconnect, rename, delete and retitle all do nothing.
    viewer$save()
    viewer$save_on_disconnect()
    expect_identical(ri_snapshot(fx), mid_stream)
    expect_error(
      viewer$rename(id, "Viewer title"),
      class = "shinychat_history_rejected"
    )
    expect_error(viewer$delete(id), class = "shinychat_history_rejected")
    viewer_private$write_title(id, "Generated", "llm")
    viewer_private$retitle(viewer$record)
    expect_identical(ri_snapshot(fx), mid_stream)

    # New chat is the escape; it still writes nothing to the source.
    viewer$new_chat()
    viewer$save_on_disconnect()
    expect_null(viewer$record)
    expect_identical(ri_snapshot(fx), mid_stream)

    # The producer finishes: its terminal record is what stays on disk.
    fx$hold <- FALSE
    fx$release("")
    wait_for(session, function() identical(producer$record@response_count, 2L))
    final <- ri_parsed(fx, id)
    expect_identical(final@nodes$n_0002@status, "ok")
    expect_identical(final@nodes$n_0002@checkpoint, "valid")
    expect_identical(final@response_count, 2L)
    expect_identical(final@title, producer$record@title)
    expect_identical(
      final@nodes$n_0002@messages[[1]]@segments[[1]]$content,
      "echo: held"
    )
    expect_identical(
      hist_v2_resolve_values(final, "n_0002"),
      list(label = "held")
    )
  })
  expect_identical(ri_parsed(fx, ri_ids(fx))@response_count, 2L)
})

# --- One test per write-isolation row -------------------------------------

# A fresh interrupted viewer restored from the "branch" file.
ri_viewer_session <- function(fx, id, code) {
  code <- rlang::enquo(code)
  ri_session(fx, {
    ri_restore(owner, session, id)
    expect_true(ri_private(owner)$isolated)
    rlang::eval_tidy(
      code,
      data = list(
        session = session,
        spy = spy,
        chat = chat,
        owner = owner,
        partition = partition
      )
    )
  })
}

test_that("Correlated admission and Edit/Retry are refused without writes", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  seen <- ri_notifications()
  ri_viewer_session(fx, id, {
    expect_error(owner$on_user_input("x"), "interrupted conversation")
    expect_error(
      owner$on_user_input("x", source = "slash"),
      "interrupted conversation"
    )
    expect_warning(
      expect_null(ri_input(owner, "wire", "w1")),
      "Could not send"
    )
    for (kind in c("retry", "regenerate")) {
      expect_warning(
        ri_resubmit(session, paste0("r-", kind), kind = kind),
        "Could not retry"
      )
    }
    expect_warning(ri_edit(session, "e-ordinary"), "Could not edit")
    expect_warning(ri_edit(session, "e-first", index = 0L), "Could not edit")
    expect_match(
      seen$text,
      "This conversation is read-only, so this message cannot be resubmitted.",
      fixed = TRUE,
      all = FALSE
    )
    expect_identical(fx$provider, 0L)
    expect_identical(ri_snapshot(fx), before)
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("Navigation keeps the selection in memory and never persists", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  ri_viewer_session(fx, id, {
    expect_true(owner$navigate(2L, "prev", "a"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(ri_snapshot(fx), before)
    expect_identical(ri_parsed(fx, id)@active_leaf, "n_0004")
    expect_true(owner$navigate(2L, "next", "b"))
    expect_identical(ri_snapshot(fx), before)
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("Save, disconnect, outgoing and New chat captures are no-ops", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  ri_viewer_session(fx, id, {
    private <- ri_private(owner)
    expect_false(owner$save())
    owner$save_on_disconnect()
    expect_false(private$save_live_model())
    # Even with a live model the viewer's own turns differ from the source.
    fx$client$set_turns(list())
    expect_false(owner$save())
    owner$save_on_disconnect()
    expect_identical(ri_snapshot(fx), before)

    owner$new_chat()
    expect_null(owner$record)
    expect_identical(ri_snapshot(fx), before)
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("The repository refuses writes to an interrupted source", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  ri_viewer_session(fx, id, {
    private <- ri_private(owner)
    expect_error(
      private$put_record(),
      class = "shinychat_error_source_isolated"
    )
    expect_error(
      private$put_record(owner$record),
      "interrupted read-only conversation"
    )
    # The settlement-style writers all go through it.
    node <- owner$record@active_leaf
    expect_error(
      private$put_record(hist_v2_finish_exchange(owner$record, node, "ok")),
      class = "shinychat_error_source_isolated"
    )
    expect_identical(ri_snapshot(fx), before)
  })
})

test_that("Rename, retitle and delete of the isolated active record are refused", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  seen <- ri_notifications()
  ri_viewer_session(fx, id, {
    private <- ri_private(owner)
    expect_error(
      owner$rename(id, "New name"),
      class = "shinychat_history_rejected"
    )
    expect_error(owner$delete(id), class = "shinychat_history_rejected")
    private$write_title(id, "Generated", "llm")
    expect_identical(ri_snapshot(fx), before)

    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_history_rename = list(
          id = id,
          title = "Wire name",
          requestId = "rename"
        )
      ),
      "Could not rename conversation"
    )
    expect_warning(
      session$setInputs(
        chat_history_delete = list(id = id, requestId = "delete")
      ),
      "Could not delete conversation"
    )
    reasons <- vapply(
      ri_actions(spy, "history_transition_rejected"),
      `[[`,
      "",
      "reason"
    )
    expect_identical(
      reasons,
      c(
        "This interrupted conversation is read-only, so it cannot be renamed.",
        "This interrupted conversation is read-only, so it cannot be deleted."
      )
    )
    expect_identical(seen$text, reasons)
    expect_identical(owner$record@id, id)
    expect_identical(ri_snapshot(fx), before)
  })
  expect_identical(ri_snapshot(fx), before)
})

test_that("Rename and delete of an inactive unresolved record are refused", {
  fx <- ri_fixture()
  stopped <- ri_write(fx, "stopped")
  # A second, healthy record in the same drawer.
  healthy <- NULL
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    ri_send(owner, session, "healthy", 1L)
    healthy <<- owner$record@id
  })
  fx$client <- ri_client(fx)
  before <- ri_snapshot(fx)
  ri_session(fx, {
    # A fresh session has no active record: both are inactive drawer rows.
    expect_null(owner$record)
    expect_error(
      owner$rename(stopped, "Renamed"),
      class = "shinychat_history_rejected"
    )
    expect_error(
      owner$delete(stopped),
      class = "shinychat_history_rejected"
    )
    expect_identical(ri_snapshot(fx), before)

    # The same holds with another record active, and the isolated one is
    # only ever read.
    ri_restore(owner, session, healthy)
    expect_false(ri_private(owner)$isolated)
    expect_error(
      owner$rename(stopped, "Renamed"),
      class = "shinychat_history_rejected"
    )
    expect_error(
      owner$delete(stopped),
      class = "shinychat_history_rejected"
    )
    expect_identical(ri_snapshot(fx), before)

    # A writable inactive record still renames and deletes.
    owner$new_chat()
    owner$rename(healthy, "Kept")
    expect_identical(ri_parsed(fx, healthy)@title, "Kept")
    expect_identical(ri_parsed(fx, healthy)@title_source, "user")
    owner$delete(healthy)
    expect_identical(ri_ids(fx), stopped)
  })
  expect_identical(ri_bytes(fx, stopped), before$files[[stopped]])
})

test_that("Delete of a healthy active record refuses a stored unresolved leaf", {
  fx <- ri_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    ri_send(owner, session, "H", 1L)
    id <- owner$record@id
    expect_false(ri_private(owner)$isolated)

    # Another tab's producer leaves a pending candidate leaf in the file.
    stored <- ri_node(
      ri_parsed(fx, id),
      "n_0001",
      "pending",
      "candidate"
    )
    expect_true(hist_v2_record_requires_isolation(stored))
    fx$store$put(partition, hist_v2_record_to_list(stored))
    before <- ri_snapshot(fx)

    expect_error(owner$delete(id), class = "shinychat_history_rejected")
    expect_identical(ri_snapshot(fx), before)
    expect_identical(owner$record@id, id)
  })
})

test_that("A writable pending record of this session still renames", {
  fx <- ri_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    fx$hold <- TRUE
    owner$on_user_input("pending")
    id <- owner$record@id
    owner$rename(id, "Named while pending")
    expect_identical(ri_parsed(fx, id)@title, "Named while pending")
  })
})

test_that("Bookmark pointers are never written by a viewer", {
  fx <- ri_fixture()
  id <- ri_write(fx, "branch")
  before <- ri_snapshot(fx)
  stored <- ri_parsed(fx, id)
  expect_null(stored@bookmark_state_id)
  ri_viewer_session(fx, id, {
    expect_null(owner$record@bookmark_state_id)
    owner$navigate(2L, "prev", "b1")
    owner$save()
    owner$save_on_disconnect()
  })
  expect_null(ri_parsed(fx, id)@bookmark_state_id)
  expect_identical(ri_snapshot(fx), before)
})

test_that("New chat after a queued restore keeps the old values out", {
  fx <- ri_fixture()
  healthy <- NULL
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    fx$label <- "old record"
    ri_send(owner, session, "healthy", 1L)
    healthy <<- owner$record@id
  })
  fx$client <- ri_client(fx)
  ri_session(fx, {
    private <- ri_private(owner)
    provider <- fx$provider
    owner$restore(healthy)
    # The flush has not run: the restore is queued.
    expect_false(is.null(private$phases$restoring_values))
    private$reset_chat()
    expect_null(private$phases$restoring_values)
    session$flushReact()
    expect_identical(fx$restore_calls, 0L)
    expect_null(fx$values)

    # The new conversation is not blocked by the abandoned restore.
    fx$label <- "new"
    ri_send(owner, session, "fresh", 1L)
    expect_identical(fx$provider, provider + 1L)
    expect_identical(fx$restore_calls, 0L)
    expect_false(identical(owner$record@id, healthy))
  })
})

test_that("A queued restore is refused for a different selected record", {
  fx <- ri_fixture()
  healthy <- NULL
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    ri_send(owner, session, "healthy", 1L)
    healthy <<- owner$record@id
  })
  fx$client <- ri_client(fx)
  ri_session(fx, {
    private <- ri_private(owner)
    owner$restore(healthy)
    operation <- private$phases$restoring_values
    expect_identical(operation$record_id, healthy)
    # The operation is still the owner's current one, but another record is
    # now selected: it must not deliver the first record's values.
    owner$record@id <- "somebody-else"
    session$flushReact()
    expect_identical(fx$restore_calls, 0L)
  })
})

test_that("Interrupted never leaks into a healthy switch", {
  fx <- ri_fixture()
  stopped <- ri_write(fx, "stopped")
  healthy <- NULL
  with_hist_v2_chat(fx$client, fx$store, {
    ri_callbacks(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    fx$label <- "healthy"
    ri_send(owner, session, "H", 1L)
    healthy <<- owner$record@id
  })
  fx$client <- ri_client(fx)
  fx$provider <- 0L
  before <- ri_snapshot(fx)
  ri_session(fx, {
    private <- ri_private(owner)
    ri_restore(owner, session, healthy)
    expect_false(private$isolated)

    owner$switch_to(stopped)
    session$flushReact()
    expect_true(private$isolated)
    expect_true(ri_last(spy, "history_update")$active_read_only)
    # Switching away wrote nothing for the healthy record either: it was
    # saved from an unchanged model.
    expect_identical(ri_snapshot(fx), before)

    # A viewer switching to a healthy record saves nothing for the viewer,
    # restores normally and regains writability.
    puts <- fx$store$puts
    owner$switch_to(healthy)
    session$flushReact()
    expect_false(private$isolated)
    expect_identical(fx$store$puts, puts)
    update <- ri_last(spy, "history_update")
    expect_false(update$active_read_only)
    expect_null(update$active_read_only_reason)
    expect_identical(fx$values, list(label = "healthy"))
    ri_send(owner, session, "again", 2L)
    expect_identical(fx$provider, 1L)

    # Each record keeps its own state on the way back.
    owner$switch_to(stopped)
    session$flushReact()
    expect_true(private$isolated)
    expect_identical(ri_bytes(fx, stopped), before$files[[stopped]])
    owner$new_chat()
    expect_false(private$isolated)
  })
  expect_identical(ri_bytes(fx, stopped), before$files[[stopped]])
  expect_identical(ri_parsed(fx, healthy)@response_count, 2L)
})
