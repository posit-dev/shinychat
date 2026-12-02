hist_v2_values_cases <- jsonlite::read_json(
  testthat::test_path("fixtures", "history-values-fixture-matrix.json")
)

for (case in hist_v2_values_cases) {
  test_that(paste("values matrix:", case$name), {
    store <- LoggingStore$new()
    values <- case$at_first_input
    calls <- 0L
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      chat$history$on_save(function(previous) {
        calls <<- calls + 1L
        values
      })
      for (i in seq_along(case$exchanges)) {
        id <- sprintf("n_%04d", i)
        if (i > 1L) {
          values <- case$exchanges[[i]]
        }
        submit_chat_input(session, paste("exchange", i))
        if (i == 1L) {
          values <- case$exchanges[[i]]
        }
        wait_for(session, function() {
          identical(owner$record@nodes[[id]]@checkpoint, "valid")
        })
        expect_identical(calls, 3L * i - 1L)
        record <- only_record(store, partition)
        entry <- record$nodes[[id]]$state[["shinychat:values"]]
        expected <- case$entries[[i]]
        if (is.null(expected)) {
          expect_null(entry)
        } else {
          expect_identical(entry$kind, "shinychat:values")
          expect_identical(entry$version, 1L)
          expect_identical(entry$mode, "snapshot")
          expect_identical(
            hist_v2_values_json(entry$data),
            hist_v2_values_json(expected)
          )
        }
        expect_true(chat$history$save())
        expect_identical(calls, 3L * i)
        saved <- only_record(store, partition)
        expect_identical(saved$nodes[[id]]$state[["shinychat:values"]], entry)
        expect_identical(hist_v2_detach_record(owner$record), saved)
        expect_identical(
          hist_v2_values_json(hist_v2_resolve_values(owner$record)),
          hist_v2_values_json(values)
        )
      }
      root <- owner$record@nodes$n_0000@state[["shinychat:values"]]
      expect_identical(
        hist_v2_values_json(root@data),
        hist_v2_values_json(case$at_first_input)
      )
      expect_false(owner$save_on_disconnect())
      expect_identical(calls, 3L * length(case$exchanges))
    })
  })
}

test_that("recapturing a parent pins inherited values, including the default", {
  for (previous in list(NULL, list(dataset = "west"))) {
    record <- new_hist_v2_record("branches")
    root <- hist_v2_root_id(record)
    if (!is.null(previous)) {
      record <- hist_v2_sparse_values_entry(record, root, previous)
    }
    record <- hist_v2_open_exchange(record)
    child <- record@active_leaf
    record <- hist_v2_open_exchange(record, parent_id = root)
    own <- record@active_leaf
    record <- hist_v2_sparse_values_entry(record, own, list(dataset = "own"))
    expected <- hist_v2_resolve_values(record, child)
    record <- hist_v2_sparse_values_entry(record, root, list(dataset = "east"))
    expect_identical(hist_v2_resolve_values(record, child), expected)
    expect_identical(hist_v2_resolve_values(record, own), list(dataset = "own"))
  }
})

test_that("recapturing a parent never pins values into a not-sent child", {
  record <- hist_v2_sparse_values_entry(
    new_hist_v2_record("branches"),
    "n_0000",
    list(dataset = "west")
  )
  record <- hist_v2_open_exchange(record)
  ordinary <- record@active_leaf
  input <- new_hist_v2_stored_message(
    "user",
    list(list(content = "again", content_type = "markdown"))
  )
  record <- hist_v2_open_exchange(record, input, "n_0000")
  failed <- record@active_leaf
  record <- hist_v2_finish_exchange(
    record,
    failed,
    "error",
    "Message not sent."
  )
  record@nodes[[failed]]@checkpoint <- "invalid"
  record@nodes[[failed]]@not_sent <- TRUE
  recaptured <- hist_v2_sparse_values_entry(
    record,
    "n_0000",
    list(dataset = "east")
  )
  expect_identical(recaptured@nodes[[failed]], record@nodes[[failed]])
  expect_identical(
    hist_v2_resolve_values(recaptured, failed),
    list(dataset = "east")
  )
  expect_identical(
    hist_v2_resolve_values(recaptured, ordinary),
    list(dataset = "west")
  )
})

test_that("canonical values detach supported R data and reject unsafe members", {
  expect_identical(
    hist_v2_canonical_values(list(day = as.Date("2025-01-01"))),
    list(day = "2025-01-01")
  )
  expect_identical(
    hist_v2_canonical_values(list(missing = NA_real_)),
    list(missing = NULL)
  )
  expect_error(
    hist_v2_canonical_values(list(nested = list(fn = identity))),
    "functions"
  )
  expect_error(hist_v2_canonical_values(list(env = new.env())), "environments")
  expect_error(hist_v2_canonical_values(data.frame(x = 1)), "JSON object")
  for (value in c(NaN, Inf, -Inf)) {
    expect_error(
      hist_v2_canonical_values(list(nested = list(value))),
      "NaN or infinite"
    )
  }
})

test_that("manual capture failures do not commit model or values changes", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  mode <- "ok"
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    chat$history$on_save(function(values) {
      switch(
        mode,
        ok = list(dataset = "west"),
        callback = stop("callback failed"),
        payload = list("unnamed"),
        nan = list(x = NaN)
      )
    })
    submit_chat_input(session, "first")
    wait_for(session, function() length(store$puts) >= 3L)
    before <- hist_v2_detach_record(owner$record)
    client$set_system_prompt("changed but not committed")
    errors <- c(
      callback = "callback failed",
      payload = "named list",
      nan = "NaN"
    )
    for (mode in names(errors)) {
      expect_error(owner$save(), errors[[mode]])
      expect_identical(hist_v2_detach_record(owner$record), before)
      expect_length(store$puts, 3L)
    }
  })
})

test_that("automatic capture failures keep the previous snapshot and invalidate settlement", {
  for (failure in list(
    function() stop("callback failed"),
    function() list(1),
    function() list(x = NaN)
  )) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      calls <- 0L
      chat$history$on_save(function(values) {
        calls <<- calls + 1L
        if (calls %in% c(3L, 4L, 6L)) failure() else list(call = calls)
      })
      submit_chat_input(session, "first")
      wait_for(session, function() length(store$puts) >= 3L)
      expect_warning(
        owner$on_user_input("/second", source = "slash"),
        "Could not capture conversation values at admission"
      )
      expect_null(owner$record@nodes$n_0002@state[["shinychat:values"]])
      expect_false(owner$save())
      owner$dispatch_slash(function() {
        chat$append("second response")
        list()
      })
      expect_warning(
        session$flushReact(),
        "Could not capture settled conversation values"
      )
      expect_identical(owner$record@nodes$n_0002@checkpoint, "invalid")
      expect_null(owner$record@nodes$n_0002@state[["shinychat:values"]])
      expect_false(owner$save())
      # Restore the last valid leaf from a detached copy, then exercise failure
      # after admission has written a value, rather than inherited one.
      prior <- store$puts[[3]]
      store$put(partition, prior)
      owner$restore(prior$id)
      session$flushReact()
      expect_identical(calls, 4L)
      owner$on_user_input("/third", source = "slash")
      owner$dispatch_slash(function() {
        chat$append("third response")
        list()
      })
      expect_warning(
        session$flushReact(),
        "Could not capture settled conversation values"
      )
      expect_identical(owner$record@nodes$n_0002@checkpoint, "invalid")
      expect_identical(hist_v2_resolve_values(owner$record), list(call = 5L))
    })
  }
})

test_that("explicit save pins children and disconnect captures only the model", {
  store <- LoggingStore$new()
  client <- deterministic_chat("original prompt")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    calls <- 0L
    chat$history$on_save(function(values) {
      calls <<- calls + 1L
      list(call = calls)
    })
    submit_chat_input(session, "first")
    wait_for(session, function() length(store$puts) >= 3L)
    record <- hist_v2_open_exchange(owner$record)
    child <- record@active_leaf
    record@active_leaf <- "n_0001"
    owner$record <- record
    client$set_system_prompt("explicit prompt")
    expect_true(owner$save())
    saved <- hist_v2_record_from_list(only_record(store, partition))
    expect_identical(hist_v2_resolve_values(saved), list(call = 3L))
    expect_identical(hist_v2_resolve_values(saved, child), list(call = 2L))
    expect_identical(hist_v2_resolve_system_prompt(saved), "explicit prompt")
    expect_identical(
      hist_v2_resolve_system_prompt(saved, child),
      "original prompt"
    )
    client$set_system_prompt("disconnect prompt")
    expect_true(owner$save_on_disconnect())
    expect_identical(calls, 3L)
    expect_identical(hist_v2_resolve_values(owner$record), list(call = 3L))
  })
})

test_that("boot restore resolves inherited values without invoking save callbacks", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    chat$history$on_save(function(values) list(dataset = "west"))
    submit_chat_input(session, "first")
    wait_for(session, function() length(store$puts) >= 3L)
  })
  partition <- conversation_partition("chat", "u1")
  record <- only_record(store, partition)
  calls <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = record$id,
    on_save = function(values) {
      calls <<- calls + 1L
      list(dataset = "east")
    },
    code = {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$record@nodes$n_0001@state[["shinychat:values"]])
      expect_identical(
        hist_v2_resolve_values(owner$record),
        list(dataset = "west")
      )
      expect_identical(calls, 0L)
      expect_length(store$puts, 3L)
    }
  )
})

for (checkpoint in c("candidate", "valid")) {
  test_that(
    paste("settlement handles a failed write of checkpoint", checkpoint),
    {
      dir <- withr::local_tempdir()
      failures <- 0L
      store <- R6::R6Class(
        inherit = FileConversationStore,
        public = list(put = function(partition, record) {
          if (
            identical(record$nodes$n_0001$status, "ok") &&
              identical(record$nodes$n_0001$checkpoint, checkpoint)
          ) {
            failures <<- failures + 1L
            stop("injected pre-commit write failure")
          }
          super$put(partition, record)
        })
      )$new(dir)
      provider_calls <- 0L
      client <- deterministic_chat(reply_for = function(...) {
        provider_calls <<- provider_calls + 1L
        "unexpected"
      })
      calls <- 0L
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        chat$history$on_save(function(values) {
          calls <<- calls + 1L
          list(captured = calls)
        })
        owner$on_user_input("/first", source = "slash")
        dispatch <- function() {
          owner$dispatch_slash(function() {
            client$set_turns(list(
              ellmer::Turn("user", "/first"),
              ellmer::Turn("assistant", "terminal response")
            ))
            chat$append("terminal response")
            list()
          })
        }
        if (checkpoint == "candidate") {
          expect_warning(dispatch(), "Could not save conversation")
          session$flushReact()
        } else {
          dispatch()
          expect_identical(
            only_record(store, partition)$nodes$n_0001$checkpoint,
            "candidate"
          )
          expect_warning(session$flushReact(), "Could not settle conversation")
        }
        session$flushReact()
        expect_identical(failures, 1L)
        expect_identical(calls, 2L)
        raw <- only_record(FileConversationStore$new(dir), partition)
        if (checkpoint == "candidate") {
          expect_identical(owner$record@response_count, 1L)
          expect_identical(raw$nodes$n_0001$checkpoint, "valid")
          expect_match(history_json(raw), "terminal response", fixed = TRUE)
        } else {
          expect_identical(raw$nodes$n_0001$checkpoint, "candidate")
          expect_identical(owner$record@nodes$n_0001@checkpoint, "candidate")
          expect_identical(owner$record@response_count, 0L)
          expect_warning(
            owner$admit_wire_input(
              list(client_message_id = "blocked"),
              function(attachments) "blocked"
            ),
            "Could not send message"
          )
        }
        expect_identical(provider_calls, 0L)
      })
      if (checkpoint == "candidate") {
        reader <- FileConversationStore$new(dir)
        raw <- only_record(reader, conversation_partition("chat", "u1"))
        fresh_client <- deterministic_chat()
        with_hist_v2_chat(fresh_client, reader, restore_id = raw$id, code = {
          owner <- resolve_history_owner(session, "chat")
          expect_identical(
            hist_v2_resolve_values(owner$record),
            list(captured = 2L)
          )
          expect_identical(
            get_turns_recorded(fresh_client),
            get_turns_recorded(client)
          )
        })
      }
    }
  )
}

restore_values_fixture <- function(
  store,
  partition,
  value,
  record = new_hist_v2_record(value)
) {
  record <- hist_v2_set_state_entry(
    record,
    hist_v2_root_id(record),
    new_hist_v2_state_entry(
      "shinychat:values",
      1L,
      "snapshot",
      list(value = value)
    )
  )
  store$put(partition, hist_v2_detach_record(record))
  record
}

test_that("only the latest successful restore dispatches, even for the same record ID", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    record <- restore_values_fixture(store, partition, "first")
    observed <- character()
    chat$history$on_restore(function(values) {
      observed <<- c(observed, values$value)
    })
    owner$restore(record@id)
    restore_values_fixture(store, partition, "second", record)
    owner$restore(record@id)
    expect_error(owner$restore("missing"), "not found")
    expect_error(owner$on_user_input("early"), "before app values are restored")
    session$flushReact()
    expect_identical(observed, "second")
  })
})

test_that("one restore callback cannot mutate the values another callback sees", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    record <- restore_values_fixture(
      store,
      partition,
      list(dataset = "west"),
      new_hist_v2_record("saved settings")
    )
    seen <- list()
    chat$history$on_restore(function(values) {
      rlang::vec_poke_n(values$value, 1L, list("east"))
      seen$first <<- values$value
    })
    chat$history$on_restore(function(values) seen$second <<- values$value)

    owner$restore(record@id)
    session$flushReact()

    expect_identical(
      seen,
      list(first = list(dataset = "east"), second = list(dataset = "west"))
    )
  })
})

test_that("cancelled or replaced owners cannot dispatch queued restores", {
  for (replace in c(FALSE, TRUE)) {
    store <- LoggingStore$new()
    client <- deterministic_chat()
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      record <- restore_values_fixture(store, partition, "stale")
      observed <- FALSE
      chat$history$on_restore(function(values) observed <<- TRUE)
      owner$restore(record@id)
      if (replace) {
        set_session_chat_bookmark_info(session, history_owner_key("chat"), NULL)
        hist_v2_attach_owner(
          "chat",
          client,
          store,
          scope = "u1",
          session = session
        )
      } else {
        owner$detach()
      }
      session$flushReact()
      expect_false(observed)
    })
  }
})

test_that("reentrant restore disowns stale callbacks, cleanup and restrictions", {
  for (throws in c(FALSE, TRUE)) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      first <- restore_values_fixture(store, partition, "first")
      second <- restore_values_fixture(store, partition, "second")
      seen <- character()
      chat$history$on_restore(function(values) {
        if (identical(values$value, "first")) {
          owner$restore(second@id)
          if (throws) {
            stop("superseded callback failed")
          }
          return(invisible())
        }
        expect_error(
          owner$on_user_input("early"),
          "before app values are restored"
        )
      })
      chat$history$on_restore(function(values) seen <<- c(seen, values$value))
      owner$restore(first@id)
      if (throws) {
        expect_warning(session$flushReact(), "on_restore")
      } else {
        session$flushReact()
      }
      expect_error(
        owner$on_user_input("early"),
        "before app values are restored"
      )
      session$flushReact()
      expect_identical(seen, "second")
      expect_true(owner$on_user_input("after restore"))
    })
  }
})
