test_that("v2 reader rejects corrupt parent chains on inactive branches", {
  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  record <- v2_open_exchange(new_v2_record("Saved"))
  record <- v2_open_exchange(record, parent_id = "n_0000")
  raw <- v2_detach_record(record)
  expect_identical(raw$active_leaf, "n_0002")

  raw$nodes$n_0001$parent_id <- "n_9999"
  store$put(partition, raw)
  expect_error(
    v2_record_from_list(store$get(partition, raw$id)),
    "Dangling parent reference at n_9999",
    class = "shinychat_error_invalid_record"
  )

  raw$nodes$n_0001$parent_id <- "n_0001"
  store$put(partition, raw)
  expect_error(
    v2_record_from_list(store$get(partition, raw$id)),
    "Cycle detected.*n_0001",
    class = "shinychat_error_invalid_record"
  )
})

for (backend in c("memory", "file")) {
  test_that(paste(backend, "v2 read-modify-write preserves untouched fields"), {
    partition <- conversation_partition("chat", "u1")
    dir <- withr::local_tempdir()
    store <- if (backend == "memory") {
      InMemoryConversationStore$new()
    } else {
      FileConversationStore$new(dir = dir)
    }
    record <- v2_open_exchange(new_v2_record("Saved"))
    raw <- v2_detach_record(record)
    raw$nodes$n_0001$future_node <- list(enabled = FALSE)
    raw$nodes$n_0001[c("future_null", "selected_child")] <- list(NULL, NULL)
    raw$nodes$n_0001$messages <- list(list(
      role = "assistant",
      icon = NULL,
      segments = list(list(
        content_type = "markdown",
        content = "Answer",
        future_segment = list(rank = 0L),
        future_null = NULL
      ))
    ))
    raw$nodes$n_0001$state <- list(
      kept = list(
        kind = "kept",
        version = 1L,
        mode = "snapshot",
        data = NULL,
        future_entry = "keep me",
        future_null = NULL
      ),
      replaced = list(
        kind = "replaced",
        version = 1L,
        mode = "snapshot",
        data = "old",
        future_entry = "discard me"
      )
    )
    store$put(partition, raw)
    saved <- store$get(partition, raw$id)
    updated <- v2_set_state_entry(
      v2_record_from_list(saved),
      "n_0001",
      new_v2_state_entry("replaced", 1L, "snapshot", "new")
    )
    snapshot <- v2_detach_record(updated)
    updated@nodes$n_0001@messages[[1]]@segments[[1]]$content <- "edited"
    expect_identical(store$get(partition, raw$id), saved)
    store$put(partition, snapshot)

    reader <- if (backend == "file") {
      FileConversationStore$new(dir = dir)
    } else {
      store
    }
    persisted <- reader$get(partition, raw$id)$nodes$n_0001
    expect_identical(persisted$future_node, list(enabled = FALSE))
    expect_false(any(c("future_null", "selected_child") %in% names(persisted)))
    expect_false("icon" %in% names(persisted$messages[[1]]))
    expect_identical(
      persisted$messages[[1]]$segments[[1]],
      list(
        content_type = "markdown",
        content = "Answer",
        future_segment = list(rank = 0L)
      )
    )
    expect_identical(
      persisted$state$kept,
      list(
        kind = "kept",
        version = 1L,
        mode = "snapshot",
        data = NULL,
        future_entry = "keep me"
      )
    )
    expect_identical(
      persisted$state$replaced,
      list(
        kind = "replaced",
        version = 1L,
        mode = "snapshot",
        data = "new"
      )
    )
  })
}

test_that("v2 file serialization and rename failures leave the saved file intact", {
  dir <- withr::local_tempdir()
  partition <- conversation_partition("chat", "u1")
  store <- FileConversationStore$new(dir = dir)
  saved <- v2_detach_record(new_v2_record("Saved"))
  store$put(partition, saved)
  files <- list.files(dir, recursive = TRUE, full.names = TRUE)
  before <- readLines(files)

  update <- saved
  update$title <- "Unsaved"
  update$unsupported <- new.env()
  expect_error(store$put(partition, update), "No method.*environment")
  expect_identical(readLines(files), before)
  expect_identical(list.files(dir, recursive = TRUE, full.names = TRUE), files)

  update$unsupported <- NULL
  write_temp <- history_write_temp_record
  local_mocked_bindings(history_write_temp_record = function(json, path) {
    write_temp(json, path)
    unlink(path)
  })
  expect_error(store$put(partition, update), "Failed to write conversation")
  expect_identical(readLines(files), before)
  expect_identical(list.files(dir, recursive = TRUE, full.names = TRUE), files)
  expect_identical(
    FileConversationStore$new(dir = dir)$get(partition, saved$id),
    saved
  )
})

test_that("prompt recapture pins inheritance across a turn snapshot", {
  record <- v2_open_exchange(new_v2_record("Saved"))
  root <- v2_root_id(record)
  child <- record@active_leaf
  record <- v2_set_state_entry(
    record,
    root,
    new_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "old"
    )
  )
  record <- v2_set_state_entry(
    record,
    child,
    new_v2_state_entry(
      "shinychat:turns",
      1L,
      "snapshot",
      list()
    )
  )

  pinned <- v2_pin_prompt_dependents(record, root, "new")
  pinned <- v2_set_state_entry(
    pinned,
    root,
    new_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "new"
    )
  )
  expect_identical(v2_resolve_system_prompt(pinned, child), "old")
  expect_identical(v2_resolve_system_prompt(pinned, root), "new")
})

test_that("prompt recapture preserves an inherited absent prompt", {
  record <- v2_open_exchange(new_v2_record("Saved"))
  root <- v2_root_id(record)
  child <- record@active_leaf
  expect_null(v2_resolve_system_prompt(record, child))

  expect_error(
    v2_pin_prompt_dependents(record, root, "new"),
    class = "shinychat_history_preservation_failed"
  )
})

test_that("turn recapture preserves a child delta against its old prefix", {
  turn <- function(text) {
    ellmer::contents_record(ellmer::UserTurn(
      contents = list(ellmer::ContentText(text = text))
    ))
  }
  old <- list(turn("old prefix"))
  new <- list(turn("new prefix"))
  suffix <- list(turn("child"))
  record <- v2_open_exchange(new_v2_record("Saved"))
  root <- v2_root_id(record)
  child <- record@active_leaf
  record <- v2_set_state_entry(
    record,
    root,
    new_v2_state_entry(
      "shinychat:turns",
      1L,
      "snapshot",
      old
    )
  )
  record <- v2_set_state_entry(
    record,
    child,
    new_v2_state_entry(
      "shinychat:turns",
      1L,
      "delta",
      suffix
    )
  )

  pinned <- v2_pin_turn_dependents(record, root, new)
  pinned <- v2_set_state_entry(
    pinned,
    root,
    new_v2_state_entry(
      "shinychat:turns",
      1L,
      "snapshot",
      new
    )
  )
  expect_identical(v2_resolve_turns(pinned, child), c(old, suffix))
  expect_identical(v2_resolve_turns(pinned, root), new)
})


test_that("recapture rejects an omitted reverse child link", {
  record <- v2_open_exchange(new_v2_record("Saved"))
  root <- v2_root_id(record)
  record@nodes[[root]]@children <- character()
  expect_error(
    v2_pin_turn_dependents(record, root, list()),
    class = "shinychat_history_preservation_failed"
  )
})

# A root with an ordinary child and a not-sent sibling that inherits.
not_sent_siblings <- function() {
  record <- new_v2_record("Saved")
  root <- v2_root_id(record)
  record <- v2_open_exchange(record)
  ordinary <- record@active_leaf
  record <- v2_finish_exchange(record, ordinary, "ok")
  input <- new_v2_stored_message(
    "user",
    list(list(content = "again", content_type = "markdown"))
  )
  record <- v2_open_exchange(record, input, root)
  failed <- record@active_leaf
  record <- v2_finish_exchange(record, failed, "error", "Message not sent.")
  record@nodes[[failed]]@checkpoint <- "invalid"
  record@nodes[[failed]]@not_sent <- TRUE
  expect_true(v2_node_not_sent(record@nodes[[failed]]))
  list(record = record, root = root, ordinary = ordinary, failed = failed)
}

test_that("recapture never pins a prompt into a not-sent child", {
  fixture <- not_sent_siblings()
  record <- v2_set_state_entry(
    fixture$record,
    fixture$root,
    new_v2_state_entry("shinychat:system_prompt", 1L, "snapshot", "old")
  )
  pinned <- v2_pin_prompt_dependents(record, fixture$root, "new")
  expect_identical(
    pinned@nodes[[fixture$failed]],
    record@nodes[[fixture$failed]]
  )
  expect_identical(v2_resolve_system_prompt(pinned, fixture$ordinary), "old")
})

test_that("recapture never pins turns into a not-sent child", {
  turn <- function(text) {
    ellmer::contents_record(ellmer::UserTurn(
      contents = list(ellmer::ContentText(text = text))
    ))
  }
  old <- list(turn("old prefix"))
  new <- list(turn("new prefix"))
  fixture <- not_sent_siblings()
  record <- v2_set_state_entry(
    fixture$record,
    fixture$root,
    new_v2_state_entry("shinychat:turns", 1L, "snapshot", old)
  )
  pinned <- v2_pin_turn_dependents(record, fixture$root, new)
  expect_identical(
    pinned@nodes[[fixture$failed]],
    record@nodes[[fixture$failed]]
  )
  expect_identical(
    v2_resolve_turns(
      v2_set_state_entry(
        pinned,
        fixture$root,
        new_v2_state_entry("shinychat:turns", 1L, "snapshot", new)
      ),
      fixture$failed
    ),
    new
  )
  # Ordinary checkpoint descendants are still pinned to their old prefix.
  expect_identical(
    pinned@nodes[[fixture$ordinary]]@state[["shinychat:turns"]]@data,
    old
  )
})
