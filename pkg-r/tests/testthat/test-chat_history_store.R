part <- function(chat_id = "chat", scope = "user1") {
  conversation_partition(chat_id, scope)
}

store_fixture_matrix <- jsonlite::fromJSON(
  test_path("fixtures", "history-store-fixture-matrix.json"),
  simplifyVector = FALSE
)

store_fixture_case <- function(name) {
  Filter(function(case) identical(case$name, name), store_fixture_matrix)[[1]]
}

store_conv_dir <- function(dir, partition, record) {
  file.path(
    dir,
    sanitize_scope(partition$chat_id),
    sanitize_scope(partition$scope),
    record$id
  )
}

store_file_snapshot <- function(path) {
  files <- list.files(path, full.names = TRUE)
  snapshot <- lapply(files, function(file) {
    readBin(file, "raw", file.size(file))
  })
  names(snapshot) <- basename(files)
  snapshot
}

# A v1-shaped record as a plain-list literal, replacing the
# new_conversation_record() helper deleted with the v1 runtime:
# every field a v1 record carries, with a fresh id and timestamp pair.
store_v1_record <- function(
  title,
  id = new_conversation_id(),
  now = utcnow_iso()
) {
  list(
    schema_version = 1L,
    id = id,
    title = title,
    title_source = NULL,
    response_count = 0L,
    created_at = now,
    updated_at = now,
    client_info = list(),
    nodes = list(),
    current_leaf = NULL,
    values = list(),
    bookmark_state_id = NULL
  )
}

store_test_record <- function() {
  rec <- store_v1_record("rollback")
  rec$nodes$n_0001 <- list(
    parent = NULL,
    children = list(),
    turns = list(list(role = "user", content = "first")),
    ui = list(list(role = "user", segments = list())),
    selected_child = NULL
  )
  rec$current_leaf <- "n_0001"
  rec
}

store_test_record_add_node <- function(rec) {
  rec$nodes$n_0001$children <- list("n_0002")
  rec$nodes$n_0002 <- list(
    parent = "n_0001",
    children = list(),
    turns = list(list(role = "assistant", content = "second")),
    ui = list(list(role = "assistant", segments = list())),
    selected_child = NULL
  )
  rec$current_leaf <- "n_0002"
  rec
}

test_that("InMemoryConversationStore: put and get", {
  store <- InMemoryConversationStore$new()
  rec <- store_v1_record("Test chat")
  store$put(part(), rec)

  result <- store$get(part(), rec$id)
  expect_equal(result$title, "Test chat")
  expect_equal(result$id, rec$id)
})

test_that("InMemoryConversationStore handles recorded HTML widgets", {
  skip_if_not_installed("ellmer")

  tool_result <- ellmer::ContentToolResult(
    value = "Map created.",
    extra = list(
      display = list(
        html = structure(list(), class = "htmlwidget")
      )
    )
  )
  recorded_turn <- ellmer::contents_record(
    ellmer::UserTurn(contents = list(tool_result))
  )
  rec <- store_v1_record("Map")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(recorded_turn),
      ui = NULL,
      selected_child = NULL
    )
  )
  rec$current_leaf <- "n_0001"

  store <- InMemoryConversationStore$new()
  store$put(part(), rec)

  metas <- store$list(part())
  expect_length(metas, 1)
  expect_equal(metas[[1]]$id, rec$id)
  expect_gt(metas[[1]]$size_bytes, 0)
})

test_that("InMemoryConversationStore: list returns newest first", {
  store <- InMemoryConversationStore$new()
  rec1 <- store_v1_record("First")
  rec1$created_at <- "2026-01-01T00:00:00Z"
  rec2 <- store_v1_record("Second")
  rec2$created_at <- "2026-06-01T00:00:00Z"

  store$put(part(), rec1)
  store$put(part(), rec2)

  metas <- store$list(part())
  expect_length(metas, 2)
  expect_equal(metas[[1]]$title, "Second")
  expect_equal(metas[[2]]$title, "First")
})

test_that("InMemoryConversationStore: update does not reorder list", {
  store <- InMemoryConversationStore$new()
  rec1 <- store_v1_record("First")
  rec1$created_at <- "2026-01-01T00:00:00Z"
  rec2 <- store_v1_record("Second")
  rec2$created_at <- "2026-06-01T00:00:00Z"

  store$put(part(), rec1)
  store$put(part(), rec2)

  rec1$updated_at <- "2026-07-01T00:00:00Z"
  store$put(part(), rec1)

  metas <- store$list(part())
  expect_equal(metas[[1]]$title, "Second")
  expect_equal(metas[[2]]$title, "First")
})

test_that("InMemoryConversationStore: delete removes conversation", {
  store <- InMemoryConversationStore$new()
  rec <- store_v1_record("Test")
  store$put(part(), rec)
  store$delete(part(), rec$id)

  expect_null(store$get(part(), rec$id))
  expect_length(store$list(part()), 0)
})

test_that("InMemoryConversationStore: get returns NULL for missing", {
  store <- InMemoryConversationStore$new()
  expect_null(store$get(part(), "nonexistent"))
})

test_that("InMemoryConversationStore: scopes are isolated", {
  store <- InMemoryConversationStore$new()
  rec <- store_v1_record("Test")
  store$put(part(scope = "user1"), rec)

  expect_null(store$get(part(scope = "user2"), rec$id))
  expect_length(store$list(part(scope = "user2")), 0)
})

test_that("InMemoryConversationStore partitions by chat id with same scope", {
  store <- InMemoryConversationStore$new()
  chat_a <- conversation_partition("chat-a", "browser-1")
  chat_b <- conversation_partition("chat-b", "browser-1")
  rec <- store_v1_record("private to chat a")

  store$put(chat_a, rec)

  expect_equal(store$get(chat_a, rec$id)$id, rec$id)
  expect_null(store$get(chat_b, rec$id))
  expect_length(store$list(chat_b), 0)
})

test_that("InMemoryConversationStore partition keys avoid delimiter collisions", {
  store <- InMemoryConversationStore$new()
  partition_a <- conversation_partition("a", "b\rc")
  partition_b <- conversation_partition("a\rb", "c")
  rec <- store_v1_record("private to a")

  store$put(partition_a, rec)

  expect_equal(store$get(partition_a, rec$id)$id, rec$id)
  expect_null(store$get(partition_b, rec$id))
  expect_length(store$list(partition_b), 0)
})

test_that("resolve_store('auto') in dev mode reuses one process memory store", {
  withr::local_options(
    shiny.devmode = TRUE,
    shinychat.history_options.store_auto.quiet = TRUE
  )
  withr::local_envvar(TESTTHAT = "false")

  store1 <- resolve_store("auto")
  store2 <- resolve_store("auto")

  expect_true(inherits(store1, "InMemoryConversationStore"))
  expect_true(identical(store1, store2))
})

test_that("resolve_store('auto') announces the dev-mode backend once per session", {
  withr::local_options(
    shiny.devmode = TRUE,
    shinychat.history_options.store_auto.quiet = FALSE
  )
  withr::local_envvar(TESTTHAT = "false")
  rlang::reset_message_verbosity("shinychat_store_auto_memory")

  expect_snapshot(invisible(resolve_store("auto")))
  expect_no_message(resolve_store("auto"))
})

test_that("resolve_store('auto') announces the file-based backend once per session", {
  withr::local_options(
    shiny.devmode = FALSE,
    shinychat.history_options.store_auto.quiet = FALSE
  )
  rlang::reset_message_verbosity("shinychat_store_auto_file")

  expect_snapshot(invisible(resolve_store("auto")))
  expect_no_message(resolve_store("auto"))
})

test_that("resolve_store('auto') is quiet by default under testthat", {
  withr::local_options(shiny.devmode = FALSE)
  rlang::reset_message_verbosity("shinychat_store_auto_file")

  expect_no_message(resolve_store("auto"))
})

test_that("resolve_store('memory') returns a fresh memory store", {
  store1 <- resolve_store("memory")
  store2 <- resolve_store("memory")

  expect_true(inherits(store1, "InMemoryConversationStore"))
  expect_true(inherits(store2, "InMemoryConversationStore"))
  expect_false(identical(store1, store2))
})

test_that("ConversationStore: search filters by title", {
  store <- InMemoryConversationStore$new()
  rec1 <- store_v1_record("Penguin analysis")
  rec2 <- store_v1_record("Weather data")
  store$put(part(), rec1)
  store$put(part(), rec2)

  results <- store$search(part(), "penguin")
  expect_length(results, 1)
  expect_equal(results[[1]]$title, "Penguin analysis")
})

test_that("InMemoryConversationStore: list does not reserialize on repeat calls", {
  store <- InMemoryConversationStore$new()
  rec <- store_v1_record("t")
  store$put(part(), rec)
  store$list(part()) # warm cache

  call_count <- 0
  testthat::local_mocked_bindings(
    record_json_size = function(record) {
      call_count <<- call_count + 1
      as.double(
        nchar(jsonlite::serializeJSON(record), type = "bytes")
      )
    }
  )
  store$list(part())
  store$list(part())
  expect_equal(call_count, 0)
})

test_that("InMemoryConversationStore: put updates warm cache", {
  store <- InMemoryConversationStore$new()
  key <- partition_key(part())
  a <- store_v1_record("first")
  store$put(part(), a)
  store$list(part()) # warm

  b <- store_v1_record("second")
  store$put(part(), b)

  cache <- store$.__enclos_env__$private$meta_cache[[key]]
  expect_setequal(vapply(cache, function(m) m$id, character(1)), c(a$id, b$id))
})

test_that("InMemoryConversationStore: put does not create cache for cold scope", {
  store <- InMemoryConversationStore$new()
  key <- partition_key(part())
  rec <- store_v1_record("cold")
  store$put(part(), rec)
  expect_null(store$.__enclos_env__$private$meta_cache[[key]])
})

test_that("InMemoryConversationStore: put v1 over a stored v2 record is refused", {
  store <- InMemoryConversationStore$new()
  partition <- part()
  v2 <- hist_v2_detach_record(new_hist_v2_record("v2", id = "conv-downgrade"))
  store$put(partition, v2)
  metas <- store$list(partition) # warm the meta cache

  v1 <- store_test_record()
  v1$id <- "conv-downgrade"
  expect_error(
    store$put(partition, v1),
    "Cannot overwrite a conversation with a different schema version\\."
  )

  # The refusal must not touch the stored record or the metadata cache.
  expect_identical(store$get(partition, v2$id), v2)
  expect_identical(store$list(partition), metas)
  expect_length(metas, 1L)
})

test_that("InMemoryConversationStore: same-version overwrite and the v2-over-v1 upgrade stay allowed", {
  store <- InMemoryConversationStore$new()
  partition <- part()

  # v1 over v1 and v2 over v2: same-version overwrite remains allowed.
  v1 <- store_v1_record("first", id = "conv-same")
  store$put(partition, v1)
  v1b <- store_v1_record("second", id = "conv-same")
  store$put(partition, v1b)
  expect_identical(store$get(partition, "conv-same"), v1b)

  v2 <- hist_v2_detach_record(new_hist_v2_record("First", id = "conv-v2-same"))
  store$put(partition, v2)
  v2b <- v2
  v2b$title <- "Second"
  store$put(partition, v2b)
  expect_identical(store$get(partition, "conv-v2-same"), v2b)

  # The one allowed mismatch: a v2 record may overwrite the v1 record it
  # was upgraded from on read (the lazy-conversion upgrade).
  v1old <- store_v1_record("v1", id = "conv-upgrade")
  store$put(partition, v1old)
  v2up <- hist_v2_detach_record(new_hist_v2_record(
    "Upgraded",
    id = "conv-upgrade"
  ))
  expect_no_error(store$put(partition, v2up))
  expect_identical(store$get(partition, "conv-upgrade"), v2up)
})

test_that("InMemoryConversationStore: delete updates warm cache", {
  store <- InMemoryConversationStore$new()
  key <- partition_key(part())
  rec <- store_v1_record("t")
  store$put(part(), rec)
  store$list(part()) # warm
  store$delete(part(), rec$id)

  expect_length(store$.__enclos_env__$private$meta_cache[[key]], 0)
})

test_that("FileConversationStore: put and get round-trip via JSON", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("Test chat")
  store$put(part(), rec)

  result <- store$get(part(), rec$id)
  expect_equal(result$title, "Test chat")
  expect_equal(result$id, rec$id)
  expect_equal(result$schema_version, 1L)
})

test_that("FileConversationStore: response_count round-trips via JSON", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("Test chat")
  rec$response_count <- 2L
  store$put(part(), rec)

  result <- store$get(part(), rec$id)
  expect_equal(result$response_count, 2L)
})

test_that("FileConversationStore preserves recorded turn types", {
  skip_if_not_installed("ellmer")
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("Test chat")
  recorded <- ellmer::contents_record(
    ellmer::AssistantTurn(
      contents = list(ellmer::ContentText("hello")),
      json = list(1, "two")
    )
  )
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(recorded),
      ui = NULL,
      selected_child = NULL
    )
  )
  rec$current_leaf <- "n_0001"

  store$put(part(), rec)
  result <- store$get(part(), rec$id)

  expect_identical(result$nodes$n_0001$turns[[1]], recorded)
})

test_that("FileConversationStore appends exact recorded turns after a cold start", {
  skip_if_not_installed("ellmer")
  dir <- withr::local_tempdir()
  first_turn <- ellmer::contents_record(
    ellmer::UserTurn(contents = list(ellmer::ContentText("first")))
  )
  second_turn <- ellmer::contents_record(
    ellmer::AssistantTurn(
      contents = list(ellmer::ContentText("second")),
      json = list(1, "two")
    )
  )
  rec <- store_v1_record("Test chat")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(first_turn),
      ui = NULL,
      selected_child = NULL
    )
  )
  rec$current_leaf <- "n_0001"

  FileConversationStore$new(dir = dir)$put(part(), rec)

  restarted_store <- FileConversationStore$new(dir = dir)
  restarted_record <- restarted_store$get(part(), rec$id)
  restarted_record$nodes$n_0001$children <- list("n_0002")
  restarted_record$nodes$n_0002 <- list(
    parent = "n_0001",
    children = list(),
    turns = list(second_turn),
    ui = NULL,
    selected_child = NULL
  )
  restarted_record$current_leaf <- "n_0002"
  restarted_store$put(part(), restarted_record)

  result <- FileConversationStore$new(dir = dir)$get(part(), rec$id)

  # The record's path is the linear n_0001 -> n_0002 chain, so its turns
  # round-trip in path order (the deleted v1 path-flattening helper
  # produced exactly this).
  expect_identical(
    c(result$nodes$n_0001$turns, result$nodes$n_0002$turns),
    list(first_turn, second_turn)
  )
})

test_that("FileConversationStore: files are written to disk", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("Persisted")
  store$put(part(), rec)

  chat_dir <- list.dirs(dir, recursive = FALSE)
  expect_length(chat_dir, 1)
  scope_dir <- list.dirs(chat_dir, recursive = FALSE)
  expect_length(scope_dir, 1)
  conv_dir <- list.dirs(scope_dir, recursive = FALSE)
  expect_length(conv_dir, 1)
  expect_true(file.exists(file.path(conv_dir, "record.json")))
})

test_that("FileConversationStore partitions by chat id on disk", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  chat_a <- conversation_partition("chat-a", "browser-1")
  chat_b <- conversation_partition("chat-b", "browser-1")
  rec <- store_v1_record("private to chat a")

  store$put(chat_a, rec)

  expect_equal(store$get(chat_a, rec$id)$id, rec$id)
  expect_null(store$get(chat_b, rec$id))
  expect_length(store$list(chat_b), 0)
  expect_length(list.dirs(dir, recursive = FALSE), 1)
})

test_that("FileConversationStore: put errors when atomic rename fails", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("Persisted")

  partition <- part()
  # Warm the store's write-state cache and create a real record.json first,
  # then replace it with a directory so the next atomic rename collides.
  store$put(partition, rec)
  cdir <- file.path(
    dir,
    sanitize_scope(partition$chat_id),
    sanitize_scope(partition$scope),
    rec$id
  )
  unlink(file.path(cdir, "record.json"))
  dir.create(file.path(cdir, "record.json"))

  expect_error(
    store$put(partition, rec),
    "Failed to write conversation"
  )
})

test_that("FileConversationStore: put v2 over v1 upgrades the record", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  v1 <- store_test_record()
  v1$id <- "conv-upgrade"
  store$put(partition, v1)
  cdir <- store_conv_dir(dir, partition, v1)
  expect_true(file.exists(file.path(cdir, "turns.jsonl")))
  expect_true(file.exists(file.path(cdir, "ui.jsonl")))

  # The lazy-conversion upgrade: a v2 record overwrites the v1 record it
  # was upgraded from on read. The dead v1 side files must be gone.
  v2 <- hist_v2_detach_record(new_hist_v2_record("Upgraded title", id = v1$id))
  store$put(partition, v2)

  raw <- jsonlite::fromJSON(
    file.path(cdir, "record.json"),
    simplifyVector = FALSE
  )
  expect_identical(check_schema_version(raw$schema_version), 2L)
  expect_false(file.exists(file.path(cdir, "turns.jsonl")))
  expect_false(file.exists(file.path(cdir, "ui.jsonl")))
  expect_identical(store$get(partition, v1$id), v2)

  metas <- store$list(partition)
  expect_length(metas, 1L)
  expect_identical(metas[[1]]$id, v1$id)
  expect_identical(metas[[1]]$title, "Upgraded title")
})

test_that("FileConversationStore: failed v2-over-v1 publication leaves the v1 record intact", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  v1 <- store_test_record()
  v1$id <- "conv-upgrade-fail"
  store$put(partition, v1)
  cdir <- store_conv_dir(dir, partition, v1)
  before <- store_file_snapshot(cdir)
  v2 <- hist_v2_detach_record(new_hist_v2_record("Upgraded", id = v1$id))

  # Fail the final publication rename without touching any v1 file: the
  # temp file is never created, so file.rename() has no source and fails
  # exactly where a collision would -- the abort path under test -- while all
  # three v1 files stay readable for the byte-equal check. (Replacing
  # record.json with a directory, the trick the v1 test above uses, would
  # destroy the very bytes this test must compare.) The mock is scoped to
  # this helper so a later v1 retry put writes normally.
  fail_publication <- function() {
    testthat::local_mocked_bindings(
      history_write_temp_record = function(json, path) NULL
    )
    store$put(partition, v2)
  }
  expect_error(fail_publication(), "Failed to write conversation")

  expect_identical(store_file_snapshot(cdir), before)
  expect_length(list.files(cdir, pattern = "\\.json\\.tmp$"), 0L)

  # The v1 record is still live: a v1 retry put (journal append + record
  # rewrite) works as if nothing happened.
  retry <- store_test_record_add_node(v1)
  expect_no_warning(store$put(partition, retry))
  restored <- store$get(partition, v1$id)
  expect_identical(sort(names(restored$nodes)), c("n_0001", "n_0002"))
})

test_that("FileConversationStore: v2 upgrade warns when an old v1 side file cannot be removed", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  v1 <- store_test_record()
  v1$id <- "conv-upgrade-warning"
  store$put(partition, v1)
  cdir <- store_conv_dir(dir, partition, v1)

  # turns.jsonl as a non-empty directory: file.remove() fails on it.
  unlink(file.path(cdir, "turns.jsonl"))
  dir.create(file.path(cdir, "turns.jsonl"))
  cat("stuck\n", file = file.path(cdir, "turns.jsonl", "keep"))

  v2 <- hist_v2_detach_record(new_hist_v2_record("Upgraded", id = v1$id))
  expect_warning(
    store$put(partition, v2),
    "was upgraded to schema 2, but the old file turns.jsonl could not be removed"
  )

  # record.json is already published as v2, so the upgrade stands.
  expect_identical(store$get(partition, v1$id), v2)
  expect_false(file.exists(file.path(cdir, "ui.jsonl")))
  expect_true(dir.exists(file.path(cdir, "turns.jsonl")))

  # v2 over v2 afterwards works and does not warn: there is no v1 cleanup
  # left to attempt, even though the stuck file is still on disk.
  hist_v2_again <- v2
  hist_v2_again$title <- "Upgraded again"
  expect_no_warning(store$put(partition, hist_v2_again))
  expect_identical(store$get(partition, v1$id), hist_v2_again)
})

test_that("FileConversationStore: put v1 over an on-disk v2 record is refused", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  v2 <- hist_v2_detach_record(new_hist_v2_record("v2", id = "conv-downgrade"))
  store$put(partition, v2)
  cdir <- store_conv_dir(dir, partition, v2)
  before <- store_file_snapshot(cdir)

  v1 <- store_test_record()
  v1$id <- "conv-downgrade"
  expect_error(
    store$put(partition, v1),
    "Cannot overwrite a conversation with a different schema version\\."
  )
  expect_identical(store_file_snapshot(cdir), before)
  expect_identical(store$get(partition, v2$id), v2)
})

test_that("FileConversationStore: v2 put for a new id and v2 over v2", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)

  v2 <- hist_v2_detach_record(new_hist_v2_record("First", id = "conv-v2-fresh"))
  expect_no_warning(store$put(partition, v2))
  cdir <- store_conv_dir(dir, partition, v2)
  expect_identical(store$get(partition, v2$id), v2)
  expect_identical(list.files(cdir), "record.json")

  v2b <- v2
  v2b$title <- "Second"
  expect_no_warning(store$put(partition, v2b))
  expect_identical(store$get(partition, v2$id), v2b)
  metas <- store$list(partition)
  expect_length(metas, 1L)
  expect_identical(metas[[1]]$title, "Second")
})

# A v2 record with pinned timestamps and a padded title, so tests control
# both ordering and the size the file store reports.
store_v2_record <- function(id, title, created_at, pad = 0L) {
  record <- hist_v2_detach_record(new_hist_v2_record(title, id = id))
  record$created_at <- created_at
  record$updated_at <- created_at
  record$title <- paste0(title, strrep("x", pad))
  record
}

store_cache <- function(store, partition) {
  store$.__enclos_env__$private$meta_cache[[partition_key(partition)]]
}

test_that("FileConversationStore: v2 put updates a warm cache without reparsing others", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  a <- store_v2_record("conv-a", "A", "2026-01-01T00:00:00Z")
  b <- store_v2_record("conv-b", "B", "2026-02-01T00:00:00Z")
  c <- store_v2_record("conv-c", "C", "2026-03-01T00:00:00Z")
  for (record in list(a, b, c)) {
    store$put(partition, record)
  }
  before <- store$list(partition) # warm the meta cache
  expect_identical(
    vapply(before, function(m) m$id, ""),
    c("conv-c", "conv-b", "conv-a")
  )

  # Rewrite the oldest conversation so it is now the newest, with a new
  # title and a bigger file.
  a2 <- store_v2_record("conv-a", "A renamed", "2026-04-01T00:00:00Z", 5000L)
  parses <- count_record_json_parses({
    store$put(partition, a2)
    warm <- store$list(partition)
  })

  # Only the written conversation's existing record is read (the put's
  # schema-version check); the unchanged conversations are never reparsed.
  expect_identical(names(parses), "conv-a")
  expect_identical(
    vapply(warm, function(m) m$id, ""),
    c("conv-a", "conv-c", "conv-b")
  )
  expect_identical(warm[[1]]$title, a2$title)
  expect_identical(warm[[1]]$created_at, "2026-04-01T00:00:00Z")
  old_a <- before[[3]]
  expect_gt(warm[[1]]$size_bytes, old_a$size_bytes + 4000)
  expect_identical(warm[[2]], before[[1]])
  expect_identical(warm[[3]], before[[2]])

  # The incrementally maintained metadata is what a cold rebuild reads.
  cold <- FileConversationStore$new(dir = dir)$list(partition)
  expect_identical(warm, cold)
})

test_that("FileConversationStore: warm v2 metadata stays in step across repeated writes", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  records <- list(
    store_v2_record("conv-a", "A", "2026-01-01T00:00:00Z"),
    store_v2_record("conv-b", "B", "2026-02-01T00:00:00Z"),
    store_v2_record("conv-c", "C", "2026-03-01T00:00:00Z")
  )
  for (record in records) {
    store$put(partition, record)
  }
  store$list(partition) # warm

  # An admission/settlement-style sweep: write, list, write, list. Nothing
  # but the written conversation may be reparsed.
  parses <- count_record_json_parses({
    for (round in 1:3) {
      records[[2]]$title <- paste0("B round ", round, strrep("y", round * 100))
      store$put(partition, records[[2]])
      store$list(partition)
      store$put(partition, records[[3]])
      store$list(partition)
    }
  })
  expect_setequal(names(parses), c("conv-b", "conv-c"))
  expect_false("conv-a" %in% names(parses))

  expect_identical(
    store$list(partition),
    FileConversationStore$new(dir = dir)$list(partition)
  )
})

test_that("FileConversationStore: a v2 put leaves a cold cache cold", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  a <- store_v2_record("conv-a", "A", "2026-01-01T00:00:00Z")
  b <- store_v2_record("conv-b", "B", "2026-02-01T00:00:00Z")
  store$put(partition, a)
  store$put(partition, b)
  expect_null(store_cache(store, partition))

  # The first list() pays the cold rebuild once; later lists are cached.
  parses <- count_record_json_parses({
    first <- store$list(partition)
    store$list(partition)
  })
  expect_identical(
    parses[order(names(parses))],
    c("conv-a" = 1L, "conv-b" = 1L)
  )
  expect_identical(
    vapply(first, function(m) m$id, ""),
    c("conv-b", "conv-a")
  )

  # A warm cache for one partition does not warm another partition.
  other <- part("chat", "user2")
  store$put(other, store_v2_record("conv-o", "O", "2026-01-01T00:00:00Z"))
  expect_null(store_cache(store, other))
})

test_that("FileConversationStore: a v2-over-v1 upgrade refreshes the warm cache size without the removed side files", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  v1 <- store_test_record()
  v1$id <- "conv-upgrade"
  v1$created_at <- "2026-01-01T00:00:00Z"
  store$put(partition, v1)
  store$put(
    partition,
    store_v2_record("conv-other", "O", "2026-02-01T00:00:00Z")
  )
  warm_before <- store$list(partition)
  v1_size <- warm_before[[2]]$size_bytes

  v2 <- store_v2_record("conv-upgrade", "Upgraded", "2026-01-01T00:00:00Z")
  store$put(partition, v2)
  cdir <- store_conv_dir(dir, partition, v1)
  expect_identical(list.files(cdir), "record.json")

  warm <- store$list(partition)
  expect_identical(warm[[2]]$title, "Upgraded")
  expect_identical(
    warm[[2]]$size_bytes,
    as.double(file.size(file.path(cdir, "record.json")))
  )
  expect_lt(warm[[2]]$size_bytes, v1_size)
  expect_identical(warm[[1]], warm_before[[1]])
  expect_identical(
    warm,
    FileConversationStore$new(dir = dir)$list(partition)
  )
})

test_that("FileConversationStore: an external delete is still picked up after a warm v2 put", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  a <- store_v2_record("conv-a", "A", "2026-01-01T00:00:00Z")
  b <- store_v2_record("conv-b", "B", "2026-02-01T00:00:00Z")
  store$put(partition, a)
  store$put(partition, b)
  expect_length(store$list(partition), 2L) # warm

  # Another process removes conv-b. A put of conv-a keeps the warm cache
  # (cross-process edits are only noticed on a get() miss, as before) ...
  unlink(store_conv_dir(dir, partition, b), recursive = TRUE)
  a$title <- "A edited"
  store$put(partition, a)
  expect_false(is.null(store_cache(store, partition)))

  # ... and the get() miss drops it, so the next list() is a cold rebuild
  # that agrees with disk.
  expect_null(store$get(partition, "conv-b"))
  expect_null(store_cache(store, partition))
  rebuilt <- store$list(partition)
  expect_identical(vapply(rebuilt, function(m) m$id, ""), "conv-a")
  expect_identical(rebuilt[[1]]$title, "A edited")

  # Deleting the conversation a put just rewrote also keeps the cache warm
  # and correct.
  store$put(partition, a)
  store$delete(partition, "conv-a")
  expect_length(store$list(partition), 0L)
})

test_that("FileConversationStore: get() miss after an external delete refreshes list()", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)
  expect_length(store$list(partition), 1L) # warm the meta cache

  # Delete the conversation behind the store's back, like another process
  # would. The get() miss must drop the cached metas so the stale entry
  # stops showing up in list().
  unlink(store_conv_dir(dir, partition, rec), recursive = TRUE)
  expect_null(store$get(partition, rec$id))
  expect_length(store$list(partition), 0L)

  # In-process delete() keeps list() correct as before.
  rec2 <- store_test_record()
  rec2$id <- "conv-delete"
  store$put(partition, rec2)
  expect_length(store$list(partition), 1L)
  store$delete(partition, rec2$id)
  expect_length(store$list(partition), 0L)
})

test_that("FileConversationStore: list returns newest first, stable after update", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec1 <- store_v1_record("First")
  rec1$created_at <- "2026-01-01T00:00:00Z"
  rec2 <- store_v1_record("Second")
  rec2$created_at <- "2026-06-01T00:00:00Z"

  store$put(part(), rec1)
  store$put(part(), rec2)

  rec1$updated_at <- "2026-07-01T00:00:00Z"
  store$put(part(), rec1)

  metas <- store$list(part())
  expect_length(metas, 2)
  expect_equal(metas[[1]]$title, "Second")
})

test_that("FileConversationStore: delete removes file", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("To delete")
  store$put(part(), rec)
  store$delete(part(), rec$id)

  expect_null(store$get(part(), rec$id))
  expect_length(store$list(part()), 0)
})

test_that("FileConversationStore: total_size is 0 for missing scope", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  expect_equal(store$total_size(part()), 0L)
})

test_that("FileConversationStore: total_size grows with put", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)

  rec <- store_v1_record("Test")
  store$put(part(), rec)
  size1 <- store$total_size(part())
  expect_gt(size1, 0)

  rec2 <- store_v1_record("Test2")
  store$put(part(), rec2)
  expect_gt(store$total_size(part()), size1)
})

test_that("FileConversationStore: total_size shrinks with delete", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)

  rec1 <- store_v1_record("A")
  rec2 <- store_v1_record("B")
  store$put(part(), rec1)
  store$put(part(), rec2)
  total <- store$total_size(part())

  store$delete(part(), rec1$id)
  expect_lt(store$total_size(part()), total)
})

test_that("InMemoryConversationStore: total_size is 0 for missing scope", {
  store <- InMemoryConversationStore$new()
  expect_equal(store$total_size(part()), 0L)
})

test_that("InMemoryConversationStore: total_size grows with put", {
  store <- InMemoryConversationStore$new()

  rec <- store_v1_record("Test")
  store$put(part(), rec)
  size1 <- store$total_size(part())
  expect_gt(size1, 0)

  rec2 <- store_v1_record("Test2")
  store$put(part(), rec2)
  expect_gt(store$total_size(part()), size1)
})

test_that("InMemoryConversationStore: total_size shrinks with delete", {
  store <- InMemoryConversationStore$new()

  rec1 <- store_v1_record("A")
  rec2 <- store_v1_record("B")
  store$put(part(), rec1)
  store$put(part(), rec2)
  total <- store$total_size(part())

  store$delete(part(), rec1$id)
  expect_lt(store$total_size(part()), total)
})

test_that("FileConversationStore persists turns and ui across multiple put()s without rewriting old data", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)

  rec <- store_v1_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(
        list(
          class = "ellmer::UserTurn",
          version = 1,
          props = list(contents = list())
        )
      ),
      ui = list(
        list(
          role = "user",
          segments = list(list(content = "hi", content_type = "markdown"))
        )
      )
    )
  )
  rec$current_leaf <- "n_0001"
  store$put(part(), rec)

  chat_dir <- list.dirs(dir, recursive = FALSE)[1]
  scope_dir <- list.dirs(chat_dir, recursive = FALSE)[1]
  conv_dir <- file.path(scope_dir, rec$id)
  expect_true(dir.exists(conv_dir))
  expect_true(file.exists(file.path(conv_dir, "turns.jsonl")))
  expect_true(file.exists(file.path(conv_dir, "ui.jsonl")))
  turns_lines_after_first_put <- length(
    readLines(
      file.path(
        conv_dir,
        "turns.jsonl"
      )
    )
  )
  expect_equal(turns_lines_after_first_put, 1)

  # Extend with a second node; the first node's turns/ui must not be rewritten.
  rec$nodes$n_0002 <- list(
    parent = "n_0001",
    children = list(),
    turns = list(
      list(
        class = "ellmer::AssistantTurn",
        version = 1,
        props = list(contents = list())
      )
    ),
    ui = list(
      list(
        role = "assistant",
        segments = list(list(content = "hello", content_type = "markdown"))
      )
    )
  )
  rec$nodes$n_0001$children <- list("n_0002")
  rec$current_leaf <- "n_0002"
  store$put(part(), rec)

  turns_lines_after_second_put <- length(
    readLines(
      file.path(
        conv_dir,
        "turns.jsonl"
      )
    )
  )
  expect_equal(turns_lines_after_second_put, 2)

  fetched <- store$get(part(), rec$id)
  expect_length(fetched$nodes, 2)
  expect_equal(fetched$nodes$n_0001$ui[[1]]$segments[[1]]$content, "hi")
  expect_equal(fetched$nodes$n_0002$ui[[1]]$segments[[1]]$content, "hello")
})

test_that("FileConversationStore re-appends a node's ui when it grows across saves", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)

  rec <- store_v1_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(
        list(
          class = "ellmer::AssistantTurn",
          version = 1,
          props = list(contents = list())
        )
      ),
      ui = list(
        list(
          role = "assistant",
          segments = list(list(content = "partial", content_type = "markdown"))
        )
      )
    )
  )
  rec$current_leaf <- "n_0001"
  store$put(part(), rec)

  # Same node grows its ui (a streamed reply attaching more content).
  rec$nodes$n_0001$ui <- c(
    rec$nodes$n_0001$ui,
    list(
      list(
        role = "assistant",
        segments = list(list(content = "more", content_type = "markdown"))
      )
    )
  )
  store$put(part(), rec)

  fetched <- store$get(part(), rec$id)
  expect_length(fetched$nodes$n_0001$ui, 2)
  expect_equal(fetched$nodes$n_0001$ui[[2]]$segments[[1]]$content, "more")
})

test_that("store fixture matrix: doubles round-trip", {
  case <- store_fixture_case("doubles_round_trip")
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  rec <- store_v1_record("doubles")
  rec$values <- list(pi = case$value)

  store$put(part(), rec)

  expect_identical(store$get(part(), rec$id)$values$pi, case$value)
})

test_that("store fixture matrix: doubles in turns round-trip", {
  case <- store_fixture_case("doubles_round_trip")
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  rec <- store_test_record()
  rec$nodes$n_0001$turns <- list(
    list(role = "assistant", value = case$value)
  )

  store$put(part(), rec)

  restored <- store$get(part(), rec$id)
  expect_identical(restored$nodes$n_0001$turns[[1]]$value, case$value)
})

test_that("store fixture matrix: unreplayable turn value persists", {
  case <- store_fixture_case("unreplayable_turn_value")
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("opaque turn")
  rec$nodes$n_0001 <- list(
    parent = NULL,
    children = list(),
    turns = list(list(role = "assistant", value = case$value)),
    ui = NULL,
    selected_child = NULL
  )
  rec$current_leaf <- "n_0001"

  store$put(part(), rec)

  restored <- FileConversationStore$new(dir = dir)$get(part(), rec$id)
  expect_identical(restored$nodes$n_0001$turns[[1]]$value, case$value)
})

test_that("store fixture matrix: malformed jsonl lines warn visibly", {
  case <- store_fixture_case("malformed_jsonl_line")
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)
  cdir <- store_conv_dir(dir, partition, rec)
  turns_file <- file.path(cdir, "turns.jsonl")
  cat(case$line, "\n", file = turns_file, append = TRUE, sep = "")

  expect_warning(
    result <- store$get(partition, rec$id),
    paste0("turns.jsonl:2")
  )
  expect_equal(result$nodes$n_0001$turns, rec$nodes$n_0001$turns)
})

test_that("undecodable referenced turns mark the node turns_missing", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)

  # A clean read omits the marker entirely.
  clean <- store$get(partition, rec$id)
  expect_false("turns_missing" %in% names(clean$nodes$n_0001))

  # Corrupt the node's recorded turn so the line parses as JSONL but the
  # payload fails to deserialize: the turn_id has no decodable turn.
  cdir <- store_conv_dir(dir, partition, rec)
  turns_file <- file.path(cdir, "turns.jsonl")
  lines <- readLines(turns_file)
  entry <- jsonlite::fromJSON(lines[[1]], simplifyVector = FALSE)
  entry$data <- "not a serialized turn"
  writeLines(
    jsonlite::toJSON(entry, auto_unbox = TRUE),
    turns_file
  )

  expect_warning(
    fetched <- FileConversationStore$new(dir = dir)$get(partition, rec$id),
    "turns.jsonl:1"
  )
  expect_true(fetched$nodes$n_0001$turns_missing)
  expect_equal(fetched$nodes$n_0001$turns, list())
})

test_that("store fixture matrix: changed UI content with same count re-persists", {
  case <- store_fixture_case("grown_content_same_count")
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  rec$nodes$n_0001$ui[[1]]$segments <- list(list(
    content = case$initial,
    content_type = "markdown"
  ))
  store$put(part(), rec)

  rec$nodes$n_0001$ui[[1]]$segments[[1]]$content <- case$updated
  store$put(part(), rec)

  restored <- FileConversationStore$new(dir = dir)$get(part(), rec$id)
  expect_equal(restored$nodes$n_0001$ui, rec$nodes$n_0001$ui)
})

test_that("FileConversationStore leaves files unchanged when serialization fails", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)
  cdir <- store_conv_dir(dir, partition, rec)
  before <- store_file_snapshot(cdir)
  rec <- store_test_record_add_node(rec)

  testthat::local_mocked_bindings(
    history_json = function(...) rlang::abort("injected serialization failure")
  )
  expect_error(store$put(partition, rec), "injected serialization failure")
  expect_identical(store_file_snapshot(cdir), before)
})

test_that("FileConversationStore rolls back journals when an append fails", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)
  cdir <- store_conv_dir(dir, partition, rec)
  before <- store_file_snapshot(cdir)
  rec <- store_test_record_add_node(rec)

  original_append <- history_append_jsonl
  calls <- 0L
  testthat::local_mocked_bindings(
    history_append_jsonl = function(path, lines) {
      calls <<- calls + 1L
      original_append(path, lines)
      if (calls == 2L) rlang::abort("injected append failure")
    }
  )
  expect_error(store$put(partition, rec), "injected append failure")
  expect_identical(store_file_snapshot(cdir), before)
})

test_that("FileConversationStore rolls back journals when rename fails", {
  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_test_record()
  store$put(partition, rec)
  cdir <- store_conv_dir(dir, partition, rec)
  before <- store_file_snapshot(cdir)
  rec <- store_test_record_add_node(rec)

  testthat::local_mocked_bindings(
    file_move = function(...) FALSE
  )
  expect_error(store$put(partition, rec), "Failed to write conversation")
  expect_identical(store_file_snapshot(cdir), before)
})

test_that("FileConversationStore preserves schema_version and children on round trip", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)

  rec <- store_v1_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list("n_0002"),
      turns = list(
        list(
          class = "ellmer::UserTurn",
          version = 1,
          props = list(contents = list())
        )
      ),
      ui = NULL
    ),
    n_0002 = list(
      parent = "n_0001",
      children = list(),
      turns = list(
        list(
          class = "ellmer::AssistantTurn",
          version = 1,
          props = list(contents = list())
        )
      ),
      ui = NULL
    )
  )
  rec$current_leaf <- "n_0002"
  store$put(part(), rec)

  fetched <- store$get(part(), rec$id)
  expect_equal(fetched$schema_version, 1)
  expect_equal(fetched$nodes$n_0001$children, list("n_0002"))
  expect_null(fetched$nodes$n_0001$ui)
})

test_that("FileConversationStore$get() treats a record.json missing schema_version as version 1", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("test")
  store$put(part(), rec)

  cdir <- file.path(
    dir,
    sanitize_scope(part()$chat_id),
    sanitize_scope(part()$scope),
    rec$id
  )
  record_file <- file.path(cdir, "record.json")
  raw <- jsonlite::fromJSON(record_file, simplifyVector = FALSE)
  raw$schema_version <- NULL
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null"),
    record_file
  )

  result <- store$get(part(), rec$id)
  expect_equal(result$schema_version, 1L)
})

test_that("FileConversationStore$get() aborts on an unsupported schema_version", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("test")
  store$put(part(), rec)

  cdir <- file.path(
    dir,
    sanitize_scope(part()$chat_id),
    sanitize_scope(part()$scope),
    rec$id
  )
  record_file <- file.path(cdir, "record.json")
  raw <- jsonlite::fromJSON(record_file, simplifyVector = FALSE)
  raw$schema_version <- 99L
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null"),
    record_file
  )

  expect_error(
    store$get(part(), rec$id),
    class = "shinychat_error_unsupported_schema_version"
  )
})

test_that("FileConversationStore$list() skips a conversation with an unsupported schema_version", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  good <- store_v1_record("good")
  bad <- store_v1_record("bad")
  store$put(part(), good)
  store$put(part(), bad)

  cdir <- file.path(
    dir,
    sanitize_scope(part()$chat_id),
    sanitize_scope(part()$scope),
    bad$id
  )
  record_file <- file.path(cdir, "record.json")
  raw <- jsonlite::fromJSON(record_file, simplifyVector = FALSE)
  raw$schema_version <- 99L
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null"),
    record_file
  )

  expect_warning(
    metas <- store$list(part()),
    "Skipping unreadable conversation"
  )
  expect_equal(vapply(metas, function(m) m$id, character(1)), good$id)
})

test_that("FileConversationStore$put() rejects an unsupported schema_version and creates no directory", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("test")
  rec$schema_version <- 99L

  expect_error(
    store$put(part(), rec),
    class = "shinychat_error_unsupported_schema_version"
  )

  pdir <- file.path(
    dir,
    sanitize_scope(part()$chat_id),
    sanitize_scope(part()$scope)
  )
  expect_false(dir.exists(file.path(pdir, rec$id)))
})

test_that("FileConversationStore$put() rejects overwriting an on-disk unsupported schema_version and leaves files untouched", {
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("test")
  rec$nodes <- list(
    n_0001 = list(
      parent = NULL,
      children = list(),
      turns = list(
        list(
          class = "ellmer::UserTurn",
          version = 1,
          props = list(contents = list())
        )
      ),
      ui = list(
        list(
          role = "user",
          segments = list(list(content = "hi", content_type = "markdown"))
        )
      )
    )
  )
  rec$current_leaf <- "n_0001"
  store$put(part(), rec)

  cdir <- file.path(
    dir,
    sanitize_scope(part()$chat_id),
    sanitize_scope(part()$scope),
    rec$id
  )
  record_file <- file.path(cdir, "record.json")
  raw <- jsonlite::fromJSON(record_file, simplifyVector = FALSE)
  raw$schema_version <- 99L
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null"),
    record_file
  )

  files <- list.files(cdir, full.names = TRUE)
  before <- lapply(files, function(f) readBin(f, "raw", file.size(f)))
  names(before) <- basename(files)

  new_rec <- store_v1_record("attempted overwrite")
  new_rec$id <- rec$id

  expect_error(
    store$put(part(), new_rec),
    class = "shinychat_error_unsupported_schema_version"
  )

  after_files <- list.files(cdir, full.names = TRUE)
  expect_setequal(basename(after_files), names(before))
  for (f in after_files) {
    expect_identical(readBin(f, "raw", file.size(f)), before[[basename(f)]])
  }
})

test_that("InMemoryConversationStore$put() rejects an unsupported schema_version", {
  store <- InMemoryConversationStore$new()
  rec <- store_v1_record("test")
  rec$schema_version <- 99L

  expect_error(
    store$put(part(), rec),
    class = "shinychat_error_unsupported_schema_version"
  )
  expect_null(store$get(part(), rec$id))
})

test_that("sanitize_scope() is safe for filesystem", {
  scope <- sanitize_scope("user@example.com/admin")
  expect_false(grepl("[^A-Za-z0-9_-]", scope))
  expect_true(nchar(scope) <= 53) # 40 + 1 + 12
})

test_that("safe_conv_path() rejects path traversal", {
  expect_error(safe_conv_path(tempdir(), "../../../etc/passwd"))
  expect_error(safe_conv_path(tempdir(), ""))
})

test_that("history_json() serializes stored messages with classed tool blocks", {
  tool_result <- ellmer::ContentToolResult(
    request = ellmer::ContentToolRequest(
      id = "t1",
      name = "rnorm",
      arguments = list(n = 3)
    ),
    value = "0.1, 0.2"
  )
  card <- contents_shinychat_wrapped(tool_result)
  expect_s3_class(card, "shinychat_block")

  ui_msg <- build_stored_message_from_content("assistant", list(card))

  json <- history_json(ui_msg)
  decoded <- jsonlite::fromJSON(json, simplifyVector = FALSE)
  seg_types <- vapply(
    decoded$segments,
    function(seg) seg$type %||% "",
    character(1)
  )
  expect_true("tool_result" %in% seg_types)
})

test_that("history_json() serializes stored messages with classed html blocks", {
  block <- new_html_block("<p>hello</p>")
  expect_s3_class(block, "shinychat_block")

  ui_msg <- build_stored_message_from_content("assistant", list(block))

  json <- history_json(ui_msg)
  decoded <- jsonlite::fromJSON(json, simplifyVector = FALSE)
  seg_types <- vapply(
    decoded$segments,
    function(seg) seg$type %||% "",
    character(1)
  )
  expect_true("html_block" %in% seg_types)
})

test_that("FileConversationStore round-trips a record with classed block segments", {
  tool_result <- ellmer::ContentToolResult(
    request = ellmer::ContentToolRequest(
      id = "t1",
      name = "rnorm",
      arguments = list(n = 3)
    ),
    value = "0.1, 0.2"
  )
  card <- contents_shinychat_wrapped(tool_result)
  ui_msg <- build_stored_message_from_content("assistant", list(card))

  dir <- withr::local_tempdir()
  partition <- part()
  store <- FileConversationStore$new(dir = dir)
  rec <- store_v1_record("tool call chat")
  rec$nodes$n_0001 <- list(
    parent = NULL,
    children = list(),
    turns = list(
      list(role = "user", content = "roll some dice"),
      list(role = "assistant", content = "0.1, 0.2")
    ),
    ui = list(ui_msg),
    selected_child = NULL
  )
  rec$current_leaf <- "n_0001"

  expect_no_error(store$put(partition, rec))

  restored <- FileConversationStore$new(dir = dir)$get(partition, rec$id)
  expect_identical(
    history_json(restored$nodes$n_0001$ui[[1]]),
    history_json(ui_msg)
  )
})
