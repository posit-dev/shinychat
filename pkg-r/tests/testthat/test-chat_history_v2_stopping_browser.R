# After Stop, a bound stream's producer may still be pulled until the
# stream settles. Until it drains, client-rewriting transitions are refused
# and Retry is not offered; after drain they proceed. Real-browser coverage
# for held slash and ordinary producers.

test_that("Stop gates transitions until held slash and ordinary producers drain", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  textbox <- "#chat [role=textbox]"
  retry_button <- '#chat button[aria-label="Retry message"]'
  stop_button <- '#chat button[aria-label="Stop generating"]'
  log <- "#chat [role=log]"
  error_notification <- "#shiny-notification-panel .shiny-notification-error"
  error_notification_close <- paste(
    error_notification,
    ".shiny-notification-close"
  )
  paparazzi::pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  paparazzi::pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', ({message}) => {
      const envelope = message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    window.logText = () => document.querySelector('#chat [role=log]').innerText;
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
    history_pz_enter(app, text)
    # A bare command name first completes from the slash menu.
    if (
      isTRUE(paparazzi::pz_evaluate(
        app,
        "document.querySelector('#chat [role=textbox]').innerText.trim().length > 0 && document.querySelector('#chat [role=textbox]').isContentEditable"
      ))
    ) {
      paparazzi::pz_act_press(app, "Enter")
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
    paparazzi::pz_expect_exists(app, stop_button)
    paparazzi::pz_evaluate(app, "actions = []")
    paparazzi::pz_act_click(app, stop_button)
    paparazzi::pz_wait_for_js(app, "actions.some(a => a.type === 'chunk_end')")
    paparazzi::pz_wait_for_shiny_idle(app)
  }
  new_chat_outcome <- function(id) {
    paparazzi::pz_evaluate(app, sprintf("requestNew('%s')", id))
    paparazzi::pz_wait_for_js(app, sprintf("outcome('%s') !== null", id))
    paparazzi::pz_evaluate(app, sprintf("outcome('%s')", id))
  }
  expect_log_empty <- function() {
    paparazzi::pz_expect_js(
      app,
      "el => el.innerText.trim() === ''",
      target = log
    )
  }

  # A failed slash exchange keeps a valid checkpoint and offers Retry.
  type_and_send("/broken")
  paparazzi::pz_expect_exists(app, retry_button)
  paparazzi::pz_wait_for_shiny_idle(app)
  # The command failure's persistent error notification overlaps the Stop
  # button, so dismiss it as a user would before the real Stop click.
  paparazzi::pz_expect_exists(app, error_notification)
  paparazzi::pz_act_click(app, error_notification_close)
  paparazzi::pz_expect_exists(app, error_notification, not = TRUE)

  # Held slash producer.
  paparazzi::pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  paparazzi::pz_wait_for_shiny_idle(app)
  type_and_send("/echo held")
  history_pz_expect_log(app, "echo: /echo held")
  stop_stream()
  # Stop withdraws the Retry offer while the producer can still be pulled.
  paparazzi::pz_expect_exists(app, retry_button, not = TRUE)
  before <- records()
  expect_identical(new_chat_outcome("new-while-slash"), "rejected")
  expect_true(paparazzi::pz_evaluate(
    app,
    "logText().includes('echo: /echo held')"
  ))
  expect_identical(records(), before)

  paparazzi::pz_evaluate(
    app,
    "actions = []; Shiny.setInputValue('release_terminal', {text: 'late slash chunk'})"
  )
  paparazzi::pz_wait_for_shiny_idle(app)
  # Drain republishes the offer; the late chunk is never displayed or stored.
  paparazzi::pz_expect_exists(app, retry_button)
  expect_false(paparazzi::pz_evaluate(
    app,
    "logText().includes('late slash chunk')"
  ))
  expect_false(paparazzi::pz_evaluate(
    app,
    "actions.some(a => a.type.startsWith('chunk'))"
  ))
  expect_identical(records(), before)
  expect_identical(new_chat_outcome("new-after-slash"), "accepted")
  expect_log_empty()

  # Held ordinary producer.
  paparazzi::pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'held ordinary', submit: true}, {priority: 'event'})"
  )
  history_pz_expect_log(app, "echo: held ordinary")
  stop_stream()
  before <- records()
  expect_identical(new_chat_outcome("new-while-ordinary"), "rejected")
  expect_identical(records(), before)
  paparazzi::pz_evaluate(
    app,
    "actions = []; Shiny.setInputValue('release_terminal', {text: 'late ordinary chunk'})"
  )
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_identical(
    paparazzi::pz_get_shiny_value(app, export = "stream_status"),
    "idle"
  )
  expect_false(paparazzi::pz_evaluate(
    app,
    "logText().includes('late ordinary chunk')"
  ))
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
  expect_log_empty()
})
