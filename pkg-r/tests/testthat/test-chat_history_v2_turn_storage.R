# Exact-prefix turn storage through the native owner and a real
# FileConversationStore. Assertions read the parsed production file record and
# compare resolved/restored turns and prompts exactly, not entry modes alone.

ts_turn <- function(role, text) {
  ellmer::Turn(role, list(ellmer::ContentText(text)))
}

ts_canon <- function(turns) lapply(turns, hist_v2_canonical_turn_json)

# The stored entry with its turns decoded: the store holds each recorded turn
# as a type-preserving `serializeJSON()` string.
ts_entry <- function(raw, id) {
  entry <- raw$nodes[[id]]$state[["shinychat:turns"]]
  if (!is.null(entry)) {
    entry$data <- lapply(entry$data, hist_v2_decode_turn)
  }
  entry
}

ts_resolved <- function(raw, id) {
  ts_canon(hist_v2_resolve_turns(hist_v2_record_from_list(raw), id))
}

ts_prompt <- function(raw, id) {
  hist_v2_resolve_system_prompt(hist_v2_record_from_list(raw), id)
}

ts_text_of <- function(recorded_turn) {
  recorded_turn$props$contents[[1]]$props$text
}

ts_exchange <- function(owner, store, partition, session, text) {
  n <- if (is.null(owner$record)) 1L else owner$record@response_count + 1L
  submit_chat_input(session, text)
  wait_for(session, function() {
    !is.null(owner$record) && identical(owner$record@response_count, n)
  })
  only_record(store, partition)
}

only_record_with_input <- function(store, partition, text) {
  for (meta in store$list(partition)) {
    raw <- store$get(partition, meta$id)
    if (identical(raw$nodes$n_0001$input$segments[[1]]$content, text)) {
      return(raw)
    }
  }
  rlang::abort("no conversation with that input")
}

test_that("turn storage follows the exact-prefix policy across the whole lifecycle", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat("p0")
  expected <- NULL
  conversation_id <- NULL

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    exchange <- function(text) {
      ts_exchange(owner, store, partition, session, text)
    }

    # Starting snapshot, then one appended suffix per exchange.
    rec <- exchange("one")
    conversation_id <<- rec$id
    expect_identical(ts_entry(rec, "n_0000")$mode, "snapshot")
    expect_identical(ts_entry(rec, "n_0000")$data, list())
    expect_identical(ts_entry(rec, "n_0001")$mode, "delta")
    expect_length(ts_entry(rec, "n_0001")$data, 2L)
    rec <- exchange("two")
    expect_identical(ts_entry(rec, "n_0002")$mode, "delta")
    expect_length(ts_entry(rec, "n_0002")$data, 2L)
    expect_identical(
      ts_resolved(rec, "n_0002"),
      ts_canon(
        get_turns_recorded(client)
      )
    )

    # Structured tool-result turns captured by an explicit save are stored
    # as an append to the same node, and keep their payload types.
    request <- ellmer::ContentToolRequest("call_1", "lookup", list(q = "x"))
    result <- ellmer::ContentToolResult(
      value = list(rows = 2L, ok = TRUE, ratio = 0.1),
      request = request
    )
    client$set_turns(c(
      client$get_turns(),
      list(
        ts_turn("user", "lookup"),
        ellmer::Turn("assistant", list(request)),
        ellmer::Turn("user", list(result)),
        ts_turn("assistant", "found")
      )
    ))
    n1_entry <- ts_entry(rec, "n_0001")
    expect_true(owner$save())
    rec <- only_record(store, partition)
    expect_identical(ts_entry(rec, "n_0001"), n1_entry)
    expect_identical(ts_entry(rec, "n_0002")$mode, "delta")
    expect_length(ts_entry(rec, "n_0002")$data, 6L)
    tool_result <- ts_entry(rec, "n_0002")$data[[5]]$props$contents[[1]]
    expect_identical(tool_result$class, "ellmer::ContentToolResult")
    expect_identical(
      tool_result$props$value,
      list(rows = 2L, ok = TRUE, ratio = 0.1)
    )
    expect_identical(
      ts_resolved(rec, "n_0002"),
      ts_canon(
        get_turns_recorded(client)
      )
    )

    # Continuing appends exactly the new exchange once.
    rec <- exchange("three")
    expect_identical(ts_entry(rec, "n_0003")$mode, "delta")
    expect_identical(
      vapply(ts_entry(rec, "n_0003")$data, ts_text_of, ""),
      c("three", "echo: three")
    )

    # An unchanged repeat capture writes the same record.
    before <- only_record(store, partition)
    expect_true(owner$save())
    expect_identical(only_record(store, partition), before)

    # A prompt-only change retains the node's existing turn state (here a
    # snapshot, which a recapture would have rewritten as a delta).
    pinned <- hist_v2_resolve_turns(owner$record, "n_0003")
    owner$record <- hist_v2_set_state_entry(
      owner$record,
      "n_0003",
      new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", pinned)
    )
    client$set_system_prompt("p1")
    expect_true(owner$save())
    rec <- only_record(store, partition)
    expect_identical(ts_entry(rec, "n_0003")$mode, "snapshot")
    expect_length(ts_entry(rec, "n_0003")$data, 10L)
    expect_identical(ts_prompt(rec, "n_0003"), "p1")
    expect_identical(ts_prompt(rec, "n_0002"), "p0")
    expect_identical(
      ts_resolved(rec, "n_0003"),
      ts_canon(
        get_turns_recorded(client)
      )
    )

    # A same-count rewrite of an earlier turn is not a prefix: snapshot.
    rewritten <- client$get_turns()
    rewritten[[1]] <- ts_turn("user", "one (rewritten)")
    client$set_turns(rewritten)
    n2_resolved <- ts_resolved(rec, "n_0002")
    expect_true(owner$save())
    rec <- only_record(store, partition)
    expect_identical(ts_entry(rec, "n_0003")$mode, "snapshot")
    expect_identical(
      ts_resolved(rec, "n_0003"),
      ts_canon(
        get_turns_recorded(client)
      )
    )
    expect_identical(ts_resolved(rec, "n_0002"), n2_resolved)

    # A true extension of that snapshot is again a delta.
    rec <- exchange("four")
    expect_identical(ts_entry(rec, "n_0004")$mode, "delta")
    expect_length(ts_entry(rec, "n_0004")$data, 2L)

    # Truncation to a shorter prefix stores the complete current turns.
    client$set_turns(client$get_turns()[1:2])
    expect_true(owner$save())
    rec <- only_record(store, partition)
    expect_identical(ts_entry(rec, "n_0004")$mode, "snapshot")
    expect_length(ts_entry(rec, "n_0004")$data, 2L)
    expect_identical(
      ts_resolved(rec, "n_0004"),
      ts_canon(
        get_turns_recorded(client)
      )
    )

    # ...and a later extension deltas against the truncated snapshot.
    rec <- exchange("five")
    expect_identical(ts_entry(rec, "n_0005")$mode, "delta")
    expect_length(ts_entry(rec, "n_0005")$data, 2L)

    # Compaction replaces the context wholesale.
    client$set_turns(list(
      ts_turn("user", "summary of the conversation"),
      ts_turn("assistant", "understood")
    ))
    expect_true(owner$save())
    rec <- only_record(store, partition)
    expect_identical(ts_entry(rec, "n_0005")$mode, "snapshot")
    expect_length(ts_entry(rec, "n_0005")$data, 2L)
    rec <- exchange("six")
    expect_identical(ts_entry(rec, "n_0006")$mode, "delta")
    expect_identical(
      vapply(ts_entry(rec, "n_0006")$data, ts_text_of, ""),
      c("six", "echo: six")
    )
    expected <<- ts_canon(get_turns_recorded(client))
    expect_length(expected, 4L)
    expect_identical(ts_resolved(rec, "n_0006"), expected)
  })

  # Reload with a fresh client: exact turns and prompt, then continue.
  seen <- NULL
  fresh <- deterministic_chat("fresh default", reply_for = function(p, seq) {
    seen <<- ts_canon(get_turns_recorded(fresh))
    paste0("echo: ", p[[1]])
  })
  with_hist_v2_chat(fresh, store, restore_id = conversation_id, {
    owner <- resolve_history_owner(session, "chat")
    expect_identical(ts_canon(get_turns_recorded(fresh)), expected)
    expect_identical(fresh$get_system_prompt(), "p1")
    rec <- ts_exchange(owner, store, partition, session, "seven")
    expect_identical(seen, expected)
    expect_identical(ts_entry(rec, "n_0007")$mode, "delta")
    expect_length(ts_entry(rec, "n_0007")$data, 2L)
    expect_identical(
      ts_resolved(rec, "n_0007"),
      ts_canon(get_turns_recorded(fresh))
    )
    expect_length(ts_resolved(rec, "n_0007"), 6L)
  })
})

test_that("a recorded empty context permits a delta but an entryless parent path needs a snapshot", {
  skip_if_not_installed("ellmer")
  for (recorded in c(TRUE, FALSE)) {
    store <- FileConversationStore$new(withr::local_tempdir())
    partition <- conversation_partition("chat", "u1")
    record <- new_hist_v2_record("Saved")
    root <- hist_v2_root_id(record)
    if (recorded) {
      record <- hist_v2_set_state_entry(
        record,
        root,
        new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", list())
      )
    }
    record <- hist_v2_open_exchange(
      record,
      input = new_hist_v2_stored_message(
        "user",
        list(list(content = "hi", content_type = "markdown"))
      )
    )
    record <- hist_v2_finish_exchange(record, "n_0001", "ok")
    record@nodes$n_0001@checkpoint <- "valid"
    record@nodes$n_0001@messages <- list(new_hist_v2_captured_message(
      role = "assistant",
      segments = list(list(content = "hello", content_type = "markdown"))
    ))
    store$put(partition, hist_v2_detach_record(record))

    client <- deterministic_chat()
    with_hist_v2_chat(client, store, restore_id = record@id, {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0001")
      rec <- ts_exchange(owner, store, partition, session, "next")
      entry <- ts_entry(rec, "n_0002")
      expect_identical(entry$mode, if (recorded) "delta" else "snapshot")
      expect_length(entry$data, 2L)
      expect_identical(
        ts_resolved(rec, "n_0002"),
        ts_canon(get_turns_recorded(client))
      )
      expect_null(ts_entry(rec, "n_0001"))
    })
  }
})

# Terminal context that is not an extension of the parent's recorded
# context is saved as a complete snapshot of the live turns, whatever its
# size relative to the context admitted for the exchange. Each case rewrites
# the client's turns after the second exchange was admitted (inside the
# producer, as an app's compaction or truncation would).
ts_below_admission_cases <- list(
  truncated_to_first_turn = function(turns) turns[1],
  truncated_to_empty = function(turns) list(),
  compacted = function(turns) {
    list(ts_turn("assistant", "summary of the conversation"))
  },
  rewritten_prefix = function(turns) {
    turns[[1]] <- ts_turn("user", "one (rewritten)")
    turns
  }
)

test_that("terminal context below the admitted context is snapshotted, saved, restored and continued", {
  skip_if_not_installed("ellmer")
  for (name in names(ts_below_admission_cases)) {
    shrink <- ts_below_admission_cases[[name]]
    before <- NULL
    store <- FileConversationStore$new(withr::local_tempdir())
    client <- deterministic_chat(
      tail_for = function(seq) {
        if (seq == 2L) {
          before <<- client$get_turns()
          client$set_turns(shrink(before))
        }
        "tail"
      }
    )
    conversation_id <- NULL
    live <- NULL
    with_hist_v2_chat(client, store, {
      owner <- resolve_history_owner(session, "chat")
      ts_exchange(owner, store, partition, session, "one")
      conversation_id <<- owner$record@id
      submit_chat_input(session, "two")
      expect_no_warning(
        wait_for(session, function() {
          !identical(
            only_record(store, partition)$nodes$n_0002$checkpoint,
            "candidate"
          )
        })
      )
      live <<- ts_canon(get_turns_recorded(client))
      expect_identical(
        live,
        ts_canon(lapply(shrink(before), ellmer::contents_record)),
        info = name
      )
      rec <- only_record(store, partition)
      expect_identical(rec$nodes$n_0002$checkpoint, "valid", info = name)
      expect_identical(ts_entry(rec, "n_0002")$mode, "snapshot", info = name)
      expect_identical(ts_resolved(rec, "n_0002"), live, info = name)
      # Display is the emitted fold, not the model turns.
      expect_identical(
        vapply(
          rec$nodes$n_0002$messages,
          function(message) message$segments[[1]]$content,
          ""
        ),
        "echo: twotail",
        info = name
      )
      # The previous checkpoint is untouched.
      expect_identical(rec$nodes$n_0001$checkpoint, "valid", info = name)
      expect_length(ts_resolved(rec, "n_0001"), 2L)
      expect_true(owner$save())
    })

    seen <- NULL
    fresh <- deterministic_chat(reply_for = function(p, seq) {
      seen <<- ts_canon(get_turns_recorded(fresh))
      paste0("echo: ", p[[1]])
    })
    with_hist_v2_chat(fresh, store, restore_id = conversation_id, {
      owner <- resolve_history_owner(session, "chat")
      expect_identical(ts_canon(get_turns_recorded(fresh)), live, info = name)
      rec <- ts_exchange(owner, store, partition, session, "three")
      expect_identical(seen, live, info = name)
      expect_identical(ts_entry(rec, "n_0003")$mode, "delta", info = name)
      expect_identical(
        ts_resolved(rec, "n_0003"),
        ts_canon(get_turns_recorded(fresh)),
        info = name
      )
      expect_length(ts_resolved(rec, "n_0003"), length(live) + 2L)
    })
  }
})

test_that("a shrunk terminal context still invalidates on a real capture failure", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat(
    tail_for = function(seq) {
      if (seq == 2L) {
        client$set_turns(client$get_turns()[1])
      }
      "tail"
    }
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    captures <- 0L
    owner$add_save_callback(function(values) {
      captures <<- captures + 1L
      # Starting capture, exchange one's settle, then exchange two's.
      if (captures == 4L) {
        stop("capture failed")
      }
      list(position = captures)
    })
    ts_exchange(owner, store, partition, session, "one")
    submit_chat_input(session, "two")
    expect_warning(
      wait_for(session, function() {
        identical(owner$record@nodes$n_0002@checkpoint, "invalid")
      }),
      "Could not capture settled conversation values"
    )
    rec <- only_record(store, partition)
    expect_identical(rec$nodes$n_0001$checkpoint, "valid")
    expect_identical(rec$nodes$n_0002$checkpoint, "invalid")
    # The shrunk turns are still recorded exactly, as a snapshot.
    expect_identical(ts_entry(rec, "n_0002")$mode, "snapshot")
    expect_identical(
      ts_resolved(rec, "n_0002"),
      ts_canon(get_turns_recorded(client))
    )
    expect_false(owner$save())
  })
})

# A conversation whose selected node P (n_0001) is the shared parent of a
# delta child (D), a sparse completed child (S), an anchored snapshot child
# (A), a pending path with a completed grandchild (G > Gc) and a not-sent
# sibling (N). The root/P turns come from a real native exchange.
ts_shared_parent <- function(store, partition, prompt = "root prompt") {
  client <- deterministic_chat(prompt)
  client$set_turns(list(
    ts_turn("user", "starting question"),
    ts_turn("assistant", "starting answer")
  ))
  id <- NULL
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    id <<- ts_exchange(owner, store, partition, session, "shared")$id
  })
  record <- hist_v2_record_from_list(store$get(partition, id))
  pair <- function(label) {
    lapply(
      list(
        ts_turn("user", label),
        ts_turn("assistant", paste(label, "answer"))
      ),
      ellmer::contents_record
    )
  }
  add_child <- function(
    record,
    parent,
    label,
    status = "ok",
    turns = NULL,
    child_prompt = NULL,
    not_sent = FALSE
  ) {
    record <- hist_v2_open_exchange(
      record,
      input = new_hist_v2_stored_message(
        "user",
        list(list(content = label, content_type = "markdown"))
      ),
      parent_id = parent
    )
    node_id <- record@active_leaf
    if (!identical(status, "pending")) {
      record <- hist_v2_finish_exchange(
        record,
        node_id,
        status,
        if (identical(status, "error")) "not sent"
      )
    }
    node <- record@nodes[[node_id]]
    node@checkpoint <- if (identical(status, "ok")) {
      "valid"
    } else if (identical(status, "error")) {
      "invalid"
    } else {
      "candidate"
    }
    node@not_sent <- not_sent
    if (identical(status, "ok")) {
      node@messages <- list(
        new_hist_v2_captured_message(
          role = "user",
          segments = list(list(content = label, content_type = "markdown"))
        ),
        new_hist_v2_captured_message(
          role = "assistant",
          segments = list(list(
            content = paste(label, "answer"),
            content_type = "markdown"
          ))
        )
      )
    }
    record@nodes[[node_id]] <- node
    if (!is.null(turns)) {
      record <- hist_v2_set_state_entry(
        record,
        node_id,
        new_hist_v2_state_entry(
          "shinychat:turns",
          1L,
          turns$mode,
          turns$data
        )
      )
    }
    if (!is.null(child_prompt)) {
      record <- hist_v2_set_state_entry(
        record,
        node_id,
        new_hist_v2_state_entry(
          "shinychat:system_prompt",
          1L,
          "snapshot",
          child_prompt
        )
      )
    }
    record
  }
  shared <- "n_0001"
  record <- add_child(
    record,
    shared,
    "delta child",
    turns = list(mode = "delta", data = pair("delta child"))
  )
  record <- add_child(record, shared, "sparse child")
  anchored <- c(
    lapply(
      list(
        ts_turn("user", "anchored start"),
        ts_turn("assistant", "anchored start answer")
      ),
      ellmer::contents_record
    ),
    pair("anchored child")
  )
  record <- add_child(
    record,
    shared,
    "anchored child",
    turns = list(mode = "snapshot", data = anchored),
    child_prompt = "anchored prompt"
  )
  record <- add_child(record, shared, "pending child", status = "pending")
  record <- add_child(
    record,
    "n_0005",
    "grandchild",
    turns = list(mode = "delta", data = pair("grandchild"))
  )
  record <- add_child(
    record,
    shared,
    "not sent",
    status = "error",
    not_sent = TRUE
  )
  record <- hist_v2_set_active_leaf(record, shared)
  store$put(partition, hist_v2_detach_record(record))
  id
}

ts_descendants <- c("n_0002", "n_0003", "n_0004", "n_0006")

for (change in c("rewrite", "growth")) {
  test_that(paste("later interior input records", change, "on the new child"), {
    store <- LoggingStore$new()
    partition <- conversation_partition("chat", "u1")
    id <- ts_shared_parent(store, partition)
    before <- store$get(partition, id)
    client <- deterministic_chat()
    with_hist_v2_chat(
      client,
      store,
      restore_id = id,
      on_save = function(values) list(setting = "live"),
      {
        owner <- resolve_history_owner(session, "chat")
        turns <- client$get_turns()
        if (identical(change, "rewrite")) {
          turns[[1]] <- ts_turn("user", "starting question (rewritten)")
        } else {
          turns <- c(turns, list(ts_turn("assistant", "extra")))
        }
        client$set_turns(turns)
        client$set_system_prompt("live prompt")
        owner$on_user_input("another branch")

        after <- store$get(partition, id)
        new_id <- after$active_leaf
        expect_identical(after$nodes[[new_id]]$parent_id, "n_0001")
        expect_identical(after$nodes[[new_id]]$status, "pending")
        expect_identical(
          ts_entry(after, new_id)$mode,
          if (identical(change, "rewrite")) "snapshot" else "delta"
        )
        expect_identical(
          ts_resolved(after, new_id),
          ts_canon(get_turns_recorded(client))
        )
        expect_identical(ts_prompt(after, new_id), "live prompt")
        expect_identical(
          hist_v2_resolve_values(hist_v2_record_from_list(after), new_id),
          list(setting = "live")
        )
        expect_identical(after$nodes$n_0001$state, before$nodes$n_0001$state)
        for (node in c(ts_descendants, "n_0005", "n_0007")) {
          expect_identical(
            after$nodes[[node]],
            before$nodes[[node]],
            info = node
          )
          expect_identical(
            ts_resolved(after, node),
            ts_resolved(before, node),
            info = node
          )
          expect_identical(
            ts_prompt(after, node),
            ts_prompt(before, node),
            info = node
          )
        }
      }
    )
  })
}

test_that("later childless input leaves model capture to response completion", {
  client <- deterministic_chat(system_prompt = "original prompt")
  store <- LoggingStore$new()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    before <- ts_exchange(owner, store, partition, session, "first")
    client$set_system_prompt("live prompt")
    client$set_turns(list(ts_turn("assistant", "compacted context")))
    owner$on_user_input("second")

    after <- store$get(partition, before$id)
    expect_identical(after$nodes$n_0001$state, before$nodes$n_0001$state)
    expect_length(after$nodes$n_0002$state, 0L)
  })
})

test_that("terminal capture writes a fresh live prompt over the admitted one", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  partition <- conversation_partition("chat", "u1")
  id <- ts_shared_parent(store, partition)

  # Admission captures "X" under the parent's "root prompt"; the app puts the
  # parent's prompt back during the response.
  client <- NULL
  owner <- NULL
  admitted <- NULL
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    record <- owner$record
    admitted <<- hist_v2_resolve_system_prompt(record, record@active_leaf)
    client$set_system_prompt("root prompt")
    paste0("echo: ", prompt)
  })
  child <- NULL
  after <- NULL
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <<- resolve_history_owner(session, "chat")
    expect_identical(client$get_system_prompt(), "root prompt")
    client$set_system_prompt("X")
    # Read the terminal write itself, before any later live capture.
    after <<- ts_exchange(owner, store, partition, session, "another branch")
    child <<- owner$record@active_leaf
  })
  expect_identical(admitted, "X")
  expect_identical(
    after$nodes[[child]]$state[["shinychat:system_prompt"]]$data,
    "root prompt"
  )
  expect_identical(ts_prompt(after, child), "root prompt")

  fresh <- deterministic_chat("unused")
  restore <- hist_v2_set_active_leaf(hist_v2_record_from_list(after), child)
  store$put(partition, hist_v2_detach_record(restore))
  with_hist_v2_chat(fresh, store, restore_id = id, {
    expect_identical(fresh$get_system_prompt(), "root prompt")
  })
})

test_that("terminal capture records the live prompt even when it matches the parent", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  partition <- conversation_partition("chat", "u1")
  id <- ts_shared_parent(store, partition)
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    expect_identical(client$get_system_prompt(), "root prompt")
    after <- ts_exchange(owner, store, partition, session, "no drift")
    child <- owner$record@active_leaf
    entry <- after$nodes[[child]]$state[["shinychat:system_prompt"]]
    expect_identical(entry$mode, "snapshot")
    expect_identical(entry$data, "root prompt")
    expect_identical(ts_prompt(after, child), "root prompt")
  })
})

test_that("prompt capture replaces the node entry and keeps absence distinct from a clear", {
  snapshot <- function(record, node_id, prompt) {
    hist_v2_set_state_entry(
      record,
      node_id,
      new_hist_v2_state_entry("shinychat:system_prompt", 1L, "snapshot", prompt)
    )
  }
  entry_data <- function(record, node_id) {
    record@nodes[[node_id]]@state[["shinychat:system_prompt"]]@data
  }
  child_of <- function(record) {
    hist_v2_open_exchange(record, parent_id = record@active_leaf)
  }

  # No ancestor prompt: an absent live prompt drops a stale admission entry.
  record <- child_of(new_hist_v2_record("t"))
  expect_false(is.null(record@active_leaf))
  child <- record@active_leaf
  record <- snapshot(record, child, "X")
  captured <- hist_v2_capture_system_prompt(record, child, NULL)
  expect_null(captured@nodes[[child]]@state[["shinychat:system_prompt"]])
  expect_null(hist_v2_resolve_system_prompt(captured, child))
  # An explicit empty string is a recorded clear, not absence.
  captured <- hist_v2_capture_system_prompt(record, child, "")
  expect_identical(entry_data(captured, child), "")

  # Ancestor prompt: the live prompt matching it is still written, and an
  # absent one records a clear so the ancestor's prompt is not inherited.
  parent <- hist_v2_finish_exchange(record, child, "ok")
  parent <- snapshot(parent, child, "Y")
  parent@nodes[[child]]@checkpoint <- "valid"
  grand <- child_of(parent)
  leaf <- grand@active_leaf
  same <- hist_v2_capture_system_prompt(snapshot(grand, leaf, "X"), leaf, "Y")
  expect_identical(entry_data(same, leaf), "Y")
  absent <- hist_v2_capture_system_prompt(grand, leaf, NULL)
  expect_identical(entry_data(absent, leaf), "")
  expect_identical(hist_v2_resolve_system_prompt(absent, leaf), "")
})

test_that("descendants restore and continue exactly after branching from a shared parent", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  partition <- conversation_partition("chat", "u1")
  id <- ts_shared_parent(store, partition)
  before <- store$get(partition, id)

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    turns <- client$get_turns()
    turns[[1]] <- ts_turn("user", "starting question (rewritten)")
    client$set_turns(turns)
    client$set_system_prompt("live prompt")
    after <- ts_exchange(owner, store, partition, session, "new branch")
    child <- after$active_leaf
    expect_identical(ts_entry(after, child)$mode, "snapshot")
    expect_identical(ts_prompt(after, child), "live prompt")
    expect_identical(
      ts_resolved(after, "n_0001"),
      ts_resolved(before, "n_0001")
    )
  })

  select <- function(leaf) {
    record <- hist_v2_set_active_leaf(
      hist_v2_record_from_list(store$get(partition, id)),
      leaf
    )
    store$put(partition, hist_v2_detach_record(record))
  }

  # Continuing a sibling deltas against its original branch context.
  select("n_0002")
  seen <- NULL
  fresh <- deterministic_chat("unused", reply_for = function(p, seq) {
    seen <<- ts_canon(get_turns_recorded(fresh))
    paste0("echo: ", p[[1]])
  })
  with_hist_v2_chat(fresh, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    expect_identical(
      ts_canon(get_turns_recorded(fresh)),
      ts_resolved(before, "n_0002")
    )
    expect_identical(fresh$get_system_prompt(), "root prompt")
    rec <- ts_exchange(owner, store, partition, session, "after delta")
    expect_identical(seen, ts_resolved(before, "n_0002"))
    new_id <- owner$record@active_leaf
    expect_identical(ts_entry(rec, new_id)$mode, "delta")
    expect_length(ts_entry(rec, new_id)$data, 2L)
    expect_identical(
      ts_resolved(rec, new_id),
      ts_canon(get_turns_recorded(fresh))
    )
    expect_identical(
      head(ts_resolved(rec, new_id), 6L),
      ts_resolved(before, "n_0002")
    )
    expect_length(ts_resolved(rec, new_id), 8L)
  })

  # Navigate to unrelated siblings: each restores its own saved context, and
  # a child of the last one deltas against that sibling, not against whatever
  # node was captured last.
  select("n_0002")
  seen <- NULL
  other <- deterministic_chat("unused", reply_for = function(p, seq) {
    seen <<- ts_canon(get_turns_recorded(other))
    paste0("echo: ", p[[1]])
  })
  with_hist_v2_chat(other, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    expect_true(owner$navigate(2L, "next", "to-sparse"))
    expect_identical(
      ts_canon(get_turns_recorded(other)),
      ts_resolved(before, "n_0003")
    )
    expect_identical(other$get_system_prompt(), "root prompt")
    expect_true(owner$navigate(2L, "next", "to-anchored"))
    expect_identical(owner$record@active_leaf, "n_0004")
    expect_identical(
      ts_canon(get_turns_recorded(other)),
      ts_resolved(before, "n_0004")
    )
    expect_identical(other$get_system_prompt(), "anchored prompt")
    rec <- ts_exchange(owner, store, partition, session, "after anchor")
    new_id <- owner$record@active_leaf
    expect_identical(seen, ts_resolved(before, "n_0004"))
    expect_identical(ts_entry(rec, new_id)$mode, "delta")
    expect_length(ts_entry(rec, new_id)$data, 2L)
    expect_identical(
      ts_resolved(rec, new_id),
      ts_canon(get_turns_recorded(other))
    )
    expect_identical(ts_prompt(rec, new_id), "anchored prompt")
    # The grandchild behind the pending path still restores unchanged.
    expect_identical(ts_resolved(rec, "n_0006"), ts_resolved(before, "n_0006"))
  })
})

test_that("a failed required interior capture does not admit or persist input", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  id <- ts_shared_parent(store, partition)
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    before <- owner$record
    saved <- store$get(partition, id)
    writes <- length(store$puts)
    saves <- 0L
    owner$add_save_callback(function(values) {
      saves <<- saves + 1L
      values
    })
    committed <- FALSE
    unlockBinding("get_system_prompt", client)
    client$get_system_prompt <- function() stop("no live prompt")
    expect_error(
      owner$on_user_input("cannot admit", function() committed <<- TRUE),
      "no live prompt"
    )
    expect_false(committed)
    expect_identical(saves, 0L)
    expect_identical(owner$record, before)
    expect_length(store$puts, writes)
    expect_identical(store$get(partition, id), saved)
  })
})

test_that("capture rejects interior targets before model getters or save hooks", {
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  id <- ts_shared_parent(store, partition)
  # Stored paths inherit via parent_id even when children is absent.
  raw <- store$get(partition, id)
  raw$nodes$n_0001$children <- NULL
  store$put(partition, raw)
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, restore_id = id, {
    owner <- resolve_history_owner(session, "chat")
    capture <- owner$.__enclos_env__$private
    before <- owner$record
    unlockBinding("get_turns", client)
    client$get_turns <- function() stop("read live turns")
    owner$add_save_callback(function(values) stop("ran save hook"))
    expect_error(
      capture$capture_live_model(before),
      "exchange 'n_0001' with children"
    )
    expect_error(
      capture$capture_model(before, "n_0001"),
      "exchange 'n_0001' with children"
    )
    expect_error(
      capture$capture_values(before, "n_0001"),
      "exchange 'n_0001' with children"
    )
    expect_identical(owner$record, before)
    expect_identical(store$get(partition, id), raw)
  })
})

test_that("failed values capture keeps the terminal turns as an exact delta and refuses continuation", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat()
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    captures <- 0L
    owner$add_save_callback(function(values) {
      captures <<- captures + 1L
      if (captures == 2L) {
        stop("capture failed")
      }
      list(selection = "initial")
    })
    submit_chat_input(session, "hello")
    expect_warning(
      wait_for(session, function() {
        !is.null(owner$record) &&
          identical(owner$record@nodes$n_0001@checkpoint, "invalid")
      }),
      "Could not capture settled conversation values"
    )
    rec <- only_record(store, partition)
    expect_identical(rec$nodes$n_0001$checkpoint, "invalid")
    expect_identical(ts_entry(rec, "n_0001")$mode, "delta")
    expect_identical(
      vapply(ts_entry(rec, "n_0001")$data, ts_text_of, ""),
      c("hello", "echo: hello")
    )
    expect_identical(
      ts_resolved(rec, "n_0001"),
      ts_canon(
        get_turns_recorded(client)
      )
    )
    # the wire path reports the refused continuation as input_rejected.
    spy$messages <- list()
    expect_warning(
      submit_chat_input(session, "refused", client_message_id = "refused"),
      "Could not send message"
    )
    expect_identical(
      Filter(
        function(a) a$type %in% c("input_received", "input_rejected"),
        wire_actions(spy)
      ),
      list(list(type = "input_rejected", id = "refused"))
    )
    expect_identical(only_record(store, partition), rec)
    expect_false(owner$save())
  })
})

test_that("a failed starting capture leaves the first exchange as a complete snapshot", {
  skip_if_not_installed("ellmer")
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat("seed prompt")
  client$set_turns(list(ts_turn("user", "seed context")))
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    calls <- 0L
    chat$history$on_save(function(values) {
      calls <<- calls + 1L
      if (calls == 1L) {
        stop("root failure")
      }
      list(position = calls)
    })
    expect_warning(
      submit_chat_input(session, "first"),
      "Could not capture starting conversation state"
    )
    wait_for(session, function() {
      !is.null(owner$record) &&
        identical(owner$record@nodes$n_0001@checkpoint, "valid")
    })
    rec <- only_record(store, partition)
    # No entry exists on the parent path, so there is no usable baseline.
    expect_null(ts_entry(rec, "n_0000"))
    expect_identical(rec$nodes$n_0000$checkpoint, "invalid")
    expect_identical(ts_entry(rec, "n_0001")$mode, "snapshot")
    expect_length(ts_entry(rec, "n_0001")$data, 3L)
    expect_identical(
      ts_resolved(rec, "n_0001"),
      ts_canon(
        get_turns_recorded(client)
      )
    )
    # The valid first exchange anchors an ordinary delta continuation.
    rec <- ts_exchange(owner, store, partition, session, "next")
    expect_identical(ts_entry(rec, "n_0002")$mode, "delta")
    expect_length(ts_entry(rec, "n_0002")$data, 2L)
    expect_identical(
      ts_resolved(rec, "n_0002"),
      ts_canon(
        get_turns_recorded(client)
      )
    )
  })
})

test_that("provider errors record the live turns and cancellation never leaks into a fresh conversation", {
  skip_if_not_installed("ellmer")
  # Error: the node's checkpoint is exactly what the live client holds when
  # the stream fails; no assistant turn is invented.
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat(
    tail_for = function(seq) stop("provider failed")
  )
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "hello")
    expect_warning(
      expect_warning(
        wait_for(session, function() {
          !is.null(owner$record) &&
            identical(owner$record@nodes$n_0001@status, "error")
        }),
        "ERROR: An error occurred in `chat_append_stream"
      ),
      "ERROR: An error occurred when invoking the ExtendedTask"
    )
    rec <- only_record(store, partition)
    expect_identical(rec$nodes$n_0001$checkpoint, "valid")
    expect_identical(
      ts_resolved(rec, "n_0001"),
      ts_canon(get_turns_recorded(client))
    )
    expect_true(owner$save())
  })

  # Cancel, then a fresh conversation starts from the live (cleared) client.
  release <- NULL
  held <- promises::promise(function(resolve, reject) release <<- resolve)
  store <- FileConversationStore$new(withr::local_tempdir())
  client <- deterministic_chat(tail_for = function(seq) {
    if (seq == 1L) held else "fresh tail"
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "held")
    wait_for(session, function() any(grepl("echo: held", unlist(spy$messages))))
    session$setInputs(chat_cancel = 1L)
    chat_clear("chat", session = session)
    release("late chunk")
    wait_for(session, function() {
      !identical(shiny::isolate(chat$status()), "streaming")
    })
    # discarding the cancelled draft goes through New chat (clear()
    # refuses whenever history is on); the cancelled pending exchange is
    # never saved and the fresh conversation starts from the live client.
    shiny::isolate(chat$new_chat())
    submit_chat_input(session, "fresh")
    wait_for(session, function() {
      !is.null(owner$record) &&
        identical(owner$record@nodes$n_0001@checkpoint, "valid")
    })
    rec <- only_record_with_input(store, partition, "fresh")
    expect_identical(ts_entry(rec, "n_0000")$data, list())
    expect_identical(
      vapply(ts_entry(rec, "n_0001")$data, ts_text_of, ""),
      c("fresh", "echo: fresh")
    )
    expect_identical(
      ts_resolved(rec, "n_0001"),
      ts_canon(
        get_turns_recorded(client)
      )
    )
  })
})

test_that("tool displays and thrown errors survive capture and follow-ups", {
  calls <- 0L
  tool <- ellmer::tool(
    function() {
      calls <<- calls + 1L
      if (calls == 1L) {
        return(ellmer::ContentToolResult(
          value = "found",
          extra = list(
            display = tool_result_display(
              title = "Looked it up",
              icon = htmltools::HTML("<i class=\"lookup-icon\"></i>")
            )
          )
        ))
      }
      stop("boom")
    },
    name = "lookup",
    description = "Look something up"
  )
  client <- deterministic_tool_chat(NULL, tool)
  store <- FileConversationStore$new(withr::local_tempdir())
  partition <- conversation_partition("chat", "u1")

  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    for (exchange in 1:3) {
      submit_chat_input(session, paste("go", exchange))
      wait_for(session, function() {
        identical(owner$record@response_count, as.integer(exchange)) &&
          identical(
            owner$record@nodes[[paste0(
              "n_",
              sprintf("%04d", exchange)
            )]]@checkpoint,
            "valid"
          )
      })
      rec <- only_record(store, partition)
      expect_identical(
        ts_resolved(rec, paste0("n_", sprintf("%04d", exchange))),
        ts_canon(get_turns_recorded(client))
      )
    }
  })

  rec <- only_record(store, partition)
  turns <- hist_v2_resolve_turns(hist_v2_record_from_list(rec), "n_0003")
  expect_no_error(lapply(
    turns,
    ellmer::contents_replay,
    tools = client$get_tools()
  ))
  results <- lapply(c(3L, 7L, 11L), function(index) {
    turns[[index]]$props$contents[[1]]$props
  })
  expect_s3_class(
    results[[1]]$extra$display,
    "shinychat_tool_result_display"
  )
  expect_identical(results[[1]]$extra$display$title, "Looked it up")
  expect_identical(lapply(results[2:3], `[[`, "error"), list("boom", "boom"))
})

test_that("capture rejects unrestorable snapshots and delta suffixes", {
  unsafe <- ellmer::contents_record(ellmer::Turn(
    "user",
    list(ellmer::ContentToolResult(value = new("externalptr")))
  ))

  expect_error(
    hist_v2_turns_entry_for(NULL, list(unsafe)),
    "Could not preserve a recorded turn for conversation history"
  )
  expect_error(
    hist_v2_turns_entry_for(list(), list(unsafe)),
    "Could not preserve a recorded turn for conversation history"
  )
})

test_that("recorded turns keep their R types through the store's JSON", {
  turn <- ellmer::AssistantTurn(
    list(ellmer::ContentText("hi")),
    tokens = c(1, 2, 3),
    cost = NA_real_,
    finish_reason = "stop"
  )
  partial <- ellmer::AssistantPartialTurn(list(ellmer::ContentText("par")))
  turns <- lapply(list(turn, partial), ellmer::contents_record)

  entry <- new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", turns)
  wire <- jsonlite::toJSON(
    hist_v2_state_entry_to_list(entry),
    auto_unbox = TRUE,
    null = "null"
  )
  restored <- hist_v2_state_entry_from_list(
    jsonlite::fromJSON(wire, simplifyVector = FALSE)
  )

  expect_identical(restored@data, turns)
  expect_no_error(lapply(restored@data, ellmer::contents_replay))
})

test_that("recorded turns keep full double precision through the store's JSON", {
  turn <- ellmer::AssistantTurn(
    list(ellmer::ContentText("hi")),
    tokens = c(1, 2, 3),
    cost = 0.1234567890123456,
    duration = 1 / 3,
    finish_reason = "stop"
  )
  turns <- list(ellmer::contents_record(turn))

  entry <- new_hist_v2_state_entry("shinychat:turns", 1L, "snapshot", turns)
  wire <- jsonlite::toJSON(
    hist_v2_state_entry_to_list(entry),
    auto_unbox = TRUE,
    null = "null"
  )
  restored <- hist_v2_state_entry_from_list(
    jsonlite::fromJSON(wire, simplifyVector = FALSE)
  )

  expect_identical(restored@data, turns)
  restored_turn <- restored@data[[1]]
  expect_identical(restored_turn$props$cost, 0.1234567890123456)
  expect_identical(restored_turn$props$duration, 1 / 3)
  expect_no_error(ellmer::contents_replay(restored_turn))
})

test_that("a stored turn that is not a recorded turn is an invalid record", {
  data <- list(
    kind = "shinychat:turns",
    version = 1L,
    mode = "snapshot",
    data = list("not serializeJSON output")
  )
  expect_error(
    hist_v2_state_entry_from_list(data),
    class = "shinychat_error_invalid_record"
  )
})
