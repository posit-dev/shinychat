# Real-Chrome proof that settled app values are restored before the next
# provider call, using paparazzi.
# Raw JavaScript is reserved for sessionStorage, the early packet, and the
# unbound composer probe.

test_that("Chrome restores settled app values before the next provider call", {
  skip_if_paparazzi_unavailable()
  dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = dir,
    # A fresh page reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-values")
  page <- history_pz_open(app_dir)
  editable <- paste0(
    "document.querySelector('#chat [role=textbox]')",
    "?.getAttribute('aria-readonly') === null"
  )
  settled <- function(node) {
    history_pz_wait_for_record(
      dir,
      function(record) {
        identical(record$nodes[[node]]$checkpoint, "valid")
      }
    )
  }

  page |> paparazzi::pz_wait_for_js(editable)
  history_pz_enter(page, "use east")
  record <- settled("n_0001")
  expect_identical(
    record$nodes$n_0000$state[["shinychat:values"]]$data,
    list(dataset = "sales")
  )
  expect_identical(
    record$nodes$n_0001$state[["shinychat:values"]]$data,
    list(dataset = "east")
  )

  paparazzi::pz_close(page)
  page <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  page <- open_conversation(page, record$id)
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#restore_count').innerText === '1'"
    )
  page |>
    paparazzi::pz_expect_shiny_value(
      "east",
      input = "dataset",
      compare = identical
    )
  page |>
    paparazzi::pz_expect_js(
      "() => document.querySelector('#chat [role=log]').innerText.includes('echo: use east')"
    )
  page |>
    paparazzi::pz_expect_shiny_value(
      "",
      output = "provider_context",
      compare = identical
    )

  page |> paparazzi::pz_wait_for_js(editable)
  history_pz_enter(page, "continue")
  record <- settled("n_0002")
  expect_null(record$nodes$n_0002$state[["shinychat:values"]])
  page |>
    paparazzi::pz_expect_shiny_value(
      "east.*use east.*echo: use east",
      output = "provider_context",
      compare = function(actual, expected) grepl(expected, actual)
    )

  paparazzi::pz_close(page)
  withr::local_envvar(SHINYCHAT_VALUES_EARLY = "yes")
  page <- history_pz_open(app_dir)
  # Mechanism change: the early packet is flagged (sessionStorage, as the
  # admission app does) and the conversation reached through the public url
  # restore, so the packet lands on the restored session exactly once; a
  # fresh browser's first, conversation-less load writes nothing.
  paparazzi::pz_evaluate(page, "sessionStorage.setItem('sendEarly', 'yes')")
  page <- open_conversation(page, record$id)
  record <- settled("n_0003")
  expect_null(record$nodes$n_0003$state[["shinychat:values"]])
  page |>
    paparazzi::pz_expect_shiny_value(
      "^1 east .*continue",
      output = "provider_context",
      compare = function(actual, expected) grepl(expected, actual)
    )

  paparazzi::pz_close(page)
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
  page <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  page <- open_conversation(page, id)
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#restore_count').innerText === '1'"
    )
  page |>
    paparazzi::pz_expect_shiny_value(
      "sales",
      input = "dataset",
      compare = identical
    )
})
