# Budget eviction for the v2 owner.
#
# Every case drives a LoggingStore over the in-memory store with records of
# known `size_bytes` (pinned per ID by `store$sizes`), so eviction math is
# deterministic regardless of what JSON the records serialize to.

ev_private <- function(owner) owner$.__enclos_env__$private

ev_collect_warnings <- function(code) {
  warnings <- character(0)
  result <- withCallingHandlers(
    code,
    warning = function(w) {
      warnings <<- c(warnings, conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )
  list(result = result, warnings = warnings)
}

# ISO timestamps that sort oldest-first across a known range, well before
# any record the owner creates at test time.
ev_ts <- function(days) {
  format(
    as.POSIXct("2024-01-01", tz = "UTC") + days * 86400,
    "%Y-%m-%dT%H:%M:%SZ",
    tz = "UTC"
  )
}

# A raw store-only v2 record for another conversation. Eviction doesn't
# need its nodes to read bookmark metadata.
ev_other <- function(store, partition, id, days) {
  record <- list(
    id = id,
    schema_version = 2L,
    title = paste("title", id),
    created_at = ev_ts(days),
    updated_at = ev_ts(days),
    nodes = list(),
    active_leaf = NULL
  )
  store$put(partition, record)
  record
}

# A minimal writable record (a root with recorded turns and a system
# prompt) that restores as a continuable conversation with a known ID.
ev_root <- function() {
  seed <- deterministic_chat(system_prompt = "saved prompt")
  seed$set_turns(list(ellmer::Turn("user", "seed context")))
  root <- new_hist_v2_record("seeded")
  root_id <- hist_v2_root_id(root)
  for (entry in list(
    new_hist_v2_state_entry(
      "shinychat:turns",
      1L,
      "snapshot",
      as.list(get_turns_recorded(seed))
    ),
    new_hist_v2_state_entry(
      "shinychat:system_prompt",
      1L,
      "snapshot",
      "saved prompt"
    )
  )) {
    root <- hist_v2_set_state_entry(root, root_id, entry)
  }
  root
}

ev_seed <- function(store, partition) {
  root <- ev_root()
  raw <- hist_v2_detach_record(root)
  store$put(partition, raw)
  list(id = root@id, raw = raw)
}

ev_ids <- function(store, partition) {
  vapply(store$list(partition), `[[`, "", "id")
}

test_that("An over-budget publish evicts the oldest other conversations first", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  ev_other(store, partition, "o_old_1", 0)
  ev_other(store, partition, "o_old_2", 1)
  ev_other(store, partition, "o_keep", 2)
  # The active record (created at publish time) keeps its real size; it is
  # a few KB, far under the 1 MB budget the eviction must stop inside.
  store$sizes <- list(
    o_old_1 = 3 * 1024^2,
    o_old_2 = 3 * 1024^2,
    o_keep = 64 * 1024
  )

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, max_store_mb = 1, {
    owner <- resolve_history_owner(session, "chat")
    # 3 seeded puts; the exchange adds exactly two (admission, terminal).
    submit_chat_input(session, "hello")
    wait_for(session, function() length(store$puts) >= 5L)

    expect_identical(store$deletes, list("o_old_1", "o_old_2"))

    # The newer other conversation and the active record are untouched.
    expect_identical(
      store$get(partition, "o_keep")$title,
      "title o_keep"
    )
    active_id <- owner$record@id
    expect_false(active_id %in% unlist(store$deletes))
    stored <- store$get(partition, active_id)
    expect_identical(stored$response_count, 1L)
    expect_identical(
      store$puts[[5]]$nodes$n_0001$input$segments[[1]]$content,
      "hello"
    )
  })
})

test_that("The active record alone over budget evicts every other conversation and warns once", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  ev_other(store, partition, "o_a", 0)
  ev_other(store, partition, "o_b", 1)

  client <- deterministic_chat()
  with_hist_v2_chat(client, store, max_store_mb = 1e-6, {
    owner <- resolve_history_owner(session, "chat")
    caught <- ev_collect_warnings(owner$on_user_input("hello"))

    expect_true(isTRUE(caught$result))
    over <- caught$warnings[grepl("exceeds", caught$warnings)]
    expect_length(over, 1L)
    # Every other conversation was evicted; the active record survived.
    expect_identical(store$deletes, list("o_a", "o_b"))
    expect_setequal(ev_ids(store, partition), owner$record@id)

    # A second publish stays over budget but adds no warning and no delete.
    second <- ev_collect_warnings(ev_private(owner)$put_record())
    expect_length(second$warnings, 0L)
    expect_identical(store$deletes, list("o_a", "o_b"))
    expect_setequal(ev_ids(store, partition), owner$record@id)
  })
})

test_that("max_store_mb = NULL disables eviction; an invalid value aborts at boot", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  ev_other(store, partition, "o_1", 0)
  store$sizes <- list(o_1 = 100)

  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    expect_null(ev_private(owner)$max_store_bytes)
    owner$on_user_input("hello")
    # The partition is far over any budget, yet nothing was evicted.
    expect_length(store$deletes, 0L)
    expect_false(is.null(store$get(partition, "o_1")))
  })

  # Invalid values abort construction, and boot passes them straight
  # through, so the abort surfaces at boot time.
  for (bad in list(-1, 0, "100", c(1, 2), NA, NA_real_, TRUE, numeric(0))) {
    expect_error(
      HistoryOwnerV2$new(
        chat_id = "chat",
        client = NULL,
        store = InMemoryConversationStore$new(),
        scope = "u1",
        session = shiny::MockShinySession$new(),
        max_store_mb = bad
      ),
      class = "shinychat_error_invalid_input"
    )
  }
  store2 <- InMemoryConversationStore$new()
  with_hist_v2_chat(deterministic_chat(), store2, {
    expect_error(
      hist_v2_attach_owner(
        "chat2",
        deterministic_chat(),
        store2,
        scope = "u1",
        session = session,
        max_store_mb = 0
      ),
      class = "shinychat_error_invalid_input"
    )
  })
})

for (restore_mode in c("bookmark", "none")) {
  test_that(
    paste(
      "Eviction store failures do not fail a publish in",
      restore_mode,
      "mode"
    ),
    {
      skip_if_not_installed("ellmer")

      store <- R6::R6Class(
        "UnreadableEvictionStore",
        inherit = LoggingStore,
        public = list(
          get = function(partition, id) {
            if (identical(id, "o_unreadable")) {
              stop("injected read failure")
            }
            super$get(partition, id)
          }
        )
      )$new()
      partition <- conversation_partition("chat", "u1")
      seed <- ev_seed(store, partition)
      ev_other(store, partition, "o_unreadable", 0)
      ev_other(store, partition, "o_delete", 1)
      store$sizes[[seed$id]] <- 100
      store$sizes$o_unreadable <- 100
      store$sizes$o_delete <- 100
      store$fail_delete <- "o_delete"
      session <- shiny::MockShinySession$new()
      session$options <- list(bookmarkStore = "server")

      with_hist_v2_chat(
        deterministic_chat(),
        store,
        restore_mode = restore_mode,
        max_store_mb = 150 / 1048576,
        session = session,
        {
          owner <- resolve_history_owner(session, "chat")
          owner$switch_to(seed$id)
          session$flushReact()
          caught <- ev_collect_warnings(owner$on_user_input("hi"))

          expect_true(isTRUE(caught$result))
          failures <- caught$warnings[grepl("Could not evict", caught$warnings)]
          if (restore_mode == "bookmark") {
            expect_length(failures, 2L)
            expect_match(failures[[1]], "o_unreadable.*injected read failure")
            expect_setequal(
              ev_ids(store, partition),
              c(seed$id, "o_unreadable", "o_delete")
            )
          } else {
            expect_length(failures, 1L)
            expect_setequal(ev_ids(store, partition), c(seed$id, "o_delete"))
          }
          expect_match(tail(failures, 1), "o_delete.*injected delete failure")
          expect_false(any(grepl("exceeds", caught$warnings)))

          # Puts 1-3 are seeded records; 4 is the admitted input.
          expect_identical(store$puts[[4]]$id, seed$id)
          expect_identical(
            store$puts[[4]]$nodes$n_0001$input$segments[[1]]$content,
            "hi"
          )
          expect_identical(store$get(partition, seed$id), store$puts[[4]])
        }
      )
    }
  )
}

test_that("An interrupted viewer evicts nothing and writes nothing", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  held <- hist_v2_open_exchange(
    ev_root(),
    input = new_hist_v2_stored_message(
      role = "user",
      segments = list(list(content = "held", content_type = "markdown"))
    )
  )
  raw <- hist_v2_detach_record(held)
  store$put(partition, raw)
  store$sizes[[held@id]] <- 100
  ev_other(store, partition, "o_1", 0)
  store$sizes$o_1 <- 100

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = held@id,
    max_store_mb = 1e-6,
    {
      owner <- resolve_history_owner(session, "chat")
      expect_true(ev_private(owner)$isolated)

      # Every write path refuses; none of them ever publishes.
      expect_error(
        owner$on_user_input("hi"),
        "interrupted conversation"
      )
      expect_false(owner$save())
      expect_false(owner$save_on_disconnect())
      expect_error(
        owner$rename(held@id, "no"),
        class = "shinychat_history_rejected"
      )
      expect_error(owner$delete(held@id), class = "shinychat_history_rejected")

      # No eviction, no write: only the seeded record put remains.
      expect_length(store$deletes, 0L)
      expect_length(store$puts, 2L)
      expect_setequal(ev_ids(store, partition), c(held@id, "o_1"))
    }
  )
})

test_that("Whole-record saves trigger eviction (live save, admission, explicit put)", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  seed <- ev_seed(store, partition)
  store$sizes[[seed$id]] <- 10

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = seed$id,
    # Active (10) + one other (10) = 20 > 15: every publish evicts exactly
    # that one other conversation.
    max_store_mb = 15 / 1048576,
    {
      owner <- resolve_history_owner(session, "chat")

      # The restore publishes nothing.
      expect_length(store$deletes, 0L)
      expect_length(store$puts, 1L)

      # save_live_model's put (a live-model change gives the capture
      # something to publish).
      owner$get_client()$set_system_prompt("live change")
      ev_other(store, partition, "site_save", 0)
      store$sizes$site_save <- 10
      expect_true(owner$save_on_disconnect())
      expect_identical(store$deletes, list("site_save"))

      # on_user_input's admission put.
      ev_other(store, partition, "site_admit", 1)
      store$sizes$site_admit <- 10
      expect_true(owner$on_user_input("hello"))
      expect_identical(store$deletes, list("site_save", "site_admit"))

      # The repository's direct put.
      ev_other(store, partition, "site_persist", 2)
      store$sizes$site_persist <- 10
      ev_private(owner)$put_record()
      expect_identical(
        store$deletes,
        list("site_save", "site_admit", "site_persist")
      )
      expect_setequal(ev_ids(store, partition), seed$id)
    }
  )
})

test_that("A title-only write does not evict other conversations", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  seed <- ev_seed(store, partition)
  ev_other(store, partition, "o_old", 0)
  store$sizes <- setNames(list(10, 10), c(seed$id, "o_old"))

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = seed$id,
    max_store_mb = 15 / 1048576,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$rename(seed$id, "Renamed")

      expect_identical(store$get(partition, seed$id)$title, "Renamed")
      expect_length(store$deletes, 0L)
      expect_setequal(ev_ids(store, partition), c(seed$id, "o_old"))
    }
  )
})

test_that("a store list() failure during eviction warns and never fails the publish", {
  skip_if_not_installed("ellmer")

  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  seed <- ev_seed(store, partition)
  store$sizes[[seed$id]] <- 10

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_id = seed$id,
    max_store_mb = 15 / 1048576,
    {
      owner <- resolve_history_owner(session, "chat")
      # The put already succeeded; now the partition cannot be swept.
      store$fail_list <- TRUE

      caught <- ev_collect_warnings(ev_private(owner)$put_record())
      evictions <- caught$warnings[grepl("Could not evict", caught$warnings)]
      expect_length(evictions, 1L)
      expect_match(evictions[[1]], "injected list failure")
      # The publish itself is intact.
      expect_identical(store$puts[[2]]$id, seed$id)
      expect_identical(store$get(partition, seed$id), store$puts[[2]])

      # The admission path stays consistent when eviction cannot sweep.
      admitted <- ev_collect_warnings(owner$on_user_input("hi"))
      expect_true(isTRUE(admitted$result))
      expect_identical(
        ev_private(owner)$phases$responding,
        owner$record@active_leaf
      )
      expect_match(
        admitted$warnings[grepl("Could not evict", admitted$warnings)][[1]],
        "injected list failure"
      )
      last <- tail(store$puts, 1)[[1]]
      expect_identical(last$id, seed$id)
      expect_identical(
        last$nodes$n_0001$input$segments[[1]]$content,
        "hi"
      )
      expect_identical(store$get(partition, seed$id), last)
    }
  )
})

test_that("Default-budget admission and settlement do not reparse unchanged file-store conversations", {
  skip_if_not_installed("ellmer")

  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  partition <- conversation_partition("chat", "u1")
  others <- c("o_1", "o_2", "o_3")
  for (i in seq_along(others)) {
    ev_other(store, partition, others[[i]], i)
  }

  # The public default budget: far above these records, so nothing is
  # evicted, but every publish still lists the partition to check the total.
  with_hist_v2_chat(deterministic_chat(), store, max_store_mb = 100, {
    owner <- resolve_history_owner(session, "chat")

    # Boot already listed the partition; make sure the cache is warm before
    # counting, so the assertion is about the writes alone.
    store$list(partition)

    # Admission publishes and sweeps; settlement-style whole-record saves
    # publish and sweep again.
    parses <- count_record_json_parses({
      expect_true(owner$on_user_input("hello"))
      ev_private(owner)$put_record()
      ev_private(owner)$put_record()
    })

    # Every sweep is served from the incrementally updated cache: no other
    # conversation's record.json is read again.
    expect_false(any(others %in% names(parses)))
    expect_setequal(ev_ids(store, partition), c(others, owner$record@id))
  })
})
