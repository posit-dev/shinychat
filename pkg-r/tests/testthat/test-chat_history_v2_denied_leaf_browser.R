# Real Chrome proof, against R's served bundle, that a selected `ok` +
# `invalid` input-bearing leaf (shinychat#hcep) shows denied-leaf composer
# copy (never "not sent") and recovers through Retry or Edit.

dlb_setup <- function(env = parent.frame()) {
  history_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )
  env$history_dir <- history_dir
  env$app_dir <- test_path("apps/history-v2-denied-leaf")
  invisible(env)
}

dlb_parsed <- function(history_dir) {
  files <- list.files(
    history_dir,
    "\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  jsonlite::fromJSON(files, simplifyVector = FALSE)
}

dlb_key <- function(app, type, key, code, vk, text = NULL) {
  args <- list(
    type = type,
    key = key,
    code = code,
    windowsVirtualKeyCode = vk,
    nativeVirtualKeyCode = vk
  )
  args$text <- text
  do.call(app$get_chromote_session()$Input$dispatchKeyEvent, args)
}

dlb_submit <- function(app, text) {
  app$run_js(sprintf(
    "
    const box = document.querySelector('#chat [role=textbox]');
    box.focus(); document.execCommand('insertText', false, '%s');
  ",
    text
  ))
  dlb_key(app, "keyDown", "Enter", "Enter", 13L, text = "\r")
  dlb_key(app, "keyUp", "Enter", "Enter", 13L)
  app$wait_for_js(sprintf(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
    text
  ))
  app$wait_for_idle()
}

dlb_set_save_fault <- function(app, on) {
  app$run_js(sprintf("Shiny.setInputValue('save_fault', %s)", tolower(on)))
  app$wait_for_js(sprintf(
    "document.getElementById('fault_mode').textContent === '%s'",
    if (on) "on" else "off"
  ))
  app$wait_for_idle()
}

dlb_edit_last <- function(app, text) {
  app$wait_for_js(
    "document.querySelectorAll('#chat button[aria-label=\"Edit message\"]').length > 0"
  )
  app$run_js(
    "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
  )
  app$wait_for_js(
    "document.querySelector('#chat button[aria-label=\"Save and resend\"]') !== null"
  )
  app$run_js(sprintf(
    "
    const box = document.querySelector('#chat button[aria-label=\"Save and resend\"]').parentElement.querySelector('[role=textbox]');
    box.focus();
    const range = document.createRange();
    range.selectNodeContents(box);
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(range);
    document.execCommand('insertText', false, '%s');
  ",
    text
  ))
  app$run_js(
    "document.querySelector('#chat button[aria-label=\"Save and resend\"]').click()"
  )
}

dlb_read_only <- "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
dlb_editable <- "document.querySelector('#chat .shiny-chat-readonly-message') === null"
dlb_retry <- "document.querySelector('#chat button[aria-label=\"Retry message\"]')"

# Leaves "second" (n_0002) as an `ok` exchange with an invalid checkpoint.
dlb_denied_leaf <- function(app) {
  app$wait_for_js(
    "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  )
  dlb_submit(app, "first")
  dlb_set_save_fault(app, TRUE)
  dlb_submit(app, "second")
  app$wait_for_js(dlb_read_only)
  app$wait_for_idle()
  dlb_set_save_fault(app, FALSE)
}

dlb_check_denied_ui <- function(app) {
  copy <- app$get_js(
    "document.querySelector('#chat .shiny-chat-readonly-message').textContent"
  )
  # Denied-leaf copy, not the "not sent" or unloadable-model copy.
  expect_match(copy, "saved context couldn't be verified", fixed = TRUE)
  expect_match(copy, "Retry or edit your message", fixed = TRUE)
  expect_no_match(copy, "not sent", fixed = TRUE)
  expect_no_match(copy, "model context", fixed = TRUE)
  app$wait_for_js(sprintf("%s !== null", dlb_retry))
  expect_identical(
    app$get_js(
      "document.querySelectorAll('.shiny-chat-message-not-sent').length"
    ),
    0L
  )
}

test_that("browser shows denied-leaf copy and Retry recovers an ok + invalid leaf", {
  skip_if_shinytest2_unavailable()
  dlb_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  dlb_denied_leaf(app)

  denied <- dlb_parsed(history_dir)
  expect_identical(denied$active_leaf, "n_0002")
  expect_identical(denied$nodes$n_0002$status, "ok")
  expect_identical(denied$nodes$n_0002$checkpoint, "invalid")
  expect_null(denied$nodes$n_0002$not_sent)
  dlb_check_denied_ui(app)
  expect_identical(app$get_value(output = "provider_calls"), "2")

  app$run_js(paste0(dlb_retry, ".click()"))
  app$wait_for_js(dlb_editable)
  # The denied branch is not a checkpoint, so it is not a navigable sibling.
  app$wait_for_js(
    "document.getElementById('provider_calls').textContent === '3'"
  )
  app$wait_for_idle()

  final <- dlb_parsed(history_dir)
  expect_identical(final$active_leaf, "n_0003")
  expect_identical(final$nodes$n_0003$parent_id, "n_0001")
  expect_identical(final$nodes$n_0003$status, "ok")
  expect_identical(final$nodes$n_0003$checkpoint, "valid")
  expect_identical(final$nodes$n_0003$input$segments[[1]]$content, "second")
  # The denied branch is preserved untouched.
  expect_identical(final$nodes$n_0002, denied$nodes$n_0002)
  expect_identical(app$get_js(sprintf("%s === null", dlb_retry)), TRUE)

  # Typed continuation works again from the recovered position.
  dlb_submit(app, "third")
  expect_identical(dlb_parsed(history_dir)$nodes$n_0004$parent_id, "n_0003")
})

test_that("browser Edit recovers an ok + invalid leaf through its valid parent", {
  skip_if_shinytest2_unavailable()
  dlb_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  dlb_denied_leaf(app)
  denied <- dlb_parsed(history_dir)
  dlb_check_denied_ui(app)

  dlb_edit_last(app, "replacement")
  app$wait_for_js(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: replacement')"
  )
  app$wait_for_idle()
  app$wait_for_js(dlb_editable)

  final <- dlb_parsed(history_dir)
  expect_identical(final$active_leaf, "n_0003")
  expect_identical(final$nodes$n_0003$parent_id, "n_0001")
  expect_identical(final$nodes$n_0003$checkpoint, "valid")
  expect_identical(
    final$nodes$n_0003$input$segments[[1]]$content,
    "replacement"
  )
  expect_identical(final$nodes$n_0002, denied$nodes$n_0002)
})
