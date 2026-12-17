# Completed standalone `chat_append()` content is durable generic UI: with no
# exchange open it lands on a real inputless position (the fresh record's
# root, else a selected inputless child of the active leaf), never on accepted
# input. Attribution is positional (`input = NULL`); no schema field marks it.

# Messages a node displays, as `role: text` strings, in order.
inputless_display <- function(node) {
  vapply(
    node$messages,
    function(message) {
      paste0(message$role, ": ", message$segments[[1]]$content)
    },
    character(1)
  )
}

inputless_private <- function(owner) owner$.__enclos_env__$private

# A turn pair the app adds to the live client between appends.
add_app_turns <- function(client, user = "app question", reply = "app answer") {
  client$add_turn(
    ellmer::Turn("user", list(ellmer::ContentText(user))),
    ellmer::Turn("assistant", list(ellmer::ContentText(reply))),
    log_tokens = FALSE
  )
}

test_that("hist_v2_open_inputless_exchange() links, selects and collision-checks the node", {
  record <- new_hist_v2_record("t")
  # A stale sequence number must not overwrite an existing node.
  record@next_node_seq <- 0L
  record <- hist_v2_open_inputless_exchange(record)
  expect_identical(record@active_leaf, "n_0001")
  child <- record@nodes[["n_0001"]]
  expect_null(child@input)
  expect_identical(child@parent_id, "n_0000")
  expect_identical(child@status, "pending")
  expect_identical(child@checkpoint, "candidate")
  expect_identical(record@nodes[["n_0000"]]@children, "n_0001")
  expect_identical(record@nodes[["n_0000"]]@selected_child, "n_0001")
  expect_identical(record@next_node_seq, 2L)

  # A modern null-input record round-trips through the store representation.
  child_node <- record@nodes[["n_0001"]]
  child_node@status <- "ok"
  child_node@checkpoint <- "valid"
  record@nodes[["n_0001"]] <- child_node
  again <- hist_v2_record_from_list(hist_v2_json_roundtrip(hist_v2_detach_record(
    record
  )))
  expect_null(again@nodes[["n_0001"]]@input)
  expect_identical(again@nodes[["n_0000"]]@selected_child, "n_0001")
  expect_identical(again@active_leaf, "n_0001")
})

test_that("fresh standalone UI lives on the root and later UI on selected inputless children", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    expect_equal(
      sync(chat_append("chat", "first assistant", session = session)),
      "first assistant"
    )
    expect_length(store$puts, 1L)
    root <- store$puts[[1]]
    expect_named(root$nodes, "n_0000")
    expect_identical(root$active_leaf, "n_0000")
    expect_null(root$nodes$n_0000$input)
    expect_identical(root$nodes$n_0000$status, "ok")
    expect_identical(root$nodes$n_0000$checkpoint, "valid")
    expect_identical(
      inputless_display(root$nodes$n_0000),
      "assistant: first assistant"
    )
    expect_identical(root$title, "New chat")

    sync(chat_append("chat", "then user", role = "user", session = session))
    sync(chat_append("chat", "then assistant", session = session))
    record <- store$puts[[3]]
    expect_named(record$nodes, c("n_0000", "n_0001", "n_0002"))
    expect_identical(record$active_leaf, "n_0002")
    expect_identical(record$nodes$n_0001$parent_id, "n_0000")
    expect_identical(record$nodes$n_0002$parent_id, "n_0001")
    expect_identical(record$nodes$n_0000$selected_child, "n_0001")
    expect_identical(record$nodes$n_0001$selected_child, "n_0002")
    expect_identical(unlist(record$nodes$n_0000$children), "n_0001")
    for (id in c("n_0001", "n_0002")) {
      expect_null(record$nodes[[id]]$input)
      expect_identical(record$nodes[[id]]$status, "ok")
      expect_identical(record$nodes[[id]]$checkpoint, "valid")
    }
    # Each message stayed on its own position, in order.
    expect_identical(
      c(
        inputless_display(record$nodes$n_0000),
        inputless_display(record$nodes$n_0001),
        inputless_display(record$nodes$n_0002)
      ),
      c(
        "assistant: first assistant",
        "user: then user",
        "assistant: then assistant"
      )
    )
    # Positions without input have no row metadata for Edit or Retry.
    actions <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    expect_false("update_exchange_metadata" %in% actions)
    # The announced conversation and its bookmark name the selected position.
    expect_identical(owner$bookmark_pointer()$node_id, "n_0002")
    expect_identical(shiny::isolate(owner$conversation_id()), record$id)
    expect_length(store$list(owner$partition), 1L)
  })
})

test_that("standalone UI restores from a fresh file reader and the chat continues", {
  dir <- withr::local_tempdir()
  id <- NULL
  with_hist_v2_chat(deterministic_chat(), FileConversationStore$new(dir), {
    sync(chat_append("chat", "root note", session = session))
    sync(chat_append("chat", "user note", role = "user", session = session))
    id <<- resolve_history_owner(session, "chat")$record@id
  })
  client <- deterministic_chat()
  restored <- NULL
  store <- FileConversationStore$new(dir)
  with_hist_v2_chat(client, store, restore_id = id, {
    session$flushReact()
    restored <<- vapply(
      Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      ),
      function(action) {
        paste0(action$message$role, ": ", action$message$segments[[1]]$content)
      },
      character(1)
    )
    expect_identical(restored, c("assistant: root note", "user: user note"))
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0001")

    # Continuation parents on the selected inputless position and the model
    # sees only the typed exchange.
    submit_chat_input(session, "typed")
    wait_for(session, function() {
      identical(
        resolve_history_owner(session, "chat")$record@response_count,
        1L
      )
    })
    record <- resolve_history_owner(session, "chat")$record
    expect_identical(record@nodes[["n_0002"]]@parent_id, "n_0001")
    expect_identical(
      record@nodes[["n_0002"]]@input@segments[[1]]$content,
      "typed"
    )
    expect_length(client$get_turns(), 2L)
  })
})

test_that("standalone messages shift the indices for edit and sibling browsing", {
  with_hist_v2_chat(deterministic_chat(), LoggingStore$new(), {
    owner <- resolve_history_owner(session, "chat")
    settled <- function() {
      node <- owner$record@nodes[[owner$record@active_leaf]]
      identical(node@checkpoint, "valid")
    }
    sync(chat_append("chat", "root note", session = session))
    sync(chat_append("chat", "user note", role = "user", session = session))
    submit_chat_input(session, "original")
    wait_for(session, settled)
    original <- owner$record@active_leaf
    expect_true(owner$edit(2L, "replacement", "edit"))
    wait_for(session, settled)

    spy$messages <- list()
    expect_true(owner$navigate(2L, "prev", "browse"))
    expect_identical(owner$record@active_leaf, original)
    actions <- wire_actions(spy)
    metadata <- Filter(
      function(x) identical(x$type, "update_exchange_metadata"),
      actions
    )
    siblings <- Filter(
      function(x) identical(x$type, "update_siblings"),
      actions
    )
    expect_named(metadata[[1]]$data, "2")
    expect_identical(
      siblings[[1]]$data,
      list("2" = list(index = 0L, total = 2L))
    )
  })
})

test_that("assistant UI records an empty turns delta, or the delta the app added", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    submit_chat_input(session, "question")
    wait_for(session, function() length(store$puts) == 2L)
    # No turns between: the recorded context is unchanged.
    sync(chat_append("chat", "notice", session = session))
    unchanged <- store$puts[[3]]$nodes$n_0002
    expect_null(unchanged$input)
    expect_identical(unchanged$parent_id, "n_0001")
    expect_identical(unchanged$state[["shinychat:turns"]]$mode, "delta")
    expect_length(unchanged$state[["shinychat:turns"]]$data, 0L)
    expect_identical(unchanged$checkpoint, "valid")
    expect_identical(store$puts[[3]]$response_count, 2L)
    # The earlier exchange is untouched.
    expect_length(store$puts[[3]]$nodes$n_0001$messages, 1L)
    expect_identical(
      store$puts[[3]]$nodes$n_0001$status,
      "ok"
    )

    # Turns the app added since the parent context are the delta.
    add_app_turns(client)
    sync(chat_append("chat", "another", session = session))
    changed <- store$puts[[4]]$nodes$n_0003
    expect_identical(changed$parent_id, "n_0002")
    expect_identical(changed$state[["shinychat:turns"]]$mode, "delta")
    expect_length(changed$state[["shinychat:turns"]]$data, 2L)
  })
})

test_that("a concluded exchange never reopens for later UI", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    submit_chat_input(session, "question")
    wait_for(session, function() length(store$puts) == 2L)
    before <- store$puts[[2]]$nodes$n_0001
    sync(chat_append("chat", "late notice", session = session))
    sync(chat_append("chat", "late user", role = "user", session = session))
    record <- store$puts[[4]]
    expect_identical(record$nodes$n_0001$messages, before$messages)
    expect_identical(record$nodes$n_0001$status, before$status)
    expect_identical(
      inputless_display(record$nodes$n_0002),
      "assistant: late notice"
    )
    expect_identical(inputless_display(record$nodes$n_0003), "user: late user")
    expect_identical(record$nodes$n_0003$parent_id, "n_0002")
    expect_identical(record$active_leaf, "n_0003")
  })
})

test_that("assistant UI settles app values like a response; user UI captures nothing", {
  store <- LoggingStore$new()
  saves <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(saves = saves)
    },
    {
      sync(chat_append("chat", "assistant note", session = session))
      # Published immediately; the app's values settle on the next flush.
      expect_identical(store$puts[[1]]$nodes$n_0000$checkpoint, "candidate")
      expect_identical(saves, 0L)
      wait_for(session, function() length(store$puts) == 2L)
      settled <- store$puts[[2]]
      expect_identical(settled$nodes$n_0000$checkpoint, "valid")
      expect_identical(
        settled$nodes$n_0000$state[["shinychat:values"]]$data,
        list(saves = 1L)
      )
      expect_identical(settled$response_count, 1L)
      expect_identical(saves, 1L)

      # A programmatic user message adds no state entry, no capture and no
      # `on_save` call, and is a valid position on its own.
      sync(chat_append("chat", "user note", role = "user", session = session))
      wait_for(session, function() length(store$puts) == 3L)
      user <- store$puts[[3]]
      expect_null(user$nodes$n_0001$input)
      expect_identical(user$nodes$n_0001$status, "ok")
      expect_identical(user$nodes$n_0001$checkpoint, "valid")
      expect_length(user$nodes$n_0001$state, 0L)
      expect_identical(user$response_count, 1L)
      expect_identical(saves, 1L)
      expect_length(store$puts, 3L)
    }
  )
})

test_that("moving off a finished candidate invalidates it for good", {
  store <- LoggingStore$new()
  saves <- 0L
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(saves = saves)
    },
    {
      submit_chat_input(session, "question")
      # Stop at the terminal write, before the reactive flush that would
      # settle it.
      deadline <- Sys.time() + 5
      while (length(store$puts) < 2L && Sys.time() < deadline) {
        later::run_now(0.02)
      }
      expect_identical(store$puts[[2]]$nodes$n_0001$checkpoint, "candidate")
      saves_before <- saves
      sync(chat_append("chat", "user note", role = "user", session = session))
      record <- store$puts[[length(store$puts)]]
      expect_identical(record$nodes$n_0001$checkpoint, "invalid")
      expect_identical(record$nodes$n_0002$checkpoint, "valid")
      expect_identical(record$nodes$n_0002$parent_id, "n_0001")
      # The scheduled settlement runs and finds nothing to settle.
      for (i in 1:5) {
        later::run_now(0.02)
        session$flushReact()
      }
      final <- resolve_history_owner(session, "chat")$record
      expect_identical(final@nodes[["n_0001"]]@checkpoint, "invalid")
      expect_null(final@nodes[["n_0001"]]@state[["shinychat:values"]])
      expect_identical(final@response_count, 0L)
      expect_identical(saves, saves_before)
      expect_identical(
        store$puts[[length(store$puts)]]$nodes$n_0001$checkpoint,
        "invalid"
      )
    }
  )
})

test_that("assistant UI deltas use the recorded context of an invalid parent", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) list(settled = TRUE),
    {
      add_app_turns(client)
      sync(chat_append("chat", "first note", session = session))
      expect_identical(store$puts[[1]]$nodes$n_0000$checkpoint, "candidate")

      # The next position leaves the candidate before its app values settle.
      sync(chat_append("chat", "second note", session = session))

      record <- store$puts[[2]]
      expect_identical(record$nodes$n_0000$checkpoint, "invalid")
      entry <- record$nodes$n_0001$state[["shinychat:turns"]]
      expect_identical(entry$mode, "delta")
      expect_length(entry$data, 0L)
      expect_length(hist_v2_resolve_turns(hist_v2_parse_record(record)), 2L)
    }
  )
})

test_that("the first accepted input after standalone UI captures the starting frame", {
  store <- LoggingStore$new()
  client <- deterministic_chat(system_prompt = "P0")
  id <- NULL
  app <- new.env()
  app$value <- "V0"
  saves <- 0L
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      list(v = app$value)
    },
    {
      owner <- resolve_history_owner(session, "chat")
      sync(chat_append("chat", "root note", session = session))
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0000"]]@checkpoint, "valid")
      })
      sync(chat_append("chat", "user note", role = "user", session = session))
      expect_identical(owner$record@active_leaf, "n_0001")
      # The app and model move on after the standalone UI was saved.
      app$value <- "V1"
      client$set_system_prompt("P1")
      add_app_turns(client)
      live_turns <- length(client$get_turns())
      expect_identical(live_turns, 2L)
      saves_before <- saves
      submit_chat_input(session, "typed")
      wait_for(session, function() identical(owner$record@response_count, 2L))
      id <<- owner$record@id
      record <- owner$record
      # The input attaches under the selected inputless position.
      expect_identical(record@nodes[["n_0002"]]@parent_id, "n_0001")
      expect_identical(record@active_leaf, "n_0002")
      # One capture, one on_save call at admission.
      expect_identical(saves, saves_before + 1L + 1L)
      # The admission write already carries the live frame for the new
      # exchange, resolved through the inputless position it attaches to.
      has_exchange <- vapply(
        store$puts,
        function(put) !is.null(put$nodes$n_0002),
        logical(1)
      )
      adm <- hist_v2_record_from_list(store$puts[[which(has_exchange)[[1]]]])
      expect_identical(hist_v2_resolve_values(adm, "n_0002"), list(v = "V1"))
      expect_identical(hist_v2_resolve_system_prompt(adm, "n_0002"), "P1")
      expect_length(hist_v2_resolve_turns(adm, "n_0002"), live_turns)
      # The inputless position holds the captured frame; the root keeps its
      # own saved frame.
      expect_identical(
        record@nodes[["n_0001"]]@state[["shinychat:turns"]]@mode,
        "snapshot"
      )
      expect_identical(
        record@nodes[["n_0001"]]@state[["shinychat:values"]]@data,
        list(v = "V1")
      )
      expect_identical(
        hist_v2_resolve_values(record, "n_0000"),
        list(v = "V0")
      )
      expect_length(hist_v2_resolve_turns(record, "n_0000"), 0L)
    }
  )
  # A fresh session restores the whole path and the model context.
  fresh <- deterministic_chat()
  with_hist_v2_chat(fresh, store, restore_id = id, {
    session$flushReact()
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_length(fresh$get_turns(), 4L)
    shown <- vapply(
      Filter(
        function(action) identical(action$type, "message"),
        wire_actions(spy)
      ),
      function(action) action$message$segments[[1]]$content,
      character(1)
    )
    expect_identical(shown, c("root note", "user note", "typed", "echo: typed"))
    submit_chat_input(session, "again")
    wait_for(session, function() length(fresh$get_turns()) == 6L)
  })
})

for (fail in c(FALSE, TRUE)) {
  test_that(
    paste(
      "first input branches from interior standalone UI; failed capture:",
      fail
    ),
    {
      store <- LoggingStore$new()
      client <- deterministic_chat(system_prompt = "saved prompt")
      with_hist_v2_chat(client, store, {
        owner <- resolve_history_owner(session, "chat")
        sync(chat_append("chat", "welcome", session = session))
        sync(chat_append(
          "chat",
          "first note",
          role = "user",
          session = session
        ))
        sync(chat_append(
          "chat",
          "later note",
          role = "user",
          session = session
        ))
        id <- owner$record@id
        owner$restore(id, node_id = "n_0001")
        session$flushReact()
        before <- store$get(partition, id)
        captures <- 0L
        owner$add_save_callback(function(values) {
          captures <<- captures + 1L
          if (fail) {
            stop("starting values refused")
          }
          list(v = "live")
        })
        client$set_system_prompt("live prompt")
        add_app_turns(client)

        if (fail) {
          expect_warning(
            owner$on_user_input("first input"),
            "starting conversation state"
          )
        } else {
          expect_true(owner$on_user_input("first input"))
        }

        after <- store$get(partition, id)
        child <- after$active_leaf
        recorded <- hist_v2_record_from_list(after)
        expect_identical(captures, 1L)
        expect_identical(after$nodes[[child]]$parent_id, "n_0001")
        expect_identical(after$nodes$n_0001$state, before$nodes$n_0001$state)
        expect_identical(after$nodes$n_0001$checkpoint, "valid")
        expect_identical(after$nodes$n_0002, before$nodes$n_0002)
        expect_identical(
          hist_v2_resolve_system_prompt(recorded, "n_0002"),
          "saved prompt"
        )
        if (fail) {
          expect_length(after$nodes[[child]]$state, 0L)
        } else {
          expect_identical(
            after$nodes[[child]]$state[["shinychat:turns"]]$mode,
            "snapshot"
          )
          expect_identical(
            hist_v2_resolve_turns(recorded, child),
            get_turns_recorded(client)
          )
          expect_identical(
            hist_v2_resolve_system_prompt(recorded, child),
            "live prompt"
          )
          expect_identical(
            hist_v2_resolve_values(recorded, child),
            list(v = "live")
          )
        }
      })
    }
  )
}

test_that("a failed first interior model capture does not admit input", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "welcome", role = "user", session = session))
    sync(chat_append("chat", "another note", role = "user", session = session))
    id <- owner$record@id
    owner$restore(id, node_id = "n_0000")
    session$flushReact()
    before <- owner$record
    writes <- length(store$puts)
    saves <- 0L
    owner$add_save_callback(function(values) {
      saves <<- saves + 1L
      values
    })
    unlockBinding("get_system_prompt", client)
    client$get_system_prompt <- function() 42L
    committed <- FALSE

    expect_error(
      owner$on_user_input("first", function() committed <<- TRUE),
      "Invalid model system prompt"
    )
    expect_false(committed)
    expect_identical(saves, 0L)
    expect_identical(owner$record, before)
    expect_length(store$puts, writes)
  })
})

test_that("a first accepted input with no standalone UI still captures the starting frame", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(system_prompt = "be brief"),
    store,
    on_save = function(values) list(seen = TRUE),
    {
      submit_chat_input(session, "hello")
      wait_for(session, function() length(store$puts) >= 3L)
      root <- store$puts[[1]]$nodes$n_0000
      expect_identical(root$state[["shinychat:turns"]]$mode, "snapshot")
      expect_identical(root$state[["shinychat:values"]]$data, list(seen = TRUE))
      expect_identical(
        root$state[["shinychat:system_prompt"]]$data,
        "be brief"
      )
      # The admission capture did not also record values on the new node.
      expect_length(store$puts[[1]]$nodes$n_0001$state, 0L)
    }
  )
})

test_that("views that must not record display the append and leave the record alone", {
  conditions <- list(
    replaying = function(owner, private) private$phases$replaying <- TRUE,
    restricted = function(owner, private) {
      private$restriction <- "model_unavailable"
    },
    interrupted = function(owner, private) private$isolated <- TRUE,
    initializing = function(owner, private) {
      private$phases$initializing <- TRUE
    },
    restoring = function(owner, private) {
      private$phases$restoring_values <- list(record_id = "x")
    }
  )
  for (name in names(conditions)) {
    store <- LoggingStore$new()
    with_hist_v2_chat(deterministic_chat(), store, {
      owner <- resolve_history_owner(session, "chat")
      conditions[[name]](owner, inputless_private(owner))
      shown <- length(spy$messages)
      expect_equal(
        sync(chat_append("chat", paste("note", name), session = session)),
        paste("note", name),
        info = name
      )
      expect_gt(length(spy$messages), shown)
      expect_length(store$puts, 0L)
      expect_null(owner$record, info = name)
    })
  }
})

# Unlike the `initializing` case above, which pokes the phase directly, this
# holds admission closed through the real `decide_initial()` path: in browser
# mode the one-time restore observer only fires when the restore input is set
# (R/chat_history_v2.R decide_initial), so the initial decision stays pending
# until the input arrives.
test_that("a pending initial restore decision displays appends without recording them", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, restore_mode = "browser", {
    owner <- resolve_history_owner(session, "chat")
    expect_true(isTRUE(inputless_private(owner)$phases$initializing))

    # No warning: unlike the Python suppressed append, the display is not
    # an error the user must hear about (see the R divergences note in
    # memory-bank/exchange-tree-history.md).
    shown <- length(spy$messages)
    expect_no_warning(
      sync(chat_append("chat", "displayed but unrecorded", session = session))
    )
    expect_gt(length(spy$messages), shown)
    expect_length(store$puts, 0L)
    expect_null(owner$record)

    # The restore input resolving to an empty id decides the empty chat and
    # opens admission; the next append records.
    session$setInputs(chat_history_current_id = "")
    expect_null(inputless_private(owner)$phases$initializing)
    sync(chat_append("chat", "recorded after admission", session = session))
    expect_length(store$puts, 1L)
    expect_identical(
      inputless_display(store$puts[[1]]$nodes[[store$puts[[1]]$active_leaf]]),
      "assistant: recorded after admission"
    )
  })
})

test_that("an unusable selected leaf displays the append without recording it", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "recorded", session = session))
    puts <- length(store$puts)
    # A leaf with no usable checkpoint is never a parent for a valid
    # position (continuation needs it too).
    owner$record@nodes[["n_0000"]]@checkpoint <- "invalid"
    shown <- length(spy$messages)
    sync(chat_append("chat", "unrecorded", session = session))
    expect_gt(length(spy$messages), shown)
    expect_length(store$puts, puts)
    expect_named(owner$record@nodes, "n_0000")
  })
})

test_that("a fresh assistant position captures turns despite an unrelated missing child link", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    sync(chat_append("chat", "first note", session = session))
    sync(chat_append("chat", "second note", session = session))
  })
  partition <- conversation_partition("chat", "u1")
  record <- store$puts[[2]]
  # Restore follows parent pointers even when a reverse link is missing.
  record$nodes$n_0000$children <- NULL
  store$put(partition, record)

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = record$id, {
    add_app_turns(client)
    sync(chat_append("chat", "third note", session = session))

    saved <- store$get(partition, record$id)
    node <- saved$nodes$n_0002
    expect_identical(saved$active_leaf, "n_0002")
    expect_identical(node$checkpoint, "valid")
    expect_identical(inputless_display(node), "assistant: third note")
    expect_length(hist_v2_resolve_turns(hist_v2_parse_record(saved)), 2L)
  })
})

test_that("a failed model capture keeps the displayed UI and marks it invalid", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    testthat::with_mocked_bindings(
      suppressMessages(suppressWarnings(
        sync(chat_append("chat", "kept", session = session))
      )),
      get_turns_recorded = function(client) stop("capture exploded")
    )
    record <- store$puts[[1]]
    expect_identical(record$nodes$n_0000$checkpoint, "invalid")
    expect_identical(inputless_display(record$nodes$n_0000), "assistant: kept")
    expect_identical(record$nodes$n_0000$status, "ok")
  })
})

test_that("a failed save is reported without failing the append", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    unlockBinding("put", store)
    store$put <- function(partition, record) stop("disk full")
    result <- NULL
    suppressMessages(suppressWarnings(
      result <- sync(chat_append("chat", "still shown", session = session))
    ))
    expect_equal(result, "still shown")
    expect_true(any(grepl("still shown", unlist(spy$messages))))
  })
})

test_that("the first typed message names a conversation standalone UI created", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "note", session = session))
    expect_identical(owner$record@title, "New chat")
    submit_chat_input(session, "What is the plan?")
    wait_for(session, function() length(store$puts) >= 3L)
    expect_identical(owner$record@title, "What is the plan?")
    expect_identical(store$puts[[2]]$title, "What is the plan?")
  })

  # A title the user or the model chose is never overwritten.
  store2 <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store2, {
    owner <- resolve_history_owner(session, "chat")
    sync(chat_append("chat", "note", session = session))
    owner$record@title <- "Chosen"
    owner$record@title_source <- "user"
    submit_chat_input(session, "first typed")
    wait_for(session, function() length(store2$puts) >= 3L)
    expect_identical(owner$record@title, "Chosen")
  })
})

# An invalid inputless position (a failed standalone capture or settlement)
# has no Retry/Edit target. Typed input must continue from it without
# promoting it, as in Python. These tests cover that ordinary continuation.

# Append an assistant note whose `on_save` settlement fails once, leaving the
# inputless position invalid. Callers inspect the owner afterwards.
append_with_failed_settlement <- function(session, text = "notice") {
  sync(chat_append("chat", text, session = session))
  expect_warning(
    session$flushReact(),
    "Could not capture settled conversation values"
  )
}

test_that("typed input continues from an invalid fresh inputless root without promoting it", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  id <- NULL
  fail_next <- TRUE
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) {
      if (fail_next) {
        fail_next <<- FALSE
        stop("save exploded once")
      }
      list(v = "after")
    },
    {
      owner <- resolve_history_owner(session, "chat")
      append_with_failed_settlement(session)
      expect_identical(owner$record@nodes[["n_0000"]]@checkpoint, "invalid")
      expect_null(owner$record@nodes[["n_0000"]]@input)

      submit_chat_input(session, "What is the plan?")
      wait_for(session, function() length(store$puts) >= 3L)
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0001"]]@checkpoint, "valid")
      })
      id <<- owner$record@id
      record <- owner$record
      # The input is admitted as a child; the invalid parent is untouched.
      expect_identical(record@nodes[["n_0001"]]@parent_id, "n_0000")
      expect_identical(record@active_leaf, "n_0001")
      expect_identical(record@nodes[["n_0000"]]@checkpoint, "invalid")
      expect_length(record@nodes[["n_0000"]]@children, 1L)
      expect_null(record@nodes[["n_0000"]]@state[["shinychat:values"]])
      # No capture is written to the invalid parent at admission; the
      # model delta and settled values land on the response node.
      admission <- Find(
        function(put) !is.null(put$nodes$n_0001),
        store$puts
      )
      expect_null(admission$nodes$n_0000$state[["shinychat:values"]])
      expect_identical(admission$nodes$n_0000$checkpoint, "invalid")
      expect_identical(
        hist_v2_resolve_values(record, "n_0001"),
        list(v = "after")
      )
      expect_length(hist_v2_resolve_turns(record, "n_0001"), 2L)
      # The first typed message still names the standalone-created chat.
      expect_identical(record@title, "What is the plan?")

      # Later input continues from the now-valid response node.
      submit_chat_input(session, "again")
      wait_for(session, function() length(client$get_turns()) == 4L)
    }
  )
  # A fresh session restores a coherent model context.
  fresh <- deterministic_chat()
  with_hist_v2_chat(fresh, store, restore_id = id, {
    session$flushReact()
    owner <- resolve_history_owner(session, "chat")
    expect_identical(owner$record@nodes[["n_0000"]]@checkpoint, "invalid")
    expect_length(fresh$get_turns(), 4L)
    submit_chat_input(session, "third")
    wait_for(session, function() length(fresh$get_turns()) == 6L)
  })
})

test_that("a failed model capture on an inputless root does not trap typed input", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    testthat::with_mocked_bindings(
      suppressMessages(suppressWarnings(
        sync(chat_append("chat", "kept", session = session))
      )),
      get_turns_recorded = function(client) stop("capture exploded")
    )
    expect_identical(owner$record@nodes[["n_0000"]]@checkpoint, "invalid")
    expect_length(owner$record@nodes[["n_0000"]]@state, 0L)

    submit_chat_input(session, "typed")
    wait_for(session, function() {
      identical(owner$record@nodes[["n_0001"]]@checkpoint, "valid")
    })
    id <<- owner$record@id
    record <- owner$record
    expect_identical(record@nodes[["n_0001"]]@parent_id, "n_0000")
    expect_identical(record@nodes[["n_0000"]]@checkpoint, "invalid")
    expect_length(record@nodes[["n_0000"]]@state, 0L)
    # With no usable baseline the response snapshots the whole context.
    expect_identical(
      record@nodes[["n_0001"]]@state[["shinychat:turns"]]@mode,
      "snapshot"
    )
    expect_length(hist_v2_resolve_turns(record, "n_0001"), 2L)
    expect_identical(record@title, "typed")
  })
  fresh <- deterministic_chat()
  with_hist_v2_chat(fresh, store, restore_id = id, {
    session$flushReact()
    expect_length(fresh$get_turns(), 2L)
    submit_chat_input(session, "again")
    wait_for(session, function() length(fresh$get_turns()) == 4L)
  })
})

test_that("typed input continues from a later invalid inputless child", {
  store <- LoggingStore$new()
  client <- deterministic_chat()
  fail_at <- 2L
  saves <- 0L
  id <- NULL
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) {
      saves <<- saves + 1L
      if (identical(saves, fail_at)) {
        stop("save exploded once")
      }
      list(n = saves)
    },
    {
      owner <- resolve_history_owner(session, "chat")
      sync(chat_append("chat", "first note", session = session))
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0000"]]@checkpoint, "valid")
      })
      expect_identical(saves, 1L)
      add_app_turns(client)
      sync(chat_append("chat", "second note", session = session))
      expect_warning(
        session$flushReact(),
        "Could not capture settled conversation values"
      )
      expect_identical(owner$record@nodes[["n_0001"]]@checkpoint, "invalid")
      expect_identical(owner$record@nodes[["n_0000"]]@checkpoint, "valid")

      submit_chat_input(session, "typed")
      wait_for(session, function() {
        identical(owner$record@nodes[["n_0002"]]@checkpoint, "valid")
      })
      id <<- owner$record@id
      record <- owner$record
      expect_identical(record@nodes[["n_0002"]]@parent_id, "n_0001")
      expect_identical(record@active_leaf, "n_0002")
      expect_identical(record@nodes[["n_0001"]]@checkpoint, "invalid")
      expect_identical(record@nodes[["n_0000"]]@checkpoint, "valid")
      # Capture lands on the new node, never on a node with children.
      expect_null(record@nodes[["n_0001"]]@state[["shinychat:values"]])
      expect_identical(
        hist_v2_resolve_values(record, "n_0000"),
        list(n = 1L)
      )
      expect_identical(
        hist_v2_resolve_values(record, "n_0002"),
        list(n = 4L)
      )
      expect_length(hist_v2_resolve_turns(record, "n_0002"), 4L)
      # The valid root keeps its own context.
      expect_length(hist_v2_resolve_turns(record, "n_0000"), 0L)
    }
  )
  fresh <- deterministic_chat()
  with_hist_v2_chat(fresh, store, restore_id = id, {
    session$flushReact()
    expect_length(fresh$get_turns(), 4L)
    submit_chat_input(session, "again")
    wait_for(session, function() length(fresh$get_turns()) == 6L)
  })
})

test_that("invalid response checkpoints still block typed input", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "first")
    wait_for(session, function() {
      identical(owner$record@nodes[["n_0001"]]@checkpoint, "valid")
    })
    owner$record@nodes[["n_0001"]]@checkpoint <- "invalid"
    puts <- length(store$puts)
    expect_error(
      owner$on_user_input("blocked"),
      "valid checkpoint"
    )
    expect_length(store$puts, puts)
    expect_named(owner$record@nodes, c("n_0000", "n_0001"))
  })
})

test_that("an invalid inputless leaf still does not accept further standalone UI", {
  store <- LoggingStore$new()
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    testthat::with_mocked_bindings(
      suppressMessages(suppressWarnings(
        sync(chat_append("chat", "kept", session = session))
      )),
      get_turns_recorded = function(client) stop("capture exploded")
    )
    expect_false(inputless_private(owner)$accepts_inputless_ui())
    puts <- length(store$puts)
    sync(chat_append("chat", "unrecorded", session = session))
    expect_length(store$puts, puts)
    expect_named(owner$record@nodes, "n_0000")
  })
})
