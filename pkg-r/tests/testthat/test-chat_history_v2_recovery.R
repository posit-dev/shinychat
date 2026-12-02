# Incompatible model context: a conversation whose recorded turns the live
# client cannot rebuild is browsable, but never continued from. Every
# scenario below starts from a record the test writes to a real
# FileConversationStore and asserts on the parsed file.

# `mode` selects what the restore callback does: "none" is healthy, "throw"
# raises, and "narrow" succeeds but leaves get_system_prompt unreadable.
rc_fixture <- function() {
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- FileConversationStore$new(dir = fx$dir)
  fx$provider <- 0L
  fx$inputs <- list()
  fx$contexts <- list()
  fx$restore_calls <- 0L
  fx$values <- NULL
  fx$label <- "x"
  fx$mode <- "none"
  fx$client <- rc_client(fx)
  fx
}

rc_client <- function(fx) {
  client <- NULL
  client <- deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      fx$inputs[[length(fx$inputs) + 1L]] <- prompt
      fx$contexts[[length(fx$contexts) + 1L]] <- rc_turns(client)
      paste0("echo: ", prompt[[1]])
    }
  )
  fx$reader <- client$get_system_prompt
  client
}

rc_turns <- function(client) {
  lapply(get_turns_recorded(client), v2_canonical_turn_json)
}

rc_set_reader <- function(client, reader) {
  unlockBinding("get_system_prompt", client)
  client$get_system_prompt <- reader
  lockBinding("get_system_prompt", client)
}

rc_add_callback <- function(fx, chat) {
  chat$history$on_restore(function(values) {
    fx$restore_calls <- fx$restore_calls + 1L
    fx$values <- values
    if (identical(fx$mode, "throw")) {
      stop("callback broken")
    }
    if (identical(fx$mode, "narrow")) {
      rc_set_reader(fx$client, function() 42)
    }
  })
  chat$history$on_save(function(values) list(label = fx$label))
}

rc_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

rc_private <- function(owner) owner$.__enclos_env__$private

rc_actions <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

rc_last <- function(spy, type) tail(rc_actions(spy, type), 1L)[[1]]

rc_displayed <- function(spy) {
  vapply(
    rc_actions(spy, "message"),
    function(x) x$message$segments[[1]]$content,
    ""
  )
}

rc_file <- function(fx, id = NULL) {
  files <- list.files(
    fx$dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  if (!is.null(id)) {
    files <- files[grepl(id, files, fixed = TRUE)]
  }
  stopifnot(length(files) == 1L)
  files
}

rc_bytes <- function(fx, id = NULL) {
  file <- rc_file(fx, id)
  readBin(file, "raw", n = file.info(file)$size)
}

# The record as parsed from the file, not as the owner holds it.
rc_parsed <- function(fx, id) {
  v2_record_from_list(
    jsonlite::fromJSON(rc_file(fx, id), simplifyVector = FALSE)
  )
}

# Rewrite one recorded turns entry in the file, as another version or an
# unrelated writer might have left it.
rc_rewrite <- function(fx, id, node_id, change) {
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  entry <- raw$nodes[[node_id]]$state[["shinychat:turns"]]
  stopifnot(!is.null(entry))
  raw$nodes[[node_id]]$state[["shinychat:turns"]] <- change(entry)
  fx$store$put(conversation_partition("chat", "u1"), raw)
  invisible(raw)
}

rc_unsupported <- function(entry) {
  entry$version <- 2L
  entry
}

rc_unreplayable <- function(entry) {
  if (length(entry$data)) {
    entry$data[[1]]$class <- "ellmer::NoSuchTurn"
  }
  entry
}

rc_incompatible <- c(version = "rc_unsupported", replay = "rc_unreplayable")

# Session one writes the file: X (n_0001), B (n_0002), a valid sibling C
# (n_0003, an Edit of B) and optionally a not-sent sibling N (n_0004, an Edit
# that fails to restore). `select` names the position left selected in the
# file. Returns the conversation ID.
rc_write_tree <- function(fx, not_sent = FALSE, select = "B") {
  id <- NULL
  with_v2_chat(fx$client, fx$store, correlated_input = TRUE, {
    rc_add_callback(fx, chat)
    owner <- resolve_history_owner(session, "chat")
    fx$label <- "x"
    rc_send(owner, session, "X", 1L)
    fx$label <- "b"
    rc_send(owner, session, "B", 2L)
    fx$label <- "c"
    session$setInputs(
      chat_message_edit = list(
        index = 2L,
        content = "C",
        requestId = "edit-c",
        exchange_id = "n_0002"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 3L))
    if (not_sent) {
      fx$mode <- "narrow"
      expect_warning(
        session$setInputs(
          chat_message_edit = list(
            index = 2L,
            content = "N",
            requestId = "edit-n",
            exchange_id = "n_0003"
          )
        ),
        "Could not edit the saved message"
      )
      expect_true(v2_node_not_sent(owner$record@nodes$n_0004))
      fx$mode <- "none"
      rc_set_reader(fx$client, fx$reader)
    }
    target <- c(B = "n_0002", C = "n_0003", N = "n_0004")[[select]]
    siblings <- names(v2_checkpoint_siblings(
      owner$record,
      owner$record@active_leaf
    ))
    here <- match(owner$record@active_leaf, siblings)
    there <- match(target, siblings)
    while (here != there) {
      direction <- if (there < here) "prev" else "next"
      owner$navigate(2L, direction, paste0("walk-", here))
      here <- here + if (there < here) -1L else 1L
    }
    expect_identical(owner$record@active_leaf, target)
    id <<- owner$record@id
  })
  fx$provider <- 0L
  fx$inputs <- list()
  fx$contexts <- list()
  fx$restore_calls <- 0L
  fx$values <- NULL
  fx$mode <- "none"
  fx$client <- rc_client(fx)
  id
}

# A fresh session over the same file. `code` runs with `owner` bound.
rc_session <- function(fx, code, ...) {
  code <- rlang::enquo(code)
  with_v2_chat(
    fx$client,
    fx$store,
    correlated_input = TRUE,
    {
      rc_add_callback(fx, chat)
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

rc_restore <- function(owner, session, id) {
  owner$restore(id)
  session$flushReact()
}

# Restoring an incompatible record warns the developer, once.
rc_restore_unavailable <- function(owner, session, id) {
  expect_warning(
    rc_restore(owner, session, id),
    "model context is unavailable"
  )
}

# --- classification -------------------------------------------------------

test_that("an unsupported turns version is a classified cause; malformed beats it", {
  record <- new_v2_record("t")
  root <- v2_root_id(record)
  record <- v2_set_state_entry(
    record,
    root,
    new_v2_state_entry("shinychat:turns", 2L, "snapshot", list())
  )
  expect_error(
    v2_resolve_turns(record),
    class = "shinychat_error_model_context_unsupported"
  )
  # A malformed entry anywhere on the path wins over an unsupported one.
  record <- v2_open_exchange(record, new_v2_stored_message("user", list()))
  child <- record@active_leaf
  record <- v2_set_state_entry(
    record,
    child,
    new_v2_state_entry("shinychat:turns", 1L, "snapshot", "oops")
  )
  err <- tryCatch(v2_resolve_turns(record, child), error = identity)
  expect_s3_class(err, "error")
  expect_false(inherits(err, "shinychat_error_model_context_unsupported"))
  expect_match(conditionMessage(err), "Invalid shinychat:turns entry")
})

test_that("restriction helpers keep the first reason and gate resolvability by target", {
  fx <- rc_fixture()
  with_v2_chat(fx$client, fx$store, correlated_input = TRUE, {
    owner <- resolve_history_owner(session, "chat")
    private <- rc_private(owner)
    expect_true(private$restriction_resolvable())
    expect_true(private$continuation_allowed())
    expect_true(private$source_writable())

    private$mark_restriction("app_restore_failed")
    private$mark_restriction("model_unavailable")
    expect_identical(private$restriction, "app_restore_failed")
    expect_false(private$continuation_allowed())

    private$restriction <- NULL
    private$mark_restriction("model_unavailable")
    private$mark_restriction("app_restore_failed")
    expect_identical(private$restriction, "model_unavailable")
    expect_error(private$mark_restriction("nonsense"))
    # Browsing may resolve it; resubmit needs the selected not-sent leaf,
    # and a missing target never resolves it.
    expect_true(private$restriction_resolvable())
    expect_false(private$restriction_resolvable(NULL))
    expect_false(private$restriction_resolvable("n_0001"))
  })
})

# --- A1 -------------------------------------------------------------------

for (kind in names(rc_incompatible)) {
  test_that(
    paste0(
      "A1 boot restore of incompatible context (",
      kind,
      ") is a read-only view"
    ),
    {
      fx <- rc_fixture()
      id <- rc_write_tree(fx, select = "B")
      for (node in c("n_0000", "n_0001", "n_0002")) {
        raw <- fx$store$get(conversation_partition("chat", "u1"), id)
        if (!is.null(raw$nodes[[node]]$state[["shinychat:turns"]])) {
          rc_rewrite(fx, id, node, get(rc_incompatible[[kind]]))
        }
      }
      before <- rc_bytes(fx, id)
      baseline <- fx$provider

      with_v2_chat(
        fx$client,
        fx$store,
        correlated_input = TRUE,
        restore_mode = "browser",
        {
          rc_add_callback(fx, chat)
          owner <- resolve_history_owner(session, "chat")
          fx$client$set_turns(list(
            ellmer::Turn("user", list(ellmer::ContentText("stale"))),
            ellmer::Turn("assistant", list(ellmer::ContentText("stale")))
          ))
          fx$label <- "b-reload"
          spy$messages <- list()
          # The real boot path: the browser's remembered conversation ID.
          expect_warning(
            session$setInputs(chat_history_current_id = id),
            "model context is unavailable"
          )

          expect_identical(owner$record@id, id)
          expect_identical(
            rc_displayed(spy),
            c("X", "echo: X", "B", "echo: B")
          )
          expect_identical(fx$restore_calls, 1L)
          expect_identical(fx$values, list(label = "b"))
          expect_length(fx$client$get_turns(), 0L)
          expect_identical(fx$client$get_system_prompt(), "old")
          update <- rc_last(spy, "history_update")
          expect_true(update$active_read_only)
          expect_identical(update$active_read_only_reason, "model_unavailable")
          expect_false(update$active_can_resubmit)

          # Correlated input is refused with no provider call.
          spy$messages <- list()
          session$setInputs(
            chat_user_input = list(text = "nope", client_message_id = "m1")
          )
          session$flushReact()
          types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
          expect_false("input_received" %in% types)
          expect_identical(fx$provider, baseline)

          # No write path moves the file.
          expect_false(owner$save())
          expect_false(owner$save_on_disconnect())
          rc_private(owner)$settle_response("n_0002", id)
          expect_identical(rc_bytes(fx, id), before)

          # New chat works and leaves the old file alone.
          owner$new_chat()
          expect_null(rc_private(owner)$restriction)
          fx$label <- "fresh"
          rc_send(owner, session, "fresh", 1L)
          expect_identical(fx$provider, baseline + 1L)
          expect_identical(rc_bytes(fx, id), before)
        }
      )
    }
  )
}

# --- A2 -------------------------------------------------------------------

for (kind in names(rc_incompatible)) {
  test_that(
    paste0(
      "A2 compatible B <-> incompatible C (",
      kind,
      ") browses without model rewind"
    ),
    {
      fx <- rc_fixture()
      id <- rc_write_tree(fx, select = "B")
      rc_rewrite(fx, id, "n_0003", get(rc_incompatible[[kind]]))
      b_turns <- lapply(
        v2_resolve_turns(rc_parsed(fx, id), "n_0002"),
        v2_canonical_turn_json
      )

      rc_session(fx, {
        rc_restore(owner, session, id)
        expect_identical(owner$record@active_leaf, "n_0002")
        expect_null(rc_private(owner)$restriction)
        expect_identical(fx$values, list(label = "b"))
        baseline <- fx$provider
        calls <- fx$restore_calls

        # Live state the file does not hold yet: the outgoing capture must
        # take it before C restricts the view.
        fx$client$set_system_prompt("B edit")
        live <- rc_turns(fx$client)
        spy$messages <- list()
        expect_true(owner$navigate(2L, "next", "to-c"))

        saved <- rc_parsed(fx, id)
        expect_identical(v2_resolve_system_prompt(saved, "n_0002"), "B edit")
        expect_identical(saved@active_leaf, "n_0003")
        expect_identical(rc_private(owner)$restriction, "model_unavailable")
        expect_identical(rc_displayed(spy), c("X", "echo: X", "C", "echo: C"))
        expect_identical(fx$restore_calls, calls + 1L)
        expect_identical(fx$values, list(label = "c"))
        # No model applied: the live client still holds B's context.
        expect_identical(rc_turns(fx$client), live)
        expect_identical(fx$client$get_system_prompt(), "B edit")
        expect_identical(fx$provider, baseline)
        update <- rc_last(spy, "history_update")
        expect_true(update$active_read_only)
        expect_identical(update$active_read_only_reason, "model_unavailable")
        expect_false(update$active_can_resubmit)
        expect_error(owner$on_user_input("blocked"), "Cannot continue")

        # Back on B: the whole prompt and turns, on_restore, validation.
        calls <- fx$restore_calls
        fx$client$set_system_prompt("poisoned")
        spy$messages <- list()
        expect_true(owner$navigate(2L, "prev", "to-b"))
        expect_identical(fx$restore_calls, calls + 1L)
        expect_identical(fx$values, list(label = "b"))
        expect_null(rc_private(owner)$restriction)
        expect_identical(fx$client$get_system_prompt(), "B edit")
        expect_identical(rc_turns(fx$client), b_turns)
        update <- rc_last(spy, "history_update")
        expect_false(update$active_read_only)
        expect_null(update$active_read_only_reason)

        fx$label <- "d"
        rc_send(owner, session, "D", 4L)
        expect_identical(fx$provider, baseline + 1L)
        expect_identical(fx$contexts[[length(fx$contexts)]], b_turns)
        expect_false(grepl(
          "poisoned",
          rawToChar(rc_bytes(fx, id)),
          fixed = TRUE
        ))
      })
    }
  )
}

# --- A3 -------------------------------------------------------------------

test_that("A3 a display-only detour never clears model_unavailable", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0003")
    before <- rc_parsed(fx, id)
    states <- function(record) lapply(record@nodes, function(node) node@state)

    # To the not-sent position and back to the incompatible one.
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_true(rc_private(owner)$selected_not_sent())
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_true(owner$navigate(2L, "prev", "to-c"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(
      rc_last(spy, "history_update")$active_read_only_reason,
      "model_unavailable"
    )
    # Only the selection moved: no state entry was written or recaptured.
    after <- rc_parsed(fx, id)
    expect_identical(after@active_leaf, "n_0003")
    expect_identical(states(after), states(before))
    expect_length(fx$client$get_turns(), 0L)
  })
})

test_that("A3 a compatible target whose on_restore throws keeps model_unavailable", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    fx$mode <- "throw"
    spy$messages <- list()
    expect_error(owner$navigate(2L, "prev", "to-b"), "callback broken")
    # First reason wins: the failed recovery does not replace it.
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(
      rc_last(spy, "history_update")$active_read_only_reason,
      "model_unavailable"
    )
    # A healed app recovers on the next compatible browse.
    fx$mode <- "none"
    expect_true(owner$navigate(2L, "next", "to-c"))
    expect_true(owner$navigate(2L, "prev", "to-b-again"))
    expect_null(rc_private(owner)$restriction)
  })
})

# --- A4 -------------------------------------------------------------------

test_that("A4 a live-model validation failure marks model_unavailable without raising", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "C")
  b_turns <- lapply(
    v2_resolve_turns(rc_parsed(fx, id), "n_0002"),
    v2_canonical_turn_json
  )

  rc_session(fx, {
    rc_restore(owner, session, id)
    expect_null(rc_private(owner)$restriction)
    baseline <- fx$provider

    fx$mode <- "narrow"
    spy$messages <- list()
    expect_warning(
      expect_true(owner$navigate(2L, "prev", "to-b")),
      "could not validate the restored model"
    )
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(rc_displayed(spy), c("X", "echo: X", "B", "echo: B"))
    expect_identical(
      rc_last(spy, "history_update")$active_read_only_reason,
      "model_unavailable"
    )
    expect_error(owner$on_user_input("blocked"), "Cannot continue")
    expect_identical(fx$provider, baseline)

    # The fault is removed: the next compatible browse clears it.
    fx$mode <- "none"
    rc_set_reader(fx$client, fx$reader)
    expect_true(owner$navigate(2L, "next", "to-c"))
    expect_true(owner$navigate(2L, "prev", "to-b-again"))
    expect_null(rc_private(owner)$restriction)
    expect_identical(rc_turns(fx$client), b_turns)
    fx$label <- "d"
    rc_send(owner, session, "D", 4L)
    expect_identical(fx$provider, baseline + 1L)
  })
})

# --- A5 -------------------------------------------------------------------

for (action in c("retry", "edit")) {
  test_that(
    paste0(
      "A5 ",
      action,
      " of the selected not-sent leaf recovers model_unavailable"
    ),
    {
      fx <- rc_fixture()
      id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
      rc_rewrite(fx, id, "n_0003", rc_unsupported)

      rc_session(fx, {
        rc_restore_unavailable(owner, session, id)
        expect_true(owner$navigate(2L, "next", "to-n"))
        expect_identical(rc_private(owner)$restriction, "model_unavailable")
        expect_true(rc_private(owner)$can_resubmit())
        expect_true(
          rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
        )
        baseline <- fx$provider
        fx$client$set_system_prompt("poisoned")
        spy$messages <- list()

        if (identical(action, "retry")) {
          session$setInputs(
            chat_message_resubmit = list(
              index = 2L,
              kind = "retry",
              requestId = "retry-n"
            )
          )
        } else {
          session$setInputs(
            chat_message_edit = list(
              index = 2L,
              content = "N",
              requestId = "edit-n",
              exchange_id = "n_0004"
            )
          )
        }
        wait_for(session, function() identical(owner$record@response_count, 4L))
        expect_identical(fx$provider, baseline + 1L)
        expect_identical(fx$inputs[[length(fx$inputs)]][[1]], "N")
        expect_null(rc_private(owner)$restriction)
        expect_identical(owner$record@active_leaf, "n_0005")
        saved <- rc_parsed(fx, id)
        expect_identical(saved@nodes$n_0005@checkpoint, "valid")
        expect_identical(
          saved@nodes$n_0001@children,
          c("n_0002", "n_0003", "n_0004", "n_0005")
        )
        expect_true(v2_node_not_sent(saved@nodes$n_0004))
        # The parent's context, not the poisoned live prompt, was restored
        # and captured.
        expect_identical(v2_resolve_system_prompt(saved, "n_0005"), "old")
        expect_false(grepl(
          "poisoned",
          rawToChar(rc_bytes(fx, id)),
          fixed = TRUE
        ))
        expect_false(rc_last(spy, "history_update")$active_read_only)
      })
    }
  )
}

test_that("A5 other targets under model_unavailable are refused read_only without mutation", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)
  reason <- function(code) {
    tryCatch(code, shinychat_history_rejected = function(e) e$message)
  }

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    fx$client$set_system_prompt("live")
    live <- rc_turns(fx$client)
    baseline <- fx$provider
    calls <- fx$restore_calls
    states <- function(record) lapply(record@nodes, function(node) node@state)
    before <- states(rc_parsed(fx, id))

    # The selected leaf is the incompatible C, an ordinary row.
    expect_identical(reason(owner$edit(2L, "x", "e1")), "read_only")
    expect_identical(reason(owner$resubmit(2L, "retry", "r1")), "read_only")
    expect_identical(reason(owner$edit(0L, "x", "e2")), "read_only")
    expect_identical(reason(owner$resubmit(0L, "retry", "r2")), "read_only")
    expect_false(rc_private(owner)$can_resubmit())

    # Even beside the not-sent leaf, only that leaf resolves, and only as
    # Retry or Edit.
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_identical(reason(owner$edit(0L, "x", "e3")), "read_only")
    expect_identical(reason(owner$resubmit(0L, "retry", "r3")), "read_only")
    expect_identical(reason(owner$resubmit(2L, "regenerate", "r4")), "target")

    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(fx$provider, baseline)
    expect_identical(fx$restore_calls, calls)
    expect_identical(rc_turns(fx$client), live)
    expect_identical(fx$client$get_system_prompt(), "live")
    saved <- rc_parsed(fx, id)
    expect_length(saved@nodes$n_0001@children, 3L)
    expect_identical(states(saved), before)
  })
})

# --- A6 -------------------------------------------------------------------

test_that("A6 a live producer, busy response or open edit blocks recovery", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)
  reason <- function(code) {
    tryCatch(code, shinychat_history_rejected = function(e) e$message)
  }

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_true(owner$navigate(2L, "next", "to-n"))
    private <- rc_private(owner)
    before <- rc_bytes(fx, id)
    attempt <- function() {
      c(
        reason(owner$navigate(2L, "prev", "n")),
        reason(owner$resubmit(2L, "retry", "r")),
        reason(owner$edit(2L, "x", "e"))
      )
    }

    private$pending_node_id <- "n_0001"
    expect_identical(attempt(), rep("unavailable", 3L))
    private$pending_node_id <- NULL

    private$editing <- TRUE
    expect_identical(attempt(), rep("unavailable", 3L))
    private$editing <- FALSE

    busy <- private$response_busy
    private$response_busy <- function() TRUE
    expect_identical(attempt(), rep("unavailable", 3L))
    private$response_busy <- busy

    expect_identical(private$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_identical(rc_bytes(fx, id), before)
  })
})

# --- A7 -------------------------------------------------------------------

test_that("A7 a malformed entry (non-list data) fails preflight and is not model_unavailable", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  # Both malformed and unsupported on one path: malformed wins.
  rc_rewrite(fx, id, "n_0003", rc_unsupported)
  rc_rewrite(fx, id, "n_0003", function(entry) {
    entry$data <- "oops"
    entry
  })
  before <- rc_bytes(fx, id)

  rc_session(fx, {
    rc_restore(owner, session, id)
    baseline <- fx$provider
    calls <- fx$restore_calls
    live <- rc_turns(fx$client)
    spy$messages <- list()
    err <- tryCatch(
      owner$navigate(2L, "next", "to-c"),
      shinychat_history_rejected = function(e) e$message
    )
    expect_identical(err, "unavailable")
    expect_null(rc_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(rc_bytes(fx, id), before)
    expect_identical(fx$restore_calls, calls)
    expect_identical(rc_turns(fx$client), live)
    expect_length(rc_actions(spy, "message"), 0L)
    expect_identical(fx$provider, baseline)

    # Restoring a record malformed on its active path aborts, too.
    raw <- fx$store$get(partition, id)
    raw$active_leaf <- "n_0003"
    raw$nodes$n_0001$selected_child <- "n_0003"
    expect_error(owner$restore(id, raw), "Invalid shinychat:turns entry")
    expect_null(rc_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("A7 a bad mode never parses, so restore aborts before any mutation", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  rc_rewrite(fx, id, "n_0002", function(entry) {
    entry$mode <- "bogus"
    entry
  })
  before <- rc_bytes(fx, id)

  rc_session(fx, {
    fx$client$set_system_prompt("live")
    expect_error(owner$restore(id), "mode must be one of")
    expect_null(owner$record)
    expect_null(rc_private(owner)$restriction)
    expect_identical(fx$client$get_system_prompt(), "live")
    expect_length(fx$client$get_turns(), 0L)
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("A7 a malformed prompt entry is not model_unavailable either", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  raw$nodes$n_0003$state[["shinychat:system_prompt"]] <- list(
    kind = "shinychat:system_prompt",
    version = 1L,
    mode = "snapshot",
    data = 7L
  )
  fx$store$put(conversation_partition("chat", "u1"), raw)
  before <- rc_bytes(fx, id)

  rc_session(fx, {
    rc_restore(owner, session, id)
    expect_identical(
      tryCatch(
        owner$navigate(2L, "next", "to-c"),
        shinychat_history_rejected = function(e) e$message
      ),
      "unavailable"
    )
    expect_null(rc_private(owner)$restriction)
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("the unavailable-context warning is raised after replay has finished", {
  # R runs every on.exit handler even when one errors, so the observable
  # contract is ordering: a handler that inspects the owner when the warning
  # fires must not see a restore still in progress.
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  rc_rewrite(fx, id, "n_0002", rc_unsupported)

  rc_session(fx, {
    replaying <- NA
    restriction <- NA
    withCallingHandlers(
      owner$restore(id),
      warning = function(w) {
        replaying <<- owner$is_replaying
        restriction <<- rc_private(owner)$restriction
        invokeRestart("muffleWarning")
      }
    )
    expect_false(replaying)
    expect_identical(restriction, "model_unavailable")
    expect_false(owner$is_replaying)
  })
})
