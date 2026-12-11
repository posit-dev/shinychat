for (keep_prefix in c(TRUE, FALSE)) {
  test_that(
    paste("edit restores before streaming; retained prefix:", keep_prefix),
    {
      store <- FileConversationStore$new(dir = withr::local_tempdir())
      settings <- shiny::reactiveVal("initial")
      events <- new.env(parent = emptyenv())
      events$log <- list()
      client <- deterministic_chat("old", reply_for = function(prompt, seq) {
        events$log[[length(events$log) + 1L]] <<- list(
          event = "provider",
          prompt = prompt,
          system = client$get_system_prompt(),
          prefix = get_turns_recorded(client)
        )
        paste0("echo: ", prompt[[1]])
      })

      with_hist_v2_chat(
        client,
        store,
        on_save = function(values) {
          list(setting = settings())
        },
        {
          owner <- resolve_history_owner(session, "chat")
          owner$on_user_input("X")
          session$setInputs(chat_user_input = "X")
          wait_for(session, function() {
            identical(owner$record@response_count, 1L)
          })
          settings("outgoing")
          owner$on_user_input("Y")
          session$setInputs(chat_user_input = "Y")
          wait_for(session, function() {
            identical(owner$record@response_count, 2L)
          })
          before <- hist_v2_record_from_list(only_record(store, partition))
          events$log <- list()
          owner$add_restore_callback(function(values) {
            events$log[[length(events$log) + 1L]] <<- list(
              event = "restore",
              values = values
            )
            settings(values$setting)
            client$set_system_prompt("new")
            if (!keep_prefix) client$set_turns(list())
          })
          session$setInputs(
            chat_message_edit = list(
              index = 2L,
              content = "Y prime",
              requestId = "edit",
              exchange_id = "n_0002"
            )
          )
          wait_for(session, function() {
            identical(owner$record@response_count, 3L)
          })
          after <- hist_v2_record_from_list(only_record(store, partition))
          expect_identical(
            vapply(events$log, `[[`, "", "event"),
            c("restore", "provider")
          )
          expect_identical(
            events$log[[1]]$values,
            hist_v2_resolve_values(before, "n_0001")
          )
          expect_identical(events$log[[2]]$prompt, list("Y prime"))
          expect_identical(events$log[[2]]$system, "new")
          expected_prefix <- if (keep_prefix) {
            hist_v2_resolve_turns(before, "n_0001")
          } else {
            list()
          }
          expect_identical(
            lapply(events$log[[2]]$prefix, hist_v2_canonical_turn_json),
            lapply(expected_prefix, hist_v2_canonical_turn_json)
          )
          expect_identical(
            hist_v2_resolve_turns(after, "n_0002"),
            hist_v2_resolve_turns(before, "n_0002")
          )
          expect_identical(
            hist_v2_resolve_system_prompt(after, "n_0002"),
            "old"
          )
          expect_identical(
            hist_v2_resolve_system_prompt(after, "n_0001"),
            "old"
          )
          expect_identical(
            hist_v2_resolve_system_prompt(after, "n_0003"),
            "new"
          )
          expect_identical(after@nodes$n_0001@children, c("n_0002", "n_0003"))
        }
      )
    }
  )
}

test_that("repeated edits branch from the original parent and capture drift before dispatch", {
  store <- LoggingStore$new()
  client <- deterministic_chat("original prompt")
  setting <- shiny::reactiveVal("root value")
  rewound <- list()
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) list(setting = setting()),
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "Original")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      before <- only_record(store, partition)
      owner$add_restore_callback(function(values) {
        rewound[[length(rewound) + 1L]] <<- list(
          values = values,
          prompt = client$get_system_prompt(),
          turns = client$get_turns()
        )
        edit <- length(rewound)
        setting(paste("edited", edit))
        client$set_system_prompt(paste("prompt", edit))
        client$add_turn(
          ellmer::Turn(
            "user",
            list(ellmer::ContentText(paste("restore drift", edit)))
          ),
          ellmer::Turn("assistant", list(ellmer::ContentText("acknowledged"))),
          log_tokens = FALSE
        )
      })
      for (edit in 1:2) {
        target <- owner$record@active_leaf
        session$setInputs(
          chat_message_edit = list(
            index = 0L,
            content = paste("Replacement", edit),
            requestId = paste0("edit-", edit),
            exchange_id = target
          )
        )
        wait_for(session, function() {
          identical(owner$record@response_count, edit + 1L)
        })
        child <- owner$record@active_leaf
        admitted <- Filter(
          function(raw) {
            identical(raw$active_leaf, child) &&
              identical(raw$nodes[[child]]$status, "pending")
          },
          store$puts
        )
        # Staging first projects the child without dispatching the input.
        # Check the last pending write, after admission but before provider work.
        frame <- hist_v2_record_from_list(tail(admitted, 1L)[[1L]])
        expect_identical(
          hist_v2_resolve_system_prompt(frame, child),
          paste("prompt", edit)
        )
        expect_identical(
          hist_v2_resolve_values(frame, child),
          list(setting = paste("edited", edit))
        )
        expect_identical(
          vapply(
            hist_v2_resolve_turns(frame, child),
            turn_fallback_markdown,
            ""
          ),
          c(paste("restore drift", edit), "acknowledged")
        )
      }
      original <- list(
        values = list(setting = "root value"),
        prompt = "original prompt",
        turns = list()
      )
      expect_identical(rewound, list(original, original))
      after <- only_record(store, partition)
      expect_identical(after$nodes$n_0000$state, before$nodes$n_0000$state)
      expect_identical(after$nodes$n_0001$state, before$nodes$n_0001$state)
      expect_identical(
        after$nodes$n_0000$children,
        list("n_0001", "n_0002", "n_0003")
      )
      parsed <- hist_v2_record_from_list(after)
      expect_identical(
        hist_v2_resolve_system_prompt(parsed, "n_0002"),
        "prompt 1"
      )
      expect_identical(
        hist_v2_resolve_system_prompt(parsed, "n_0003"),
        "prompt 2"
      )
    }
  )
})

test_that("active staged admission consumes its identity before a replay", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  client <- deterministic_chat("old")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("X")
    session$setInputs(chat_user_input = "X")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    captures <- 0L
    owner$add_save_callback(function(values) {
      captures <<- captures + 1L
      values
    })
    edit <- function(exchange_id) {
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "X prime",
          requestId = exchange_id,
          exchange_id = exchange_id
        )
      )
    }
    spy$messages <- list()
    expect_warning(edit("unknown"), "Could not edit the saved message")
    expect_false(
      "history_edit_projection" %in%
        vapply(wire_actions(spy), function(x) x$type %||% "", "")
    )
    expect_identical(captures, 0L)
    edit("n_0001")
    wait_for(session, function() identical(owner$record@response_count, 2L))
    expect_identical(owner$record@active_leaf, "n_0002")
    baseline <- captures
    before <- only_record(store, partition)
    admit <- owner$.__enclos_env__$private$admit_staged
    expect_error(
      admit("n_0002", function() stop("unexpected acceptance")),
      "not the active submission"
    )
    spy$messages <- list()
    expect_no_warning(edit("n_0001"))
    expect_false(
      "history_edit_projection" %in%
        vapply(wire_actions(spy), function(x) x$type %||% "", "")
    )
    expect_identical(captures, baseline)
    expect_identical(only_record(store, partition), before)
  })
})

# The `projection` boundary has its own proof below: a failed projection
# send now retains the staged attempt as a not-sent position instead of
# rolling it back.
for (fault in c("restore", "clear", "invalid prompt", "put")) {
  test_that(paste("edit failure settles at the", fault, "boundary"), {
    fault_store <- R6::R6Class(
      "EditFaultStore",
      inherit = FileConversationStore,
      public = list(
        fail = FALSE,
        attempts = 0L,
        put = function(partition, record) {
          self$attempts <- self$attempts + 1L
          if (self$fail) {
            stop("first put failed")
          }
          super$put(partition, record)
        }
      )
    )
    store <- fault_store$new(dir = withr::local_tempdir())
    calls <- new.env(parent = emptyenv())
    calls$provider <- 0L
    client <- deterministic_chat("old", reply_for = function(prompt, seq) {
      calls$provider <- calls$provider + 1L
      "answer"
    })
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("X")
      session$setInputs(chat_user_input = "X")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      before <- only_record(store, partition)
      attempts <- store$attempts
      store$fail <- fault == "put"
      calls$restore <- 0L
      owner$add_restore_callback(function(values) {
        calls$restore <- calls$restore + 1L
        if (fault == "restore") {
          stop("restore failed")
        }
        if (fault == "clear") {
          expect_error(owner$new_chat(), class = "shinychat_history_rejected")
          expect_error(
            owner$delete(owner$record@id),
            class = "shinychat_history_rejected"
          )
          chat$clear()
        }
        unlockBinding("get_system_prompt", client)
        client$get_system_prompt <- function() 42
        lockBinding("get_system_prompt", client)
      })
      spy$messages <- list()
      expect_warning(
        session$setInputs(
          chat_message_edit = list(
            index = 0L,
            content = "replacement",
            requestId = "edit",
            exchange_id = "n_0001"
          )
        ),
        "Could not edit the saved message"
      )
      expect_identical(calls$provider, 1L)
      restored <- fault %in% c("restore", "clear", "invalid prompt")
      expect_identical(calls$restore, if (restored) 1L else 0L)
      expect_identical(chat$last_input(), "X")
      types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
      expect_identical(sum(types == "history_transition_complete"), 1L)
      expect_false("history_transition_rejected" %in% types)
      expect_false("input_received" %in% types)
      expect_identical(sum(types == "history_edit_projection"), 1L)
      after <- only_record(store, partition)
      node <- owner$record@nodes$n_0002
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(node@status, "error")
      expect_identical(node@error@message, "Message not sent.")
      expect_identical(node@checkpoint, "invalid")
      expect_true(node@not_sent)
      expect_true("remove_loading" %in% types)
      # The client settles before its composer unlocks. The last
      # `history_update` and `update_exchange_metadata` precede
      # `remove_loading`, and neither follows it before the transition
      # completes (Python's `_fail_staged_input` never unlocks first
      # either).
      complete <- which(types == "history_transition_complete")
      unlock <- which(types == "remove_loading")
      settled <- seq_len(unlock - 1L)
      expect_true(any(types[settled] == "history_update"))
      expect_true(any(types[settled] == "update_exchange_metadata"))
      expect_false(any(
        types[seq_along(types) > unlock & seq_along(types) < complete] %in%
          c("history_update", "update_exchange_metadata")
      ))
      expect_true(any(vapply(
        wire_actions(spy),
        function(action) {
          identical(action$type, "history_update") &&
            isTRUE(action$active_read_only)
        },
        logical(1)
      )))
      expect_error(owner$on_user_input("blocked"), "Cannot continue")
      # Only a throwing on_restore callback restricts the record (the
      # `clear` callback raises when it clears the chat mid-restore); the
      # other faults leave a selection-derived read-only not-sent position.
      private <- owner$.__enclos_env__$private
      expect_identical(
        private$restriction,
        if (fault %in% c("restore", "clear")) "app_restore_failed"
      )
      expect_true(private$selected_not_sent())
      if (restored) {
        expect_identical(store$attempts, attempts + 2L)
        expect_identical(after$active_leaf, "n_0002")
        expect_identical(after$nodes$n_0002$status, "error")
        expect_identical(after$nodes$n_0001, before$nodes$n_0001)
      } else {
        expect_identical(store$attempts, attempts + 1L)
        expect_identical(after, before)
      }
    })
  })
}

# A failed projection send is a delivery failure, not a reason to roll the
# staged attempt back: the retained not-sent position is durable, selected,
# read-only, and recovers through Retry (Python's retain-and-recover).
test_that("a failed projection send retains the staged edit as not-sent", {
  fault_store <- R6::R6Class(
    "ProjectionFaultStore",
    inherit = FileConversationStore,
    public = list(
      attempts = 0L,
      put = function(partition, record) {
        self$attempts <- self$attempts + 1L
        super$put(partition, record)
      }
    )
  )
  store <- fault_store$new(dir = withr::local_tempdir())
  calls <- new.env(parent = emptyenv())
  calls$provider <- 0L
  client <- deterministic_chat("old", reply_for = function(prompt, seq) {
    calls$provider <- calls$provider + 1L
    "answer"
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("X")
    session$setInputs(chat_user_input = "X")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    before <- only_record(store, partition)
    attempts <- store$attempts
    sender <- session$sendCustomMessage
    session$sendCustomMessage <- function(type, message) {
      if (identical(message$action$type, "history_edit_projection")) {
        stop("projection delivery failed")
      }
      sender(type, message)
    }
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "replacement",
          requestId = "edit",
          exchange_id = "n_0001"
        )
      ),
      "Could not edit the saved message"
    )

    # The staged attempt is retained, never rolled back to the original
    # branch.
    node <- owner$record@nodes$n_0002
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(node@status, "error")
    expect_identical(node@error@message, "Message not sent.")
    expect_identical(node@checkpoint, "invalid")
    expect_true(node@not_sent)
    expect_length(node@state, 0L)
    expect_identical(
      as.character(unlist(owner$record@nodes$n_0000@children)),
      c("n_0001", "n_0002")
    )

    # The retained attempt is durable: one put wrote the not-sent outcome.
    after <- only_record(store, partition)
    expect_identical(store$attempts, attempts + 1L)
    expect_identical(after$active_leaf, "n_0002")
    expect_identical(after$nodes$n_0002$status, "error")
    expect_identical(after$nodes$n_0002$checkpoint, "invalid")
    expect_true(after$nodes$n_0002$not_sent)
    expect_identical(
      as.character(unlist(after$nodes$n_0000$children)),
      c("n_0001", "n_0002")
    )

    # The attempt never reached the provider and never rewound the model.
    expect_identical(calls$provider, 1L)
    expect_identical(chat$last_input(), "X")

    # Composer state: the not-sent position is selected, read-only, and
    # denies typed follow-up; the failed projection itself never went out.
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_false("history_edit_projection" %in% types)
    expect_false("input_received" %in% types)
    expect_true("remove_loading" %in% types)
    expect_identical(sum(types == "history_transition_complete"), 1L)
    expect_false("history_transition_rejected" %in% types)
    update <- Filter(
      function(action) identical(action$type, "history_update"),
      wire_actions(spy)
    )[[1]]
    expect_true(update$active_read_only)
    expect_true(update$active_can_resubmit)
    metadata <- Filter(
      function(action) identical(action$type, "update_exchange_metadata"),
      wire_actions(spy)
    )[[1]]$data[["0"]]
    expect_identical(metadata$status, "error")
    expect_true(metadata$preparation_failed)
    expect_identical(metadata$error_message, "Message not sent.")
    expect_true(metadata$retryable)
    private <- owner$.__enclos_env__$private
    expect_null(private$restriction)
    expect_true(private$selected_not_sent())
    expect_error(owner$on_user_input("blocked"), "Cannot continue")

    # Recovery through Retry: a new sibling under the valid parent runs.
    session$sendCustomMessage <- sender
    spy$messages <- list()
    session$setInputs(
      chat_message_resubmit = list(
        index = 0L,
        kind = "retry",
        requestId = "retry-1"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 2L))
    expect_identical(calls$provider, 2L)
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(
      as.character(unlist(owner$record@nodes$n_0000@children)),
      c("n_0001", "n_0002", "n_0003")
    )
    expect_identical(owner$record@nodes$n_0003@status, "ok")
    expect_identical(owner$record@nodes$n_0003@checkpoint, "valid")
    expect_identical(
      owner$record@nodes$n_0003@input@segments[[1]]$content,
      "replacement"
    )
    after <- only_record(store, partition)
    expect_true(after$nodes$n_0002$not_sent)
    expect_identical(after$nodes$n_0003$checkpoint, "valid")
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_identical(sum(types == "history_edit_projection"), 1L)
    expect_identical(sum(types == "history_transition_complete"), 1L)
    expect_false("history_transition_rejected" %in% types)
  })
})

test_that("an unreadable outgoing descendant does not block an edit", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  calls <- new.env(parent = emptyenv())
  calls$provider <- 0L
  client <- deterministic_chat("old", reply_for = function(prompt, seq) {
    calls$provider <- calls$provider + 1L
    "answer"
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("X")
    session$setInputs(chat_user_input = "X")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    record <- hist_v2_open_exchange(owner$record)
    record <- hist_v2_set_state_entry(
      record,
      "n_0002",
      new_hist_v2_state_entry(
        "shinychat:turns",
        1L,
        "delta",
        list(list(class = "invalid"))
      )
    )
    record@active_leaf <- "n_0001"
    owner$record <- record
    store$put(partition, hist_v2_detach_record(record))
    before <- only_record(store, partition)
    client$set_turns(list())
    spy$messages <- list()
    session$setInputs(
      chat_message_edit = list(
        index = 0L,
        content = "replacement",
        requestId = "edit",
        exchange_id = "n_0001"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 2L))
    after <- only_record(store, partition)
    expect_identical(calls$provider, 2L)
    expect_identical(after$nodes$n_0001, before$nodes$n_0001)
    expect_identical(after$nodes$n_0002, before$nodes$n_0002)
    expect_identical(after$nodes$n_0003$parent_id, "n_0000")
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_true("history_edit_projection" %in% types)
    expect_false("history_transition_rejected" %in% types)
  })
})

test_that("navigation preflights target state and restricts a failed app restore", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  calls <- 0L
  client <- deterministic_chat("prompt", reply_for = function(prompt, seq) {
    calls <<- calls + 1L
    "answer"
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    for (i in 1:2) {
      question <- c("X", "Y")[[i]]

      owner$on_user_input(question)
      session$setInputs(chat_user_input = question)
      wait_for(session, function() identical(owner$record@response_count, i))
    }
    session$setInputs(
      chat_message_edit = list(
        index = 2L,
        content = "replacement",
        requestId = "edit"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 3L))
    healthy <- owner$record
    broken <- hist_v2_set_state_entry(
      healthy,
      "n_0002",
      new_hist_v2_state_entry("shinychat:values", 1L, "snapshot", list("bad"))
    )
    owner$record <- broken
    before <- only_record(store, partition)
    turns <- client$get_turns()
    spy$messages <- list()
    # Malformed state propagates as a plain error; only the generic
    # notification reports it, never a refusal.
    expect_error(
      owner$navigate(2L, "prev", "bad"),
      "Invalid shinychat:values snapshot"
    )
    expect_identical(owner$record, broken)
    expect_identical(client$get_turns(), turns)
    expect_identical(only_record(store, partition), before)
    expect_length(wire_actions(spy), 0L)
    expect_warning(
      session$setInputs(
        chat_message_navigate = list(
          index = 2L,
          direction = "prev",
          requestId = "bad-wire"
        )
      ),
      "Could not switch to the saved version"
    )
    expect_false(
      "history_transition_rejected" %in%
        vapply(wire_actions(spy), function(x) x$type %||% "", "")
    )

    for (entry in list(
      new_hist_v2_state_entry("wrong", 1L, "snapshot", "readable"),
      new_hist_v2_state_entry(
        "shinychat:system_prompt",
        88L,
        "snapshot",
        "readable"
      ),
      new_hist_v2_state_entry(
        "shinychat:system_prompt",
        1L,
        "delta",
        "readable"
      )
    )) {
      broken <- healthy
      broken@nodes$n_0002@state[["shinychat:system_prompt"]] <- entry
      owner$record <- broken
      expect_error(
        owner$navigate(2L, "prev", "invalid"),
        "Invalid model system prompt"
      )
      expect_identical(owner$record, broken)
      expect_identical(only_record(store, partition), before)
    }
    owner$record <- healthy
    owner$record@nodes$n_0001@checkpoint <- "invalid"
    client$set_system_prompt("override")

    expect_true(owner$navigate(2L, "prev", "metadata"))
    expect_identical(client$get_system_prompt(), "override")

    metadata <- Filter(
      function(x) identical(x$type, "update_exchange_metadata"),
      wire_actions(spy)
    )[[1]]$data
    expect_true(metadata[["0"]]$parent_editable)
    expect_false(metadata[["2"]]$parent_editable)
    expect_error(owner$edit(2L, "stale", "stale"), "^parent$")
    spy$messages <- list()
    expect_true(owner$navigate(2L, "next", "return"))
    metadata <- Filter(
      function(x) identical(x$type, "update_exchange_metadata"),
      wire_actions(spy)
    )[[1]]$data
    # With `exchange_id` gone from the wire shape (it matches Python's
    # ExchangeMetadata), locate the entry's node through the record instead:
    # metadata keys are the path display index where each node's exchange
    # starts: one row for its input, then each stored message.
    metadata_node <- function(record, key) {
      at <- 0L
      for (node_id in hist_v2_path_node_ids(record)) {
        node <- record@nodes[[node_id]]
        if (!is.null(node@input) && identical(at, key)) {
          return(node_id)
        }
        at <- at + as.integer(!is.null(node@input)) + length(node@messages)
      }
      NULL
    }
    expect_identical(metadata_node(owner$record, 2L), "n_0003")
    expect_false(metadata[["2"]]$parent_editable)
    spy$messages <- list()
    owner$add_restore_callback(function(values) stop("restore broke"))
    expect_error(owner$navigate(2L, "prev", "restore"), "restore broke")
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(only_record(store, partition)$active_leaf, "n_0002")
    updates <- Filter(
      function(x) identical(x$type, "history_update"),
      wire_actions(spy)
    )
    expect_true(updates[[1]]$active_read_only)
    actions <- wire_actions(spy)
    messages <- Filter(function(x) identical(x$type, "message"), actions)
    expect_identical(
      vapply(messages, function(x) x$message$segments[[1]]$content, ""),
      c("X", "answer", "Y", "answer")
    )
    expect_length(Filter(function(x) identical(x$type, "clear"), actions), 1L)
    expect_error(owner$on_user_input("blocked"), "Cannot continue")
    expect_identical(calls, 3L)
  })
})

for (action in c("disconnect", "navigate", "switch", "new chat")) {
  test_that(paste("leaving an interior exchange skips capture:", action), {
    store <- LoggingStore$new()
    client <- deterministic_chat("saved prompt")
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "Original")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "Sibling",
          requestId = "edit",
          exchange_id = "n_0001"
        )
      )
      wait_for(session, function() identical(owner$record@response_count, 2L))
      sync(chat_append("chat", "child note", role = "user", session = session))
      id <- owner$record@id
      owner$restore(id, node_id = "n_0002")
      session$flushReact()
      before <- store$get(partition, id)
      if (action == "switch") {
        other <- new_hist_v2_record("Other")
        store$put(partition, hist_v2_detach_record(other))
      }
      owner$add_save_callback(function(values) stop("unexpected app capture"))
      client$set_turns(list())
      client$set_system_prompt("unsaved prompt")
      expect_no_warning(switch(
        action,
        disconnect = expect_false(owner$save_on_disconnect()),
        navigate = expect_true(owner$navigate(0L, "prev", "leave parent")),
        switch = {
          owner$switch_to(other@id)
          session$flushReact()
          expect_identical(owner$record@id, other@id)
        },
        `new chat` = {
          owner$new_chat()
          expect_null(owner$record)
        }
      ))
      after <- store$get(partition, id)
      expect_identical(after$nodes$n_0002$state, before$nodes$n_0002$state)
      expect_identical(after$nodes$n_0003, before$nodes$n_0003)
      state <- hist_v2_record_from_list(after)
      expect_identical(
        hist_v2_resolve_system_prompt(state, "n_0003"),
        "saved prompt"
      )
    })
  })
}

test_that("wire edits validate and deduplicate request IDs before preflight", {
  store <- LoggingStore$new()
  calls <- 0L
  client <- deterministic_chat("prompt", reply_for = function(prompt, seq) {
    calls <<- calls + 1L
    "answer"
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("original")
    session$setInputs(chat_user_input = "original")
    wait_for(session, function() owner$record@response_count == 1L)
    edit <- function(request, content) {
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = content,
          requestId = request
        )
      )
    }
    spy$messages <- list()
    writes <- length(store$puts)
    for (request in list(NULL, "", " \t", NA_character_, c("a", "b"))) {
      edit(request, "invalid")
      session$setInputs(
        chat_message_navigate = list(
          index = 0L,
          direction = "prev",
          requestId = request
        )
      )
    }
    expect_length(store$puts, writes)
    expect_length(wire_actions(spy), 0L)
    expect_identical(calls, 1L)

    edit("A", "first replacement")
    wait_for(session, function() owner$record@response_count == 2L)
    edit("B", "second replacement")
    wait_for(session, function() owner$record@response_count == 3L)
    before <- owner$record
    writes <- length(store$puts)
    spy$messages <- list()
    edit("A", "first replacement")
    expect_identical(owner$record, before)
    expect_length(store$puts, writes)
    expect_identical(calls, 3L)
    expect_false(
      "history_edit_projection" %in%
        vapply(
          wire_actions(spy),
          function(action) action$type,
          ""
        )
    )
  })
})

for (kickoff_fails in c(FALSE, TRUE)) {
  test_that(
    paste(
      "accepted edit survives metadata failure; kickoff fails:",
      kickoff_fails
    ),
    {
      store <- LoggingStore$new()
      client <- deterministic_chat("prompt")
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        owner$on_user_input("original")
        session$setInputs(chat_user_input = "original")
        wait_for(session, function() owner$record@response_count == 1L)
        tag_client <- set_client_conversation_id
        send <- send_chat_action
        failed <- FALSE
        with_mocked_bindings(
          expect_warning(
            if (kickoff_fails) {
              expect_error(
                owner$edit(0L, "replacement", "edit"),
                "kickoff failed"
              )
            } else {
              expect_true(owner$edit(0L, "replacement", "edit"))
            },
            "Could not update saved message metadata"
          ),
          set_client_conversation_id = function(...) {
            if (kickoff_fails) {
              stop("kickoff failed")
            }
            tag_client(...)
          },
          send_chat_action = function(id, action, ...) {
            if (!failed && identical(action$type, "update_exchange_metadata")) {
              failed <<- TRUE
              stop("metadata send failed")
            }
            send(id, action, ...)
          }
        )
        expect_true(failed)
        if (kickoff_fails) {
          expect_identical(
            owner$record@nodes[[owner$record@active_leaf]]@status,
            "error"
          )
        } else {
          wait_for(session, function() owner$record@response_count == 2L)
        }
        expect_no_error(owner$new_chat())
      })
    }
  )
}

test_that("first input does not recapture an unreadable standalone branch", {
  store <- LoggingStore$new()
  client <- deterministic_chat("prompt")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "root note", session = session))
    client$add_turn(
      ellmer::Turn("user", list(ellmer::ContentText("app question"))),
      ellmer::Turn("assistant", list(ellmer::ContentText("app answer"))),
      log_tokens = FALSE
    )
    sync(chat_append("chat", "child note", session = session))
    healthy <- owner$record
    record <- hist_v2_set_state_entry(
      healthy,
      "n_0001",
      new_hist_v2_state_entry(
        "shinychat:turns",
        1L,
        "delta",
        list(list(bad = TRUE))
      )
    )
    # The input attaches to the root, whose child holds the bad delta.
    record@active_leaf <- "n_0000"
    owner$record <- record
    writes <- length(store$puts)
    accepted <- FALSE
    expect_true(owner$on_user_input("replacement", on_commit = function() {
      accepted <<- TRUE
    }))
    expect_true(accepted)
    expect_length(store$puts, writes + 1L)
    expect_identical(owner$record@nodes$n_0000@state, record@nodes$n_0000@state)
    expect_identical(owner$record@nodes$n_0001, record@nodes$n_0001)
    expect_identical(owner$record@nodes$n_0002@parent_id, "n_0000")
  })
})

test_that("interior disconnect preserves prompt absence for a fresh client", {
  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = NULL)
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    owner$on_user_input("original")
    session$setInputs(chat_user_input = "original")
    wait_for(session, function() owner$record@response_count == 1L)
    saved <- only_record(store, partition)
    record <- owner$record
    record@active_leaf <- hist_v2_root_id(record)
    owner$record <- record
    client$set_system_prompt("recaptured")
    writes <- length(store$puts)
    expect_false(owner$save_on_disconnect())
    expect_length(store$puts, writes)
    expect_identical(only_record(store, partition), saved)
    owner$replace_client(client, sync = FALSE)
  })
  saved <- store$puts[[2L]]
  fresh <- deterministic_chat("fresh default")
  with_hist_v2_chat(fresh, store, restore_id = saved$id, {
    expect_identical(fresh$get_system_prompt(), "fresh default")
  })
})

# Port of the retired handle_edit() MIME guard, on the wire edit path.
# An edit whose attachments include an unsupported MIME type is refused
# before anything is written or resubmitted (the "target" refusal of
# hist_v2_run_history_transition: "This message can no longer be resubmitted.").
test_that("an edit rejects unsupported attachment MIME types before resubmitting", {
  store <- LoggingStore$new()
  calls <- 0L
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    calls <<- calls + 1L
    paste0("echo: ", prompt)
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))

    bad_attachment <- list(
      mime = "application/octet-stream",
      name = "x.bin",
      size = 1L,
      data_url = "data:application/octet-stream;base64,AA=="
    )
    before <- length(store$puts)
    record_before <- owner$record
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "see attached",
          requestId = "mime",
          attachments = list(bad_attachment)
        )
      ),
      "Could not edit the saved message"
    )

    # Refused as a history transition, and the request completes.
    actions <- Filter(
      function(action) {
        action$type %in%
          c("history_transition_rejected", "history_transition_complete")
      },
      wire_actions(spy)
    )
    expect_identical(
      actions,
      list(
        list(
          type = "history_transition_rejected",
          requestId = "mime",
          reason = "This message can no longer be resubmitted."
        ),
        list(type = "history_transition_complete", requestId = "mime")
      )
    )
    # No store write, no provider call, no record mutation.
    expect_identical(calls, 1L)
    expect_identical(length(store$puts), before)
    expect_identical(owner$record, record_before)
  })
})

# The browser's edit wire may carry attachment fields no reader knows (a
# newer client, or anything else the client chooses). stage_resubmit()
# filters every attachment to the four known keys (filter_wire_attachments)
# before validating, staging and projecting, so an unknown field never
# reaches the staged input, the projection or the store.
test_that("an edit discards unknown attachment wire fields before staging", {
  store <- LoggingStore$new()
  client <- deterministic_chat(reply_for = function(prompt, seq) "answer")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))

    expected <- list(list(
      mime = "text/plain",
      data_url = "data:text/plain;base64,aGVsbG8=",
      name = "notes.txt",
      size = 5L
    ))
    spy$messages <- list()
    session$setInputs(
      chat_message_edit = list(
        index = 0L,
        content = "see attached",
        requestId = "edit-attach",
        exchange_id = "n_0001",
        attachments = list(c(
          expected[[1]],
          list(
            browser_only_field = list(payload = "x" |> strrep(10L))
          )
        ))
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 2L))

    staged <- owner$record@active_leaf
    expect_identical(
      owner$record@nodes[[staged]]@input@attachments,
      expected
    )
    stored <- only_record(store, partition)
    expect_identical(stored$nodes[[staged]]$input$attachments, expected)
    projection <- Filter(
      function(action) identical(action$type, "history_edit_projection"),
      wire_actions(spy)
    )[[1]]
    expect_identical(projection$attachments, expected)
  })
})

# The client's row index is untrusted: every malformed shape (not a single
# finite number, or a number that matches no row) is a "target" refusal
# before any staging, projection or mutation -- locate_input's integerish
# check and its path walk. Python #463 pins None/"0"/True/-1; R refuses the
# same shapes through the same fixed reason.
test_that("a malformed wire index refuses the edit without mutation", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    before <- owner$record
    puts_before <- length(store$puts)
    malformed <- list(
      NULL,
      "0",
      TRUE,
      -1L,
      c(0L, 1L),
      list(0L),
      NA_integer_,
      NaN,
      Inf,
      -Inf,
      0.5,
      99L
    )
    for (i in seq_along(malformed)) {
      index <- malformed[[i]]
      request <- sprintf("bad-index-%d", i)
      spy$messages <- list()
      expect_warning(
        session$setInputs(
          chat_message_edit = list(
            index = index,
            content = "replacement",
            requestId = request,
            exchange_id = "n_0001"
          )
        ),
        "Could not edit the saved message"
      )
      expect_identical(
        wire_actions(spy),
        list(
          list(
            type = "history_transition_rejected",
            requestId = request,
            reason = "This message can no longer be resubmitted."
          ),
          list(type = "history_transition_complete", requestId = request)
        )
      )
      expect_identical(owner$record, before)
    }
    expect_identical(length(store$puts), puts_before)
  })
})

# An unexpected failure (a bug, not a classed refusal) is never mislabeled
# as a safe refusal: no history_transition_rejected, one notification
# carrying only the fixed heading -- never the exception text -- the
# developer warning keeps the cause, and the request still completes.
# Python #463 pins the same contract for retry and regenerate kinds; R's
# resubmit shares this wrapper (hist_v2_run_history_transition, the only
# transition seam).
test_that("an unexpected edit failure completes without a rejection and notifies the fixed heading", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  shown <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) shown <<- c(shown, ui),
    .package = "shiny"
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    before <- owner$record
    spy$messages <- list()
    parent_detail <- NULL
    expect_warning(
      withCallingHandlers(
        hist_v2_run_history_transition(
          "chat",
          session,
          list(requestId = "bug"),
          function(request_id) stop("private preflight detail"),
          owner = owner,
          operation = "edit"
        ),
        warning = function(w) {
          parent_detail <<- conditionMessage(w$parent %||% w)
        }
      ),
      "Could not edit the saved message"
    )
    # The real notify_error path: the user sees only the fixed heading,
    # never the exception text; the cause stays in the warning's parent.
    expect_identical(shown, "Could not edit the saved message")
    expect_false(any(grepl("private preflight detail", shown, fixed = TRUE)))
    expect_match(parent_detail, "private preflight detail")
    expect_identical(
      wire_actions(spy),
      list(list(type = "history_transition_complete", requestId = "bug"))
    )
    expect_identical(owner$record, before)
  })
})

# Preflight exceptions are unexpected failures, not safe refusals: malformed
# state on the resubmit path completes through the generic notification, never
# `history_transition_rejected`, and nothing moves.
# Python: _history_controller.py `except Exception -> _fail_staged_input`
# (test_history_model_recovery.py pins the plain ValueError path).
test_that("a malformed preflight state fails generically instead of refusing", {
  store <- LoggingStore$new()
  client <- deterministic_chat("old")
  shown <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) shown <<- c(shown, ui),
    .package = "shiny"
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    healthy <- owner$record
    record <- healthy
    record@nodes$n_0001@state[["shinychat:system_prompt"]] <-
      new_hist_v2_state_entry("shinychat:system_prompt", 1L, "snapshot", 7L)
    owner$record <- record
    store$put(partition, hist_v2_detach_record(record))
    before <- only_record(store, partition)
    puts <- length(store$puts)
    turns <- client$get_turns()
    spy$messages <- list()
    parent_detail <- NULL
    expect_warning(
      withCallingHandlers(
        session$setInputs(
          chat_message_edit = list(
            index = 0L,
            content = "replacement",
            requestId = "malformed"
          )
        ),
        warning = function(w) {
          parent_detail <<- conditionMessage(w$parent %||% w)
        }
      ),
      "Could not edit the saved message"
    )
    expect_identical(shown, "Could not edit the saved message")
    expect_match(parent_detail, "Invalid model system prompt")
    expect_identical(
      wire_actions(spy),
      list(list(type = "history_transition_complete", requestId = "malformed"))
    )
    expect_identical(owner$record, record)
    expect_identical(length(store$puts), puts)
    expect_identical(only_record(store, partition), before)
    expect_identical(client$get_turns(), turns)
    # Leave a healthy record so the disconnect save has nothing to report.
    owner$record <- healthy
  })
})

# Python: navigation preflight failures take the unexpected-failure path.
test_that("a malformed navigation destination fails generically instead of refusing", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  client <- deterministic_chat("prompt")
  shown <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) shown <<- c(shown, ui),
    .package = "shiny"
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    for (i in 1:2) {
      question <- c("X", "Y")[[i]]
      owner$on_user_input(question)
      session$setInputs(chat_user_input = question)
      wait_for(session, function() identical(owner$record@response_count, i))
    }
    session$setInputs(
      chat_message_edit = list(
        index = 2L,
        content = "replacement",
        requestId = "edit"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 3L))
    broken <- hist_v2_set_state_entry(
      owner$record,
      "n_0002",
      new_hist_v2_state_entry("shinychat:values", 1L, "snapshot", list("bad"))
    )
    owner$record <- broken
    before <- only_record(store, partition)
    spy$messages <- list()
    parent_detail <- NULL
    expect_warning(
      withCallingHandlers(
        session$setInputs(
          chat_message_navigate = list(
            index = 2L,
            direction = "prev",
            requestId = "bad-nav"
          )
        ),
        warning = function(w) {
          parent_detail <<- conditionMessage(w$parent %||% w)
        }
      ),
      "Could not switch to the saved version"
    )
    expect_identical(shown, "Could not switch to the saved version")
    expect_match(parent_detail, "Invalid shinychat:values snapshot")
    expect_identical(
      wire_actions(spy),
      list(list(type = "history_transition_complete", requestId = "bad-nav"))
    )
    expect_identical(owner$record, broken)
    expect_identical(only_record(store, partition), before)
  })
})

# An unsupported (well-formed) turns version raised while capturing the
# OUTGOING leaf still refuses the resubmit: for an edit at index 0 the
# corrupted n_0001 is the target being captured, not the parent, so the
# refusal comes from capture_live_model's hist_v2_resolve_turns inside the
# narrowed catch. That overlap is the accepted residual (plan flag 2, R
# design call: the class-based catch refuses wherever the class arises);
# Python makes the same capture failure a generic toast
# (_history_controller.py `except Exception -> _fail_staged_input`), and
# navigate, whose handler was removed, keeps it generic.
test_that("an unsupported turns version on the captured outgoing leaf still refuses the resubmit", {
  store <- LoggingStore$new()
  client <- deterministic_chat("old")
  shown <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) shown <<- c(shown, ui),
    .package = "shiny"
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    healthy <- owner$record
    record <- healthy
    entry <- record@nodes$n_0001@state[["shinychat:turns"]]
    record@nodes$n_0001@state[["shinychat:turns"]] <- new_hist_v2_state_entry(
      entry@kind,
      99L,
      entry@mode,
      entry@data
    )
    owner$record <- record
    store$put(partition, hist_v2_detach_record(record))
    before <- only_record(store, partition)
    spy$messages <- list()
    expect_warning(
      session$setInputs(
        chat_message_edit = list(
          index = 0L,
          content = "replacement",
          requestId = "unsupported"
        )
      ),
      "Could not edit the saved message"
    )
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_true("history_transition_rejected" %in% types)
    expect_true("history_transition_complete" %in% types)
    expect_false("history_edit_projection" %in% types)
    expect_match(shown[[1]], "Please try again")
    expect_identical(owner$record, record)
    expect_identical(only_record(store, partition), before)
    owner$record <- healthy
  })
})

# preflight_rewind deliberately re-raises an unreplayable parent as a classed
# refusal before staging or capture: editing the second exchange makes the
# corrupted n_0001 the parent, so the abort fires in preflight (not in the
# outgoing capture the previous test pins), the wire carries only the
# rejection and the completion, and nothing moves.
# Python: an unreplayable parent raises a plain ValueError
# (_history_plan.py, no refusal pinned); the R design call keeps the safe
# refusal.
test_that("an unsupported parent context refuses the resubmit before staging", {
  store <- LoggingStore$new()
  client <- deterministic_chat("old")
  shown <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) shown <<- c(shown, ui),
    .package = "shiny"
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "original")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    submit_chat_input(session, "second")
    wait_for(session, function() identical(owner$record@response_count, 2L))
    healthy <- owner$record
    record <- healthy
    # The index 2 edit (the wire index counts every message) targets the
    # second exchange, whose parent is the first: leave the parent's
    # turns well-formed but at an unsupported version.
    entry <- record@nodes$n_0001@state[["shinychat:turns"]]
    record@nodes$n_0001@state[["shinychat:turns"]] <- new_hist_v2_state_entry(
      entry@kind,
      99L,
      entry@mode,
      entry@data
    )
    owner$record <- record
    store$put(partition, hist_v2_detach_record(record))
    before <- only_record(store, partition)
    spy$messages <- list()
    cause <- NULL
    expect_warning(
      withCallingHandlers(
        session$setInputs(
          chat_message_edit = list(
            index = 2L,
            content = "replacement",
            requestId = "unsupported-parent"
          )
        ),
        warning = function(w) {
          cause <<- w$parent$parent %||% w$parent %||% w
        }
      ),
      "Could not edit the saved message"
    )
    # The preserved cause proves this is preflight_rewind's parent abort,
    # not the outgoing capture path.
    expect_s3_class(cause, "shinychat_error_model_context_unsupported")
    expect_match(
      conditionMessage(cause),
      "parent's model context is unavailable"
    )
    expect_identical(
      wire_actions(spy),
      list(
        list(
          type = "history_transition_rejected",
          requestId = "unsupported-parent",
          reason = "This message cannot be resubmitted right now. Please try again."
        ),
        list(
          type = "history_transition_complete",
          requestId = "unsupported-parent"
        )
      )
    )
    expect_identical(
      shown,
      "This message cannot be resubmitted right now. Please try again."
    )
    expect_identical(owner$record, record)
    expect_identical(only_record(store, partition), before)
    owner$record <- healthy
  })
})
