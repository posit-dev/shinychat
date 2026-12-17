# Bookmark mode plumbing -- settle, navigate, clean up.
#
# Everything testable of `restore_mode = "bookmark"` short of the mint
# trigger (wired through doBookmark/onBookmarked and proved in Chrome):
# the boot gate (bookmarkStore = "server"), the strict settle of a
# minted state id onto the still-active record at the same leaf, the
# address-bar navigation table, and the state-directory cleanup for
# evicted and deleted conversations. The fixtures are file-local on
# purpose: each test file is self-sufficient; `with_hist_v2_chat()`,
# `wire_actions()`, `wait_for()` and `LoggingStore` come from the shared
# v2 helpers.

# --- File-local helpers ---------------------------------------------------

# A MockShinySession a bookmark-mode boot can live in: it exposes
# `bookmarkStore = "server"` (and, for the cleanup tests, `appDir`) through
# `session$options`, which is what `shiny::getShinyOption()` reads while the
# session is the reactive domain -- setting the global options would be
# ignored inside testServer. A non-NULL `values` also presents a restoring
# server bookmark, the shape the boot decision reads from a stamp.
#
# `mint = FALSE` (the default) installs an inert `doBookmark()` so the
# tests' responses settle without minting; `mint = TRUE` installs a fake that
# behaves like a server bookmark (see `bm_fake_bookmark()`).
bm_session <- function(values = NULL, app_dir = NULL, mint = FALSE) {
  session <- shiny::MockShinySession$new()
  session$bm <- bm_fake_bookmark(session, app_dir, mint)
  opts <- session$options
  if (is.null(opts)) {
    opts <- list()
  }
  opts$bookmarkStore <- "server"
  if (!is.null(app_dir)) {
    opts$appDir <- app_dir
  }
  session$options <- opts
  if (!is.null(values)) {
    session$restoreContext <- list(active = TRUE, values = values)
  }
  session
}

# MockShinySession has no `onBookmarked()`/`doBookmark()`. This installs
# stand-ins on the root session (`rootScope()` is the session itself):
# `doBookmark()` mints the next state id (`minted01`, ...), creates its
# directory under `app_dir`, runs the optional `before(state_id)` hook (to
# move the record under the callback), then runs every registered
# `onBookmarked` callback with a bookmark URL. When `mint` is FALSE it
# does nothing at all. The returned environment records `n` (mint count),
# `minted`, `registered` (callbacks still registered) and `registrations`.
bm_fake_bookmark <- function(session, app_dir, mint) {
  state <- new.env(parent = emptyenv())
  state$n <- 0L
  state$minted <- character()
  state$registered <- list()
  state$registrations <- 0L
  state$before <- NULL
  session$onBookmarked <- function(callback) {
    state$registrations <- state$registrations + 1L
    key <- as.character(state$registrations)
    state$registered[[key]] <- callback
    function() state$registered[[key]] <- NULL
  }
  session$doBookmark <- function() {
    if (!mint) {
      return(invisible())
    }
    state$n <- state$n + 1L
    state_id <- sprintf("minted%02d", state$n)
    state$minted <- c(state$minted, state_id)
    if (!is.null(app_dir)) {
      bm_state_dir(app_dir, state_id)
    }
    if (!is.null(state$before)) {
      state$before(state_id)
    }
    for (callback in state$registered) {
      callback(paste0("http://localhost/?_state_id_=", state_id))
    }
    invisible()
  }
  state
}

bm_reply <- function(prompt, seq) paste0("echo: ", prompt[[1]])

bm_client <- function(fx) {
  deterministic_chat(
    reply_for = bm_reply,
    tail_for = function(seq) {
      if (isTRUE(fx$hold)) {
        promises::promise(function(resolve, reject) fx$release <- resolve)
      } else {
        ""
      }
    }
  )
}

bm_send <- function(owner, session, text, count) {
  owner$on_user_input(text)
  session$setInputs(chat_user_input = text)
  wait_for(session, function() identical(owner$record@response_count, count))
}

bm_private <- function(owner) owner$.__enclos_env__$private

bm_navigates <- function(spy) {
  Filter(
    function(action) identical(action$type, "history_navigate"),
    wire_actions(spy)
  )
}

bm_file <- function(fx, id) {
  files <- list.files(
    fx$dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  files <- files[grepl(id, files, fixed = TRUE)]
  stopifnot(length(files) == 1L)
  files
}

bm_parsed <- function(fx, id) {
  hist_v2_record_from_list(
    jsonlite::fromJSON(bm_file(fx, id), simplifyVector = FALSE)
  )
}

bm_bytes <- function(fx, id) {
  file <- bm_file(fx, id)
  readBin(file, "raw", n = file.info(file)$size)
}

# A real directory under `appDir`'s `shiny_bookmarks`, the shape a
# server-side `doBookmark()` leaves behind for a state id.
bm_state_dir <- function(app_dir, state_id) {
  dir <- file.path(app_dir, "shiny_bookmarks", state_id)
  dir.create(dir, recursive = TRUE, showWarnings = FALSE)
  writeLines("state", file.path(dir, "input.rds"))
  dir
}

bm_has_state_dir <- function(app_dir, state_id) {
  dir.exists(file.path(app_dir, "shiny_bookmarks", state_id))
}

# Produce real records the way a producer session does, on a file store
# unless one is handed over:
# - "branch": X (n_0001), B (n_0002), then an edit of B producing C
#   (n_0003) -- n_0002 and n_0003 are sibling positions under n_0001,
#   stored leaf n_0003.
# - "stopped": X, B and a held D (n_0003) that never settles -- an
#   interrupted record whose coherent view is n_0002.
# With `settle_id`, the settled state id is persisted right after B (the
# last terminal publish before the shape-specific step), the way a real
# mint-then-settle would leave it stored -- for node n_0002, so on the
# "branch" shape (stored leaf n_0003) it is minted for another node than
# the selection. With `settle_leaf_id`, a state id is persisted for the
# final active leaf instead (after the shape-specific step).
bm_produce <- function(
  shape = c("branch", "stopped"),
  store = NULL,
  settle_id = NULL,
  settle_leaf_id = NULL
) {
  shape <- match.arg(shape)
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- store %||% FileConversationStore$new(dir = fx$dir)
  fx$hold <- FALSE
  fx$release <- NULL
  fx$client <- bm_client(fx)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(),
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      bm_send(owner, session, "B", 2L)
      if (!is.null(settle_id)) {
        settled <- bm_private(owner)$settle_bookmark_state_id(
          owner$record@id,
          "n_0002",
          settle_id
        )
        stopifnot(isTRUE(settled$updated))
      }
      if (identical(shape, "branch")) {
        session$setInputs(
          chat_message_edit = list(
            index = 2L,
            content = "C",
            requestId = "edit-c",
            exchange_id = "n_0002"
          )
        )
        wait_for(session, function() {
          identical(owner$record@response_count, 3L)
        })
      } else {
        fx$hold <- TRUE
        owner$on_user_input("D")
        session$setInputs(chat_user_input = "D")
        session$flushReact()
      }
      if (!is.null(settle_leaf_id)) {
        settled <- bm_private(owner)$settle_bookmark_state_id(
          owner$record@id,
          owner$record@active_leaf,
          settle_leaf_id
        )
        stopifnot(isTRUE(settled$updated))
      }
      fx$id <- owner$record@id
      fx$settled_leaf <- "n_0002"
      # The position a restoring bookmark would point at: the active leaf
      # for a settled shape, and for an interrupted one the coherent leaf
      # (the pending exchange is pruned from the isolated view, so it is
      # not a restorable position).
      fx$leaf <- if (identical(shape, "branch")) {
        owner$record@active_leaf
      } else {
        fx$settled_leaf
      }
    }
  )
  fx$client <- bm_client(fx)
  fx
}

# The stamp values a restoring server bookmark carries so a test reopens
# `fx` at its stored position the way a bookmarked app would: the
# pointer supersedes the browser/url inputs in every restore_mode.
bm_pointer_values <- function(fx) {
  list(
    chat_history_exchange_pointer = list(
      conversation_id = fx$id,
      node_id = fx$leaf
    )
  )
}

# A one-shot put failure: the boot restore applies the moved selection in
# memory and on screen, and only its publish fails (a restore that fails
# late).
bm_fail_once_store <- function() {
  R6::R6Class(
    "BmFailOnceStore",
    inherit = InMemoryConversationStore,
    public = list(
      fail_once = FALSE,
      put = function(partition, record) {
        if (isTRUE(self$fail_once)) {
          self$fail_once <- FALSE
          rlang::abort("injected put failure")
        }
        super$put(partition, record)
      }
    )
  )$new()
}

test_that("Bookmark mode requires bookmarkStore = 'server'", {
  store <- InMemoryConversationStore$new()
  # Without the app option the boot aborts with the v1 text, before the
  # test expression ever runs (testServer propagates server-function
  # errors), and nothing is registered.
  expect_error(
    with_hist_v2_chat(
      deterministic_chat(),
      store,
      restore_mode = "bookmark",
      {
        fail("the bookmark-mode boot must abort first")
      }
    ),
    "restore_mode = 'bookmark' requires bookmarkStore = 'server' in the Shiny app options."
  )
  expect_error(
    with_hist_v2_chat(
      deterministic_chat(),
      store,
      restore_mode = "bookmark",
      {
        fail("the bookmark-mode boot must abort first")
      }
    ),
    class = "rlang_error"
  )

  # With it, the boot succeeds: the owner is registered, empty, and the
  # bookmark pointer (not a browser/url input) owns the initial decision,
  # so nothing is awaited and the empty chat is announced up front.
  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "bookmark",
    session = bm_session(),
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$record)
      expect_false(bm_private(owner)$in_phase("initializing"))
      announced <- Filter(
        function(action) identical(action$type, "history_update"),
        wire_actions(spy)
      )
      expect_length(announced, 1L)
      expect_null(announced[[1]]$active_id)
      # No input-bound restore effect exists: the browser/url inputs are
      # inert in bookmark mode.
      session$setInputs(chat_history_current_id = "no-such-id")
      session$setInputs(chat_history_url_id = "no-such-id")
      expect_null(owner$record)
    }
  )
})

test_that("Settle persists the state id and returns the replaced one", {
  fx <- bm_produce("branch")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx)),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0003")

      # No prior state id: nothing is replaced.
      settled <- bm_private(owner)$settle_bookmark_state_id(
        fx$id,
        "n_0003",
        "stA"
      )
      expect_identical(settled, list(updated = TRUE, delete_state_id = NULL))
      expect_identical(bm_parsed(fx, fx$id)@bookmark_state_id, "stA")

      # Repeating the same id replaces nothing.
      settled <- bm_private(owner)$settle_bookmark_state_id(
        fx$id,
        "n_0003",
        "stA"
      )
      expect_identical(settled, list(updated = TRUE, delete_state_id = NULL))

      # A fresh mint returns the replaced id for the caller to delete.
      settled <- bm_private(owner)$settle_bookmark_state_id(
        fx$id,
        "n_0003",
        "stB"
      )
      expect_identical(
        settled,
        list(updated = TRUE, delete_state_id = "stA")
      )
      expect_identical(bm_parsed(fx, fx$id)@bookmark_state_id, "stB")
      expect_identical(bm_parsed(fx, fx$id)@bookmark_node_id, "n_0003")
      expect_identical(owner$record@bookmark_state_id, "stB")
      expect_identical(owner$record@bookmark_node_id, "n_0003")

      # The settle is only the persistence step: the mint trigger owns
      # the address bar, so no navigation is sent from here.
      expect_length(bm_navigates(spy), 0L)

      # After a settle, the mint trigger sends the formatted URL as an
      # address-bar action without a reload.
      bm_private(owner)$navigate_to_bookmark("?_state_id_=stB", fx$id)
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_identical(nav[[1]]$url, "?_state_id_=stB")
      expect_identical(nav[[1]]$active_id, fx$id)
      expect_false(nav[[1]]$reload)
    }
  )
})

# --- The stale settle -----------------------------------------------------

test_that("A settle that is no longer current returns the offered id", {
  fx <- bm_produce("branch")
  partition <- conversation_partition("chat", "u1")

  # A different conversation id.
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx)),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      settled <- bm_private(owner)$settle_bookmark_state_id(
        "other-conversation",
        "n_0003",
        "stX"
      )
      expect_identical(
        settled,
        list(updated = FALSE, delete_state_id = "stX")
      )
      expect_null(bm_parsed(fx, fx$id)@bookmark_state_id)
    }
  )

  # A moved active leaf: the bookmark was minted for n_0003, but a sibling
  # navigation has since moved the selection to n_0002.
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx)),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      owner$navigate(2L, "prev", "nav-prev")
      expect_identical(owner$record@active_leaf, "n_0002")
      settled <- bm_private(owner)$settle_bookmark_state_id(
        fx$id,
        "n_0003",
        "stX"
      )
      expect_identical(
        settled,
        list(updated = FALSE, delete_state_id = "stX")
      )
      expect_null(bm_parsed(fx, fx$id)@bookmark_state_id)
    }
  )

  # No record at all (an empty chat).
  with_hist_v2_chat(
    deterministic_chat(),
    InMemoryConversationStore$new(),
    restore_mode = "bookmark",
    session = bm_session(),
    {
      owner <- resolve_history_owner(session, "chat")
      settled <- bm_private(owner)$settle_bookmark_state_id(
        "c1",
        "n_0001",
        "stX"
      )
      expect_identical(
        settled,
        list(updated = FALSE, delete_state_id = "stX")
      )
      expect_null(owner$record)
    }
  )
})

test_that("An interrupted viewer never settles a bookmark state id", {
  # The producer settled stS at n_0002 before the exchange that never
  # settled; the stored record is interrupted with that state id.
  fx <- bm_produce("stopped", settle_id = "stS")
  bytes <- bm_bytes(fx, fx$id)
  app_dir <- withr::local_tempdir()
  bm_state_dir(app_dir, "stS")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx), app_dir = app_dir),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_null(owner$bookmark_pointer())

      # The offered id comes back for deletion; nothing is written.
      settled <- bm_private(owner)$settle_bookmark_state_id(
        fx$id,
        "n_0002",
        "stV"
      )
      expect_identical(
        settled,
        list(updated = FALSE, delete_state_id = "stV")
      )
      expect_identical(owner$record@bookmark_state_id, "stS")
      expect_identical(bm_bytes(fx, fx$id), bytes)
      expect_true(bm_has_state_dir(app_dir, "stS"))
    }
  )
})

test_that("A persist failure during settle rolls back and propagates", {
  store <- LoggingStore$new()
  with_hist_v2_chat(
    deterministic_chat(reply_for = bm_reply),
    store,
    restore_mode = "bookmark",
    session = bm_session(),
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      id <- owner$record@id
      settled <- bm_private(owner)$settle_bookmark_state_id(id, "n_0001", "st1")
      expect_identical(settled$updated, TRUE)
      expect_identical(
        store$get(partition, id)$bookmark_state_id,
        "st1"
      )

      # The next put fails: the error propagates and the in-memory record
      # keeps its last persisted state id.
      store$fail_put <- id
      expect_error(
        bm_private(owner)$settle_bookmark_state_id(id, "n_0001", "st2"),
        "injected put failure"
      )
      expect_identical(owner$record@bookmark_state_id, "st1")
      expect_identical(owner$record@bookmark_node_id, "n_0001")
      expect_identical(
        store$get(partition, id)$bookmark_state_id,
        "st1"
      )
      expect_identical(
        store$get(partition, id)$bookmark_node_id,
        "n_0001"
      )
    }
  )
})

# --- The navigation table -------------------------------------------------

test_that("Switch restores and New chat navigate the address bar", {
  # Conversation A carries a state id minted for its active leaf; B does
  # not carry one; C has one minted for another node (stale); D has one
  # with no recorded node (unknown).
  fx_a <- bm_produce("branch", settle_leaf_id = "stA")
  fx_b <- bm_produce("branch", store = fx_a$store)
  fx_c <- bm_produce("branch", store = fx_a$store, settle_id = "stC")
  fx_d <- bm_produce("branch", store = fx_a$store, settle_leaf_id = "stD")
  stored <- fx_a$store$get(
    conversation_partition("chat", "u1"),
    fx_d$id
  )
  stored$bookmark_node_id <- NULL
  fx_a$store$put(conversation_partition("chat", "u1"), stored)
  with_hist_v2_chat(
    deterministic_chat(reply_for = bm_reply),
    fx_a$store,
    restore_mode = "bookmark",
    session = bm_session(),
    {
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$record)

      # A successful in-session switch soft-updates the address bar to
      # the target's stored state id, without a reload.
      owner$switch_to(fx_a$id)
      # The restore queues its values dispatch; drain it so the next
      # lifecycle transition is admissible again.
      session$flushReact()
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_identical(nav[[1]]$url, "?_state_id_=stA")
      expect_identical(nav[[1]]$active_id, fx_a$id)
      expect_false(nav[[1]]$reload)

      # A target without a state id clears the query instead.
      spy$messages <- list()
      owner$switch_to(fx_b$id)
      session$flushReact()
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_null(nav[[1]]$url)
      expect_identical(nav[[1]]$active_id, fx_b$id)
      expect_false(nav[[1]]$reload)

      # A state id minted for another node than the restored selection,
      # or with no recorded node, is not published: the query is cleared.
      for (stale in list(fx_c, fx_d)) {
        spy$messages <- list()
        owner$switch_to(stale$id)
        session$flushReact()
        nav <- bm_navigates(spy)
        expect_length(nav, 1L)
        expect_null(nav[[1]]$url)
        expect_identical(nav[[1]]$active_id, stale$id)
      }

      # New chat drops the bookmark from the browser entirely: a NULL url
      # with a reload.
      spy$messages <- list()
      owner$new_chat()
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_null(nav[[1]]$url)
      expect_null(nav[[1]]$active_id)
      expect_true(nav[[1]]$reload)

      # So does deleting the active record.
      owner$switch_to(fx_a$id)
      session$flushReact()
      spy$messages <- list()
      owner$delete(fx_a$id)
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_null(nav[[1]]$url)
      expect_null(nav[[1]]$active_id)
      expect_true(nav[[1]]$reload)
    }
  )
})

test_that("A failed restore clears the query without a reload", {
  fx <- bm_produce("branch", store = bm_fail_once_store())
  notifications <- list()
  local_mocked_bindings(notify_error = function(title, condition) {
    notifications[[length(notifications) + 1L]] <<- title
  })
  boot <- bm_session(
    values = list(
      chat_history_exchange_pointer = list(
        conversation_id = fx$id,
        node_id = fx$settled_leaf
      )
    )
  )
  # The boot restore's moved-selection publish is this session's first
  # put: it must fail, and only it.
  fx$store$fail_once <- TRUE
  with_hist_v2_chat(
    deterministic_chat(reply_for = bm_reply),
    fx$store,
    restore_mode = "bookmark",
    session = boot,
    {
      owner <- resolve_history_owner(session, "chat")
      # The pointer named the stored branch's earlier position, so the
      # restore applied the moved selection and only its publish failed:
      # one notification, an empty chat, and the stale query cleared with
      # a soft navigation -- never the reload an intentional New chat
      # sends (it would discard the failure notification).
      expect_length(notifications, 1L)
      expect_null(owner$record)
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_null(nav[[1]]$url)
      expect_null(nav[[1]]$active_id)
      expect_false(nav[[1]]$reload)
    }
  )
})

# --- State-directory cleanup ----------------------------------------------

# A raw store-only v2 record for another conversation, the eviction
# shape C1's tests use, optionally carrying a bookmark state id.
bm_ts <- function(days) {
  format(
    as.POSIXct("2024-01-01", tz = "UTC") + days * 86400,
    "%Y-%m-%dT%H:%M:%SZ",
    tz = "UTC"
  )
}

bm_other <- function(store, partition, id, days, state_id = NULL) {
  record <- list(
    id = id,
    schema_version = 2L,
    title = paste("title", id),
    created_at = bm_ts(days),
    updated_at = bm_ts(days),
    nodes = list(),
    active_leaf = NULL,
    bookmark_state_id = state_id
  )
  store$put(partition, record)
  record
}

for (restore_mode in c("bookmark", "none")) {
  test_that(
    paste("Eviction cleans up stored bookmarks in", restore_mode, "mode"),
    {
      skip_if_not_installed("ellmer")

      app_dir <- withr::local_tempdir()
      bm_state_dir(app_dir, "st_old_1")
      bm_state_dir(app_dir, "st_keep")
      store <- LoggingStore$new()
      partition <- conversation_partition("chat", "u1")
      bm_other(store, partition, "o_old_1", 0, state_id = "st_old_1")
      # Evicted too, but it names no state id: nothing to delete, and the
      # eviction itself still succeeds.
      bm_other(store, partition, "o_old_2", 1)
      bm_other(store, partition, "o_keep", 2, state_id = "st_keep")
      store$sizes <- list(
        o_old_1 = 3 * 1024^2,
        o_old_2 = 3 * 1024^2,
        o_keep = 64 * 1024
      )

      with_hist_v2_chat(
        deterministic_chat(),
        store,
        restore_mode = restore_mode,
        max_store_mb = 1,
        session = bm_session(app_dir = app_dir),
        {
          owner <- resolve_history_owner(session, "chat")
          bm_send(owner, session, "hello", 1L)
          wait_for(session, function() length(store$deletes) >= 2L)

          expect_identical(store$deletes, list("o_old_1", "o_old_2"))
          # The evicted conversation's state directory is gone; a surviving
          # record's is untouched.
          expect_false(bm_has_state_dir(app_dir, "st_old_1"))
          expect_true(bm_has_state_dir(app_dir, "st_keep"))
        }
      )
    }
  )
}

test_that("An unsuccessful eviction retains the stored record's bookmark", {
  app_dir <- withr::local_tempdir()
  bm_state_dir(app_dir, "st_keep")
  store <- LoggingStore$new()
  partition <- conversation_partition("chat", "u1")
  bm_other(store, partition, "o_keep", 0, state_id = "st_keep")
  store$sizes$o_keep <- 3 * 1024^2
  store$fail_delete <- "o_keep"

  with_hist_v2_chat(
    deterministic_chat(),
    store,
    restore_mode = "bookmark",
    max_store_mb = 1,
    session = bm_session(app_dir = app_dir),
    {
      owner <- resolve_history_owner(session, "chat")
      expect_warning(
        owner$on_user_input("hello"),
        "Could not evict conversation o_keep: injected delete failure"
      )
      expect_identical(
        store$get(partition, "o_keep")$bookmark_state_id,
        "st_keep"
      )
      expect_true(bm_has_state_dir(app_dir, "st_keep"))
    }
  )
})

test_that("Deleting a conversation deletes its bookmark state directory", {
  app_dir <- withr::local_tempdir()
  bm_state_dir(app_dir, "stA")
  bm_state_dir(app_dir, "st_orphan")
  fx_a <- bm_produce("branch", settle_id = "stA")
  fx_b <- bm_produce("branch", store = fx_a$store)
  with_hist_v2_chat(
    deterministic_chat(reply_for = bm_reply),
    fx_a$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx_b), app_dir = app_dir),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@id, fx_b$id)

      # A record without a state id deletes nothing: the delete succeeds
      # and every directory that exists is still there.
      owner$delete(fx_b$id)
      expect_null(owner$record)
      expect_true(bm_has_state_dir(app_dir, "stA"))
      expect_true(bm_has_state_dir(app_dir, "st_orphan"))

      # The record B was deleted; switching to A and deleting it removes
      # its state directory with it.
      owner$switch_to(fx_a$id)
      session$flushReact()
      owner$delete(fx_a$id)
      expect_false(bm_has_state_dir(app_dir, "stA"))
      expect_true(bm_has_state_dir(app_dir, "st_orphan"))
    }
  )
})

test_that("A viewer cannot delete an unresolved source's state directory", {
  app_dir <- withr::local_tempdir()
  bm_state_dir(app_dir, "stS")
  fx <- bm_produce("stopped", settle_id = "stS")
  bytes <- bm_bytes(fx, fx$id)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx), app_dir = app_dir),
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0002")

      # The delete gate refuses outright, so the source record and
      # its state directory both stay.
      expect_error(
        owner$delete(fx$id),
        class = "shinychat_history_rejected"
      )
      expect_identical(bm_bytes(fx, fx$id), bytes)
      expect_true(bm_has_state_dir(app_dir, "stS"))
    }
  )
})

# --- The mint trigger -----------------------------------------------------
#
# After a response settles as a successful valid checkpoint, the owner mints
# exactly one server bookmark and settles its state id for the still-active
# leaf. `bm_session(mint = TRUE)` stands in for Shiny's server bookmark.

# The navigations that carry a bookmark URL (a switch to a target without a
# state id or a New chat sends `url = NULL`).
bm_minted_urls <- function(spy) {
  urls <- lapply(bm_navigates(spy), function(action) action$url)
  Filter(Negate(is.null), urls)
}

test_that("A settled response mints exactly one bookmark and settles it", {
  # Both settlement shapes: with an on_save callback the checkpoint settles
  # on flush (`settle_response()`); without one it is valid on the terminal
  # publish (`conclude_exchange()`).
  for (with_on_save in c(FALSE, TRUE)) {
    app_dir <- withr::local_tempdir()
    fx <- new.env(parent = emptyenv())
    fx$dir <- withr::local_tempdir()
    store <- FileConversationStore$new(dir = fx$dir)
    session <- bm_session(app_dir = app_dir, mint = TRUE)
    with_hist_v2_chat(
      bm_client(fx),
      store,
      restore_mode = "bookmark",
      on_save = if (with_on_save) function(values) list(),
      session = session,
      {
        owner <- resolve_history_owner(session, "chat")

        bm_send(owner, session, "X", 1L)
        id <- owner$record@id
        expect_identical(session$bm$minted, "minted01")
        expect_identical(
          bm_minted_urls(spy),
          list("?_state_id_=minted01")
        )
        navigate <- bm_navigates(spy)[[1]]
        expect_identical(navigate$active_id, id)
        expect_false(isTRUE(navigate$reload))
        expect_identical(owner$record@bookmark_state_id, "minted01")
        expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted01")
        expect_true(bm_has_state_dir(app_dir, "minted01"))
        # The registration is cancelled once the bookmark is taken.
        expect_length(session$bm$registered, 0L)

        # The next response replaces it: one more mint, one more
        # navigation, the previous state directory deleted.
        bm_send(owner, session, "B", 2L)
        expect_identical(session$bm$minted, c("minted01", "minted02"))
        expect_identical(
          bm_minted_urls(spy),
          list("?_state_id_=minted01", "?_state_id_=minted02")
        )
        expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted02")
        expect_false(bm_has_state_dir(app_dir, "minted01"))
        expect_true(bm_has_state_dir(app_dir, "minted02"))

        # A rename (a title write) is not a settled response.
        owner$rename(id, "Renamed")
        session$flushReact()
        expect_identical(session$bm$n, 2L)
        expect_length(bm_minted_urls(spy), 2L)
        expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted02")
      }
    )
  }
})

test_that("A failed response and a non-bookmark mode mint nothing", {
  # A provider failure is an accepted exchange but not a successful one.
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = fx$dir)
  failing <- deterministic_chat(
    reply_for = function(prompt, seq) stop("provider down")
  )
  session <- bm_session(mint = TRUE)
  with_hist_v2_chat(
    failing,
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      owner$on_user_input("X")
      # The failure is reported as warnings by the stream machinery.
      suppressWarnings({
        session$setInputs(chat_user_input = "X")
        wait_for(session, function() {
          !is.null(owner$record) &&
            identical(owner$record@response_count, 1L)
        })
      })
      expect_identical(session$bm$n, 0L)
      expect_length(bm_minted_urls(spy), 0L)
      expect_null(owner$record@bookmark_state_id)
    }
  )

  # `restore_mode = "none"` never touches the bookmark machinery.
  session <- shiny::MockShinySession$new()
  session$bm <- bm_fake_bookmark(session, NULL, TRUE)
  fx$hold <- FALSE
  with_hist_v2_chat(
    bm_client(fx),
    InMemoryConversationStore$new(),
    restore_mode = "none",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
    }
  )
})

test_that("An interrupted viewer mints nothing", {
  fx <- bm_produce("stopped")
  before <- bm_bytes(fx, fx$id)
  session <- bm_session(values = bm_pointer_values(fx), mint = TRUE)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = session,
    {
      # The pointer restore lands its app-value dispatch on the flush
      # cycle; drive it once before the assertions.
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      # An isolated viewer has no bookmark pointer, so its mint
      # returns before registering anything or taking a bookmark.
      expect_null(owner$bookmark_pointer())
      bm_private(owner)$mint_bookmark()
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
      expect_length(bm_minted_urls(spy), 0L)
    }
  )
  expect_identical(bm_bytes(fx, fx$id), before)
})

test_that("A stale mint deletes the new state and changes nothing", {
  # The active leaf moves, or the record is replaced, between the pointer
  # snapshot and the callback.
  moves <- list(
    leaf = function(owner) owner$record@active_leaf <- "n_0001",
    record = function(owner) owner$record@id <- "c_replaced"
  )
  for (move in names(moves)) {
    app_dir <- withr::local_tempdir()
    fx <- new.env(parent = emptyenv())
    fx$dir <- withr::local_tempdir()
    store <- FileConversationStore$new(dir = fx$dir)
    session <- bm_session(app_dir = app_dir, mint = TRUE)
    with_hist_v2_chat(
      bm_client(fx),
      store,
      restore_mode = "bookmark",
      session = session,
      {
        owner <- resolve_history_owner(session, "chat")
        bm_send(owner, session, "X", 1L)
        id <- owner$record@id
        expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted01")
        urls <- length(bm_minted_urls(spy))

        session$bm$before <- function(state_id) moves[[move]](owner)
        bm_send(owner, session, "B", 2L)

        expect_identical(session$bm$minted, c("minted01", "minted02"))
        expect_false(bm_has_state_dir(app_dir, "minted02"))
        expect_true(bm_has_state_dir(app_dir, "minted01"))
        expect_length(bm_minted_urls(spy), urls)
        expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted01")
      }
    )
  }
})

test_that("A settle persist failure is contained", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  store <- LoggingStore$new()
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      id <- owner$record@id
      urls <- length(bm_minted_urls(spy))
      # The response's own publish succeeds; only the settle's fails.
      session$bm$before <- function(state_id) {
        store$fail_put <- id
      }
      expect_warning(
        bm_send(owner, session, "B", 2L),
        "Could not save the conversation bookmark"
      )
      store$fail_put <- character()

      # The stream is unaffected: the response is stored and displayed.
      expect_identical(owner$record@response_count, 2L)
      expect_false(bm_has_state_dir(app_dir, "minted02"))
      expect_true(bm_has_state_dir(app_dir, "minted01"))
      expect_length(bm_minted_urls(spy), urls)
      # The in-memory record rolled back with the store.
      expect_identical(owner$record@bookmark_state_id, "minted01")
      expect_identical(
        store$get(partition, id)$bookmark_state_id,
        "minted01"
      )
    }
  )
})

# --- Explicit save mints a bookmark --------------------------------------

test_that("An explicit save bookmarks the saved position and reload restores it", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = fx$dir)
  setting <- "one"
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      chat$history$on_save(function(values) list(setting = setting))
      bm_send(owner, session, "X", 1L)
      id <- owner$record@id
      expect_identical(session$bm$minted, "minted01")

      # The explicit save captures the new app value and mints the next
      # bookmark at the same position.
      setting <- "two"
      expect_true(owner$save())
      expect_identical(session$bm$minted, c("minted01", "minted02"))
      expect_identical(
        bm_minted_urls(spy),
        list("?_state_id_=minted01", "?_state_id_=minted02")
      )
      expect_identical(
        bm_navigates(spy)[[2]]$active_id,
        id
      )
      expect_false(isTRUE(bm_navigates(spy)[[2]]$reload))
      expect_identical(owner$record@bookmark_state_id, "minted02")
      saved <- bm_parsed(fx, id)
      expect_identical(saved@bookmark_state_id, "minted02")
      expect_false(bm_has_state_dir(app_dir, "minted01"))
      expect_true(bm_has_state_dir(app_dir, "minted02"))
      expect_length(session$bm$registered, 0L)
      fx$pointer <- owner$bookmark_pointer()
    }
  )

  # A fresh page opened from the new bookmark resolves the saved
  # conversation and node with the explicitly saved app values.
  restored <- NULL
  boot <- bm_session(
    values = list(chat_history_exchange_pointer = fx$pointer)
  )
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = boot,
    {
      owner <- resolve_history_owner(session, "chat")
      chat$history$on_restore(function(values) restored <<- values)
      session$flushReact()
      expect_identical(owner$record@id, fx$pointer$conversation_id)
      expect_identical(owner$record@active_leaf, fx$pointer$node_id)
      expect_identical(restored, list(setting = "two"))
    }
  )
})

test_that("An explicit save at a position with children bookmarks that position", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = fx$dir)
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      bm_send(owner, session, "B", 2L)
      id <- owner$record@id
      # Select the first exchange, which now has a child.
      owner$record@active_leaf <- "n_0001"
      expect_true(owner$save())
      expect_identical(session$bm$minted, c("minted01", "minted02", "minted03"))
      expect_identical(
        bm_minted_urls(spy)[[3]],
        "?_state_id_=minted03"
      )
      expect_identical(bm_parsed(fx, id)@bookmark_state_id, "minted03")
      expect_identical(bm_parsed(fx, id)@active_leaf, "n_0001")
    }
  )
})

test_that("A save that returns FALSE or fails mints nothing", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  store <- LoggingStore$new()
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      # No history yet: nothing to save, nothing to bookmark.
      expect_false(owner$save())
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
      expect_length(bm_navigates(spy), 0L)

      bm_send(owner, session, "X", 1L)
      id <- owner$record@id
      urls <- length(bm_minted_urls(spy))

      # A write failure propagates and mints nothing; the record keeps its
      # settled bookmark.
      store$fail_put <- id
      expect_error(owner$save())
      store$fail_put <- character()
      expect_identical(session$bm$n, 1L)
      expect_length(bm_minted_urls(spy), urls)
      expect_identical(owner$record@bookmark_state_id, "minted01")
      expect_true(bm_has_state_dir(app_dir, "minted01"))

      # A pending response is not a saveable position.
      fx$hold <- TRUE
      owner$on_user_input("B")
      session$setInputs(chat_user_input = "B")
      session$flushReact()
      expect_false(owner$save())
      expect_identical(session$bm$n, 1L)
      expect_length(bm_minted_urls(spy), urls)
      fx$release("")
    }
  )
})

test_that("An interrupted viewer's explicit save mints nothing", {
  fx <- bm_produce("stopped")
  session <- bm_session(values = bm_pointer_values(fx), mint = TRUE)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = session,
    {
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_false(owner$save())
      expect_identical(session$bm$n, 0L)
      expect_length(bm_minted_urls(spy), 0L)
    }
  )
})

test_that("An explicit save outside bookmark mode mints nothing", {
  session <- shiny::MockShinySession$new()
  session$bm <- bm_fake_bookmark(session, NULL, TRUE)
  fx <- new.env(parent = emptyenv())
  fx$hold <- FALSE
  with_hist_v2_chat(
    bm_client(fx),
    InMemoryConversationStore$new(),
    restore_mode = "none",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      expect_true(owner$save())
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
      expect_length(bm_minted_urls(spy), 0L)
    }
  )
})

test_that("An explicit save contains a bookmark settle failure", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  store <- LoggingStore$new()
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_send(owner, session, "X", 1L)
      id <- owner$record@id
      urls <- length(bm_minted_urls(spy))
      # The save's own write succeeds; only the settle's fails.
      session$bm$before <- function(state_id) store$fail_put <- id
      expect_warning(
        saved <- owner$save(),
        "Could not save the conversation bookmark"
      )
      store$fail_put <- character()

      expect_true(saved)
      expect_false(bm_has_state_dir(app_dir, "minted02"))
      expect_true(bm_has_state_dir(app_dir, "minted01"))
      expect_length(bm_minted_urls(spy), urls)
      expect_identical(owner$record@bookmark_state_id, "minted01")
      expect_identical(
        store$get(partition, id)$bookmark_state_id,
        "minted01"
      )
    }
  )
})

# --- Sibling navigation re-mints the bookmark ----------------------------

# X (n_0001), B (n_0002), then an edit of B producing C (n_0003, selected):
# three settled responses, so `minted01` .. `minted03` exist and the stored
# state id is `minted03` for n_0003. Returns the owner's session fixture.
bm_build_branches <- function(owner, session) {
  bm_send(owner, session, "X", 1L)
  bm_send(owner, session, "B", 2L)
  session$setInputs(
    chat_message_edit = list(
      index = 2L,
      content = "C",
      requestId = "edit-c",
      exchange_id = "n_0002"
    )
  )
  wait_for(session, function() identical(owner$record@response_count, 3L))
  expect_identical(owner$record@active_leaf, "n_0003")
}

test_that("Sibling navigation re-mints the bookmark for the new leaf", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir()
  fx$hold <- FALSE
  store <- FileConversationStore$new(dir = fx$dir)
  other <- bm_produce("branch", store = store)
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  pointers <- list()
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_build_branches(owner, session)
      id <- owner$record@id
      expect_identical(session$bm$n, 3L)
      expect_identical(owner$record@bookmark_state_id, "minted03")
      expect_identical(owner$record@bookmark_node_id, "n_0003")
      # What the real doBookmark's onBookmark hook stamps: the pointer
      # read at mint time.
      session$bm$before <- function(state_id) {
        pointers[[state_id]] <<- owner$bookmark_pointer()
      }

      spy$messages <- list()
      expect_true(owner$navigate(2L, "prev", "to-b"))
      expect_identical(owner$record@active_leaf, "n_0002")

      # One new mint, published once, for the same conversation.
      expect_identical(session$bm$n, 4L)
      expect_identical(bm_minted_urls(spy), list("?_state_id_=minted04"))
      expect_identical(bm_navigates(spy)[[1]]$active_id, id)
      expect_false(bm_navigates(spy)[[1]]$reload)
      expect_identical(owner$record@id, id)
      # The previous state directory is deleted, the new one kept.
      expect_false(bm_has_state_dir(app_dir, "minted03"))
      expect_true(bm_has_state_dir(app_dir, "minted04"))
      # Record and persisted record agree on state id and node id.
      for (record in list(owner$record, bm_parsed(fx, id))) {
        expect_identical(record@bookmark_state_id, "minted04")
        expect_identical(record@bookmark_node_id, "n_0002")
        expect_identical(record@active_leaf, "n_0002")
      }
      expect_identical(
        pointers$minted04,
        list(conversation_id = id, node_id = "n_0002")
      )

      # Navigating back re-mints again, for the other leaf.
      spy$messages <- list()
      expect_true(owner$navigate(2L, "next", "to-c"))
      expect_identical(bm_minted_urls(spy), list("?_state_id_=minted05"))
      expect_identical(bm_parsed(fx, id)@bookmark_node_id, "n_0003")
      expect_false(bm_has_state_dir(app_dir, "minted04"))

      # A switch back to this navigated record publishes the stored state.
      owner$navigate(2L, "prev", "to-b-again")
      owner$switch_to(other$id)
      session$flushReact()
      spy$messages <- list()
      owner$switch_to(id)
      session$flushReact()
      expect_identical(bm_minted_urls(spy), list("?_state_id_=minted06"))
    }
  )

  # A fresh session with the navigated stamp restores the navigated leaf.
  fresh <- bm_session(
    values = list(
      chat_history_exchange_pointer = pointers$minted04
    )
  )
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = fresh,
    {
      fresh$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_identical(owner$record@active_leaf, "n_0002")
    }
  )
})

test_that("Navigation outside bookmark mode and in an isolated view mints nothing", {
  # `restore_mode = "none"` never touches the bookmark machinery.
  fx <- new.env(parent = emptyenv())
  fx$hold <- FALSE
  session <- shiny::MockShinySession$new()
  session$bm <- bm_fake_bookmark(session, NULL, TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    InMemoryConversationStore$new(),
    restore_mode = "none",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_build_branches(owner, session)
      expect_true(owner$navigate(2L, "prev", "to-b"))
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
      expect_length(bm_navigates(spy), 0L)
    }
  )

  # An interrupted viewer is isolated: no pointer, so no mint and the
  # address bar is left exactly as it is.
  stopped <- bm_produce("stopped")
  before <- bm_bytes(stopped, stopped$id)
  session <- bm_session(values = bm_pointer_values(stopped), mint = TRUE)
  with_hist_v2_chat(
    stopped$client,
    stopped$store,
    restore_mode = "bookmark",
    session = session,
    {
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      expect_null(owner$bookmark_pointer())
      bm_private(owner)$sync_bookmark_after_navigation()
      expect_identical(session$bm$n, 0L)
      expect_identical(session$bm$registrations, 0L)
      expect_length(bm_navigates(spy), 0L)
    }
  )
  expect_identical(bm_bytes(stopped, stopped$id), before)
})

test_that("A failing settle during navigation clears the query and navigation succeeds", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  fx$hold <- FALSE
  store <- LoggingStore$new()
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    store,
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_build_branches(owner, session)
      id <- owner$record@id
      # The navigation's own publish succeeds; only the settle's fails.
      session$bm$before <- function(state_id) store$fail_put <- id
      spy$messages <- list()
      expect_warning(
        expect_true(owner$navigate(2L, "prev", "to-b")),
        "Could not save the conversation bookmark"
      )
      store$fail_put <- character()

      expect_identical(owner$record@active_leaf, "n_0002")
      nav <- bm_navigates(spy)
      expect_length(nav, 1L)
      expect_null(nav[[1]]$url)
      expect_identical(nav[[1]]$active_id, id)
      expect_false(nav[[1]]$reload)
      # The rolled-back state belongs to the old leaf: nothing publishes it.
      expect_identical(owner$record@bookmark_state_id, "minted03")
      expect_identical(owner$record@bookmark_node_id, "n_0003")
      expect_false(bm_has_state_dir(app_dir, "minted04"))
      expect_null(bm_private(owner)$bookmark_url_for_selection())
    }
  )
})

test_that("A navigation whose on_restore callback fails still re-mints", {
  app_dir <- withr::local_tempdir()
  fx <- new.env(parent = emptyenv())
  fx$hold <- FALSE
  session <- bm_session(app_dir = app_dir, mint = TRUE)
  with_hist_v2_chat(
    bm_client(fx),
    InMemoryConversationStore$new(),
    restore_mode = "bookmark",
    session = session,
    {
      owner <- resolve_history_owner(session, "chat")
      bm_build_branches(owner, session)
      owner$add_restore_callback(function(values) stop("callback broken"))
      spy$messages <- list()
      expect_error(owner$navigate(2L, "prev", "to-b"), "callback broken")
      # The destination was selected and saved behind its restriction, so
      # its bookmark is minted like any other navigation's.
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_identical(bm_minted_urls(spy), list("?_state_id_=minted04"))
      expect_identical(owner$record@bookmark_node_id, "n_0002")
    }
  )
})

test_that("bookmark_url_for_selection needs a node id matching the active leaf", {
  fx <- bm_produce("branch", settle_leaf_id = "stA")
  with_hist_v2_chat(
    fx$client,
    fx$store,
    restore_mode = "bookmark",
    session = bm_session(values = bm_pointer_values(fx)),
    {
      session$flushReact()
      owner <- resolve_history_owner(session, "chat")
      private <- bm_private(owner)
      expect_identical(private$bookmark_url_for_selection(), "?_state_id_=stA")

      owner$record@bookmark_node_id <- "n_0002"
      expect_null(private$bookmark_url_for_selection())
      owner$record@bookmark_node_id <- NULL
      expect_null(private$bookmark_url_for_selection())
      owner$record@bookmark_node_id <- "n_0003"
      owner$record@bookmark_state_id <- NULL
      expect_null(private$bookmark_url_for_selection())
    }
  )
})
