test_that("Chrome restores settled app values before the next provider call", {
  skip_if_shinytest2_unavailable()
  dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = dir,
    # A fresh AppDriver reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-values")
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  send <- function(app, text) {
    app$wait_for_js(
      "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
    )
    app$run_js(sprintf(
      "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('selectAll'); document.execCommand('insertText', false, %s);",
      jsonlite::toJSON(text, auto_unbox = TRUE)
    ))
    browser <- app$get_chromote_session()
    for (event in c("keyDown", "keyUp")) {
      browser$Input$dispatchKeyEvent(
        type = event,
        code = "Enter",
        key = "Enter",
        windowsVirtualKeyCode = 13,
        nativeVirtualKeyCode = 13
      )
    }
  }
  settled <- function(node) {
    deadline <- Sys.time() + 15
    repeat {
      path <- list.files(
        dir,
        "^record\\.json$",
        recursive = TRUE,
        full.names = TRUE
      )
      if (length(path) == 1L) {
        record <- jsonlite::fromJSON(path, simplifyVector = FALSE)
        if (identical(record$nodes[[node]]$checkpoint, "valid")) {
          return(record)
        }
      }
      if (Sys.time() > deadline) {
        stop(
          "Checkpoint did not settle: ",
          node,
          "
",
          paste(
            capture.output(print(app$get_logs())),
            collapse = "
"
          ),
          "
",
          if (length(path)) {
            paste(readLines(path), collapse = "")
          } else {
            "No record"
          }
        )
      }
      later::run_now(0.05)
    }
  }
  send(app, "use east")
  record <- settled("n_0001")
  expect_identical(
    record$nodes$n_0000$state[["shinychat:values"]]$data,
    list(dataset = "sales")
  )
  expect_identical(
    record$nodes$n_0001$state[["shinychat:values"]]$data,
    list(dataset = "east")
  )
  app$stop()
  app <- shinytest2::AppDriver$new(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(app, record$id)
  app$wait_for_js("document.querySelector('#restore_count').innerText === '1'")
  expect_identical(app$get_value(input = "dataset"), "east")
  expect_true(app$get_js(
    "document.querySelector('#chat [role=log]').innerText.includes('echo: use east')"
  ))
  expect_identical(app$get_value(output = "provider_context"), "")
  send(app, "continue")
  record <- settled("n_0002")
  expect_null(record$nodes$n_0002$state[["shinychat:values"]])
  expect_match(
    app$get_value(output = "provider_context"),
    "east.*use east.*echo: use east"
  )
  app$stop()
  withr::local_envvar(SHINYCHAT_VALUES_EARLY = "yes")
  app <- shinytest2::AppDriver$new(app_dir)
  # Mechanism change: the early packet is flagged (sessionStorage, as the
  # admission app does) and the conversation reached through the public url
  # restore, so the packet lands on the restored session exactly once; a
  # fresh browser's first, conversation-less load writes nothing.
  app$run_js("sessionStorage.setItem('sendEarly', 'yes')")
  open_conversation(app, record$id)
  record <- settled("n_0003")
  expect_null(record$nodes$n_0003$state[["shinychat:values"]])
  expect_match(app$get_value(output = "provider_context"), "^1 east .*continue")
  app$stop()
  withr::local_envvar(SHINYCHAT_VALUES_EARLY = "no")
  store <- FileConversationStore$new(dir)
  partition <- conversation_partition("chat", "browser-values")
  id <- store$list(partition)[[1]]$id
  saved <- store$get(partition, id)
  # The later exchanges inherit this snapshot from the first exchange.
  saved$nodes$n_0001$state[["shinychat:values"]]$data <- list(
    old_dataset = "east"
  )
  store$put(partition, saved)
  app <- shinytest2::AppDriver$new(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(app, id)
  app$wait_for_js("document.querySelector('#restore_count').innerText === '1'")
  expect_identical(app$get_value(input = "dataset"), "sales")
})
