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
  lapply(get_turns_recorded(client), hist_v2_canonical_turn_json)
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
  hist_v2_record_from_list(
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
    turn <- hist_v2_decode_turn(entry$data[[1]])
    turn$class <- "ellmer::NoSuchTurn"
    entry$data[[1]] <- hist_v2_encode_turn(turn)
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
  with_hist_v2_chat(fx$client, fx$store, {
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
      expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0004))
      fx$mode <- "none"
      rc_set_reader(fx$client, fx$reader)
    }
    target <- c(B = "n_0002", C = "n_0003", N = "n_0004")[[select]]
    siblings <- names(hist_v2_checkpoint_siblings(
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
  with_hist_v2_chat(
    fx$client,
    fx$store,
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

for (omitted in c("n_0000", "n_0001")) {
  test_that(paste("fresh restore and navigation reconstruct", omitted), {
    fx <- rc_fixture()
    id <- rc_write_tree(fx, select = "B")
    raw <- fx$store$get(conversation_partition("chat", "u1"), id)
    raw$nodes[[omitted]]$children <- NULL
    fx$store$put(conversation_partition("chat", "u1"), raw)

    rc_session(fx, {
      rc_restore(owner, session, id)
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(
        rc_last(spy, "update_siblings")$data[["2"]],
        list(index = 0L, total = 2L)
      )
      expect_true(owner$navigate(2L, "next", paste0("next-", omitted)))
      expect_identical(owner$record@active_leaf, "n_0003")
      expect_true(owner$navigate(2L, "prev", paste0("prev-", omitted)))
      expect_identical(owner$record@active_leaf, "n_0002")
    })
  })
}

# --- classification -------------------------------------------------------

test_that("an unsupported turns version is a classified cause; malformed beats it", {
  record <- new_hist_v2_record("t")
  root <- hist_v2_root_id(record)
  record <- hist_v2_set_state_entry(
    record,
    root,
    new_hist_v2_state_entry("shinychat:turns", 2L, "snapshot", list())
  )
  expect_error(
    hist_v2_resolve_turns(record),
    class = "shinychat_error_model_context_unsupported"
  )
  # A malformed entry anywhere on the path wins over an unsupported one.
  record <- hist_v2_open_exchange(
    record,
    new_hist_v2_stored_message("user", list())
  )
  child <- record@active_leaf
  record <- hist_v2_set_state_entry(
    record,
    child,
    new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", "oops")
  )
  err <- tryCatch(hist_v2_resolve_turns(record, child), error = identity)
  expect_s3_class(err, "error")
  expect_false(inherits(err, "shinychat_error_model_context_unsupported"))
  expect_match(conditionMessage(err), "Invalid shinychat:turns entry")
})

test_that("typed continuation is denied from an input-bearing invalid leaf of any status", {
  fx <- rc_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    private <- rc_private(owner)
    leaf_with <- function(status, checkpoint, input) {
      record <- hist_v2_open_exchange(
        new_hist_v2_record("t"),
        if (input) {
          new_hist_v2_stored_message(
            "user",
            list(list(content = "q", content_type = "markdown"))
          )
        }
      )
      id <- record@active_leaf
      node <- record@nodes[[id]]
      node@status <- status
      node@checkpoint <- checkpoint
      record@nodes[[id]] <- node
      record
    }
    # Python shares this rule (shinychat#gvga): neither status nor `not_sent`
    # matters, and an `ok` response whose capture failed is still denied.
    for (status in c("ok", "error", "cancelled")) {
      owner$record <- leaf_with(status, "invalid", TRUE)
      expect_false(private$continuation_allowed(), info = status)
    }
    owner$record <- leaf_with("ok", "valid", TRUE)
    expect_true(private$continuation_allowed())
    # An inputless invalid position has nothing displayed to lose.
    owner$record <- leaf_with("ok", "invalid", FALSE)
    expect_true(private$continuation_allowed())
  })
})

test_that("continuation restrictions keep the first reason and gate resubmit by target", {
  fx <- rc_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    private <- rc_private(owner)
    expect_true(private$continuation_allowed())

    private$mark_restriction("app_restore_failed")
    private$mark_restriction("model_unavailable")
    expect_identical(private$restriction, "app_restore_failed")
    expect_false(private$continuation_allowed())
    expect_true(private$source_writable())

    private$restriction <- NULL
    private$mark_restriction("model_unavailable")
    private$mark_restriction("app_restore_failed")
    expect_identical(private$restriction, "model_unavailable")
    expect_error(private$mark_restriction("nonsense"))
    expect_error(private$mark_restriction("interrupted"))
    # Resubmit under model_unavailable requires the selected not-sent leaf.
    expect_false(private$restriction_allows_resubmit(NULL))
    expect_false(private$restriction_allows_resubmit("n_0001"))
  })
})

for (kind in names(rc_incompatible)) {
  test_that(
    paste0(
      "Boot restore of incompatible context (",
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

      with_hist_v2_chat(
        fx$client,
        fx$store,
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

for (kind in names(rc_incompatible)) {
  test_that(
    paste0(
      "Compatible B <-> incompatible C (",
      kind,
      ") browses without model rewind"
    ),
    {
      fx <- rc_fixture()
      id <- rc_write_tree(fx, select = "B")
      rc_rewrite(fx, id, "n_0003", get(rc_incompatible[[kind]]))
      b_turns <- lapply(
        hist_v2_resolve_turns(rc_parsed(fx, id), "n_0002"),
        hist_v2_canonical_turn_json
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
        expect_identical(
          hist_v2_resolve_system_prompt(saved, "n_0002"),
          "B edit"
        )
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

test_that("A display-only detour never clears model_unavailable", {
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

test_that("A compatible target whose on_restore throws keeps model_unavailable", {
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

test_that("A live-model validation failure marks model_unavailable without raising", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "C")
  b_turns <- lapply(
    hist_v2_resolve_turns(rc_parsed(fx, id), "n_0002"),
    hist_v2_canonical_turn_json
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

for (action in c("retry", "edit")) {
  test_that(
    paste0(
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
        expect_true(hist_v2_node_not_sent(saved@nodes$n_0004))
        # The parent's context, not the poisoned live prompt, was restored
        # and captured.
        expect_identical(hist_v2_resolve_system_prompt(saved, "n_0005"), "old")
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

test_that("Other targets under model_unavailable are refused read_only without mutation", {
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

test_that("A live producer, busy response or open edit blocks recovery", {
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

    private$phases$responding <- "n_0001"
    expect_identical(attempt(), rep("unavailable", 3L))
    private$phases$responding <- NULL

    private$phases$staging <- list()
    expect_identical(attempt(), rep("unavailable", 3L))
    private$phases$staging <- NULL

    busy <- private$response_busy
    private$response_busy <- function() TRUE
    expect_identical(attempt(), rep("unavailable", 3L))
    private$response_busy <- busy

    expect_identical(private$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("A malformed entry (non-list data) fails preflight and is not model_unavailable", {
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
    # Malformed state is a plain propagating error (the generic transition
    # failure), not a refusal.
    expect_error(
      owner$navigate(2L, "next", "to-c"),
      "Invalid shinychat:turns entry"
    )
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
    record <- hist_v2_record_from_list(raw)
    expect_error(owner$restore(id, record), "Invalid shinychat:turns entry")
    expect_null(rc_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("A bad mode never parses, so restore aborts before any mutation", {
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

test_that("A malformed prompt entry is not model_unavailable either", {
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
    expect_error(
      owner$navigate(2L, "next", "to-c"),
      "Invalid model system prompt"
    )
    expect_null(rc_private(owner)$restriction)
    expect_identical(rc_bytes(fx, id), before)
  })
})

# An entry name this client does not read was written by a client that knows
# more: applying the record without it would silently drop state, so every
# path that applies state fails closed. Storage still preserves it.
# Python: _history_plan.preflight_state's name loop; boot restore pinned by
# test_history_controller.py (phase "restore"), navigation by the rewind
# phase.
rc_add_unknown_entry <- function(fx, id, node_id, name = "x:future_entry") {
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  raw$nodes[[node_id]]$state[[name]] <- list(
    kind = name,
    version = 1L,
    mode = "snapshot",
    data = list(note = "kept")
  )
  fx$store$put(conversation_partition("chat", "u1"), raw)
  invisible(raw)
}

test_that("An unknown state entry refuses restore before any mutation", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  rc_add_unknown_entry(fx, id, "n_0001")
  before <- rc_bytes(fx, id)

  rc_session(fx, {
    fx$client$set_system_prompt("live")
    expect_error(
      owner$restore(id),
      "Unsupported restore state entry 'x:future_entry'",
      class = "shinychat_error_unknown_state_entry"
    )
    expect_null(owner$record)
    expect_null(rc_private(owner)$restriction)
    expect_identical(fx$client$get_system_prompt(), "live")
    expect_length(fx$client$get_turns(), 0L)
    expect_identical(fx$restore_calls, 0L)
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("An unknown state entry refuses restore of an interrupted record too", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  # The active leaf is neither a valid checkpoint nor not-sent: unresolved.
  raw <- fx$store$get(conversation_partition("chat", "u1"), id)
  raw$nodes$n_0002$checkpoint <- "candidate"
  fx$store$put(conversation_partition("chat", "u1"), raw)

  # Without the unknown entry the record opens as a read-only view.
  rc_session(fx, {
    rc_restore(owner, session, id)
    expect_true(rc_private(owner)$isolated)
  })

  rc_add_unknown_entry(fx, id, "n_0001")
  before <- rc_bytes(fx, id)
  rc_session(fx, {
    expect_error(
      owner$restore(id),
      "Unsupported restore state entry",
      class = "shinychat_error_unknown_state_entry"
    )
    expect_null(owner$record)
    expect_false(rc_private(owner)$isolated)
    expect_null(rc_private(owner)$restriction)
    expect_identical(rc_bytes(fx, id), before)
  })
})

test_that("An unknown state entry on the active path stops resubmit and navigation", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_session(fx, {
    rc_restore(owner, session, id)
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_true(rc_private(owner)$can_resubmit())
    private <- rc_private(owner)
    private$send_metadata()
    expect_true(
      rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
    )

    # Another client leaves an entry this one does not read on the path.
    healthy <- owner$record
    record <- healthy
    record@nodes$n_0001@state[["x:future_entry"]] <- new_hist_v2_state_entry(
      "x:future_entry",
      1L,
      "snapshot",
      list(note = "kept")
    )
    owner$record <- record
    before <- rc_bytes(fx, id)
    baseline <- fx$provider

    # Retry is no longer advertised.
    expect_false(private$can_resubmit())
    private$send_metadata()
    private$send_navigation_update()
    expect_false(
      rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
    )
    expect_false(rc_last(spy, "history_update")$active_can_resubmit)

    # Resubmit aborts with the classed error, before staging.
    expect_error(
      owner$resubmit(2L, "retry", "unknown"),
      "Unsupported rewind state entry 'x:future_entry'",
      class = "shinychat_error_unknown_state_entry"
    )
    # On the wire this is an unexpected failure, never a refusal.
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_resubmit = list(
          index = 2L,
          kind = "retry",
          requestId = "unknown-wire"
        )
      ),
      "Could not retry the saved message"
    )
    transition <- Filter(
      function(x) startsWith(x$type %||% "", "history_transition"),
      wire_actions(spy)
    )
    expect_identical(
      transition,
      list(
        list(type = "history_transition_complete", requestId = "unknown-wire")
      )
    )

    # Navigation aborts the same way, not as a refusal.
    expect_error(
      owner$navigate(2L, "prev", "to-c"),
      "Unsupported rewind state entry",
      class = "shinychat_error_unknown_state_entry"
    )
    expect_identical(owner$record, record)
    expect_identical(rc_bytes(fx, id), before)
    expect_identical(fx$provider, baseline)
    expect_identical(owner$record@active_leaf, "n_0004")
    owner$record <- healthy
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
        replaying <<- rc_private(owner)$in_phase("replaying")
        restriction <<- rc_private(owner)$restriction
        invokeRestart("muffleWarning")
      }
    )
    expect_false(replaying)
    expect_identical(restriction, "model_unavailable")
    expect_false(rc_private(owner)$in_phase("replaying"))
  })
})

# --- The not-sent leaf under model_unavailable ------------------------------

# The Retry advertisement must classify the saved parent state without
# reading (let alone capturing) the poisoned live client: the getters raise,
# so any live read would fail the offer that Python's
# test_kvte_notsent_after_unavailable_detour_restores_parent_before_admission
# proves is computed from the record alone.
test_that("The retry advertisement never reads the poisoned live model", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    fx$client$set_system_prompt("poisoned")
    turns_reader <- fx$client$get_turns

    # Any live-model read raises; classifying the saved state alone must not.
    rc_set_reader(fx$client, function() stop("live prompt read"))
    unlockBinding("get_turns", fx$client)
    fx$client$get_turns <- function(...) stop("live turns read")
    lockBinding("get_turns", fx$client)

    expect_true(rc_private(owner)$can_resubmit())
    private <- rc_private(owner)
    private$send_metadata()
    private$send_navigation_update()
    expect_true(
      rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
    )
    update <- rc_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "model_unavailable")
    expect_true(update$active_can_resubmit)

    rc_set_reader(fx$client, fx$reader)
    unlockBinding("get_turns", fx$client)
    fx$client$get_turns <- turns_reader
    lockBinding("get_turns", fx$client)
    expect_identical(fx$client$get_system_prompt(), "poisoned")
  })
})

# A Retry from the selected not-sent leaf under model_unavailable whose
# parent restore fails again must attach the outcome to the staged node as a
# NEW not-sent sibling, admit no input, and keep the first reason (the failed
# retry is still recoverable). Python: test_kvte_failed_parent_recovery_
# never_admits_input.
test_that("A retry whose parent restore fails again never admits input", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    baseline <- fx$provider
    failed <- rc_parsed(fx, id)@nodes$n_0004
    fx$client$set_system_prompt("poisoned")
    fx$mode <- "throw"

    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_resubmit = list(
          index = 2L,
          kind = "retry",
          requestId = "parent-failure"
        )
      ),
      "Could not retry the saved message"
    )

    # A NEW not-sent sibling, never a rewrite and never an admission.
    expect_identical(fx$provider, baseline)
    expect_identical(owner$record@active_leaf, "n_0005")
    expect_true(hist_v2_node_not_sent(owner$record@nodes$n_0005))
    expect_identical(owner$record@nodes$n_0005@parent_id, "n_0001")
    expect_length(owner$record@nodes$n_0005@state, 0L)
    expect_identical(
      owner$record@nodes$n_0001@children,
      c("n_0002", "n_0003", "n_0004", "n_0005")
    )
    saved <- rc_parsed(fx, id)
    expect_identical(saved@nodes$n_0004, failed)
    expect_false(grepl(
      "poisoned",
      rawToChar(rc_bytes(fx, id)),
      fixed = TRUE
    ))

    # First reason wins: the failed retry keeps model_unavailable, and the
    # offer to try again survives it.
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_true(rc_private(owner)$can_resubmit())
    update <- rc_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "model_unavailable")
    expect_true(update$active_can_resubmit)
    expect_true(
      rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
    )

    # The healed retry restores the parent and admits the stored input.
    fx$mode <- "none"
    spy$messages <- list()
    session$setInputs(
      chat_message_resubmit = list(
        index = 2L,
        kind = "retry",
        requestId = "healed"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 4L))
    expect_identical(fx$provider, baseline + 1L)
    expect_null(rc_private(owner)$restriction)
    expect_identical(owner$record@active_leaf, "n_0006")
    expect_identical(fx$client$get_system_prompt(), "old")
    expect_false(rc_last(spy, "history_update")$active_read_only)
  })
})

# A not-sent leaf whose parent context is unusable (a turns entry whose kind
# is not shinychat:turns, or malformed data) must not advertise or accept a
# Retry: the refusal is the preflight abort, before any staging, and nothing
# moves. Python: test_kvte_notsent_recovery_rejects_unusable_parent_before_
# staging (its unavailable_model param corrupts the entry kind).
test_that("An unusable parent context refuses the Retry before staging", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_rewrite(fx, id, "n_0003", rc_unsupported)

  rc_session(fx, {
    rc_restore_unavailable(owner, session, id)
    expect_true(owner$navigate(2L, "next", "to-n"))
    expect_true(rc_private(owner)$can_resubmit())

    # Corrupt the parent's turns entry in memory, as another version might
    # have left it: resubmit can no longer restore that context.
    record <- owner$record
    entry <- record@nodes$n_0001@state[["shinychat:turns"]]
    record@nodes$n_0001@state[["shinychat:turns"]] <- new_hist_v2_state_entry(
      "unsupported",
      entry@version,
      entry@mode,
      entry@data
    )
    owner$record <- record

    expect_false(rc_private(owner)$can_resubmit())
    private <- rc_private(owner)
    private$send_metadata()
    private$send_navigation_update()
    expect_false(
      rc_last(spy, "update_exchange_metadata")$data[["2"]]$retryable
    )
    update <- rc_last(spy, "history_update")
    expect_false(update$active_can_resubmit)
    expect_identical(update$active_read_only_reason, "model_unavailable")

    before <- rc_bytes(fx, id)
    baseline <- fx$provider
    # The entry is malformed (its kind is wrong), so the preflight abort is
    # a plain propagating error, not a refusal.
    expect_error(
      owner$resubmit(2L, "retry", "unusable"),
      "Invalid shinychat:turns entry"
    )
    expect_identical(rc_bytes(fx, id), before)
    expect_identical(fx$provider, baseline)
    expect_identical(rc_private(owner)$restriction, "model_unavailable")
    expect_identical(owner$record@active_leaf, "n_0004")
  })
})

# --- sibling browsing order -----------------------------------------------

# A callback that observes what has happened when it runs and appends chat
# content, like an app that reports the restored state in the transcript.
rc_probe_callback <- function(fx, chat, session, spy, events, id) {
  chat$history$on_restore(function(values) {
    events$log[[length(events$log) + 1L]] <- list(
      label = values$label,
      leaf = fx$store$get(conversation_partition("chat", "u1"), id)$active_leaf,
      turns = rc_turns(fx$client),
      clears = length(rc_actions(spy, "clear"))
    )
    chat_append("chat", "callback note", session = session)
    if (isTRUE(events$fail)) {
      stop("callback broken")
    }
  })
}

# The index of each wire action of `type` among all recorded actions.
rc_positions <- function(spy, type) {
  which(vapply(wire_actions(spy), function(x) identical(x$type, type), TRUE))
}

# The messages displayed after the last clear, and the position of the first
# callback note relative to that clear.
rc_after_clear <- function(spy) {
  actions <- wire_actions(spy)
  clear <- max(rc_positions(spy, "clear"))
  shown <- vapply(
    Filter(function(x) identical(x$type, "message"), actions[-seq_len(clear)]),
    function(x) x$message$segments[[1]]$content,
    ""
  )
  shown
}

rc_note_positions <- function(spy) {
  which(vapply(
    wire_actions(spy),
    function(x) grepl("callback note", jsonlite::toJSON(x, auto_unbox = TRUE)),
    TRUE
  ))
}

# Drain the stream a callback's `chat_append()` started.
rc_drain <- function(session) {
  for (i in 1:10) {
    later::run_now(0.02)
    session$flushReact()
  }
}

test_that("sibling browsing applies the model and values before replaying the display", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  turns_at <- function(node) {
    lapply(
      hist_v2_resolve_turns(rc_parsed(fx, id), node),
      hist_v2_canonical_turn_json
    )
  }

  rc_session(fx, {
    rc_restore(owner, session, id)
    events <- new.env(parent = emptyenv())
    events$log <- list()
    rc_probe_callback(fx, chat, session, spy, events, id)
    spy$messages <- list()

    expect_true(owner$navigate(2L, "next", "to-c"))
    rc_drain(session)

    # The probe ran once, after the model and the saved selection reached
    # the target and before any replay, and its content did not survive.
    expect_length(events$log, 1L)
    seen <- events$log[[1]]
    expect_identical(seen$label, "c")
    expect_identical(seen$leaf, "n_0003")
    expect_identical(seen$turns, turns_at("n_0003"))
    expect_false(identical(seen$turns, turns_at("n_0002")))
    expect_identical(seen$clears, 0L)
    expect_true(length(rc_note_positions(spy)) > 0L)
    expect_true(all(rc_note_positions(spy) < max(rc_positions(spy, "clear"))))
    expect_identical(rc_after_clear(spy), c("X", "echo: X", "C", "echo: C"))
    expect_null(rc_private(owner)$restriction)

    # Backward browsing follows the same order.
    events$log <- list()
    spy$messages <- list()
    expect_true(owner$navigate(2L, "prev", "to-b"))
    rc_drain(session)
    expect_length(events$log, 1L)
    expect_identical(events$log[[1]]$label, "b")
    expect_identical(events$log[[1]]$leaf, "n_0002")
    expect_identical(events$log[[1]]$turns, turns_at("n_0002"))
    expect_identical(events$log[[1]]$clears, 0L)
    expect_true(length(rc_note_positions(spy)) > 0L)
    expect_true(all(rc_note_positions(spy) < max(rc_positions(spy, "clear"))))
    expect_identical(rc_after_clear(spy), c("X", "echo: X", "B", "echo: B"))
  })
})

test_that("a failing on_restore runs before replay and leaves the destination browsable", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  rc_session(fx, {
    rc_restore(owner, session, id)
    events <- new.env(parent = emptyenv())
    events$log <- list()
    rc_probe_callback(fx, chat, session, spy, events, id)
    events$fail <- TRUE
    spy$messages <- list()

    # rc_add_callback's callback runs first and succeeds; the probe appends
    # chat content and then throws.
    expect_error(owner$navigate(2L, "next", "to-c"), "callback broken")
    rc_drain(session)

    expect_length(events$log, 1L)
    expect_identical(events$log[[1]]$clears, 0L)
    expect_true(length(rc_note_positions(spy)) > 0L)
    expect_true(all(rc_note_positions(spy) < max(rc_positions(spy, "clear"))))
    expect_identical(rc_after_clear(spy), c("X", "echo: X", "C", "echo: C"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(rc_parsed(fx, id)@active_leaf, "n_0003")
    expect_identical(rc_private(owner)$restriction, "app_restore_failed")
    update <- rc_last(spy, "history_update")
    expect_true(update$active_read_only)
    expect_identical(update$active_read_only_reason, "app_restore_failed")
    expect_error(owner$on_user_input("blocked"), "Cannot continue")
  })
})

test_that("a display failure after a failed on_restore reports the callback failure", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, select = "B")
  rc_session(fx, {
    rc_restore(owner, session, id)
    private <- rc_private(owner)
    fx$mode <- "throw"
    unlockBinding("replay_display", private)
    private$replay_display <- function(record) stop("publish broke")
    expect_error(owner$navigate(2L, "next", "to-c"), "callback broken")
    expect_identical(private$restriction, "app_restore_failed")
    expect_error(owner$on_user_input("blocked"), "Cannot continue")
  })
})

for (kind in names(rc_incompatible)) {
  test_that(
    paste0(
      "display-only browsing to incompatible context (",
      kind,
      ") restores values before replay"
    ),
    {
      fx <- rc_fixture()
      id <- rc_write_tree(fx, select = "B")
      rc_rewrite(fx, id, "n_0003", get(rc_incompatible[[kind]]))

      rc_session(fx, {
        rc_restore(owner, session, id)
        events <- new.env(parent = emptyenv())
        events$log <- list()
        rc_probe_callback(fx, chat, session, spy, events, id)
        live <- rc_turns(fx$client)
        spy$messages <- list()

        expect_true(owner$navigate(2L, "next", "to-c"))
        rc_drain(session)

        expect_length(events$log, 1L)
        seen <- events$log[[1]]
        expect_identical(seen$label, "c")
        # Display-only: the selection is saved, the live model is untouched.
        expect_identical(seen$leaf, "n_0003")
        expect_identical(seen$turns, live)
        expect_identical(seen$clears, 0L)
        expect_true(length(rc_note_positions(spy)) > 0L)
        expect_true(all(
          rc_note_positions(spy) < max(rc_positions(spy, "clear"))
        ))
        expect_identical(rc_after_clear(spy), c("X", "echo: X", "C", "echo: C"))
        expect_identical(rc_private(owner)$restriction, "model_unavailable")
      })
    }
  )
}

test_that("browsing to a not-sent position skips on_restore and still replays", {
  fx <- rc_fixture()
  id <- rc_write_tree(fx, not_sent = TRUE, select = "C")
  rc_session(fx, {
    rc_restore(owner, session, id)
    events <- new.env(parent = emptyenv())
    events$log <- list()
    rc_probe_callback(fx, chat, session, spy, events, id)
    calls <- fx$restore_calls
    spy$messages <- list()

    expect_true(owner$navigate(2L, "next", "to-n"))
    rc_drain(session)

    expect_identical(owner$record@active_leaf, "n_0004")
    expect_identical(fx$restore_calls, calls)
    expect_length(events$log, 0L)
    expect_length(rc_note_positions(spy), 0L)
    expect_length(rc_positions(spy, "clear"), 1L)
    expect_true("N" %in% rc_after_clear(spy))
  })
})
