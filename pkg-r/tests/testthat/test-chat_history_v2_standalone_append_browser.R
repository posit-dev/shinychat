# Complete `chat_append()` calls made with no exchange open (an assistant
# message, then a programmatic user message) are saved as inputless positions
# to real files, and a fresh browser session restores both with their content
# and HTML dependencies intact.

test_that("standalone assistant and user appends survive a fresh browser restore", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path(
    "apps/history-v2-standalone-append"
  ))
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
  wait_for_node <- function(node_id) {
    deadline <- Sys.time() + 15
    while (
      !length(files()) ||
        !identical(read_record()$nodes[[node_id]]$checkpoint, "valid")
    ) {
      if (Sys.time() > deadline) {
        stop("The standalone position did not save: ", node_id)
      }
      Sys.sleep(0.1)
    }
    read_record()
  }
  click <- function(id) {
    app$run_js(sprintf("document.getElementById('%s').click()", id))
  }

  click("append_assistant")
  app$wait_for_js("document.getElementById('sa-assistant') !== null")
  wait_for_node("n_0000")
  click("append_user")
  app$wait_for_js("document.getElementById('sa-user') !== null")
  record <- wait_for_node("n_0001")
  expect_identical(displayed(), c("standalone assistant", "standalone user"))

  # Two inputless positions, the second a selected child of the root.
  expect_length(files(), 1L)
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
  open_conversation(app, record$id)
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.children.length === 2"
  )
  expect_identical(displayed(), c("standalone assistant", "standalone user"))
  app$wait_for_js("window.saAssistantDep === true && window.saUserDep === true")
  expect_identical(
    app$get_js(
      "document.querySelectorAll('#sa-assistant').length + document.querySelectorAll('#sa-user').length"
    ),
    2L
  )
})
