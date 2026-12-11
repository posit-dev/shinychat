# Browser helpers shared by the FA6 and FB5 proofs. `history_dir` is where the
# app under test stores its record.
fa_browser_helpers <- function(history_dir) {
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
  submit <- function(app, text) {
    app$run_js(sprintf(
      "
      const box = document.querySelector('#chat [role=textbox]');
      box.focus(); document.execCommand('insertText', false, '%s');
    ",
      text
    ))
    press_enter(app)
    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
      text
    ))
    app$wait_for_idle()
  }
  set_fault <- function(app, mode) {
    app$run_js(sprintf("Shiny.setInputValue('fault', '%s')", mode))
    app$wait_for_js(sprintf(
      "document.getElementById('fault_mode').textContent === '%s'",
      mode
    ))
    app$wait_for_idle()
  }
  attach_to_editor <- function(app, name) {
    app$run_js(sprintf(
      "
      const box = document.querySelector('.shiny-chat-edit-box');
      const files = new DataTransfer();
      files.items.add(new File(['hello attachment'], '%s', {type: 'text/plain'}));
      const upload = box.querySelector('input[type=file]');
      upload.files = files.files;
      upload.dispatchEvent(new Event('change', {bubbles: true}));
    ",
      name
    ))
    app$wait_for_js(sprintf(
      "document.querySelector('.shiny-chat-edit-box').textContent.includes('%s')",
      name
    ))
  }
  edit_last <- function(app, text, attach = NULL) {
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
    if (!is.null(attach)) {
      attach_to_editor(app, attach)
    }
    app$run_js(
      "document.querySelector('#chat button[aria-label=\"Save and resend\"]').click()"
    )
  }
  click_retry <- function(app) {
    app$wait_for_js(
      "document.querySelector('#chat button[aria-label=\"Retry message\"]') !== null"
    )
    app$run_js(
      "document.querySelector('#chat button[aria-label=\"Retry message\"]').click()"
    )
  }
  app_text_has_sibling <- function(app, label) {
    app$get_js(sprintf(
      "document.querySelector('#chat .shiny-chat-sibling-nav span').textContent.trim() === '%s'",
      label
    ))
  }
  has_retry <- function(app) {
    app$get_js(
      "document.querySelector('#chat button[aria-label=\"Retry message\"]') !== null"
    )
  }
  not_sent_shown <- function(app, count = 1L) {
    app$wait_for_js(sprintf(
      "document.querySelectorAll('.shiny-chat-message-not-sent').length === %d",
      count
    ))
    app$wait_for_idle()
  }
  settled <- function(app, text) {
    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('%s')",
      text
    ))
    app$wait_for_idle()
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
  editable <- "document.querySelector('#chat .shiny-chat-readonly-message') === null"
  log_text <- "document.querySelector('#chat [role=log]').textContent"
  occurrences <- function(app, text) {
    app$get_js(sprintf(
      "(%s.match(/%s/g) || []).length",
      log_text,
      text
    ))
  }
  notices <- function(app) {
    app$get_js(
      "document.querySelectorAll('.shiny-chat-message-not-sent').length"
    )
  }
  file <- function() {
    list.files(history_dir, "\\.json$", recursive = TRUE, full.names = TRUE)
  }
  parsed <- function() {
    expect_length(file(), 1L)
    jsonlite::fromJSON(file(), simplifyVector = FALSE)
  }
  bytes <- function() readBin(file(), "raw", n = file.info(file())$size)
  counter <- function(app, output) app$get_value(output = output)

  as.list(environment())
}

fa_browser_setup <- function(env = parent.frame()) {
  history_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh AppDriver reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )
  list2env(fa_browser_helpers(history_dir), envir = env)
  env$history_dir <- history_dir
  env$app_dir <- test_path("apps/history-v2-failed")
  invisible(env)
}

# Real Chrome proof for faithful not-sent positions (FA6).
test_that("browser browses and reloads a not-sent position by keyboard", {
  skip_if_shinytest2_unavailable()
  fa_browser_setup()

  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  submit(app, "first")
  submit(app, "second")
  expect_identical(counter(app, "provider_calls"), "2")
  healthy <- parsed()

  # Edit B with the narrow fault: B' shows once, with the not-sent notice.
  set_fault(app, "narrow")
  edit_last(app, "replacement")
  app$wait_for_js(
    "document.querySelectorAll('.shiny-chat-message-not-sent').length === 1"
  )
  app$wait_for_idle()
  expect_identical(notices(app), 1L)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_identical(occurrences(app, "echo: replacement"), 0L)
  expect_identical(counter(app, "provider_calls"), "2")
  expect_identical(counter(app, "restore_calls"), "1")
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-sibling-nav span').textContent.trim() === '2 / 2'"
  ))
  app$wait_for_js(read_only)
  failed <- parsed()
  expect_identical(failed$active_leaf, "n_0003")
  expect_identical(failed$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(failed$nodes$n_0001$selected_child, "n_0003")
  expect_identical(failed$nodes$n_0002, healthy$nodes$n_0002)
  node <- failed$nodes$n_0003
  expect_identical(node$status, "error")
  expect_identical(node$checkpoint, "invalid")
  expect_true(node$not_sent)
  expect_length(node$state, 0L)
  expect_identical(node$input$segments[[1]]$content, "replacement")

  # Browse to B and back with the keyboard; the app recovers (fault cleared).
  set_fault(app, "none")
  sibling_key(app, "Previous")
  app$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  app$wait_for_idle()
  expect_identical(notices(app), 0L)
  app$wait_for_js(editable)
  expect_identical(occurrences(app, "replacement"), 0L)
  expect_identical(counter(app, "restore_calls"), "2")
  expect_identical(parsed()$active_leaf, "n_0002")
  sibling_key(app, "Next")
  app$wait_for_js(
    "document.querySelectorAll('.shiny-chat-message-not-sent').length === 1"
  )
  app$wait_for_idle()
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_identical(counter(app, "restore_calls"), "2")
  expect_identical(counter(app, "provider_calls"), "2")
  selected <- parsed()
  expect_identical(selected$active_leaf, "n_0003")
  expect_identical(selected$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(selected$nodes$n_0002, healthy$nodes$n_0002)
  app$stop()
  on_disk <- bytes()

  # A fresh browser reloads the not-sent selection.
  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(fresh, healthy$id)
  fresh$wait_for_js(
    "document.querySelectorAll('.shiny-chat-message-not-sent').length === 1"
  )
  fresh$wait_for_idle()
  expect_identical(occurrences(fresh, "replacement"), 1L)
  expect_identical(notices(fresh), 1L)
  expect_identical(counter(fresh, "restore_calls"), "0")
  expect_identical(counter(fresh, "provider_calls"), "0")
  fresh$wait_for_js(read_only)
  expect_true(fresh$get_js(
    "document.querySelector('#chat .shiny-chat-sibling-nav span').textContent.trim() === '2 / 2'"
  ))
  expect_identical(bytes(), on_disk)

  sibling_key(fresh, "Previous")
  fresh$wait_for_js(sprintf("%s.includes('echo: second')", log_text))
  fresh$wait_for_idle()
  expect_identical(counter(fresh, "restore_calls"), "1")
  expect_identical(notices(fresh), 0L)
  fresh$wait_for_js(editable)
  sibling_key(fresh, "Next")
  fresh$wait_for_js(
    "document.querySelectorAll('.shiny-chat-message-not-sent').length === 1"
  )
  fresh$wait_for_idle()
  expect_identical(counter(fresh, "restore_calls"), "1")
  expect_identical(counter(fresh, "provider_calls"), "0")
  fresh$stop()
  final <- parsed()
  expect_identical(final$active_leaf, "n_0003")
  expect_identical(final$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(final$nodes$n_0002, healthy$nodes$n_0002)
})

# Real Chrome proof that Retry recovers a not-sent position (FB5).
fb5_check_file <- function(final, healthy, failed_ids, retried, attachment) {
  # Original descendants and every failed attempt are preserved.
  expect_identical(final$nodes$n_0002, healthy$nodes$n_0002)
  expect_identical(final$active_leaf, retried)
  expect_identical(final$nodes$n_0001$selected_child, retried)
  expect_identical(
    final$nodes$n_0001$children[seq_len(length(failed_ids) + 1L)],
    as.list(c("n_0002", failed_ids))
  )
  for (id in failed_ids) {
    node <- final$nodes[[id]]
    expect_identical(node$status, "error")
    expect_identical(node$checkpoint, "invalid")
    expect_true(node$not_sent)
    expect_length(node$state, 0L)
    expect_identical(node$input$attachments[[1]]$name, attachment)
  }
  node <- final$nodes[[retried]]
  expect_identical(node$status, "ok")
  expect_identical(node$checkpoint, "valid")
  expect_identical(node$input$segments[[1]]$content, "replacement")
  expect_identical(node$input$attachments[[1]]$name, attachment)
  expect_identical(
    node$input$attachments,
    final$nodes[[failed_ids[[1]]]]$input$attachments
  )
}

test_that("browser Retry recovers a callback failure after keyboard browse and reload", {
  skip_if_shinytest2_unavailable()
  fa_browser_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()

  # The callback throws: B' is shown once and offers Retry while read-only.
  set_fault(app, "throw")
  edit_last(app, "replacement", attach = "draft.txt")
  not_sent_shown(app)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_identical(counter(app, "provider_calls"), "2")
  expect_identical(counter(app, "restore_calls"), "1")
  app$wait_for_js(read_only)
  expect_true(app$get_js(
    "document.querySelector('.shiny-chat-readonly-message').textContent.includes('This message was not sent')"
  ))
  expect_true(has_retry(app))
  failed <- parsed()
  expect_identical(failed$active_leaf, "n_0003")
  expect_true(failed$nodes$n_0003$not_sent)
  expect_identical(
    failed$nodes$n_0003$input$attachments[[1]]$name,
    "draft.txt"
  )
  expect_length(failed$nodes$n_0003$state, 0L)

  # Keyboard Prev to the original B with the callback still broken, then Next.
  sibling_key(app, "Previous")
  settled(app, "echo: second")
  expect_identical(notices(app), 0L)
  expect_identical(counter(app, "restore_calls"), "2")
  sibling_key(app, "Next")
  not_sent_shown(app)
  expect_identical(counter(app, "restore_calls"), "2")
  expect_identical(counter(app, "provider_calls"), "2")
  expect_true(has_retry(app))
  browsed <- parsed()
  expect_identical(browsed$active_leaf, "n_0003")
  expect_identical(browsed$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(browsed$nodes$n_0002, healthy$nodes$n_0002)
  app$stop()

  # A fresh browser reloads B' (the app is healthy again): nothing is called.
  reloaded_bytes <- bytes()
  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_identical(occurrences(fresh, "replacement"), 1L)
  expect_identical(counter(fresh, "restore_calls"), "0")
  expect_identical(counter(fresh, "provider_calls"), "0")
  fresh$wait_for_js(read_only)
  expect_true(has_retry(fresh))
  expect_identical(bytes(), reloaded_bytes)

  # A refused Edit of the not-sent row keeps the draft text and attachment.
  before <- bytes()
  fresh$run_js(
    "
    window.sendInput = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (key, value, options) => {
      if (key === 'chat_message_edit') window.heldEdit = value;
      else sendInput(key, value, options);
    };
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    "
  )
  fresh$run_js(
    "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
  )
  fresh$wait_for_js(
    "document.querySelector('.shiny-chat-edit-box [role=textbox]') !== null"
  )
  fresh$run_js(
    "
    window.editBox = () => document.querySelector('.shiny-chat-edit-box');
    window.editor = () => editBox()?.querySelector('[role=textbox]');
    editor().focus();
    document.execCommand('insertText', false, ' again');
    window.draft = editor().textContent;
    "
  )
  attach_to_editor(fresh, "extra.txt")
  fresh$run_js(
    "editBox().querySelector('button[aria-label=\"Save and resend\"]').click()"
  )
  fresh$wait_for_js("typeof heldEdit !== 'undefined'")
  fresh$run_js(
    "
    window.firstRequest = heldEdit.requestId;
    sendInput('chat_message_edit', {...heldEdit, attachments: heldEdit.attachments.map(a => ({...a, mime: 'text/markdown'}))}, {priority: 'event'});
    "
  )
  fresh$wait_for_js(
    "actions.some(x => x.type === 'history_transition_complete' && x.requestId === heldEdit.requestId)"
  )
  expect_true(fresh$get_js(
    "editBox() !== null && editor().textContent === draft && editBox().textContent.includes('extra.txt')"
  ))
  expect_identical(bytes(), before)
  expect_identical(counter(fresh, "provider_calls"), "0")
  fresh$run_js(
    "document.querySelector('.shiny-chat-edit-cancel-outside').click()"
  )
  fresh$wait_for_js("document.querySelector('.shiny-chat-edit-box') === null")

  # Retry streams B'' from the stored input and attachment.
  click_retry(fresh)
  settled(fresh, "echo: replacement")
  expect_identical(counter(fresh, "provider_calls"), "1")
  expect_identical(counter(fresh, "restore_calls"), "1")
  expect_identical(notices(fresh), 0L)
  fresh$wait_for_js(editable)
  expect_true(app_text_has_sibling(fresh, "3 / 3"))
  fresh$stop()
  final <- parsed()
  fb5_check_file(final, healthy, "n_0003", "n_0004", "draft.txt")
})

test_that("browser Retry recovers a narrow model fault", {
  skip_if_shinytest2_unavailable()
  fa_browser_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()
  set_fault(app, "narrow")
  edit_last(app, "replacement", attach = "draft.txt")
  not_sent_shown(app)
  expect_identical(counter(app, "provider_calls"), "2")
  app$wait_for_js(read_only)
  expect_true(has_retry(app))
  failed <- parsed()
  expect_length(failed$nodes$n_0003$state, 0L)

  # The reader is healthy again (fault cleared); browse Prev and Next by key.
  set_fault(app, "none")
  sibling_key(app, "Previous")
  settled(app, "echo: second")
  sibling_key(app, "Next")
  not_sent_shown(app)
  app$stop()

  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_identical(counter(fresh, "provider_calls"), "0")
  expect_identical(counter(fresh, "restore_calls"), "0")
  click_retry(fresh)
  settled(fresh, "echo: replacement")
  expect_identical(counter(fresh, "provider_calls"), "1")
  fresh$stop()
  fb5_check_file(parsed(), healthy, "n_0003", "n_0004", "draft.txt")
})

test_that("browser Retry recovers after two failed siblings", {
  skip_if_shinytest2_unavailable()
  fa_browser_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()
  set_fault(app, "throw")
  edit_last(app, "replacement", attach = "draft.txt")
  not_sent_shown(app)
  first_failed <- parsed()

  # The callback is still broken: Retry creates a second failed sibling.
  click_retry(app)
  # Flake fix: the old single wait read the sibling counter off a nav that
  # did not exist yet. Wait for the nav to exist and for the retry's own
  # restore to settle on the server (restore_calls) before reading it.
  app$wait_for_js(
    "document.querySelector('#chat .shiny-chat-sibling-nav span') !== null"
  )
  app$wait_for_js(
    "document.getElementById('restore_calls').textContent === '2'"
  )
  app$wait_for_js(
    "document.querySelector('#chat .shiny-chat-sibling-nav span').textContent.trim() === '3 / 3'"
  )
  app$wait_for_idle()
  not_sent_shown(app)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_identical(counter(app, "provider_calls"), "2")
  expect_identical(counter(app, "restore_calls"), "2")
  app$wait_for_js(read_only)
  expect_true(has_retry(app))
  twice <- parsed()
  expect_identical(
    twice$nodes$n_0001$children,
    list("n_0002", "n_0003", "n_0004")
  )
  expect_identical(twice$nodes$n_0003, first_failed$nodes$n_0003)

  # Fix the app: the third attempt streams.
  set_fault(app, "none")
  click_retry(app)
  settled(app, "echo: replacement")
  app$wait_for_js(editable)
  expect_identical(counter(app, "provider_calls"), "3")
  expect_true(app_text_has_sibling(app, "4 / 4"))
  app$stop()
  final <- parsed()
  expect_identical(
    final$nodes$n_0001$children,
    list("n_0002", "n_0003", "n_0004", "n_0005")
  )
  expect_identical(final$nodes$n_0003, twice$nodes$n_0003)
  expect_identical(final$nodes$n_0004, twice$nodes$n_0004)
  fb5_check_file(final, healthy, c("n_0003", "n_0004"), "n_0005", "draft.txt")
})

# A failed projection send never reaches the browser, so the same-session
# transcript cannot show the retained row; the proof is on disk (the staged
# attempt is kept as a not-sent position, not rolled back) and in a fresh
# browser, whose reload displays it and whose Retry recovers it.
test_that("browser Retry recovers a failed projection send after reload", {
  skip_if_shinytest2_unavailable()
  fa_browser_setup()
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()

  set_fault(app, "projection")
  edit_last(app, "replacement")
  # The edit completes without a projection. The wire never replaced the
  # row, so the transcript keeps the original branch; the failed request
  # still settles the client (composer read-only, recovery through the
  # valid parent) and the editor keeps the user's draft for a re-save.
  app$wait_for_js(read_only)
  app$wait_for_idle()
  expect_identical(counter(app, "provider_calls"), "2")
  expect_identical(counter(app, "restore_calls"), "0")
  expect_identical(occurrences(app, "echo: replacement"), 0L)
  expect_true(app$get_js(
    "document.querySelector('.shiny-chat-edit-box') !== null && document.querySelector('.shiny-chat-edit-box [role=textbox]').textContent === 'replacement'"
  ))

  # The staged attempt is retained on disk, not rolled back to the branch.
  failed <- parsed()
  expect_identical(failed$active_leaf, "n_0003")
  node <- failed$nodes$n_0003
  expect_identical(node$status, "error")
  expect_identical(node$checkpoint, "invalid")
  expect_true(node$not_sent)
  expect_length(node$state, 0L)
  expect_identical(node$input$segments[[1]]$content, "replacement")
  expect_identical(failed$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(failed$nodes$n_0002, healthy$nodes$n_0002)
  app$stop()
  on_disk <- bytes()

  # A fresh browser reloads the retained not-sent selection.
  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_identical(occurrences(fresh, "replacement"), 1L)
  expect_identical(counter(fresh, "restore_calls"), "0")
  expect_identical(counter(fresh, "provider_calls"), "0")
  fresh$wait_for_js(read_only)
  expect_true(has_retry(fresh))
  expect_identical(bytes(), on_disk)

  # Retry recovers: a valid sibling streams from the stored input.
  click_retry(fresh)
  settled(fresh, "echo: replacement")
  expect_identical(counter(fresh, "provider_calls"), "1")
  expect_identical(counter(fresh, "restore_calls"), "1")
  expect_identical(notices(fresh), 0L)
  fresh$wait_for_js(editable)
  expect_true(app_text_has_sibling(fresh, "3 / 3"))
  fresh$stop()
  final <- parsed()
  expect_identical(final$active_leaf, "n_0004")
  expect_identical(
    final$nodes$n_0001$children,
    list("n_0002", "n_0003", "n_0004")
  )
  expect_identical(final$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(final$nodes$n_0004$status, "ok")
  expect_identical(final$nodes$n_0004$checkpoint, "valid")
  expect_identical(
    final$nodes$n_0004$input$segments[[1]]$content,
    "replacement"
  )
})
