# Complete `chat_append()` calls made with no exchange open (an assistant
# message, then a programmatic user message) are saved as inputless positions
# to real files, and a fresh browser session restores both with their content
# and HTML dependencies intact.

test_that("standalone assistant and user appends survive a fresh browser restore", {
  skip_if_paparazzi_unavailable()
  history_dir <- withr::local_tempdir()
  page <- history_pz_open(
    test_path("apps/history-v2-standalone-append"),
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
  displayed <- function() {
    unlist(paparazzi::pz_evaluate(
      page,
      "Array.from(document.querySelector('#chat [role=log]').children, el => el.innerText)"
    ))
  }
  wait_for_node <- function(node_id) {
    history_pz_wait_for_record(
      history_dir,
      function(record) {
        identical(record$nodes[[node_id]]$checkpoint, "valid")
      }
    )
  }

  page |>
    paparazzi::pz_act_click("#append_assistant") |>
    paparazzi::pz_wait_for_js(
      "document.getElementById('sa-assistant') !== null"
    )
  wait_for_node("n_0000")
  page |>
    paparazzi::pz_act_click("#append_user") |>
    paparazzi::pz_wait_for_js("document.getElementById('sa-user') !== null")
  record <- wait_for_node("n_0001")
  expect_identical(displayed(), c("standalone assistant", "standalone user"))

  # Two inputless positions, the second a selected child of the root.
  expect_length(history_pz_records(history_dir), 1L)
  expect_named(record$nodes, c("n_0000", "n_0001"))
  expect_null(record$nodes$n_0000$input)
  expect_null(record$nodes$n_0001$input)
  expect_identical(record$nodes$n_0001$parent_id, "n_0000")
  expect_identical(record$nodes$n_0000$selected_child, "n_0001")
  expect_identical(record$active_leaf, "n_0001")
  expect_identical(
    vapply(
      record$nodes$n_0000$messages[[1]]$segments,
      function(segment) !is.null(segment$html_deps),
      logical(1)
    )[[1]],
    TRUE
  )

  # A new document and Shiny session restores the stored conversation; the
  # dependencies' flags are not set until its replay registers them.
  page <- open_conversation(page, record$id)
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=log]')?.children.length === 2"
    )
  expect_identical(displayed(), c("standalone assistant", "standalone user"))
  page |>
    paparazzi::pz_wait_for_js(
      "window.saAssistantDep === true && window.saUserDep === true"
    )
  expect_identical(
    as.integer(paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#sa-assistant').length + document.querySelectorAll('#sa-user').length"
    )),
    2L
  )
})
