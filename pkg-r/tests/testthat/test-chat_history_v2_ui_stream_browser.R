# A standalone `chat_append()` stream is saved only once it ends: while it
# streams nothing is written to the real store, and after its last chunk a
# fresh browser session restores the terminal message with its HTML
# dependency intact.

test_that("a streamed standalone message is saved at its end and restores in a fresh session", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-ui-stream"))
  withr::defer(app$stop())
  app$wait_for_js(
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  displayed <- function() {
    unlist(app$get_js(
      "Array.from(document.querySelector('#chat [role=log]').children, el => el.innerText)"
    ))
  }
  files <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  read_record <- function() {
    jsonlite::fromJSON(files()[[1]], simplifyVector = FALSE)
  }
  click <- function(id) {
    app$run_js(sprintf("document.getElementById('%s').click()", id))
  }

  click("start")
  # Wait for the start chunk to reach the page; the stream is still open.
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.children.length === 1"
  )
  click("chunk1")
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.innerText.includes('streamed')"
  )
  # The first chunk is on screen and nothing is saved: a fresh root is not
  # published while it streams.
  Sys.sleep(0.5)
  expect_length(files(), 0L)

  click("chunk2")
  app$wait_for_js("document.getElementById('us-widget') !== null")
  deadline <- Sys.time() + 15
  while (
    !length(files()) ||
      !identical(read_record()$nodes$n_0000$checkpoint, "valid")
  ) {
    if (Sys.time() > deadline) {
      stop("The streamed position did not save")
    }
    Sys.sleep(0.1)
  }
  record <- read_record()
  expect_length(files(), 1L)
  expect_named(record$nodes, "n_0000")
  expect_null(record$nodes$n_0000$input)
  expect_identical(record$nodes$n_0000$status, "ok")
  expect_length(record$nodes$n_0000$messages, 1L)

  open_conversation(app, record$id)
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.children.length === 1"
  )
  expect_match(displayed(), "streamed")
  app$wait_for_js("window.usStreamDep === true")
  expect_identical(
    app$get_js("document.querySelectorAll('#us-widget').length"),
    1L
  )
})
