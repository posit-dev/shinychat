# Applied sibling navigation: a failure never leaves a mixed position. A
# failure before the destination is published (model restore or the store
# write) and a display failure with no callback failure all take the
# failed-restore cleanup Python's `_rewind_locked()` takes: the chat resets
# to an empty draft, the saved record is untouched by the failed move, and no
# restriction names a callback that never failed. Only an `on_restore`
# failure installs `app_restore_failed` (see test-chat_history_v2_recovery.R).

nf_fixture <- function() {
  fx <- new.env(parent = emptyenv())
  fx$store <- LoggingStore$new()
  fx$client <- deterministic_chat("old")
  fx
}

nf_private <- function(owner) owner$.__enclos_env__$private

nf_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

# X (n_0001) -> B (n_0002), plus B' (n_0003), an Edit of B left selected.
nf_build <- function(owner, session) {
  nf_send(owner, session, "X", 1L)
  nf_send(owner, session, "B", 2L)
  session$setInputs(
    chat_message_edit = list(
      index = 2L,
      content = "B prime",
      requestId = "edit",
      exchange_id = "n_0002"
    )
  )
  wait_for(session, function() identical(owner$record@response_count, 3L))
  expect_identical(owner$record@active_leaf, "n_0003")
}

nf_types <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

nf_last <- function(spy, type) tail(nf_types(spy, type), 1L)[[1]]

# What the browser shows after the last clear, and the history/metadata
# actions sent after it.
nf_after_clear <- function(spy) {
  actions <- wire_actions(spy)
  clears <- which(vapply(actions, function(x) identical(x$type, "clear"), TRUE))
  stopifnot(length(clears) > 0L)
  actions[-seq_len(max(clears))]
}

nf_shown <- function(actions) {
  messages <- Filter(function(x) identical(x$type, "message"), actions)
  vapply(messages, function(x) x$message$segments[[1]]$content, "")
}

nf_turn_count <- function(client) length(client$get_turns())

# The one coherent outcome of a failed applied move: an empty draft whose
# controls, metadata and restriction describe no conversation, with the saved
# record still available.
nf_expect_cleared <- function(owner, spy, fx, id) {
  expect_null(owner$record)
  expect_null(nf_private(owner)$restriction)
  expect_identical(nf_turn_count(fx$client), 0L)
  after <- nf_after_clear(spy)
  expect_identical(nf_shown(after), character())
  # No sibling or exchange metadata describes the position that was left.
  expect_length(Filter(function(x) x$type == "update_siblings", after), 0L)
  expect_length(
    Filter(function(x) x$type == "update_exchange_metadata", after),
    0L
  )
  update <- nf_last(spy, "history_update")
  expect_null(update$active_id)
  expect_false(update$active_read_only)
  expect_null(update$active_read_only_reason)
  expect_true(any(vapply(
    update$conversations,
    function(meta) identical(meta$id, id),
    TRUE
  )))
}

test_that("a failed put during applied navigation clears to an empty draft", {
  fx <- nf_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    nf_build(owner, session)
    id <- owner$record@id
    stored <- fx$store$get(partition, id)
    fx$store$fail_put <- id
    spy$messages <- list()

    expect_error(
      owner$navigate(2L, "prev", "to-b"),
      "injected put failure"
    )
    nf_expect_cleared(owner, spy, fx, id)

    # Nothing was written, so the saved selection is still the outgoing one.
    expect_identical(fx$store$get(partition, id), stored)

    # Every control works from the cleared draft: reopening the saved
    # conversation shows the outgoing position, and browsing works again.
    fx$store$fail_put <- character()
    spy$messages <- list()
    owner$switch_to(id)
    session$flushReact()
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(
      nf_shown(nf_after_clear(spy)),
      c("X", "echo: X", "B prime", "echo: B prime")
    )
    expect_null(nf_private(owner)$restriction)
    expect_true(owner$navigate(2L, "prev", "to-b-again"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(fx$store$get(partition, id)$active_leaf, "n_0002")
    expect_false(nf_last(spy, "history_update")$active_read_only)
  })
})

test_that("a failed model restore during applied navigation clears to an empty draft", {
  fx <- nf_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    nf_build(owner, session)
    id <- owner$record@id
    stored <- fx$store$get(partition, id)
    puts <- length(fx$store$puts)
    private <- nf_private(owner)
    unlockBinding("apply_model", private)
    private$apply_model <- function(...) stop("model restore broke")
    spy$messages <- list()

    expect_error(owner$navigate(2L, "prev", "to-b"), "model restore broke")
    nf_expect_cleared(owner, spy, fx, id)
    expect_length(fx$store$puts, puts)
    expect_identical(fx$store$get(partition, id), stored)
  })
})

test_that("a display failure with no callback failure clears without app_restore_failed", {
  fx <- nf_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    nf_build(owner, session)
    id <- owner$record@id
    private <- nf_private(owner)
    unlockBinding("replay_display", private)
    private$replay_display <- function(record) stop("publish broke")
    spy$messages <- list()

    expect_error(owner$navigate(2L, "prev", "to-b"), "publish broke")
    nf_expect_cleared(owner, spy, fx, id)
    # The move itself reached the store before the display failed.
    expect_identical(fx$store$get(partition, id)$active_leaf, "n_0002")
  })
})

test_that("a list failure after a successful put leaves the destination coherent", {
  fx <- nf_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    nf_build(owner, session)
    id <- owner$record@id
    fx$store$fail_list <- TRUE
    spy$messages <- list()

    # Publication is best-effort: the drawer update warns, the move stands.
    expect_warning(
      expect_true(owner$navigate(2L, "prev", "to-b")),
      "Could not send history navigation update"
    )
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(fx$store$get(partition, id)$active_leaf, "n_0002")
    expect_null(nf_private(owner)$restriction)
    expect_identical(
      nf_shown(nf_after_clear(spy)),
      c("X", "echo: X", "B", "echo: B")
    )
    expect_identical(
      nf_last(spy, "update_siblings")$data[["2"]],
      list(index = 0L, total = 2L)
    )
    fx$store$fail_list <- FALSE
    expect_true(owner$navigate(2L, "next", "to-b-prime"))
    expect_identical(owner$record@active_leaf, "n_0003")
  })
})
