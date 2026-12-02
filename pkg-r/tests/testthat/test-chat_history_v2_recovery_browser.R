# Real Chrome proof that an incompatible position is browsable and
# recoverable: keyboard sibling navigation between a compatible B and an
# incompatible C, a read-only composer on C, a writable one back on B, and a
# fresh reload that stays read-only on C. The file is parsed at each step.

rcb_helpers <- function(history_dir) {
  ready <- "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  key <- function(app, type, key, code, vk, text = NULL) {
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
  press_enter <- function(app) {
    key(app, "keyDown", "Enter", "Enter", 13L, text = "\r")
    key(app, "keyUp", "Enter", "Enter", 13L)
  }
  settled <- function(app, text) {
    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('%s')",
      text
    ))
    app$wait_for_idle()
  }
  submit <- function(app, text) {
    app$run_js(sprintf(
      "
      const box = document.querySelector('#chat [role=textbox]');
      box.focus(); document.execCommand('insertText', false, '%s');
    ",
      text
    ))
    press_enter(app)
    settled(app, paste0("echo: ", text))
  }
  edit_last <- function(app, text) {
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
    settled(app, paste0("echo: ", text))
  }
  # Sibling navigation is operated from the keyboard: focus, then Enter.
  sibling_key <- function(app, label) {
    selector <- sprintf("#chat button[aria-label=\"%s version\"]", label)
    app$wait_for_js(sprintf(
      "document.querySelector('%s') && !document.querySelector('%s').disabled",
      selector,
      selector
    ))
    app$run_js(sprintf("document.querySelector('%s').focus()", selector))
    expect_true(app$get_js(sprintf(
      "document.activeElement === document.querySelector('%s')",
      selector
    )))
    press_enter(app)
  }
  read_only <- "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
  editable <- "document.querySelector('#chat .shiny-chat-readonly-message') === null && document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  log_text <- "document.querySelector('#chat [role=log]').textContent"
  files <- function() {
    list.files(history_dir, "\\.json$", recursive = TRUE, full.names = TRUE)
  }
  parsed <- function() {
    expect_length(files(), 1L)
    jsonlite::fromJSON(files(), simplifyVector = FALSE)
  }
  bytes <- function() readBin(files(), "raw", n = file.info(files())$size)
  counter <- function(app, output) app$get_value(output = output)
  as.list(environment())
}

test_that("browser browses an incompatible position and recovers on a compatible one", {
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
  list2env(rcb_helpers(history_dir), environment())
  app_dir <- test_path("apps/history-v2-recovery")

  # Seed: X, B and an edited sibling C, with B selected.
  seed <- shinytest2::AppDriver$new(app_dir)
  withr::defer(seed$stop())
  seed$wait_for_js(ready)
  submit(seed, "first")
  submit(seed, "second")
  edit_last(seed, "replacement")
  sibling_key(seed, "Previous")
  settled(seed, "echo: second")
  expect_identical(parsed()$active_leaf, "n_0002")
  expect_identical(parsed()$nodes$n_0001$children, list("n_0002", "n_0003"))
  seed$stop()

  # C's recorded turns now use a version this build does not understand.
  store <- FileConversationStore$new(dir = history_dir)
  partition <- shinychat:::conversation_partition("chat", "browser-recovery")
  raw <- store$get(partition, store$list(partition)[[1]]$id)
  raw$nodes$n_0003$state[["shinychat:turns"]]$version <- 2L
  store$put(partition, raw)
  seeded <- parsed()
  expect_identical(
    seeded$nodes$n_0003$state[["shinychat:turns"]]$version,
    2L
  )

  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(app, seeded$id)
  app$wait_for_js(ready)
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  expect_identical(counter(app, "provider_calls"), "0")
  expect_identical(counter(app, "restore_calls"), "1")

  # Keyboard Next shows C read-only: no model applied, values applied.
  sibling_key(app, "Next")
  app$wait_for_js(sprintf("%s.includes('echo: replacement')", log_text))
  app$wait_for_js(read_only)
  app$wait_for_idle()
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-readonly-message').textContent.includes('saved model context')"
  ))
  # The composer is hidden, and the read-only block offers New chat.
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-input').closest('[hidden]') !== null"
  ))
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-readonly-new-chat') !== null"
  ))
  expect_identical(counter(app, "restore_calls"), "2")
  expect_identical(counter(app, "provider_calls"), "0")
  on_c <- parsed()
  expect_identical(on_c$active_leaf, "n_0003")
  expect_identical(on_c$nodes$n_0003, seeded$nodes$n_0003)

  # Back on B the composer is writable and the provider answers once.
  sibling_key(app, "Previous")
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  app$wait_for_js(editable)
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-input').closest('[hidden]') === null"
  ))
  expect_identical(counter(app, "restore_calls"), "3")
  submit(app, "again")
  expect_identical(counter(app, "provider_calls"), "1")
  recovered <- parsed()
  expect_identical(recovered$nodes$n_0004$checkpoint, "valid")
  expect_identical(recovered$nodes$n_0003, seeded$nodes$n_0003)

  # C, selected again, stays read-only across a fresh reload.
  sibling_key(app, "Next")
  app$wait_for_js(read_only)
  app$wait_for_idle()
  app$stop()
  on_disk <- bytes()
  expect_identical(parsed()$active_leaf, "n_0003")

  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(fresh, seeded$id)
  fresh$wait_for_js(read_only)
  fresh$wait_for_js(sprintf("%s.includes('echo: replacement')", log_text))
  fresh$wait_for_idle()
  expect_identical(counter(fresh, "provider_calls"), "0")
  expect_identical(counter(fresh, "restore_calls"), "1")
  expect_identical(bytes(), on_disk)
  fresh$stop()
  expect_identical(bytes(), on_disk)
})

test_that("browser Stop leaves an interrupted record that reloads read-only", {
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
  list2env(rcb_helpers(history_dir), environment())
  app_dir <- test_path("apps/history-v2-recovery")

  # Two answered exchanges, then a third whose stream is stopped in the page.
  seed <- shinytest2::AppDriver$new(app_dir)
  withr::defer(seed$stop())
  seed$wait_for_js(ready)
  submit(seed, "first")
  submit(seed, "second")
  seed$run_js("Shiny.setInputValue('hold_terminal', true)")
  seed$wait_for_idle()
  seed$run_js(
    "
    const box = document.querySelector('#chat [role=textbox]');
    box.focus(); document.execCommand('insertText', false, 'third');
  "
  )
  press_enter(seed)
  settled(seed, "echo: third")
  stop_button <- "document.querySelector('#chat button[aria-label=\"Stop generating\"]')"
  seed$wait_for_js(paste0("Boolean(", stop_button, ")"))
  seed$run_js(paste0(stop_button, ".click()"))
  seed$wait_for_js(ready)
  seed$wait_for_idle()
  stopped <- parsed()
  expect_identical(stopped$active_leaf, "n_0003")
  expect_identical(stopped$nodes$n_0003$status, "pending")
  expect_identical(stopped$nodes$n_0003$checkpoint, "candidate")
  expect_identical(stopped$nodes$n_0002$checkpoint, "valid")
  seed$stop()
  on_disk <- bytes()

  # A fresh session shows the earlier checkpoint read-only; the stopped
  # exchange is not shown.
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(app, stopped$id)
  app$wait_for_js(read_only)
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  app$wait_for_idle()
  expect_false(app$get_js(sprintf("%s.includes('third')", log_text)))
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-readonly-message').textContent.includes('was interrupted')"
  ))
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-input').closest('[hidden]') !== null"
  ))
  expect_identical(counter(app, "provider_calls"), "0")
  expect_identical(counter(app, "restore_calls"), "1")
  expect_identical(bytes(), on_disk)

  # New chat is reachable from the keyboard and starts a writable chat.
  new_chat <- "document.querySelector('#chat .shiny-chat-readonly-new-chat')"
  app$run_js(paste0(new_chat, ".focus()"))
  expect_true(app$get_js(paste0("document.activeElement === ", new_chat)))
  press_enter(app)
  app$wait_for_js(editable)
  app$wait_for_idle()
  expect_false(app$get_js(sprintf("%s.includes('echo: second')", log_text)))
  submit(app, "fresh")
  expect_identical(counter(app, "provider_calls"), "1")
  app$wait_for_idle()
  app$stop()

  records <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(records, 2L)
  contents <- lapply(records, function(file) {
    jsonlite::fromJSON(file, simplifyVector = FALSE)
  })
  old <- vapply(contents, function(x) identical(x$active_leaf, "n_0003"), NA)
  expect_identical(sum(old), 1L)
  expect_identical(
    readBin(records[old], "raw", n = file.info(records[old])$size),
    on_disk
  )
  fresh <- contents[!old][[1]]
  expect_identical(fresh$nodes$n_0001$checkpoint, "valid")
  expect_identical(fresh$nodes$n_0001$input$segments[[1]]$content, "fresh")
})
