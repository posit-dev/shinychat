# An exchange whose reply is preceded by an app's side-channel notice shows
# user -> notice -> reply live, saves that order to real files, and a fresh
# browser session restores exactly the same three messages in the same order.

test_that("an out-of-band notice keeps its position through a fresh browser restore", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-out-of-band"))
  withr::defer(app$stop())
  app$wait_for_js(
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  displayed <- function() {
    app$get_js(
      "Array.from(document.querySelector('#chat [role=log]').children, el => el.innerText)"
    )
  }
  expected <- c("first question", "out-of-band notice", "echo: first question")

  app$run_js(
    "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('insertText', false, 'first question');"
  )
  for (event in c("keyDown", "keyUp")) {
    app$get_chromote_session()$Input$dispatchKeyEvent(
      type = event,
      code = "Enter",
      key = "Enter",
      windowsVirtualKeyCode = 13
    )
  }
  app$wait_for_js(
    "document.querySelector('#chat [role=log]').children.length === 3 && document.querySelector('#chat [role=log]').lastElementChild.innerText === 'echo: first question'"
  )
  expect_identical(unlist(displayed()), expected)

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
  deadline <- Sys.time() + 15
  while (
    !length(files()) ||
      !identical(read_record()$nodes$n_0001$checkpoint, "valid")
  ) {
    if (Sys.time() > deadline) {
      stop("The exchange did not settle")
    }
    Sys.sleep(0.1)
  }
  record <- read_record()
  expect_length(files(), 1L)
  # One exchange, no sibling position for the notice, and the question held
  # once in `input` ahead of two stored messages.
  expect_named(record$nodes, c("n_0000", "n_0001"))
  stored <- vapply(
    c(list(record$nodes$n_0001$input), record$nodes$n_0001$messages),
    function(message) message$segments[[1]]$content,
    character(1)
  )
  expect_length(stored, 3L)
  expect_identical(stored[[1]], "first question")
  expect_match(stored[[2]], "out-of-band notice", fixed = TRUE)
  expect_identical(stored[[3]], "echo: first question")

  # A new document and Shiny session restores the stored conversation.
  open_conversation(app, record$id)
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.children.length === 3"
  )
  expect_identical(unlist(displayed()), expected)
  expect_identical(
    app$get_js("document.querySelectorAll('#oob-marker').length"),
    1L
  )
})
