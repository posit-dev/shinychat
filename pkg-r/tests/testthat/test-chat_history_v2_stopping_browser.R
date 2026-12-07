# After Stop, a bound stream's producer may still be pulled until the
# stream settles. Until it drains, client-rewriting transitions are refused
# and Retry is not offered; after drain they proceed. Real-browser coverage
# for held slash and ordinary producers.

test_that("Stop gates transitions until held slash and ordinary producers drain", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-admission"))
  withr::defer(app$stop())
  browser <- app$get_chromote_session()
  app$wait_for_js(
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  app$run_js(
    "
    window.actions = [];
    $(document).on('shiny:message', ({message}) => {
      const envelope = message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    window.logText = () => document.querySelector('#chat [role=log]').innerText;
    window.retryButton = () =>
      document.querySelector('#chat button[aria-label=\"Retry message\"]');
    window.stopButton = () =>
      document.querySelector('#chat button[aria-label=\"Stop generating\"]');
    window.requestNew = id => Shiny.setInputValue(
      'chat_history_new', {requestId: id}, {priority: 'event'}
    );
    window.outcome = id => {
      const done = actions.find(a => a.requestId === id &&
        a.type === 'history_transition_complete');
      if (!done) return null;
      return actions.some(a => a.requestId === id &&
        a.type === 'history_transition_rejected') ? 'rejected' : 'accepted';
    };
    "
  )
  type_and_send <- function(text) {
    app$run_js(sprintf(
      "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('selectAll'); document.execCommand('insertText', false, %s);",
      jsonlite::toJSON(text, auto_unbox = TRUE)
    ))
    enter <- function() {
      for (event in c("keyDown", "keyUp")) {
        browser$Input$dispatchKeyEvent(
          type = event,
          code = "Enter",
          key = "Enter",
          windowsVirtualKeyCode = 13
        )
      }
    }
    enter()
    # A bare command name first completes from the slash menu.
    if (
      isTRUE(app$get_js(
        "document.querySelector('#chat [role=textbox]').innerText.trim().length > 0 && document.querySelector('#chat [role=textbox]').isContentEditable"
      ))
    ) {
      enter()
    }
  }
  records <- function() {
    files <- sort(list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    ))
    stats::setNames(lapply(files, readLines), files)
  }
  stop_stream <- function() {
    app$wait_for_js("Boolean(stopButton())")
    app$run_js("actions = []; stopButton().click()")
    app$wait_for_js("actions.some(a => a.type === 'chunk_end')")
    app$wait_for_idle()
  }
  new_chat_outcome <- function(id) {
    app$run_js(sprintf("requestNew('%s')", id))
    app$wait_for_js(sprintf("outcome('%s') !== null", id))
    app$get_js(sprintf("outcome('%s')", id))
  }

  # A failed slash exchange keeps a valid checkpoint and offers Retry.
  type_and_send("/broken")
  app$wait_for_js("Boolean(retryButton())")
  app$wait_for_idle()

  # Held slash producer.
  app$run_js("Shiny.setInputValue('hold_terminal', true)")
  app$wait_for_idle()
  type_and_send("/echo held")
  app$wait_for_js("logText().includes('echo: /echo held')")
  stop_stream()
  # Stop withdraws the Retry offer while the producer can still be pulled.
  app$wait_for_js("retryButton() === null")
  before <- records()
  expect_identical(new_chat_outcome("new-while-slash"), "rejected")
  expect_true(app$get_js("logText().includes('echo: /echo held')"))
  expect_identical(records(), before)

  app$run_js(
    "actions = []; Shiny.setInputValue('release_terminal', {text: 'late slash chunk'})"
  )
  app$wait_for_idle()
  # Drain republishes the offer; the late chunk is never displayed or stored.
  app$wait_for_js("Boolean(retryButton())")
  expect_false(app$get_js("logText().includes('late slash chunk')"))
  expect_false(app$get_js(
    "actions.some(a => a.type.startsWith('chunk'))"
  ))
  expect_identical(records(), before)
  expect_identical(new_chat_outcome("new-after-slash"), "accepted")
  app$wait_for_js("logText().trim() === ''")

  # Held ordinary producer.
  app$run_js(
    "Shiny.setInputValue('draft', {value: 'held ordinary', submit: true}, {priority: 'event'})"
  )
  app$wait_for_js("logText().includes('echo: held ordinary')")
  stop_stream()
  before <- records()
  expect_identical(new_chat_outcome("new-while-ordinary"), "rejected")
  expect_identical(records(), before)
  app$run_js(
    "actions = []; Shiny.setInputValue('release_terminal', {text: 'late ordinary chunk'})"
  )
  app$wait_for_idle()
  expect_identical(app$get_value(export = "stream_status"), "idle")
  expect_false(app$get_js("logText().includes('late ordinary chunk')"))
  # The ordinary stream's final drain captured the stopped client: the
  # cancelled node is now a checkpoint with a model entry, and the late chunk
  # is nowhere in the record.
  held_record <- Filter(
    function(text) grepl("held ordinary", text[[1]], fixed = TRUE),
    records()
  )
  expect_length(held_record, 1L)
  expect_false(grepl("late ordinary chunk", held_record[[1]], fixed = TRUE))
  node <- jsonlite::fromJSON(
    held_record[[1]],
    simplifyVector = FALSE
  )$nodes$n_0001
  expect_identical(node$status, "cancelled")
  expect_identical(node$checkpoint, "valid")
  expect_false(is.null(node$state[["shinychat:turns"]]))
  expect_identical(new_chat_outcome("new-after-ordinary"), "accepted")
  app$wait_for_js("logText().trim() === ''")
})
