# A standalone `chat_append()` stream is saved only once it ends: while it
# streams nothing is written to the real store, and after its last chunk a
# fresh browser session restores the terminal message with its HTML
# dependency intact.

test_that("a streamed standalone message is saved at its end and restores in a fresh session", {
  history_dir <- withr::local_tempdir()
  page <- history_pz_open(
    test_path("apps/history-v2-ui-stream"),
    envvars = c(
      SHINYCHAT_HISTORY_TEST_DIR = history_dir,
      SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
        "helper-deterministic-chat.R"
      ))
    )
  )
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=textbox]')?.isContentEditable"
    )
  log <- "document.querySelector('#chat [role=log]')"
  displayed <- function() {
    unlist(
      paparazzi::pz_evaluate(
        page,
        paste0("Array.from(", log, ".children, el => el.innerText)")
      ),
      use.names = FALSE
    )
  }

  page <- page |> paparazzi::pz_act_click("#start")
  # Wait for the start chunk to reach the page; the stream is still open.
  page |> paparazzi::pz_wait_for_js(paste0(log, "?.children.length === 1"))
  page <- page |> paparazzi::pz_act_click("#chunk1")
  page |>
    paparazzi::pz_wait_for_js(paste0(log, "?.innerText.includes('streamed')"))
  # The first chunk is on screen and nothing is saved: a fresh root is not
  # published while it streams.
  Sys.sleep(0.5)
  expect_length(history_pz_records(history_dir), 0L)

  page <- page |> paparazzi::pz_act_click("#chunk2")
  page |>
    paparazzi::pz_wait_for_js("document.getElementById('us-widget') !== null")
  record <- history_pz_wait_for_record(
    history_dir,
    function(record) identical(record$nodes$n_0000$checkpoint, "valid")
  )
  expect_length(history_pz_records(history_dir), 1L)
  expect_named(record$nodes, "n_0000")
  expect_null(record$nodes$n_0000$input)
  expect_identical(record$nodes$n_0000$status, "ok")
  expect_length(record$nodes$n_0000$messages, 1L)

  page <- open_conversation(page, record$id)
  page |> paparazzi::pz_wait_for_js(paste0(log, "?.children.length === 1"))
  expect_match(displayed(), "streamed")
  page |> paparazzi::pz_wait_for_js("window.usStreamDep === true")
  page |> paparazzi::pz_expect_count(1L, target = "#us-widget")
})
