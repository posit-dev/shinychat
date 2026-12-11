# The shared v2 conversation-lifecycle behavior matrix (vendored
# from tests/shared/history-behavior-matrix.json by `make
# r-sync-fixtures`). Python consumes the same bytes in
# test_history_behavior_matrix.py::test_behavior_matrix_case.
#
# Each seed conversation is one settled exchange (the native admission of
# user message "hello", then the settled response "echo: hello",
# automatic titling off -- `with_hist_v2_chat()`'s default `title = NULL`),
# `$active`/`$first` are the seeded ids, `$missing` is the literal id
# "does-not-exist", and every op goes through the public input handlers
# the browser drives (`hist_v2_run_history_transition()`), so no op may be
# refused or fail. Refusals and errors both warn
# (`hist_v2_run_history_transition()` calls rlang::warn on rejection and
# notify_error() on error), but only ops whose payload carries a
# requestId (delete, new) also reach the transition wire -- the same
# shapes the real browser sends -- so the runner checks both the wire
# and the warnings around the op dispatch.
#
# Two cases from the v1 matrix retire here. The edit case is CHANGED for
# v2: node-first edits create siblings, covered natively by
# test-chat_history_v2_edit.R (Python: test_history_node_first*.py).
# The navigate-without-siblings case is dropped: with no destination, R
# refuses (`hist_v2_reject_transition("target")`), while Python returns
# silently for a settled exchange and raises for an unsettled one, so
# the case cannot be shared; navigation is covered natively.
#
# Negative discrimination: `expect_failure()` requires exactly one failed
# expectation and zero successes, so `check_behavior_case()` holds ONE
# composite `expect_identical` -- the seeded-state checks are hard stops
# (`behavior_stop_unless()`), and waiting uses the expectation-free
# `behavior_poll()` instead of the shared `wait_for()`, which asserts.
# Mutating a case's expectation therefore yields exactly one failure,
# which the `expect_failure()` tests below prove for a mutated
# expectation and for an op that errors.

behavior_matrix <- jsonlite::read_json(
  test_path("fixtures", "history-behavior-matrix.json")
)

# Expectation-free wait: unlike the shared wait_for(), this emits no
# expectations, so it stays invisible to expect_failure() (see the
# turn-rewrite matrix file, which uses the same pattern).
behavior_poll <- function(session, predicate, timeout = 10) {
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
    rlang::abort("behavior matrix: the wait did not settle in time")
  }
}

# A seeded-state check as a hard stop, not an expectation: inside
# check_behavior_case() a passing expectation would break the
# negative-discrimination wrapper.
behavior_stop_unless <- function(ok, message) {
  if (!isTRUE(ok)) {
    rlang::abort(paste0("behavior matrix: ", message))
  }
}

# Map a fixture id placeholder to the run's concrete id. `NULL` (the
# `active: null` expectation) stays `NULL`; `$missing` is the literal id
# the v1 matrix used.
behavior_resolve_id <- function(placeholder, ids) {
  if (is.null(placeholder)) {
    return(NULL)
  }
  if (identical(placeholder, "$active")) {
    return(ids$active)
  }
  if (identical(placeholder, "$first")) {
    return(ids$first)
  }
  if (identical(placeholder, "$missing")) {
    return("does-not-exist")
  }
  placeholder
}

check_behavior_case <- function(case, before_op = NULL) {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "browser",
    {
      owner <- resolve_history_owner(session, "chat")
      # Browser mode defers the initial decision to the browser's
      # remembered conversation id. A browser with no remembered
      # conversation reports the empty id, which announces the empty
      # history and unblocks admission (the same input shape the
      # turn-rewrite matrix drives).
      session$setInputs(chat_history_current_id = "")
      behavior_poll(session, function() owner$ready())

      behavior_stop_unless(
        case$seed$conversations %in% c(1L, 2L),
        paste0("unknown seed count ", case$seed$conversations)
      )

      # One settled exchange: the native admission of "hello" and the
      # deterministic client's settled "echo: hello" reply.
      seed_exchange <- function(step) {
        submit_chat_input(session, "hello")
        behavior_poll(session, function() {
          identical(owner$record@response_count, 1L)
        })
        behavior_stop_unless(
          identical(
            owner$record@nodes[[owner$record@active_leaf]]@status,
            "ok"
          ),
          "the seeded exchange did not settle"
        )
        owner$record@id
      }

      ids <- list()
      ids$first <- seed_exchange(1L)
      ids$active <- ids$first
      if (identical(case$seed$conversations, 2L)) {
        session$setInputs(chat_history_new = list(requestId = "seed-new"))
        behavior_poll(session, function() {
          is.null(shiny::isolate(owner$conversation_id()))
        })
        ids$active <- seed_exchange(2L)
      }

      # A hook for the discrimination tests: it may degrade the store after
      # seeding, so the op meets a fault of the test's choosing.
      if (!is.null(before_op)) {
        before_op(store, ids)
      }

      expected <- case$expect
      # The active record's detached JSON form, captured before the op
      # for the `active_unchanged` guard.
      active_before <- if ("active_unchanged" %in% names(expected)) {
        hist_v2_detach_record(owner$record)
      }

      operation <- case$operation
      target <- behavior_resolve_id(operation$target, ids)
      # Only the op's own wire traffic belongs to the refusal check.
      spy$messages <- list()
      # Every refusal and error path warns (see the file header); count
      # the warnings the op dispatch emits, muffled so they stay
      # invisible to expect_failure() in the discrimination tests.
      signals <- new.env(parent = emptyenv())
      signals$warned <- 0L
      behavior_run_op <- function(expr) {
        withCallingHandlers(
          expr,
          warning = function(w) {
            signals$warned <- signals$warned + 1L
            invokeRestart("muffleWarning")
          }
        )
      }
      behavior_run_op({
        if (identical(operation$op, "rename")) {
          session$setInputs(
            chat_history_rename = list(
              id = target,
              title = operation$title
            )
          )
        } else if (identical(operation$op, "delete")) {
          session$setInputs(
            chat_history_delete = list(
              id = target,
              requestId = "op-delete"
            )
          )
        } else if (identical(operation$op, "select")) {
          session$setInputs(chat_history_select = list(id = target))
        } else if (identical(operation$op, "new")) {
          session$setInputs(chat_history_new = list(requestId = "op-new"))
        } else {
          behavior_stop_unless(
            FALSE,
            paste0("unknown op ", operation$op)
          )
        }
        session$flushReact()
      })
      expected_active <- behavior_resolve_id(expected$active, ids)
      behavior_poll(session, function() {
        identical(shiny::isolate(owner$conversation_id()), expected_active)
      })

      # Fold every check into ONE composite expectation (see the file
      # header): mutating any expectation must fail exactly once.
      actual <- list()
      expected_actual <- list()
      for (key in names(expected)) {
        if (identical(key, "active")) {
          actual[[key]] <- shiny::isolate(owner$conversation_id())
          expected_actual[[key]] <- expected_active
        } else if (identical(key, "active_unchanged")) {
          actual[[key]] <- identical(
            active_before,
            hist_v2_detach_record(owner$record)
          )
          expected_actual[[key]] <- expected[[key]]
        } else if (identical(key, "active_matches_stored")) {
          active_now <- shiny::isolate(owner$conversation_id())
          behavior_stop_unless(
            !is.null(active_now),
            "no active conversation to compare with its stored copy"
          )
          actual[[key]] <- identical(
            hist_v2_detach_record(owner$record),
            store$get(owner$partition, active_now)
          )
          expected_actual[[key]] <- expected[[key]]
        } else if (identical(key, "active_title")) {
          actual[[key]] <- hist_v2_detach_record(owner$record)$title
          expected_actual[[key]] <- expected[[key]]
        } else if (identical(key, "active_title_source")) {
          actual[[key]] <- hist_v2_detach_record(owner$record)$title_source
          expected_actual[[key]] <- expected[[key]]
        } else if (identical(key, "stored_ids")) {
          actual[[key]] <- sort(vapply(
            store$list(owner$partition),
            function(meta) meta$id,
            character(1)
          ))
          expected_actual[[key]] <- sort(vapply(
            expected[[key]],
            function(placeholder) {
              behavior_resolve_id(placeholder, ids)
            },
            character(1)
          ))
        } else if (identical(key, "stored")) {
          stored_actual <- list()
          stored_expected <- list()
          for (placeholder in names(expected$stored)) {
            stored_id <- behavior_resolve_id(placeholder, ids)
            raw <- store$get(owner$partition, stored_id)
            stored_actual[[stored_id]] <- list(
              title = raw$title,
              title_source = raw$title_source
            )
            stored_expected[[stored_id]] <- expected$stored[[placeholder]]
          }
          actual[[key]] <- stored_actual
          expected_actual[[key]] <- stored_expected
        } else {
          behavior_stop_unless(FALSE, paste0("unknown expectation ", key))
        }
      }
      # No op may be refused or fail: the transition wire carries no
      # rejection, and neither refusal nor error path warned.
      actual$refused <- sum(vapply(
        wire_actions(spy),
        function(action) {
          identical(action$type, "history_transition_rejected")
        },
        numeric(1)
      ))
      expected_actual$refused <- 0
      actual$warned <- signals$warned
      expected_actual$warned <- 0L

      expect_identical(actual, expected_actual)
    }
  )
}

test_that("behavior matrix shape", {
  expect_identical(behavior_matrix$schema_version, 2L)
  names <- vapply(
    behavior_matrix$cases,
    function(case) case$name,
    character(1)
  )
  expect_identical(names, unique(names))
  known_ops <- c("rename", "delete", "select", "new")
  known_expect <- c(
    "active",
    "active_unchanged",
    "active_matches_stored",
    "active_title",
    "active_title_source",
    "stored_ids",
    "stored"
  )
  for (case in behavior_matrix$cases) {
    expect_true(case$operation$op %in% known_ops, info = case$name)
    expect_true(
      all(names(case$expect) %in% known_expect),
      info = case$name
    )
    expect_true(
      identical(case$operation$op, "new") || !is.null(case$operation$target),
      info = case$name
    )
  }
})

for (case in behavior_matrix$cases) {
  test_that(paste("behavior matrix:", case$name), {
    check_behavior_case(case)
  })
}

# Each negative mutates ONE expectation key of a fixture case and requires
# the single failed expectation to name that key (the composite compares
# `actual` against `expected_actual` by key).
behavior_case_named <- function(name) {
  Filter(function(case) identical(case$name, name), behavior_matrix$cases)[[1]]
}

test_that("behavior matrix rejects a mutated active title", {
  case <- behavior_matrix$cases[[1]]
  # Mutate a copy directly: the fixture lists are copied on modify, so
  # `case` itself stays intact for its own test.
  mutated <- case
  mutated$expect$active_title <- "mutated expectation"
  expect_failure(check_behavior_case(mutated), "active_title")
})

test_that("behavior matrix rejects mutated stored ids", {
  mutated <- behavior_case_named("delete_active_clears_the_active_conversation")
  mutated$expect$stored_ids <- list("$active")
  expect_failure(check_behavior_case(mutated), "stored_ids")
})

test_that("behavior matrix rejects a wrongly unchanged active record", {
  # A rename that changes the active record must not satisfy `active_unchanged`.
  mutated <- behavior_case_named(
    "rename_active_normalizes_title_and_marks_user_source"
  )
  mutated$expect$active_unchanged <- TRUE
  expect_failure(check_behavior_case(mutated), "active_unchanged")
})

test_that("behavior matrix rejects an op that errors", {
  # A constructed case outside the fixture: renaming the active
  # conversation while the store's put() throws for it. The transition
  # handler turns the error into a notification and warning, which the
  # runner counts. No fixture case is allowed to behave this way; this
  # proves the runner detects it.
  mutated <- list(
    name = "constructed_rename_with_failing_put",
    seed = list(conversations = 1L),
    operation = list(op = "rename", target = "$active", title = "New Title"),
    expect = list(active = "$active")
  )
  expect_failure(
    check_behavior_case(
      mutated,
      before_op = function(store, ids) store$fail_put <- ids$active
    ),
    "warned"
  )
})
