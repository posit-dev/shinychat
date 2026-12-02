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
