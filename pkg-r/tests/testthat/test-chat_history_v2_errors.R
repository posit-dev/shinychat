# Provider and handler failures are accepted exchanges: the error node keeps
# the user's input and any partial reply the stream emitted as display (never
# one derived from turns), takes the same terminal model-only capture
# as a success, settles to a valid checkpoint and carries one projected error
# string (never the raw message). A valid error leaf reloads, offers Retry and
# can be continued; an invalid one reloads selectable but cannot be continued.

PeStore <- R6::R6Class(
  "PeStore",
  inherit = FileConversationStore,
  public = list(
    puts = 0L,
    log = NULL,
    initialize = function(...) {
      super$initialize(...)
      self$log <- list()
    },
    put = function(partition, record) {
      self$puts <- self$puts + 1L
      self$log[[length(self$log) + 1L]] <- record
      super$put(partition, record)
    }
  )
)

# The fixture owns the fault toggles. `fault` is "none", "start" (the
# provider rejects before yielding anything) or "mid" (it fails after the
# first chunk); `shrink` makes a "mid" failure also drop the client's turns,
# which the terminal capture records as a complete snapshot; `hold` parks
# the stream. The raw exception always carries `marker`.
pe_client <- function(fx, terminal_turns = FALSE) {
  deterministic_chat(
    "old",
    reply_for = function(prompt, seq) {
      fx$provider <- fx$provider + 1L
      fx$inputs[[length(fx$inputs) + 1L]] <- prompt
      fx$contexts[[length(fx$contexts) + 1L]] <- lapply(
        get_turns_recorded(fx$client),
        hist_v2_canonical_turn_json
      )
      if (identical(fx$fault, "start")) {
        stop("provider rejected ", fx$marker)
      }
      paste0("echo: ", prompt[[1]])
    },
    tail_for = function(seq) {
      if (isTRUE(fx$hold)) {
        return(promises::promise(function(resolve, reject) {
          fx$release <- resolve
        }))
      }
      if (identical(fx$fault, "mid")) {
        if (isTRUE(fx$shrink)) {
          fx$client$set_turns(list())
        }
        stop("stream broke ", fx$marker)
      }
      ""
    },
    terminal_turns = terminal_turns
  )
}

pe_fixture <- function(terminal_turns = FALSE) {
  fx <- new.env(parent = emptyenv())
  fx$dir <- withr::local_tempdir(.local_envir = parent.frame())
  fx$store <- PeStore$new(dir = fx$dir)
  fx$provider <- 0L
  fx$inputs <- list()
  fx$contexts <- list()
  fx$fault <- "none"
  fx$shrink <- FALSE
  fx$hold <- FALSE
  fx$release <- NULL
  fx$fail_save <- FALSE
  fx$label <- "x"
  fx$marker <- "RAW-MARKER-7f3a9"
  fx$client <- pe_client(fx, terminal_turns)
  fx
}

# A fresh client over the same store, as a new session gets.
pe_reset_client <- function(fx, terminal_turns = FALSE) {
  fx$provider <- 0L
  fx$inputs <- list()
  fx$contexts <- list()
  fx$fault <- "none"
  fx$shrink <- FALSE
  fx$hold <- FALSE
  fx$fail_save <- FALSE
  fx$client <- pe_client(fx, terminal_turns)
}

pe_save_callback <- function(fx) {
  function(values) {
    if (isTRUE(fx$fail_save)) {
      stop("save boom")
    }
    list(label = fx$label)
  }
}

pe_quiet <- function(code) {
  withCallingHandlers(
    code,
    warning = function(w) invokeRestart("muffleWarning")
  )
}

pe_private <- function(owner) owner$.__enclos_env__$private

# One exchange under `fault`, waiting for the owner to count it.
pe_send <- function(
  fx,
  owner,
  session,
  text,
  count,
  fault = "none",
  attachments = NULL
) {
  fx$fault <- fault
  pe_quiet({
    owner$on_user_input(text, attachments = attachments)
    session$setInputs(chat_user_input = text)
    wait_for(session, function() identical(owner$record@response_count, count))
  })
  fx$fault <- "none"
}

# A fresh session over the same store with `owner` bound; the conversation is
# restored by `id` when given.
pe_session <- function(
  fx,
  code,
  id = NULL,
  on_save = NULL,
  restore = c("boot", "switch"),
  on_restore = NULL
) {
  code <- rlang::enquo(code)
  restore <- rlang::arg_match(restore)
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = on_save,
    restore_id = if (restore == "boot") id,
    {
      owner <- resolve_history_owner(session, "chat")
      if (!is.null(on_restore)) {
        owner$add_restore_callback(on_restore)
      }
      if (!is.null(id) && restore == "switch") {
        # The chat is already running: this is a switch from the history list.
        session$flushReact()
        pe_quiet({
          owner$restore(id)
          session$flushReact()
        })
      }
      rlang::eval_tidy(
        code,
        data = list(
          session = session,
          spy = spy,
          chat = chat,
          owner = owner,
          partition = partition
        )
      )
    }
  )
}

pe_files <- function(fx) {
  list.files(fx$dir, "^record\\.json$", recursive = TRUE, full.names = TRUE)
}

pe_bytes <- function(fx) {
  files <- pe_files(fx)
  expect_length(files, 1L)
  readBin(files, "raw", n = file.info(files)$size)
}

pe_raw <- function(fx) {
  jsonlite::fromJSON(rawToChar(pe_bytes(fx)), simplifyVector = FALSE)
}

pe_resolved <- function(fx, id) {
  lapply(
    hist_v2_resolve_turns(hist_v2_record_from_list(pe_raw(fx)), id),
    hist_v2_canonical_turn_json
  )
}

pe_live <- function(client) {
  lapply(get_turns_recorded(client), hist_v2_canonical_turn_json)
}

pe_actions <- function(spy, type) {
  Filter(function(x) identical(x$type, type), wire_actions(spy))
}

pe_last <- function(spy, type) tail(pe_actions(spy, type), 1L)[[1]]

pe_meta <- function(spy, index) {
  pe_last(spy, "update_exchange_metadata")$data[[as.character(index)]]
}

# The node whose exchange starts at `index` on the record path: metadata
# entries are keyed by that cumulative message index (the wire shape carries
# no exchange_id).
pe_meta_node <- function(record, index) {
  at <- 0L
  for (node_id in hist_v2_path_node_ids(record)) {
    node <- record@nodes[[node_id]]
    if (!is.null(node@input) && identical(at, index)) {
      return(node_id)
    }
    at <- at + as.integer(!is.null(node@input)) + length(node@messages)
  }
  NULL
}

pe_displayed <- function(spy) {
  vapply(
    pe_actions(spy, "message"),
    function(x) x$message$segments[[1]]$content,
    ""
  )
}

# The action types that carry the marker. A failure is reported by
# notification only, so no wire action -- chat message traffic included --
# may carry the raw exception.
pe_wire_leak <- function(spy, marker) {
  leaks <- Filter(
    function(action) any(grepl(marker, unlist(action), fixed = TRUE)),
    wire_actions(spy)
  )
  unique(vapply(leaks, function(action) action$type %||% "", ""))
}

pe_resubmit <- function(session, id, kind = "retry", index = 2L) {
  session$setInputs(
    chat_message_resubmit = list(index = index, kind = kind, requestId = id)
  )
}

pe_navigate <- function(session, direction, id, index = 2L) {
  session$setInputs(
    chat_message_navigate = list(
      index = index,
      direction = direction,
      requestId = id
    )
  )
}

pe_notifications <- function(env = parent.frame()) {
  seen <- new.env(parent = emptyenv())
  seen$text <- character()
  testthat::local_mocked_bindings(
    showNotification = function(ui, ...) {
      seen$text[[length(seen$text) + 1L]] <- ui
    },
    .package = "shiny",
    .env = env
  )
  seen
}

# Everything a refused request must leave alone.
pe_snapshot <- function(fx, owner) {
  list(
    file = pe_bytes(fx),
    puts = fx$store$puts,
    record = owner$record,
    turns = pe_live(fx$client),
    prompt = fx$client$get_system_prompt(),
    isolated = pe_private(owner)$isolated,
    restriction = pe_private(owner)$restriction,
    provider = fx$provider
  )
}

# Session one leaves X (n_0001) and a failed B (n_0002, "start" or "mid")
# behind. Returns the conversation ID and leaves a fresh client in place.
pe_write_failed <- function(fx, fault = "mid", callback = FALSE, ...) {
  id <- NULL
  pe_session(
    fx,
    {
      pe_send(fx, owner, session, "X", 1L)
      pe_send(fx, owner, session, "B", 2L, fault = fault, ...)
      id <<- owner$record@id
    },
    on_save = if (callback) pe_save_callback(fx)
  )
  id
}

pe_reject_text <- list(
  target = "This message can no longer be resubmitted.",
  unavailable = "This message cannot be resubmitted right now. Please try again.",
  parent = paste(
    "This message cannot be resubmitted because its previous",
    "state checkpoint is unavailable."
  ),
  read_only = paste(
    "This conversation is read-only, so this message cannot be resubmitted."
  )
)

test_that("the projection admits only the fixed strings", {
  expect_identical(
    hist_v2_project_error_message(HIST_V2_ERROR_STREAM_START),
    HIST_V2_ERROR_STREAM_START
  )
  expect_identical(
    hist_v2_project_error_message(HIST_V2_ERROR_STREAM_TERMINAL),
    HIST_V2_ERROR_STREAM_TERMINAL
  )
  expect_identical(
    hist_v2_project_error_message("  The response   could not be completed.\n"),
    HIST_V2_ERROR_GENERIC
  )
  for (raw in list(
    "Request to https://api.invalid?key=sk-123 failed",
    "",
    NA_character_,
    NULL,
    42L,
    c("a", "b"),
    "bad \xff bytes",
    strrep("long ", 200L)
  )) {
    expect_identical(hist_v2_project_error_message(raw), HIST_V2_ERROR_GENERIC)
  }

  record <- new_hist_v2_record("t")
  record <- hist_v2_open_exchange(
    record,
    new_hist_v2_stored_message(
      "user",
      list(list(content = "q", content_type = "markdown"))
    ),
    hist_v2_root_id(record)
  )
  finished <- hist_v2_finish_exchange(record, "n_0001", "error", "raw sk-123")
  expect_identical(finished@nodes$n_0001@error@message, HIST_V2_ERROR_GENERIC)
  finished <- hist_v2_finish_exchange(
    record,
    "n_0001",
    "error",
    HIST_V2_ERROR_STREAM_START
  )
  expect_identical(
    finished@nodes$n_0001@error@message,
    HIST_V2_ERROR_STREAM_START
  )
})

test_that("A pre-stream rejection is a valid error checkpoint with the user input only", {
  fx <- pe_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    parent <- pe_raw(fx)$nodes$n_0001
    puts <- fx$store$puts
    provider <- fx$provider
    spy$messages <- list()

    pe_send(fx, owner, session, "hello", 2L, fault = "start")

    # Admission and the terminal write; no save callbacks, so no settlement.
    expect_identical(fx$store$puts, puts + 2L)
    expect_identical(fx$provider, provider + 1L)
    raw <- pe_raw(fx)
    node <- raw$nodes$n_0002
    expect_identical(node$status, "error")
    expect_identical(node$checkpoint, "valid")
    expect_identical(node$error$message, HIST_V2_ERROR_STREAM_START)
    expect_identical(raw$active_leaf, "n_0002")
    expect_identical(raw$response_count, 2L)
    # The display is the user's input and nothing else: `input` alone owns
    # the row, and no assistant row is fabricated.
    expect_length(node$messages, 0L)
    expect_identical(node_display(node), "user: hello")
    # No new turns: the node resolves to its parent's context, which the
    # live client still holds.
    expect_length(node$state[["shinychat:turns"]]$data, 0L)
    expect_identical(pe_resolved(fx, "n_0002"), pe_resolved(fx, "n_0001"))
    expect_identical(pe_live(fx$client), pe_resolved(fx, "n_0002"))
    keep <- setdiff(names(parent), c("children", "selected_child"))
    expect_identical(raw$nodes$n_0001[keep], parent[keep])

    meta <- pe_meta(spy, 2)
    expect_identical(meta$status, "error")
    expect_true(meta$retryable)
    expect_true(meta$parent_editable)
    expect_identical(meta$error_message, HIST_V2_ERROR_STREAM_START)
    expect_identical(pe_meta_node(owner$record, 2L), "n_0002")

    # The raw exception reaches neither the file nor any wire action: the
    # failure is a notification, not an inline message.
    expect_false(grepl(fx$marker, rawToChar(pe_bytes(fx)), fixed = TRUE))
    expect_identical(pe_wire_leak(spy, fx$marker), character())
    expect_false(grepl("An error occurred", rawToChar(pe_bytes(fx))))
    expect_true(owner$save())
  })
})

for (fault in c("start", "mid")) {
  for (sanitize in c(TRUE, FALSE)) {
    test_that(
      paste0(
        "A ",
        fault,
        "-phase provider failure is a notification only (sanitize = ",
        sanitize,
        ")"
      ),
      {
        withr::local_options(shiny.sanitize.errors = sanitize)
        fx <- pe_fixture()
        notices <- pe_notifications()
        with_hist_v2_chat(fx$client, fx$store, {
          owner <- resolve_history_owner(session, "chat")
          pe_send(fx, owner, session, "X", 1L)
          spy$messages <- list()
          notices$text <- character()
          pe_send(fx, owner, session, "B", 2L, fault = fault)

          # No wire action carries error text of any kind: the stream's end
          # adds no content, so the failure is not an inline message.
          expect_identical(pe_wire_leak(spy, fx$marker), character())
          wire_text <- unlist(wire_actions(spy))
          expect_false(any(grepl("An error occurred", wire_text)))
          types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
          expect_identical(sum(types == "chunk_start"), 1L)
          expect_identical(sum(types == "chunk_end"), 1L)
          streamed <- types[types %in% c("chunk_start", "chunk", "chunk_end")]
          expect_identical(streamed[[length(streamed)]], "chunk_end")
          expect_identical(streamed[[1]], "chunk_start")
          expect_true("remove_loading" %in% types)
          expect_identical(
            if (fault == "mid") {
              unlist(lapply(pe_actions(spy, "chunk"), `[[`, "content"))
            } else {
              NULL
            },
            if (fault == "mid") "echo: B"
          )

          # The user is told once: sanitized text under
          # `shiny.sanitize.errors`, the actual message for developers
          # otherwise. The file and the footer never hold the raw message.
          expect_length(notices$text, 1L)
          if (sanitize) {
            expect_identical(
              notices$text,
              "An error occurred. Please try again or contact the app author."
            )
            expect_false(grepl(fx$marker, notices$text, fixed = TRUE))
          } else {
            expect_match(notices$text, fx$marker, fixed = TRUE)
          }
          expect_false(grepl(fx$marker, rawToChar(pe_bytes(fx)), fixed = TRUE))
          node <- pe_raw(fx)$nodes$n_0002
          expect_identical(node$status, "error")
          expect_identical(node$checkpoint, "valid")
          expect_identical(
            node$error$message,
            if (fault == "mid") {
              HIST_V2_ERROR_STREAM_TERMINAL
            } else {
              HIST_V2_ERROR_STREAM_START
            }
          )
          expect_identical(
            pe_meta(spy, 2)$error_message,
            node$error$message
          )
          expect_true(pe_meta(spy, 2)$retryable)

          # The composer is usable again and the next exchange is recorded.
          pe_send(fx, owner, session, "C", 3L)
          expect_identical(pe_raw(fx)$nodes$n_0003$status, "ok")
        })
      }
    )
  }
}

# Characterization of a known gap (shinychat#w0b2, shinychat#s8n1). A failure
# before the first chunk still opened a live assistant message, and the record
# has no reply to keep for it. Moving the failure out of the message
# therefore does not realign the live list: it holds one more assistant
# message than the record, and the settled metadata (keyed by record offsets)
# lands one position early for later exchanges. A failure after content is
# aligned, because the record keeps the partial reply the stream displayed
# (shinychat#43r1). Flip this when the empty message is dropped from, or kept
# in, both.
test_that("Characterization: a failed exchange's started assistant message stays live", {
  fx <- pe_fixture()
  notices <- pe_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "start")
    pe_send(fx, owner, session, "C", 3L)

    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    live_assistants <- sum(types == "chunk_start")
    record <- owner$record
    stored_assistants <- sum(vapply(
      hist_v2_path_node_ids(record),
      function(id) {
        sum(vapply(
          record@nodes[[id]]@messages,
          function(m) identical(m@role, "assistant"),
          NA
        ))
      },
      0L
    ))
    expect_identical(live_assistants, 3L)
    expect_identical(stored_assistants, 2L)
  })
})

for (terminal_turns in c(FALSE, TRUE)) {
  test_that(
    paste(
      "A mid-stream failure stores exactly the live turns",
      if (terminal_turns) "(turns not yet recorded)" else "(turns recorded)"
    ),
    {
      fx <- pe_fixture(terminal_turns)
      with_hist_v2_chat(fx$client, fx$store, {
        owner <- resolve_history_owner(session, "chat")
        pe_send(fx, owner, session, "X", 1L)
        spy$messages <- list()
        pe_send(fx, owner, session, "B", 2L, fault = "mid")

        node <- pe_raw(fx)$nodes$n_0002
        expect_identical(node$status, "error")
        expect_identical(node$checkpoint, "valid")
        expect_identical(node$error$message, HIST_V2_ERROR_STREAM_TERMINAL)
        # The input plus the partial reply the stream emitted; neither comes
        # from the client's turns.
        expect_length(node$messages, 1L)
        expect_identical(node$messages[[1]]$role, "assistant")
        expect_identical(node_display(node), c("user: B", "assistant: echo: B"))

        live <- pe_live(fx$client)
        stored <- pe_resolved(fx, "n_0002")
        expect_identical(stored, live)
        # Recorded: X's pair plus the pair the client added before the
        # failure. Unrecorded: nothing was added, so nothing is invented.
        expect_length(stored, if (terminal_turns) 2L else 4L)
        if (terminal_turns) {
          expect_identical(stored, pe_resolved(fx, "n_0001"))
          # The reply the stream emitted is displayed but is not model
          # context: nothing is invented from it.
          expect_false(grepl("echo: B", jsonlite::toJSON(node$state)))
        }
        expect_identical(
          pe_meta(spy, 2)$error_message,
          HIST_V2_ERROR_STREAM_TERMINAL
        )
        expect_false(grepl(fx$marker, rawToChar(pe_bytes(fx)), fixed = TRUE))
        expect_identical(pe_wire_leak(spy, fx$marker), character())
      })
    }
  )
}

# Characterization pin: it asserts the order the wire delivers today
# (`chunk_end`, then the settled metadata, then the navigation update), not a
# decision that the composer unlocks only after settling. The unlock-ordering
# guarantee lives in the failed-edit tests (`fail_staged()`).
test_that("Characterization: a mid-stream failure sends chunk_end, metadata, then history_update", {
  fx <- pe_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    spy$messages <- list()
    fx$fault <- "mid"
    pe_quiet({
      submit_chat_input(session, "B")
      wait_for(session, function() identical(owner$record@response_count, 2L))
    })
    fx$fault <- "none"

    # The wire order a failed ordinary exchange owes the client:
    # `input_received` acknowledges admission; the stream's `chunk_end`
    # (which carries no error text; the failure is a notification) ends the
    # client's loading state, and `remove_loading` clears any pending state
    # as Python does; then the terminal metadata and navigation update. Retry
    # is offered without an idle refresh.
    ordered <- c(
      "input_received",
      "chunk_end",
      "update_exchange_metadata",
      "history_update"
    )
    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    filtered <- types[types %in% ordered]
    expect_identical(filtered, ordered)
    settled <- pe_actions(spy, "update_exchange_metadata")[[1]]
    expect_identical(settled$data[["2"]]$status, "error")
    expect_true(settled$data[["2"]]$retryable)
    expect_identical(
      settled$data[["2"]]$error_message,
      HIST_V2_ERROR_STREAM_TERMINAL
    )
  })
})

test_that("A failed terminal write still settles the row and never announces it", {
  fail_store <- R6::R6Class(
    "TerminalFailStore",
    inherit = FileConversationStore,
    public = list(
      fail = FALSE,
      put = function(partition, record) {
        if (isTRUE(self$fail)) {
          rlang::abort("injected terminal put failure")
        }
        super$put(partition, record)
      }
    )
  )
  store <- fail_store$new(dir = withr::local_tempdir())
  seen <- pe_notifications()
  client <- deterministic_chat(reply_for = function(prompt, seq) {
    # Fail only the terminal write of the second exchange: the admission
    # put (which also failed when `fail` was set outright) must succeed,
    # so the stream runs and the terminal capture is what fails.
    if (identical(prompt[[1]], "B")) {
      store$fail <- TRUE
    }
    paste0("echo: ", prompt[[1]])
  })
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "X")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    spy$messages <- list()
    pe_quiet({
      submit_chat_input(session, "B")
      wait_for(session, function() identical(owner$record@response_count, 2L))
    })

    types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
    # The settled metadata for the exchange still reaches the client (the
    # send precedes the terminal persist)...
    settled <- pe_actions(spy, "update_exchange_metadata")[[1]]
    expect_identical(settled$data[["2"]]$status, "ok")
    # ...but a failed terminal save never announces the conversation: no
    # navigation update (and no retitle or bookmark mint) follows the
    # failed write.
    expect_false("history_update" %in% types)
    # The save failure is reported to the user exactly once.
    expect_length(seen$text, 1L)
    expect_identical(seen$text, "Could not save conversation")
    expect_false("history_navigate" %in% types)

    # The exchange is concluded in memory, but the failed write left the
    # stored record at its admission state.
    expect_identical(owner$record@nodes$n_0002@status, "ok")
    on_disk <- only_record(store, partition)
    expect_identical(on_disk$nodes$n_0002$status, "pending")

    # The failure does not wedge the owner: once writes succeed again, the
    # next input is admitted and completes.
    store$fail <- FALSE
    pe_quiet({
      submit_chat_input(session, "C")
      wait_for(session, function() identical(owner$record@response_count, 3L))
    })
    expect_identical(owner$record@nodes$n_0003@status, "ok")
    expect_identical(only_record(store, partition)$nodes$n_0003$status, "ok")
  })
})


test_that("An error node is a candidate until settlement and then valid with values", {
  fx <- pe_fixture()
  with_hist_v2_chat(
    fx$client,
    fx$store,
    on_save = pe_save_callback(fx),
    {
      owner <- resolve_history_owner(session, "chat")
      pe_send(fx, owner, session, "X", 1L)
      first <- length(fx$store$log) + 1L
      fx$label <- "b"
      pe_send(fx, owner, session, "B", 2L, fault = "mid")

      b_states <- vapply(
        fx$store$log[first:length(fx$store$log)],
        function(record) {
          node <- record$nodes$n_0002
          paste(node$status, node$checkpoint)
        },
        ""
      )
      # admission, the terminal write, then the settlement.
      expect_identical(
        b_states,
        c(
          "pending candidate",
          "error candidate",
          "error valid"
        )
      )
      node <- pe_raw(fx)$nodes$n_0002
      expect_identical(node$state[["shinychat:values"]]$data, list(label = "b"))
      expect_identical(node$error$message, HIST_V2_ERROR_STREAM_TERMINAL)
      expect_identical(owner$record@response_count, 2L)
      expect_identical(pe_resolved(fx, "n_0002"), pe_live(fx$client))
    }
  )
})

# A stored `error` + `invalid` leaf with accepted input reloads as a selectable
# position (shinychat#wsxa), like an `ok` + `invalid` one (shinychat#5c5j):
# selected and visible without isolation or `on_restore`, typed follow-up
# refused, Retry offered and creating a sibling from the valid parent.
pe_assert_selectable_reload <- function(fx, id, parent = "n_0001") {
  stored <- hist_v2_record_from_list(pe_raw(fx))
  expect_identical(stored@nodes$n_0002@status, "error")
  expect_identical(stored@nodes$n_0002@checkpoint, "invalid")
  expect_false(hist_v2_record_requires_isolation(stored))
  denied <- stored@nodes$n_0002
  pe_reset_client(fx)
  restores <- 0L
  pe_session(
    fx,
    {
      expect_identical(owner$record@active_leaf, "n_0002")
      expect_false(pe_private(owner)$isolated)
      expect_null(pe_private(owner)$restriction)
      expect_identical(pe_displayed(spy), c("X", "echo: X", "B", "echo: B"))
      session$flushReact()
      expect_identical(restores, 0L)
      update <- pe_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_null(update$active_read_only_reason)
      expect_true(update$active_can_resubmit)
      row <- pe_meta(spy, 2)
      expect_true(row$follow_up_denied)
      expect_true(row$retryable)
      expect_true(row$parent_editable)
      expect_error(owner$on_user_input("more"), "Cannot continue")
      expect_identical(fx$provider, 0L)

      session$setInputs(
        chat_message_resubmit = list(
          index = 2L,
          kind = "retry",
          requestId = "r"
        )
      )
      wait_for(session, function() {
        !identical(owner$record@active_leaf, "n_0002") &&
          identical(owner$record@nodes[[owner$record@active_leaf]]@status, "ok")
      })
      expect_identical(fx$provider, 1L)
      attempt <- owner$record@nodes[[owner$record@active_leaf]]
      expect_identical(attempt@parent_id, parent)
      expect_identical(attempt@checkpoint, "valid")
      expect_identical(owner$record@nodes$n_0002, denied)
    },
    id = id,
    restore = "switch",
    on_restore = function(values) restores <<- restores + 1L
  )
  # The source holds both siblings; the denied branch is kept.
  after <- hist_v2_record_from_list(pe_raw(fx))
  expect_identical(after@nodes$n_0002, denied)
  expect_false(identical(after@active_leaf, "n_0002"))
}

test_that("An on_save raise on the error node leaves it invalid and reloads selectable", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  id <- NULL
  pe_session(
    fx,
    {
      pe_send(fx, owner, session, "X", 1L)
      fx$fail_save <- TRUE
      pe_quiet({
        fx$fault <- "mid"
        owner$on_user_input("B")
        session$setInputs(chat_user_input = "B")
        wait_for(session, function() {
          identical(owner$record@nodes$n_0002@checkpoint, "invalid")
        })
      })
      expect_identical(owner$record@nodes$n_0002@status, "error")
      id <<- owner$record@id
      expect_identical(pe_raw(fx)$nodes$n_0002$checkpoint, "invalid")
    },
    on_save = pe_save_callback(fx)
  )
  pe_assert_selectable_reload(fx, id)
})

test_that("A capture failure leaves the error node invalid and reloads selectable", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  id <- NULL
  # A shrunk context is not itself a capture failure; one the model capture
  # cannot read still invalidates the node.
  read_turns <- get_turns_recorded
  local_mocked_bindings(
    get_turns_recorded = function(client) {
      if (isTRUE(fx$shrink) && length(client$get_turns()) == 0L) {
        stop("turns unreadable ", fx$marker)
      }
      read_turns(client)
    }
  )
  pe_session(
    fx,
    {
      pe_send(fx, owner, session, "X", 1L)
      fx$shrink <- TRUE
      pe_send(fx, owner, session, "B", 2L, fault = "mid")
      expect_identical(owner$record@nodes$n_0002@status, "error")
      expect_identical(owner$record@nodes$n_0002@checkpoint, "invalid")
      expect_false(pe_private(owner)$model_attached)
      expect_true(pe_meta(spy, 2)$retryable)
      id <<- owner$record@id
    }
  )
  raw <- pe_raw(fx)
  expect_identical(raw$nodes$n_0002$checkpoint, "invalid")
  expect_identical(
    raw$nodes$n_0002$error$message,
    HIST_V2_ERROR_STREAM_TERMINAL
  )
  expect_false(grepl(fx$marker, rawToChar(pe_bytes(fx)), fixed = TRUE))
  pe_assert_selectable_reload(fx, id)
})

test_that("An error exchange whose client dropped its turns records the live context as a snapshot", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    fx$shrink <- TRUE
    pe_send(fx, owner, session, "B", 2L, fault = "mid")
    expect_identical(owner$record@nodes$n_0002@status, "error")
    expect_identical(owner$record@nodes$n_0002@checkpoint, "valid")
    raw <- pe_raw(fx)
    entry <- raw$nodes$n_0002$state[["shinychat:turns"]]
    expect_identical(entry$mode, "snapshot")
    expect_length(entry$data, 0L)
    expect_identical(pe_resolved(fx, "n_0002"), pe_live(fx$client))
    expect_length(pe_live(fx$client), 0L)
    expect_identical(
      raw$nodes$n_0002$error$message,
      HIST_V2_ERROR_STREAM_TERMINAL
    )
  })
})

for (fault in c("start", "mid")) {
  test_that(paste("The chat continues after a", fault, "error"), {
    fx <- pe_fixture()
    with_hist_v2_chat(fx$client, fx$store, {
      owner <- resolve_history_owner(session, "chat")
      pe_send(fx, owner, session, "X", 1L)
      pe_send(fx, owner, session, "B", 2L, fault = fault)
      error_turns <- pe_resolved(fx, "n_0002")
      expect_identical(error_turns, pe_live(fx$client))
      provider <- fx$provider

      pe_send(fx, owner, session, "C", 3L)

      expect_identical(fx$provider, provider + 1L)
      expect_identical(fx$inputs[[length(fx$inputs)]], list("C"))
      # The provider saw exactly the error node's captured context.
      expect_identical(fx$contexts[[length(fx$contexts)]], error_turns)
      raw <- pe_raw(fx)
      expect_identical(raw$nodes$n_0003$parent_id, "n_0002")
      expect_identical(raw$nodes$n_0003$status, "ok")
      expect_identical(raw$nodes$n_0003$checkpoint, "valid")
      entry <- raw$nodes$n_0003$state[["shinychat:turns"]]
      expect_identical(entry$mode, "delta")
      expect_length(entry$data, 2L)
      resolved <- pe_resolved(fx, "n_0003")
      expect_identical(resolved[seq_along(error_turns)], error_turns)
      expect_identical(resolved, pe_live(fx$client))
      expect_identical(
        raw$nodes$n_0002$error$message,
        if (fault == "start") {
          HIST_V2_ERROR_STREAM_START
        } else {
          HIST_V2_ERROR_STREAM_TERMINAL
        }
      )
    })
  })
}

test_that("A mid-stream failure's partial reply reloads with its footer and Retry unchanged", {
  fx <- pe_fixture()
  id <- NULL
  live <- NULL
  pe_session(fx, {
    pe_send(fx, owner, session, "X", 1L)
    spy$messages <- list()
    pe_send(fx, owner, session, "B", 2L, fault = "mid")
    live <<- paste(
      vapply(pe_actions(spy, "chunk"), function(a) a$content, ""),
      collapse = ""
    )
    id <<- owner$record@id
  })
  # What the file keeps is what the live stream displayed.
  expect_identical(live, "echo: B")
  stored <- pe_raw(fx)$nodes$n_0002
  expect_identical(stored$messages[[1]]$segments[[1]]$content, live)
  pe_reset_client(fx)
  seen <- pe_notifications()
  before <- pe_bytes(fx)

  pe_session(fx, id = id, {
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_identical(pe_displayed(spy), c("X", "echo: X", "B", "echo: B"))
    meta <- pe_meta(spy, 2)
    expect_identical(meta$status, "error")
    expect_true(meta$retryable)
    expect_identical(meta$error_message, HIST_V2_ERROR_STREAM_TERMINAL)
    expect_identical(fx$provider, 0L)
  })
  expect_identical(pe_bytes(fx), before)
})

test_that("Reload shows the error footer and Retry makes a sibling, repeatedly", {
  fx <- pe_fixture()
  id <- NULL
  pe_session(fx, {
    pe_send(fx, owner, session, "X", 1L)
    pe_send(
      fx,
      owner,
      session,
      "B",
      2L,
      fault = "start",
      attachments = list(list(
        mime = "text/plain",
        data_url = "data:text/plain;base64,YQ==",
        name = "a.txt",
        size = 1L
      ))
    )
    id <<- owner$record@id
  })
  pe_reset_client(fx)
  error_node <- pe_raw(fx)$nodes$n_0002
  expect_length(error_node$input$attachments, 1L)
  seen <- pe_notifications()

  pe_session(fx, id = id, {
    expect_identical(owner$record@active_leaf, "n_0002")
    # The user bubble and the error affordance, not ordinary content.
    expect_identical(pe_displayed(spy), c("X", "echo: X", "B"))
    meta <- pe_meta(spy, 2)
    expect_identical(meta$status, "error")
    expect_true(meta$retryable)
    expect_identical(meta$error_message, HIST_V2_ERROR_STREAM_START)
    expect_identical(fx$provider, 0L)

    # Retry 1 succeeds.
    spy$messages <- list()
    pe_resubmit(session, "r1")
    wait_for(session, function() identical(owner$record@response_count, 3L))
    expect_identical(fx$provider, 1L)
    sent <- fx$inputs[[1]]
    expect_identical(sent[[1]], "B")
    expect_true(inherits(sent[[2]], "ellmer::Content"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_identical(
      owner$record@nodes$n_0001@children,
      c("n_0002", "n_0003")
    )
    projection <- pe_last(spy, "history_edit_projection")
    expect_identical(projection$requestId, "r1")
    expect_identical(projection$content, "B")
    expect_length(projection$attachments, 1L)
    raw <- pe_raw(fx)
    expect_identical(raw$nodes$n_0002, error_node)
    expect_identical(raw$nodes$n_0003$status, "ok")
    expect_identical(
      raw$nodes$n_0003$input$attachments,
      error_node$input$attachments
    )
    expect_identical(raw$nodes$n_0003$checkpoint, "valid")

    # Keyboard Prev returns to the error node; the sibling total is 2.
    expect_true(owner$navigate(2L, "prev", "p1"))
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_equal(
      pe_last(spy, "update_siblings")$data[["2"]],
      list(index = 0L, total = 2L)
    )
    expect_identical(pe_meta(spy, 2)$status, "error")
    expect_true(pe_meta(spy, 2)$retryable)
    expect_identical(pe_raw(fx)$nodes$n_0002, error_node)

    # A request ID is spent once; a stale row (now healthy) is refused.
    provider <- fx$provider
    pe_resubmit(session, "r1")
    expect_identical(fx$provider, provider)
    expect_identical(pe_raw(fx)$nodes$n_0002, error_node)
    expect_true(owner$navigate(2L, "next", "p2"))
    expect_identical(owner$record@active_leaf, "n_0003")
    expect_warning(pe_resubmit(session, "r-stale"), "Could not retry")
    expect_identical(fx$provider, provider)

    # Retry 2 fails again: a third sibling, and Retry still works from it.
    fx$fault <- "start"
    owner$navigate(2L, "prev", "p3")
    pe_quiet({
      pe_resubmit(session, "r2")
      wait_for(session, function() {
        identical(owner$record@active_leaf, "n_0004") &&
          is.null(pe_private(owner)$phases$responding)
      })
    })
    expect_identical(owner$record@nodes$n_0004@status, "error")
    expect_identical(fx$provider, provider + 1L)
    expect_identical(
      owner$record@nodes$n_0001@children,
      c("n_0002", "n_0003", "n_0004")
    )
    expect_identical(pe_raw(fx)$nodes$n_0004$checkpoint, "valid")
    expect_identical(pe_raw(fx)$nodes$n_0002, error_node)
    expect_true(pe_meta(spy, 2)$retryable)
    expect_equal(
      pe_last(spy, "update_siblings")$data[["2"]],
      list(index = 2L, total = 3L)
    )
    fx$fault <- "none"
    pe_resubmit(session, "r3")
    wait_for(session, function() identical(owner$record@active_leaf, "n_0005"))
    expect_identical(owner$record@nodes$n_0005@status, "ok")
    expect_identical(
      owner$record@nodes$n_0001@children,
      c("n_0002", "n_0003", "n_0004", "n_0005")
    )
    expect_identical(pe_raw(fx)$nodes$n_0002, error_node)
    expect_identical(
      pe_raw(fx)$nodes$n_0004$error$message,
      HIST_V2_ERROR_STREAM_START
    )
  })
})

test_that("Retry of an error row with a later successful follow-up keeps the descendants", {
  fx <- pe_fixture()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "mid")
    pe_send(fx, owner, session, "C", 3L)
    expect_identical(owner$record@active_leaf, "n_0003")
    before <- pe_raw(fx)
    spy$messages <- list()
    owner$.__enclos_env__$private$send_metadata()
    # B is an error row mid-path and is retryable; C is not. B keeps its
    # input and the partial reply it streamed, so C starts two messages later.
    expect_true(pe_meta(spy, 2)$retryable)
    expect_false(pe_meta(spy, 4)$retryable)
    provider <- fx$provider

    pe_resubmit(session, "rw")
    wait_for(session, function() identical(owner$record@response_count, 4L))

    expect_identical(fx$provider, provider + 1L)
    expect_identical(fx$inputs[[length(fx$inputs)]][[1]], "B")
    # The retry restored B's parent: its context is X's, plus the new pair.
    expect_identical(
      fx$contexts[[length(fx$contexts)]],
      pe_resolved(fx, "n_0001")
    )
    expect_identical(owner$record@active_leaf, "n_0004")
    after <- pe_raw(fx)
    expect_identical(after$nodes$n_0004$parent_id, "n_0001")
    expect_identical(after$nodes$n_0001$children, list("n_0002", "n_0004"))
    expect_identical(after$nodes$n_0002$children, list("n_0003"))
    expect_identical(after$nodes$n_0002, before$nodes$n_0002)
    expect_identical(after$nodes$n_0003, before$nodes$n_0003)
    expect_identical(after$nodes$n_0004$status, "ok")
    expect_identical(pe_resolved(fx, "n_0004"), pe_live(fx$client))
  })
})

# A failed B (n_0002) is the active leaf; each refusal is pre-staging with one
# notification and no change to the file, the record, the model or the
# provider count.
pe_refused <- function(fx, owner, session, spy, seen, request, text) {
  before <- pe_snapshot(fx, owner)
  seen$text <- character()
  spy$messages <- list()
  suppressWarnings(request())
  types <- vapply(wire_actions(spy), function(x) x$type %||% "", "")
  expect_length(seen$text, 1L)
  expect_identical(sum(types == "history_transition_rejected"), 1L)
  expect_identical(sum(types == "history_transition_complete"), 1L)
  expect_false("history_edit_projection" %in% types)
  expect_identical(pe_last(spy, "history_transition_rejected")$reason, text)
  expect_identical(pe_snapshot(fx, owner), before)
}

pe_not_retryable <- function(owner, spy, index = 2L) {
  private <- pe_private(owner)
  spy$messages <- list()
  private$send_metadata()
  private$send_navigation_update()
  expect_false(pe_meta(spy, index)$retryable)
  expect_false(pe_last(spy, "history_update")$active_can_resubmit)
}

test_that("Retry of an error row is refused under restriction or isolation", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "mid")
    private <- pe_private(owner)
    expect_true(pe_meta(spy, 2)$retryable)
    for (reason in c(
      "model_unavailable",
      "app_restore_failed",
      "interrupted"
    )) {
      private$isolated <- identical(reason, "interrupted")
      private$restriction <- NULL
      if (!private$isolated) {
        private$mark_restriction(reason)
      }
      pe_not_retryable(owner, spy)
      pe_refused(
        fx,
        owner,
        session,
        spy,
        seen,
        function() pe_resubmit(session, paste0("retry-", reason)),
        pe_reject_text$read_only
      )
      # The owner's wire reason class.
      expect_identical(
        tryCatch(
          owner$resubmit(2L, "retry", "direct"),
          shinychat_history_rejected = function(e) e$message
        ),
        "read_only"
      )
    }
    private$isolated <- FALSE
    private$restriction <- NULL
    private$send_metadata()
    expect_true(pe_meta(spy, 2)$retryable)
  })
})

test_that("Regenerate, request ids, a busy producer and an invalid parent are refused", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "start")
    private <- pe_private(owner)
    refused <- function(request, text) {
      pe_refused(fx, owner, session, spy, seen, request, text)
    }

    refused(
      function() pe_resubmit(session, "regen", "regenerate"),
      pe_reject_text$target
    )
    refused(
      function() pe_resubmit(session, "edit-kind", "edit"),
      pe_reject_text$target
    )
    refused(
      function() pe_resubmit(session, "row0", index = 0L),
      pe_reject_text$target
    )
    refused(
      function() pe_resubmit(session, "row9", index = 9L),
      pe_reject_text$target
    )

    # A repeated ID is remembered, whether it was refused or not, so its
    # replay changes nothing and notifies nobody.
    before <- pe_snapshot(fx, owner)
    seen$text <- character()
    session$setInputs(
      chat_message_resubmit = list(
        index = 2L,
        kind = "retry",
        requestId = "regen",
        nonce = 2L
      )
    )
    session$flushReact()
    session$setInputs(chat_message_resubmit = list(index = 2L, kind = "retry"))
    session$flushReact()
    expect_length(seen$text, 0L)
    expect_identical(pe_snapshot(fx, owner), before)

    # Producer state does not change the offer, but blocks the click.
    private$response_busy <- function() TRUE
    spy$messages <- list()
    private$send_metadata()
    expect_true(pe_meta(spy, 2)$retryable)
    refused(function() pe_resubmit(session, "busy"), pe_reject_text$unavailable)
    expect_identical(
      tryCatch(
        owner$resubmit(2L, "retry", "direct-busy"),
        shinychat_history_rejected = function(e) e$message
      ),
      "unavailable"
    )
    private$response_busy <- function() FALSE

    # An invalid parent checkpoint.
    record <- owner$record
    record@nodes$n_0001@checkpoint <- "invalid"
    owner$record <- record
    pe_not_retryable(owner, spy)
    refused(
      function() pe_resubmit(session, "bad-parent"),
      pe_reject_text$parent
    )
    expect_identical(
      tryCatch(
        owner$resubmit(2L, "retry", "direct-parent"),
        shinychat_history_rejected = function(e) e$message
      ),
      "parent"
    )
    record@nodes$n_0001@checkpoint <- "valid"
    owner$record <- record
    expect_identical(
      tryCatch(
        owner$resubmit(2L, "regenerate", "direct-regen"),
        shinychat_history_rejected = function(e) e$message
      ),
      "target"
    )
  })
})

test_that("An unreplayable parent leaves Retry offered but refuses the click", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  with_hist_v2_chat(fx$client, fx$store, {
    owner <- resolve_history_owner(session, "chat")
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "start")

    # The checkpoint is still marked valid, but its recorded turn cannot
    # be replayed by this client. Only a Retry request should check that.
    record <- owner$record
    entry <- record@nodes$n_0001@state[["shinychat:turns"]]
    entry@data[[1L]]$class <- "ellmer::NoSuchTurn"
    record@nodes$n_0001@state[["shinychat:turns"]] <- entry
    owner$record <- record

    spy$messages <- list()
    pe_private(owner)$send_metadata()
    expect_true(pe_meta(spy, 2)$retryable)
    pe_refused(
      fx,
      owner,
      session,
      spy,
      seen,
      function() pe_resubmit(session, "unreplayable-parent"),
      pe_reject_text$unavailable
    )
  })
})

test_that("An error row in an interrupted viewer is not retryable and nothing writes", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  id <- NULL
  # X, a failed B, then a D whose stream never finishes.
  pe_session(fx, {
    pe_send(fx, owner, session, "X", 1L)
    pe_send(fx, owner, session, "B", 2L, fault = "mid")
    fx$hold <- TRUE
    pe_quiet({
      owner$on_user_input("D")
      session$setInputs(chat_user_input = "D")
      session$flushReact()
    })
    fx$hold <- FALSE
    id <<- owner$record@id
  })
  expect_identical(pe_raw(fx)$nodes$n_0003$status, "pending")
  before <- pe_bytes(fx)
  pe_reset_client(fx)
  pe_session(fx, id = id, restore = "switch", {
    # The coherent ancestor is the error row itself.
    expect_identical(owner$record@active_leaf, "n_0002")
    expect_true(pe_private(owner)$isolated)
    expect_identical(pe_meta(spy, 2)$status, "error")
    pe_not_retryable(owner, spy)
    pe_refused(
      fx,
      owner,
      session,
      spy,
      seen,
      function() pe_resubmit(session, "viewer"),
      pe_reject_text$read_only
    )
    expect_identical(fx$provider, 0L)
  })
  expect_identical(pe_bytes(fx), before)
})

test_that("A failed app restore of an error leaf withdraws Retry", {
  fx <- pe_fixture()
  seen <- pe_notifications()
  id <- pe_write_failed(fx, "start", callback = TRUE)
  before <- pe_bytes(fx)
  pe_reset_client(fx)
  pe_session(
    fx,
    id = id,
    restore = "switch",
    on_restore = function(values) stop("callback broken"),
    {
      expect_identical(pe_private(owner)$restriction, "app_restore_failed")
      expect_identical(owner$record@active_leaf, "n_0002")
      # The row was described before the restore failed; it is described
      # again once the restore has settled.
      expect_false(pe_meta(spy, 2)$retryable)
      pe_not_retryable(owner, spy)
      pe_refused(
        fx,
        owner,
        session,
        spy,
        seen,
        function() pe_resubmit(session, "failed-restore"),
        pe_reject_text$read_only
      )
      expect_identical(fx$provider, 0L)
    }
  )
  expect_identical(pe_bytes(fx), before)
})

test_that("A stored raw error message is projected on the wire and never rewritten", {
  fx <- pe_fixture()
  id <- pe_write_failed(fx, "start")
  file <- pe_files(fx)
  raw <- pe_raw(fx)
  secret <- "Request to https://api.invalid/v1?key=sk-SECRET-123 failed"
  raw$nodes$n_0002$error$message <- secret
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null"),
    file,
    useBytes = TRUE
  )
  before <- pe_bytes(fx)
  expect_true(grepl("sk-SECRET-123", rawToChar(before), fixed = TRUE))
  puts <- fx$store$puts
  pe_reset_client(fx)

  pe_session(fx, id = id, {
    meta <- pe_meta(spy, 2)
    expect_identical(meta$status, "error")
    expect_true(meta$retryable)
    expect_identical(meta$error_message, HIST_V2_ERROR_GENERIC)
    expect_identical(pe_wire_leak(spy, "sk-SECRET-123"), character())
    # The record in memory still holds what was stored: reads never rewrite.
    expect_identical(owner$record@nodes$n_0002@error@message, secret)
    expect_identical(pe_bytes(fx), before)
    expect_identical(fx$store$puts, puts)
    # A second send of the metadata stays generic too.
    spy$messages <- list()
    pe_private(owner)$send_metadata()
    expect_identical(pe_meta(spy, 2)$error_message, HIST_V2_ERROR_GENERIC)
  })
})

pe_slash <- function(session, text, id) {
  session$setInputs(
    chat_slash_command = list(
      command = "broken",
      userText = text,
      echo = TRUE,
      client_message_id = id
    )
  )
}

for (callback in c(FALSE, TRUE)) {
  test_that(
    paste(
      "A failing slash handler keeps its display and records a projected error",
      if (callback) "(with on_save)" else "(no callbacks)"
    ),
    {
      withr::local_options(shiny.sanitize.errors = TRUE)
      notices <- pe_notifications()
      fx <- pe_fixture()
      with_hist_v2_chat(
        fx$client,
        fx$store,
        on_save = if (callback) pe_save_callback(fx),
        {
          owner <- resolve_history_owner(session, "chat")
          chat$slash_command("broken", "Broken", function(content) {
            chat_append("chat", "handler note", session = session)
            stop("handler raw ", fx$marker)
          })
          session$flushReact()
          pe_send(fx, owner, session, "X", 1L)
          first <- length(fx$store$log) + 1L
          fx$label <- "b"
          spy$messages <- list()
          pe_quiet(pe_slash(session, "now", "s1"))
          wait_for(session, function() {
            identical(owner$record@response_count, 2L)
          })

          states <- vapply(
            fx$store$log[first:length(fx$store$log)],
            function(record) {
              node <- record$nodes$n_0002
              paste(node$status, node$checkpoint)
            },
            ""
          )
          expect_identical(
            states,
            if (callback) {
              c("pending candidate", "error candidate", "error valid")
            } else {
              c("pending candidate", "error valid")
            }
          )
          node <- pe_raw(fx)$nodes$n_0002
          expect_identical(node$status, "error")
          expect_identical(node$checkpoint, "valid")
          expect_identical(node$error$message, HIST_V2_ERROR_GENERIC)
          # The slash display is retained: the command and what the handler
          # showed before it failed.
          expect_identical(
            node_display(node),
            c("user: /broken now", "assistant: handler note")
          )
          expect_identical(pe_resolved(fx, "n_0002"), pe_live(fx$client))
          expect_identical(pe_meta(spy, 2)$error_message, HIST_V2_ERROR_GENERIC)
          expect_false(grepl(fx$marker, rawToChar(pe_bytes(fx)), fixed = TRUE))
          expect_identical(pe_wire_leak(spy, fx$marker), character())
          # The handler failure is a sanitized notification, not inline text
          # appended to the retained display.
          expect_false(any(grepl(
            "An error occurred",
            unlist(wire_actions(spy))
          )))
          expect_identical(
            notices$text,
            "An error occurred. Please try again or contact the app author."
          )
          if (callback) {
            expect_identical(
              node$state[["shinychat:values"]]$data,
              list(label = "b")
            )
          }
        }
      )
    }
  )
}

test_that("a failed metadata send does not skip the terminal write", {
  store <- FileConversationStore$new(dir = withr::local_tempdir())
  client <- deterministic_chat("old")
  with_hist_v2_chat(client, store, {
    owner <- resolve_history_owner(session, "chat")
    send <- session$sendCustomMessage
    session$sendCustomMessage <- function(type, message) {
      if (identical(message$action$type, "update_exchange_metadata")) {
        stop("metadata send failed")
      }
      send(type, message)
    }
    expect_warning(
      {
        owner$on_user_input("X")
        session$setInputs(chat_user_input = "X")
        wait_for(session, function() identical(owner$record@response_count, 1L))
      },
      "Could not describe the concluded exchange"
    )
    stored <- only_record(store, partition)
    expect_identical(stored$nodes$n_0001$status, "ok")
    expect_identical(stored$nodes$n_0001$checkpoint, "valid")
  })
})
