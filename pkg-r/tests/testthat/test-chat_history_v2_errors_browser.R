# Real Chrome proof that a provider error is a durable, retryable checkpoint:
# the error footer and Retry are offered live and again after a fresh reload,
# and Retry against a healthy provider streams once into a new sibling. The
# file is parsed at each step.

test_that("browser records a provider error, restores its footer and retries it once", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh AppDriver reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-recovery")
  ready <- "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  log_text <- "document.querySelector('#chat [role=log]').textContent"
  footer <- "document.querySelector('#chat .shiny-chat-message-footer-error')"
  retry_button <- "document.querySelector('#chat button[aria-label=\"Retry message\"]')"
  visible <- function(element) {
    sprintf(
      "(function(el) { return el !== null && !el.disabled && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden' && getComputedStyle(el).display !== 'none'; })(%s)",
      element
    )
  }
  files <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  parsed <- function() {
    expect_length(files(), 1L)
    jsonlite::fromJSON(files(), simplifyVector = FALSE)
  }
  bytes <- function() readBin(files(), "raw", n = file.info(files())$size)
  key <- function(app, type) {
    app$get_chromote_session()$Input$dispatchKeyEvent(
      type = type,
      key = "Enter",
      code = "Enter",
      windowsVirtualKeyCode = 13L,
      nativeVirtualKeyCode = 13L,
      text = if (type == "keyDown") "\r"
    )
  }
  send <- function(app, text) {
    app$run_js(sprintf(
      "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('insertText', false, '%s');",
      text
    ))
    key(app, "keyDown")
    key(app, "keyUp")
  }
  count_of <- function(app, text) {
    app$get_js(sprintf(
      "%s.split('%s').length - 1",
      log_text,
      text
    ))
  }
  fault <- function(app, on) {
    app$run_js(sprintf(
      "Shiny.setInputValue('provider_fault', %s)",
      tolower(on)
    ))
    app$wait_for_idle()
  }
  error_text <- "The response stream could not be started."

  # An answered exchange, then a provider that rejects the second.
  seed <- shinytest2::AppDriver$new(app_dir)
  withr::defer(seed$stop())
  seed$wait_for_js(ready)
  send(seed, "first")
  seed$wait_for_js(sprintf("%s.includes('echo: first')", log_text))
  seed$wait_for_idle()
  fault(seed, TRUE)
  send(seed, "second")
  # The error footer and Retry are offered live, without a reload.
  seed$wait_for_js(visible(footer))
  seed$wait_for_js(visible(retry_button))
  expect_identical(seed$get_value(output = "provider_calls"), "2")
  expect_true(seed$get_js(sprintf("%s.includes('second')", log_text)))
  expect_false(seed$get_js(sprintf("%s.includes('echo: second')", log_text)))
  expect_identical(
    seed$get_js(sprintf("%s.textContent", footer)),
    error_text
  )
  # The failure is reported by an error notification, not as inline assistant
  # markdown in the transcript.
  seed$wait_for_js(
    "document.querySelector('#shiny-notification-panel .shiny-notification-error') !== null"
  )
  expect_false(seed$get_js(sprintf(
    "%s.includes('An error occurred')",
    log_text
  )))
  expect_false(seed$get_js(sprintf(
    "%s.includes('private-detail-4711')",
    log_text
  )))
  seed$wait_for_idle()
  failed <- parsed()
  expect_identical(failed$active_leaf, "n_0002")
  expect_identical(failed$nodes$n_0002$status, "error")
  expect_identical(failed$nodes$n_0002$checkpoint, "valid")
  expect_identical(failed$nodes$n_0002$error$message, error_text)
  # The input is the node's only row: no assistant row is fabricated.
  expect_length(failed$nodes$n_0002$messages, 0L)
  expect_false(grepl("private-detail-4711", rawToChar(bytes()), fixed = TRUE))
  seed$stop()
  on_disk <- bytes()

  # A fresh page shows the user bubble and the error affordance, not ordinary
  # content, and the provider is not called.
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(app, failed$id)
  app$wait_for_js(sprintf("%s.includes('second')", log_text))
  app$wait_for_js(visible(footer))
  app$wait_for_js(visible(retry_button))
  app$wait_for_idle()
  expect_identical(
    app$get_js(sprintf("%s.textContent", footer)),
    error_text
  )
  expect_false(app$get_js(sprintf("%s.includes('echo: second')", log_text)))
  expect_identical(app$get_value(output = "provider_calls"), "0")
  expect_identical(bytes(), on_disk)

  # With a healthy provider, Retry streams once into a new sibling.
  fault(app, FALSE)
  app$run_js(paste0(retry_button, ".click()"))
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  app$wait_for_idle()
  expect_identical(app$get_value(output = "provider_calls"), "1")
  expect_identical(count_of(app, "echo: second"), 1L)
  expect_identical(
    app$get_js(
      "document.querySelector('#chat .shiny-chat-sibling-nav span').textContent"
    ),
    "2 / 2"
  )
  expect_false(app$get_js(sprintf("%s !== null", footer)))
  app$stop()

  retried <- parsed()
  expect_identical(retried$active_leaf, "n_0003")
  expect_identical(retried$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(retried$nodes$n_0002, failed$nodes$n_0002)
  expect_identical(retried$nodes$n_0003$status, "ok")
  expect_identical(retried$nodes$n_0003$checkpoint, "valid")
  expect_identical(
    retried$nodes$n_0003$input$segments[[1]]$content,
    "second"
  )
})

test_that("browser keeps the partial reply of a failed stream live and after reload", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-recovery")
  ready <- "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  log_text <- "document.querySelector('#chat [role=log]').textContent"
  footer <- "document.querySelector('#chat .shiny-chat-message-footer-error')"
  files <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  parsed <- function() {
    expect_length(files(), 1L)
    jsonlite::fromJSON(files(), simplifyVector = FALSE)
  }
  key <- function(app, type) {
    app$get_chromote_session()$Input$dispatchKeyEvent(
      type = type,
      key = "Enter",
      code = "Enter",
      windowsVirtualKeyCode = 13L,
      nativeVirtualKeyCode = 13L,
      text = if (type == "keyDown") "\r"
    )
  }
  send <- function(app, text) {
    app$run_js(sprintf(
      "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('insertText', false, '%s');",
      text
    ))
    key(app, "keyDown")
    key(app, "keyUp")
  }
  count_of <- function(app, text) {
    app$get_js(sprintf("%s.split('%s').length - 1", log_text, text))
  }

  seed <- shinytest2::AppDriver$new(app_dir)
  withr::defer(seed$stop())
  seed$wait_for_js(ready)
  send(seed, "first")
  seed$wait_for_js(sprintf("%s.includes('echo: first')", log_text))
  seed$wait_for_idle()
  seed$run_js("Shiny.setInputValue('stream_fault', true)")
  seed$wait_for_idle()
  send(seed, "second")
  seed$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  seed$wait_for_js(sprintf("%s !== null", footer))
  seed$wait_for_idle()
  # The partial reply is displayed once, and the failure is not inline text.
  expect_identical(count_of(seed, "echo: second"), 1L)
  expect_false(seed$get_js(sprintf(
    "%s.includes('private-detail-4711')",
    log_text
  )))

  failed <- parsed()
  node <- failed$nodes$n_0002
  expect_identical(node$status, "error")
  expect_identical(node$checkpoint, "valid")
  expect_identical(
    vapply(node$messages, function(m) m$role, ""),
    "assistant"
  )
  expect_identical(node$messages[[1]]$segments[[1]]$content, "echo: second")
  expect_false(grepl("private-detail-4711", jsonlite::toJSON(failed)))
  seed$stop()

  # The same display, once, from the file.
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  open_conversation(app, failed$id)
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  app$wait_for_js(sprintf("%s !== null", footer))
  app$wait_for_idle()
  expect_identical(count_of(app, "echo: second"), 1L)
  expect_identical(app$get_value(output = "provider_calls"), "0")
})
