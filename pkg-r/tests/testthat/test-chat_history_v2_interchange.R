# Display-only interchange of schema-2 records between R and Python.
#
# Schema 2 promises that either language can open the other's record and
# display every exchange; model continuation stays native to the producing
# language. Foreign model state loads read-only (`model_unavailable`), is
# never handed to the local client, and survives browsing untouched.
#
# Fixtures are defined in tests/shared/ and vendored here by
# `make r-sync-fixtures`:
#
# - history-interchange-python-origin.json: written by
#   pkg-py/tests/test_history_interchange.py (real Chat + chatlas client).
# - history-interchange-r-origin.json: written by the generator below (real
#   chat_server() + ellmer client). Python opens it.
#
# Regenerate the R-origin fixture with
# `SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1 make r-check-tests FILTER=interchange`,
# then `make r-sync-fixtures`.

interchange_display <- function(record, leaf) {
  record <- hist_v2_set_active_leaf(record, leaf)
  rows <- list()
  for (id in hist_v2_path_node_ids(record, leaf)) {
    node <- record@nodes[[id]]
    for (message in c(list(node@input), node@messages)) {
      if (!is.null(message)) {
        rows[[length(rows) + 1L]] <- list(
          message@role,
          message@segments[[1]]$content
        )
      }
    }
  }
  rows
}

test_that("the R-origin interchange fixture can be regenerated", {
  skip_if_not(
    identical(Sys.getenv("SHINYCHAT_WRITE_INTERCHANGE_FIXTURE"), "1"),
    "Set SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1 to regenerate."
  )
  dir <- withr::local_tempdir()
  store <- FileConversationStore$new(dir = dir)
  client <- deterministic_chat(
    "Answer briefly.",
    reply_for = function(prompt, seq) paste0("reply: ", prompt[[1]])
  )
  tab <- shiny::reactiveVal("first")
  with_hist_v2_chat(
    client,
    store,
    on_save = function(values) list(tab = tab()),
    {
      owner <- resolve_history_owner(session, "chat")
      submit_chat_input(session, "first question")
      wait_for(session, function() identical(owner$record@response_count, 1L))
      tab("second")
      submit_chat_input(session, "second question")
      wait_for(session, function() identical(owner$record@response_count, 2L))
      tab("edited")
      session$setInputs(
        chat_message_edit = list(
          index = 2L,
          content = "edited question",
          requestId = "edit-1"
        )
      )
      wait_for(session, function() identical(owner$record@response_count, 3L))
      record <- owner$record
      edited <- record@active_leaf
      parent <- record@nodes[[edited]]@parent_id
      original <- setdiff(record@nodes[[parent]]@children, edited)
      files <- list.files(
        dir,
        "record.json",
        recursive = TRUE,
        full.names = TRUE
      )
      expect_length(files, 1L)
      raw <- jsonlite::fromJSON(files, simplifyVector = FALSE)
      # A record written before inputs became unversioned carries the legacy
      # message marker; R preserves it as written.
      first <- hist_v2_path_node_ids(record, edited)[[2]]
      raw$nodes[[first]]$input <- c(
        list(version = 1L),
        raw$nodes[[first]]$input
      )
      # Fields a newer writer might add; every reader must carry them through.
      raw$x_future_record_field <- "kept"
      raw$nodes[[edited]]$x_future_node_field <- list(kept = TRUE)
      raw$nodes[[edited]]$state[["shinychat:turns"]]$x_future_entry_field <-
        list(1L, "two")
      display <- stats::setNames(
        list(
          interchange_display(record, edited),
          interchange_display(record, original)
        ),
        c(edited, original)
      )
      fixture <- list(
        description = paste(
          "A schema-2 record written by R's FileConversationStore from a",
          "real chat_server() + ellmer client. The first input carries the",
          "legacy message version marker. Opened by Python as display-only",
          "interchange. Regenerate with SHINYCHAT_WRITE_INTERCHANGE_FIXTURE=1",
          "make r-check-tests FILTER=interchange, then make r-sync-fixtures.",
          "The x_future_* fields stand in for fields a newer writer adds."
        ),
        origin = "r",
        record = raw,
        expect = list(
          active_leaf = edited,
          sibling_leaf = original,
          display = display
        )
      )
      out <- test_path(
        "../../../tests/shared/history-interchange-r-origin.json"
      )
      writeLines(
        jsonlite::toJSON(
          fixture,
          auto_unbox = TRUE,
          pretty = 2,
          null = "null",
          digits = NA
        ),
        out,
        useBytes = TRUE
      )
    }
  )
})

# --- Readers ------------------------------------------------------------------

interchange_fixture <- function(origin) {
  jsonlite::fromJSON(
    test_path(
      "fixtures",
      paste0("history-interchange-", origin, "-origin.json")
    ),
    simplifyVector = FALSE
  )
}

# Write `raw` where R's FileConversationStore reads partition ("chat", "u1").
interchange_write <- function(dir, raw) {
  cdir <- file.path(dir, sanitize_scope("chat"), sanitize_scope("u1"), raw$id)
  dir.create(cdir, recursive = TRUE)
  file <- file.path(cdir, "record.json")
  writeLines(
    jsonlite::toJSON(raw, auto_unbox = TRUE, null = "null", digits = NA),
    file
  )
  file
}

# Everything browsing must leave untouched: the record without its selection
# pointers and write timestamp, with object keys sorted so field order (which
# JSON does not define) does not matter.
interchange_opaque <- function(raw) {
  raw$active_leaf <- NULL
  raw$updated_at <- NULL
  for (id in names(raw$nodes)) {
    raw$nodes[[id]]$selected_child <- NULL
  }
  sort_keys <- function(x) {
    if (!is.list(x)) {
      return(x)
    }
    if (!is.null(names(x))) {
      x <- x[order(names(x))]
    }
    lapply(x, sort_keys)
  }
  jsonlite::toJSON(
    sort_keys(raw),
    auto_unbox = TRUE,
    null = "null",
    digits = NA
  )
}

interchange_displayed <- function(spy) {
  rows <- Filter(
    function(x) identical(x$type, "message"),
    wire_actions(spy)
  )
  lapply(rows, function(x) {
    list(x$message$role, x$message$segments[[1]]$content)
  })
}

interchange_last <- function(spy, type) {
  actions <- Filter(function(x) identical(x$type, type), wire_actions(spy))
  actions[[length(actions)]]
}

test_that("R opens a Python-origin record for display only", {
  fixture <- interchange_fixture("python")
  raw <- fixture$record
  expect <- fixture$expect
  active <- expect$active_leaf
  sibling <- expect$sibling_leaf
  # Real Python output: chatlas turn dictionaries, no input version.
  turns <- raw$nodes[[active]]$state[["shinychat:turns"]]
  expect_identical(turns$kind, "chatlas")
  expect_true(all(vapply(turns$data, is.list, logical(1))))
  expect_null(raw$nodes[[active]]$input$version)
  expect_identical(raw$x_future_record_field, "kept")
  expect_false(is.null(turns$x_future_entry_field))

  dir <- withr::local_tempdir()
  file <- interchange_write(dir, raw)
  store <- FileConversationStore$new(dir = dir)
  provider_calls <- 0L
  client <- deterministic_chat(
    "Answer briefly.",
    reply_for = function(prompt, seq) {
      provider_calls <<- provider_calls + 1L
      "never"
    }
  )
  set_turns_calls <- list()
  set_turns <- client$set_turns
  unlockBinding("set_turns", client)
  client$set_turns <- function(value, ...) {
    set_turns_calls[[length(set_turns_calls) + 1L]] <<- value
    set_turns(value, ...)
  }
  lockBinding("set_turns", client)
  restored <- list()

  with_hist_v2_chat(
    client,
    store,
    restore_mode = "browser",
    {
      chat$history$on_restore(function(values) {
        restored[[length(restored) + 1L]] <<- values
      })
      owner <- resolve_history_owner(session, "chat")
      spy$messages <- list()
      expect_warning(
        expect_warning(
          session$setInputs(chat_history_current_id = raw$id),
          "model context is unavailable"
        ),
        "values were written by another shinychat language"
      )

      expect_identical(owner$record@active_leaf, active)
      expect_identical(interchange_displayed(spy), expect$display[[active]])
      update <- interchange_last(spy, "history_update")
      expect_true(update$active_read_only)
      expect_identical(update$active_read_only_reason, "model_unavailable")
      expect_false(update$active_can_resubmit)
      # The local client never receives Python's turns or prompt, and the
      # app never receives Python's values.
      expect_true(all(vapply(set_turns_calls, length, 1L) == 0L))
      expect_length(client$get_turns(), 0L)
      expect_identical(client$get_system_prompt(), "Answer briefly.")
      expect_length(restored, 0L)

      # Typed follow-up is refused coherently with no provider call.
      spy$messages <- list()
      # Through the browser's input handler, which sends the receipt.
      expect_warning(
        submit_chat_input(session, "follow up", client_message_id = "m1"),
        "Could not send message"
      )
      session$flushReact()
      expect_identical(interchange_last(spy, "input_rejected")$id, "m1")
      expect_identical(provider_calls, 0L)
      expect_setequal(names(owner$record@nodes), names(raw$nodes))

      # Branch navigation replays the sibling without touching the client.
      spy$messages <- list()
      expect_warning(
        expect_true(owner$navigate(2L, "prev", "nav-1")),
        "another shinychat language"
      )
      expect_identical(owner$record@active_leaf, sibling)
      expect_identical(interchange_displayed(spy), expect$display[[sibling]])
      expect_identical(
        interchange_last(spy, "history_update")$active_read_only_reason,
        "model_unavailable"
      )
      spy$messages <- list()
      expect_warning(
        expect_true(owner$navigate(2L, "next", "nav-2")),
        "another shinychat language"
      )
      expect_identical(owner$record@active_leaf, active)
      expect_identical(interchange_displayed(spy), expect$display[[active]])
      expect_true(all(vapply(set_turns_calls, length, 1L) == 0L))
      expect_length(client$get_turns(), 0L)
      expect_length(restored, 0L)
      expect_identical(provider_calls, 0L)
    }
  )

  # Browsing wrote the selection back without certifying or rewriting
  # Python's native state or any other field.
  stored <- jsonlite::fromJSON(file, simplifyVector = FALSE)
  expect_identical(stored$active_leaf, active)
  expect_identical(interchange_opaque(stored), interchange_opaque(raw))
})

test_that("R reopens its own interchange fixture writable", {
  # Control: the classification above is about origin, not the fixture.
  fixture <- interchange_fixture("r")
  dir <- withr::local_tempdir()
  interchange_write(dir, fixture$record)
  client <- deterministic_chat("Answer briefly.")
  restored <- list()
  with_hist_v2_chat(
    client,
    FileConversationStore$new(dir = dir),
    restore_mode = "browser",
    {
      chat$history$on_restore(function(values) {
        restored[[length(restored) + 1L]] <<- values
      })
      owner <- resolve_history_owner(session, "chat")
      spy$messages <- list()
      session$setInputs(chat_history_current_id = fixture$record$id)
      session$flushReact()
      active <- fixture$expect$active_leaf
      expect_identical(
        interchange_displayed(spy),
        fixture$expect$display[[active]]
      )
      expect_null(owner$.__enclos_env__$private$restriction)
      expect_length(client$get_turns(), 4L)
      expect_identical(restored, list(list(tab = "edited")))
    }
  )
})

test_that("an unsupported outer schema_version stays fatal", {
  for (origin in c("python", "r")) {
    raw <- interchange_fixture(origin)$record
    raw$schema_version <- 3L
    expect_error(
      hist_v2_record_from_list(raw),
      class = "shinychat_error_unsupported_schema_version"
    )
  }
})

test_that("Python's builtin entries are foreign: validated, never applied", {
  record <- hist_v2_record_from_list(interchange_fixture("python")$record)
  expect_error(
    hist_v2_resolve_turns(record),
    class = "shinychat_error_model_context_unsupported"
  )
  expect_error(
    hist_v2_resolve_system_prompt(record),
    class = "shinychat_error_model_context_unsupported"
  )
  expect_error(
    hist_v2_resolve_values(record),
    class = "shinychat_error_foreign_values"
  )
  expect_null(hist_v2_restorable_values(record))

  # Only Python's exact kinds are foreign; any other unexpected kind of a
  # builtin entry stays malformed.
  root <- hist_v2_root_id(record)
  for (name in c(
    "shinychat:turns",
    "shinychat:system_prompt",
    "shinychat:values"
  )) {
    bad <- record
    bad@nodes[[root]]@state[[name]]@kind <- "nonsense"
    resolve <- switch(
      name,
      "shinychat:turns" = hist_v2_resolve_turns,
      "shinychat:system_prompt" = hist_v2_resolve_system_prompt,
      "shinychat:values" = hist_v2_resolve_values
    )
    err <- expect_error(resolve(bad, root), "Invalid")
    expect_false(inherits(err, "shinychat_error_model_context_unsupported"))
  }
})

test_that("foreign values alone skip on_restore but keep display and model", {
  fixture <- interchange_fixture("r")
  raw <- fixture$record
  active <- fixture$expect$active_leaf
  raw$nodes[[active]]$state[["shinychat:values"]]$kind <- "values"
  dir <- withr::local_tempdir()
  interchange_write(dir, raw)
  client <- deterministic_chat("Answer briefly.")
  restored <- list()
  with_hist_v2_chat(
    client,
    FileConversationStore$new(dir = dir),
    restore_mode = "browser",
    {
      chat$history$on_restore(function(values) {
        restored[[length(restored) + 1L]] <<- values
      })
      owner <- resolve_history_owner(session, "chat")
      spy$messages <- list()
      expect_warning(
        session$setInputs(chat_history_current_id = raw$id),
        "another shinychat language"
      )
      session$flushReact()
      expect_identical(
        interchange_displayed(spy),
        fixture$expect$display[[active]]
      )
      expect_identical(
        owner$.__enclos_env__$private$restriction,
        "app_restore_failed"
      )
      expect_length(client$get_turns(), 4L)
      expect_length(restored, 0L)
      # Retry/Edit cannot rewind to a parent whose values are foreign.
      record <- owner$record
      record@nodes[[record@nodes[[active]]@parent_id]]@state[[
        "shinychat:values"
      ]] <- record@nodes[[active]]@state[["shinychat:values"]]
      expect_error(
        owner$.__enclos_env__$private$preflight_rewind(
          record,
          record@nodes[[active]]@parent_id
        ),
        "another shinychat language",
        class = "shinychat_error_model_context_unsupported"
      )
    }
  )
})
