# An exchange whose reply is preceded by an app's side-channel notice shows
# user -> notice -> reply live, saves that order to real files, and a fresh
# browser session restores exactly the same three messages in the same order.
# Driven by paparazzi: the exchange is composed with real keyboard actions
# and raw JavaScript is reserved for reading the displayed log.

test_that("an out-of-band notice keeps its position through a fresh browser restore", {
  history_dir <- withr::local_tempdir()
  page <- history_pz_open(
    test_path("apps/history-v2-out-of-band"),
    envvars = c(
      SHINYCHAT_HISTORY_TEST_DIR = history_dir,
      SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
        "helper-deterministic-chat.R"
      ))
    )
  )
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=textbox]')?.isContentEditable === true"
    )
  displayed <- function(page) {
    unlist(paparazzi::pz_evaluate(
      page,
      "Array.from(document.querySelector('#chat [role=log]').children, el => el.innerText)"
    ))
  }
  expected <- c("first question", "out-of-band notice", "echo: first question")

  page <- history_pz_submit(page, "first question")
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=log]')?.children.length === 3"
    )
  expect_identical(displayed(page), expected)

  record <- history_pz_wait_for_record(
    history_dir,
    function(record) {
      identical(record$nodes$n_0001$checkpoint, "valid")
    }
  )
  expect_length(history_pz_records(history_dir), 1L)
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
  page <- open_conversation(page, record$id)
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=log]')?.children.length === 3"
    )
  expect_identical(displayed(page), expected)
  page |> paparazzi::pz_expect_count(1L, target = "#oob-marker")
})
