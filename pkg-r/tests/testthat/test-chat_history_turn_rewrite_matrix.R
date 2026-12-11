# The shared turn-rewrite matrix (vendored from
# tests/shared/history-turn-rewrite-matrix.json by `make r-sync-fixtures`).
# Python consumes the same bytes in
# test_history_turn_rewrite_matrix.py::test_turn_rewrite_scenario.
#
# #421: when the client rewrites its own turn list between exchanges
# (`set_turns()` compaction), switching away and back must restore the
# rewritten turns plus the post-rewrite response -- never the stale
# pre-rewrite turn log the v1 engine persisted. The second case rewrites the
# context below the one admitted for the exchange (a shrink during the
# response): terminal capture must still store a complete snapshot rather
# than refuse the checkpoint.
#
# The case runs through the production owner end to end: a real
# FileConversationStore (records go through on-disk files), a
# deterministic ellmer client whose replies are the case's `response`
# contents in order, and lifecycle steps driven the way the browser drives
# them (`chat_history_new` / `chat_history_select` inputs), with the final
# expectations covering the client's restored turns, the response count,
# the display the switch replayed to the browser, the stored record and
# the second exchange's `shinychat:turns` entry mode.
#
# Negative discrimination: `expect_failure()` requires exactly one failed
# expectation and zero successes, so `run_turn_rewrite_case()` contains no
# other testthat expectation -- the step checks are hard stops, waiting
# uses an expectation-free poll (the shared `wait_for()` asserts), and the
# whole result is ONE composite `expect_identical`. Mutating the case's
# `expect` therefore yields exactly one failure, which the two
# `expect_failure()` tests below prove.

rewrite_matrix <- jsonlite::read_json(
  test_path("fixtures", "history-turn-rewrite-matrix.json")
)

# The step `turns` entries are plain {role, content} maps; build the same
# shape the turn-storage tests build (ts_turn()).
rewrite_turn <- function(turn) {
  ellmer::Turn(turn$role, list(ellmer::ContentText(turn$content)))
}

# The client's live turns, mapped to the matrix's {role, content} shape
# with the text of each turn's first ContentText segment.
rewrite_turn_view <- function(client) {
  lapply(client$get_turns(), function(turn) {
    list(role = turn@role, content = turn@contents[[1]]@text)
  })
}

# Expectation-free wait: unlike the shared wait_for(), this emits no
# expectations, so it stays invisible to expect_failure().
rewrite_poll <- function(session, predicate, timeout = 10) {
  deadline <- Sys.time() + timeout
  while (!isTRUE(predicate()) && Sys.time() < deadline) {
    later::run_now(0.02)
    session$flushReact()
  }
  # Drain trailing promise callbacks (stream completions) the way
  # wait_for() does, then judge the outcome.
  for (i in 1:5) {
    later::run_now(0.02)
    session$flushReact()
  }
  if (!isTRUE(predicate())) {
    rlang::abort("turn rewrite matrix: the exchange did not settle in time")
  }
}

# A step check as a hard stop, not an expectation: see the file header.
rewrite_stop_unless <- function(ok, message) {
  if (!isTRUE(ok)) {
    rlang::abort(paste0("turn rewrite matrix: ", message))
  }
}

# The messages the switch replayed to the browser, straight from the
# session spy (the same wire the recovery tests read with rc_displayed()).
rewrite_displayed <- function(spy) {
  actions <- Filter(
    function(action) identical(action$type, "message"),
    wire_actions(spy)
  )
  lapply(actions, function(action) {
    list(
      role = action$message$role,
      content = action$message$segments[[1]]$content
    )
  })
}

# The store's single record, without only_record()'s expect_length():
# inside run_turn_rewrite_case() a passing expectation would break the
# negative-discrimination wrapper.
rewrite_only_record <- function(store, partition) {
  metas <- store$list(partition)
  rewrite_stop_unless(length(metas) == 1L, "the partition holds one record")
  store$get(partition, metas[[1]]$id)
}

run_turn_rewrite_case <- function(case) {
  responses <- vapply(
    Filter(function(step) identical(step$op, "response"), case$steps),
    function(step) step$content,
    character(1)
  )
  response_turns <- lapply(
    Filter(function(step) identical(step$op, "response"), case$steps),
    function(step) step$turns
  )
  # A `response` step whose `turns` hold fewer turns than the client has
  # when its stream finishes is a below-admission shrink: the client
  # rewrites its own context (compaction, truncation) inside the exchange,
  # after admission and before terminal capture. Python's harness sets the
  # step's turns directly before settling; this is the same fact, produced
  # by the client mid-exchange. Any other mismatch is left for the step
  # check below to reject.
  client <- deterministic_chat(
    reply_for = function(prompt, seq) responses[[seq]],
    tail_for = function(seq) {
      target <- response_turns[[seq]]
      if (length(target) < length(client$get_turns())) {
        client$set_turns(lapply(target, rewrite_turn))
      }
      ""
    }
  )
  store <- FileConversationStore$new(withr::local_tempdir())
  conversation_id <- NULL
  response_count <- 0L

  with_hist_v2_chat(client, store, restore_mode = "browser", {
    owner <- resolve_history_owner(session, "chat")
    # Browser mode defers the initial decision to the browser's remembered
    # conversation id. A browser with no remembered conversation reports
    # the empty id, which announces the empty history and unblocks
    # admission (the same input shape test-chat_history_public.R drives).
    session$setInputs(chat_history_current_id = "")
    rewrite_poll(session, function() owner$ready())
    for (step in case$steps) {
      if (identical(step$op, "input")) {
        submit_chat_input(session, step$content)
        if (is.null(conversation_id)) {
          # The first input opens the conversation; its id is what the
          # switch_to step switches back to.
          rewrite_poll(session, function() !is.null(owner$record))
          conversation_id <<- owner$record@id
        }
      } else if (identical(step$op, "response")) {
        response_count <<- response_count + 1L
        rewrite_poll(session, function() {
          identical(owner$record@response_count, response_count)
        })
        rewrite_stop_unless(
          identical(rewrite_turn_view(client), step$turns),
          "the client turns after the response do not match the step"
        )
      } else if (identical(step$op, "client_set_turns")) {
        client$set_turns(lapply(step$turns, rewrite_turn))
      } else if (identical(step$op, "new_chat")) {
        session$setInputs(chat_history_new = list(requestId = "m-new"))
      } else if (identical(step$op, "switch_to")) {
        # Only the switch's replay belongs to the display assertion.
        spy$messages <- list()
        session$setInputs(chat_history_select = list(id = conversation_id))
        rewrite_poll(session, function() {
          !is.null(owner$record) &&
            identical(owner$record@id, conversation_id)
        })
      }
    }

    expected <- case$expect
    # The case has exactly two exchanges, so the active leaf is the second
    # one -- the exchange whose terminal capture ran against the rewritten
    # (non-prefix) client context.
    second_exchange <- owner$record@nodes[[owner$record@active_leaf]]
    expect_identical(
      list(
        turns = rewrite_turn_view(client),
        response_count = owner$record@response_count,
        display = rewrite_displayed(spy),
        stored_record = rewrite_only_record(store, partition),
        second_exchange_turns_mode = second_exchange@state[[
          "shinychat:turns"
        ]]@mode
      ),
      list(
        turns = expected$turns,
        response_count = as.integer(expected$response_count),
        display = expected$display,
        stored_record = hist_v2_detach_record(owner$record),
        second_exchange_turns_mode = "snapshot"
      )
    )
  })
}

test_that("turn rewrite matrix shape", {
  # Python pins the #421 case by name; the fixture is shared bytes, so
  # the same pin keeps the vendored copy from drifting.
  expect_setequal(
    vapply(rewrite_matrix, function(case) case$name, character(1)),
    c(
      "set_turns_compaction_survives_switch_round_trip",
      "below_admission_shrink_survives_switch_round_trip"
    )
  )
  known_ops <- c(
    "input",
    "response",
    "client_set_turns",
    "new_chat",
    "switch_to"
  )
  for (case in rewrite_matrix) {
    expect_true(length(case$steps) > 0, info = case$name)
    for (index in seq_along(case$steps)) {
      step <- case$steps[[index]]
      expect_true(step$op %in% known_ops, info = case$name)
      if (step$op %in% c("input", "response")) {
        expect_true(!is.null(step$content), info = case$name)
      }
      if (step$op %in% c("input", "response", "client_set_turns")) {
        expect_true(length(step$turns) > 0, info = case$name)
      }
    }
    expect_setequal(names(case$expect), c("turns", "display", "response_count"))
  }
})

for (case in rewrite_matrix) {
  test_that(paste("turn rewrite matrix:", case$name), {
    run_turn_rewrite_case(case)
  })
}

test_that("turn rewrite matrix rejects a mutated response count", {
  case <- rewrite_matrix[[1]]
  # Mutate a copy directly: modifyList() does not merge into the nested
  # unnamed turn lists, and the mutation would be silently dropped.
  mutated <- case
  mutated$expect$response_count <- case$expect$response_count + 1L
  expect_failure(run_turn_rewrite_case(mutated), "response_count")
})

test_that("turn rewrite matrix rejects a mutated expected turn", {
  case <- rewrite_matrix[[1]]
  mutated <- case
  mutated$expect$turns[[1]]$content <- paste0(
    mutated$expect$turns[[1]]$content,
    " (mutated)"
  )
  expect_failure(run_turn_rewrite_case(mutated), "turns")
})

test_that("turn rewrite matrix rejects a mutated expected display", {
  case <- rewrite_matrix[[1]]
  mutated <- case
  mutated$expect$display[[1]]$content <- paste0(
    mutated$expect$display[[1]]$content,
    " (mutated)"
  )
  expect_failure(run_turn_rewrite_case(mutated), "display")
})
