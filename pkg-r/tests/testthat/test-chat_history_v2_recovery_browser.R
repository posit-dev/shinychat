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

test_that("browser Stop settles a cancelled exchange that reloads with Retry", {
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
  retry <- "document.querySelector('#chat button[aria-label=\"Retry message\"]')"
  not_sent <- "document.querySelector('#chat .shiny-chat-message-not-sent') !== null"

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
  seed$wait_for_js(read_only)
  seed$wait_for_idle()
  stopped <- parsed()
  expect_identical(stopped$active_leaf, "n_0003")
  expect_identical(stopped$nodes$n_0003$status, "cancelled")
  expect_identical(stopped$nodes$n_0003$checkpoint, "invalid")
  expect_identical(stopped$nodes$n_0003$input$segments[[1]]$content, "third")
  expect_identical(
    stopped$nodes$n_0003$messages[[1]]$segments[[1]]$content,
    "echo: third"
  )
  expect_null(stopped$nodes$n_0003$state[["shinychat:turns"]])
  expect_null(stopped$nodes$n_0003$error)
  expect_identical(stopped$nodes$n_0002$checkpoint, "valid")
  # The held producer never settles, so this session withholds Retry.
  expect_false(seed$get_js(paste0("Boolean(", retry, ")")))
  expect_false(seed$get_js(not_sent))
  seed$stop()
  on_disk <- bytes()

  # A fresh session shows the cancelled exchange with its partial reply and
  # offers Retry without calling the provider or on_restore.
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  open_conversation(app, stopped$id)
  app$wait_for_js(read_only)
  app$wait_for_js(sprintf("%s.includes('echo: third')", log_text))
  app$wait_for_js(paste0("Boolean(", retry, ")"))
  app$wait_for_idle()
  expect_true(app$get_js(sprintf("%s.includes('echo: second')", log_text)))
  expect_false(app$get_js(
    "document.querySelector('#chat .shiny-chat-readonly-message').textContent.includes('was interrupted')"
  ))
  expect_false(app$get_js(not_sent))
  expect_identical(counter(app, "provider_calls"), "0")
  expect_identical(counter(app, "restore_calls"), "0")
  expect_identical(bytes(), on_disk)

  # Retry restores the second exchange and streams a new sibling.
  app$run_js("Shiny.setInputValue('hold_terminal', false)")
  app$wait_for_idle()
  app$run_js(paste0(retry, ".click()"))
  app$wait_for_js(editable)
  app$wait_for_idle()
  expect_identical(counter(app, "provider_calls"), "1")
  expect_identical(counter(app, "restore_calls"), "1")
  app$stop()
  retried <- parsed()
  leaf <- retried$active_leaf
  expect_false(identical(leaf, "n_0003"))
  expect_identical(retried$nodes[[leaf]]$parent_id, "n_0002")
  expect_identical(retried$nodes[[leaf]]$status, "ok")
  expect_identical(retried$nodes$n_0003, stopped$nodes$n_0003)
})

test_that("browser sibling browsing replaces chat content a restore callback appends", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_TEST_RESTORE_NOTE = "1",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  list2env(rcb_helpers(history_dir), environment())
  app_dir <- test_path("apps/history-v2-recovery")

  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  app$run_js(
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
  "
  )
  submit(app, "first")
  submit(app, "second")
  edit_last(app, "replacement")
  # The edit's own restore is not under test; count browsing from here.
  baseline <- as.integer(counter(app, "restore_calls"))

  # Browsing runs on_restore once; the note it appends is replaced by the
  # replay, so it does not trail the destination's history.
  app$run_js("window.actions.length = 0")
  sibling_key(app, "Previous")
  settled(app, "echo: second")
  app$wait_for_js(sprintf(
    "document.querySelector('#restore_calls').textContent === '%d'",
    baseline + 1L
  ))
  app$wait_for_idle()
  expect_false(app$get_js(sprintf(
    "%s.includes('restore note')",
    log_text
  )))
  expect_true(app$get_js(
    "(() => {
      const notes = actions.flatMap((a, i) => JSON.stringify(a).includes('restore note') ? [i] : []);
      const clears = actions.flatMap((a, i) => a.type === 'clear' ? [i] : []);
      return notes.length > 0 && Math.max(...notes) < Math.max(...clears);
    })()"
  ))

  # Forward browsing behaves the same way.
  app$run_js("window.actions.length = 0")
  sibling_key(app, "Next")
  settled(app, "echo: replacement")
  app$wait_for_js(sprintf(
    "document.querySelector('#restore_calls').textContent === '%d'",
    baseline + 2L
  ))
  app$wait_for_idle()
  expect_false(app$get_js(sprintf(
    "%s.includes('restore note')",
    log_text
  )))
})
