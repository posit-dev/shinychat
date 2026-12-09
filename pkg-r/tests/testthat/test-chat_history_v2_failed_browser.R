# Browser helpers shared by the FA6 and FB5 proofs, driven through paparazzi.
# `history_dir` is where the app under test stores its record; `files_dir`
# holds the attachments the editor uploads. Raw JavaScript is reserved for
# Shiny wire interception and unbound inputs.
fa_browser_helpers <- function(history_dir, files_dir) {
  box <- "#chat [role=textbox]"
  retry_button <- '#chat button[aria-label="Retry message"]'
  sibling_nav <- paparazzi::pz_loc(
    "#chat .shiny-chat-sibling-nav span",
    which = "first"
  )
  not_sent <- ".shiny-chat-message-not-sent"
  readonly_message <- "#chat .shiny-chat-readonly-message"

  ready <- function(page) {
    paparazzi::pz_expect_js(
      page,
      "el => el.getAttribute('aria-readonly') === null",
      target = box
    )
  }
  submit <- function(page, text) {
    history_pz_submit(page, text)
  }
  set_fault <- function(page, mode) {
    paparazzi::pz_evaluate(
      page,
      sprintf("Shiny.setInputValue('fault', '%s')", mode)
    )
    page |>
      paparazzi::pz_expect_shiny_value(
        mode,
        output = "fault_mode",
        compare = identical
      ) |>
      paparazzi::pz_wait_for_shiny_idle()
  }
  attach_to_editor <- function(page, name) {
    path <- file.path(files_dir, name)
    writeBin(charToRaw("hello attachment"), path)
    page |>
      paparazzi::pz_set_files(
        path,
        target = ".shiny-chat-edit-box input[type=file]"
      ) |>
      paparazzi::pz_expect_text(
        paparazzi::pz_regex(name, fixed = TRUE),
        target = ".shiny-chat-edit-box"
      )
  }
  edit_last <- function(page, text, attach = NULL) {
    user_message <- paparazzi::pz_loc(
      "#chat .shiny-chat-user-message",
      which = "last"
    )
    edit_button <- paparazzi::pz_loc(
      "button[aria-label='Edit message']",
      within = user_message
    )
    edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"
    page |>
      paparazzi::pz_act_hover(user_message) |>
      paparazzi::pz_act_click(edit_button) |>
      paparazzi::pz_expect_visible(edit_box) |>
      paparazzi::pz_act_click(edit_box) |>
      paparazzi::pz_act_press("Mod+a") |>
      paparazzi::pz_act_type(text)
    if (!is.null(attach)) {
      attach_to_editor(page, attach)
    }
    paparazzi::pz_act_click(page, '#chat button[aria-label="Save and resend"]')
  }
  click_retry <- function(page) {
    page |>
      paparazzi::pz_expect_exists(retry_button) |>
      paparazzi::pz_act_click(retry_button)
  }
  expect_sibling <- function(page, label) {
    paparazzi::pz_expect_js(
      page,
      sprintf("el => el.textContent.trim() === '%s'", label),
      target = sibling_nav
    )
  }
  expect_retry <- function(page) {
    paparazzi::pz_expect_exists(page, retry_button)
  }
  # Wait for `count` not-sent notices and for the app to go idle.
  not_sent_shown <- function(page, count = 1L) {
    page |>
      paparazzi::pz_expect_count(count, target = not_sent) |>
      paparazzi::pz_wait_for_shiny_idle()
  }
  settled <- function(page, text) {
    page |>
      history_pz_expect_log(text) |>
      paparazzi::pz_wait_for_shiny_idle()
  }
  # Sibling navigation is operated from the keyboard: focus, then Enter.
  sibling_key <- function(page, label) {
    button <- sprintf('#chat button[aria-label="%s version"]', label)
    page |>
      paparazzi::pz_expect_enabled(button) |>
      paparazzi::pz_act_focus(button) |>
      paparazzi::pz_expect_focused(button) |>
      paparazzi::pz_act_press("Enter")
  }
  expect_read_only <- function(page) {
    paparazzi::pz_expect_exists(page, readonly_message)
  }
  expect_editable <- function(page) {
    paparazzi::pz_expect_count(page, 0L, target = readonly_message)
  }
  occurrences <- function(page, text) {
    as.integer(paparazzi::pz_evaluate(
      page,
      sprintf(
        "document.querySelector('#chat [role=log]').textContent.split(%s).length - 1",
        jsonlite::toJSON(text, auto_unbox = TRUE)
      )
    ))
  }
  notices <- function(page) {
    paparazzi::pz_get_count(page, target = not_sent)
  }
  file <- function() {
    list.files(history_dir, "\\.json$", recursive = TRUE, full.names = TRUE)
  }
  parsed <- function() {
    expect_length(file(), 1L)
    jsonlite::fromJSON(file(), simplifyVector = FALSE)
  }
  bytes <- function() readBin(file(), "raw", n = file.info(file())$size)
  expect_counter <- function(page, output, value) {
    paparazzi::pz_expect_shiny_value(
      page,
      value,
      output = output,
      compare = identical
    )
  }

  as.list(environment())
}

fa_browser_setup <- function(env = parent.frame()) {
  history_dir <- withr::local_tempdir(.local_envir = env)
  files_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh page reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )
  list2env(fa_browser_helpers(history_dir, files_dir), envir = env)
  env$history_dir <- history_dir
  env$app_dir <- test_path("apps/history-v2-failed")
  invisible(env)
}

# Real Chrome proof for faithful not-sent positions (FA6).
test_that("browser browses and reloads a not-sent position by keyboard", {
  fa_browser_setup()

  app <- history_pz_open(app_dir)
  ready(app)
  submit(app, "first")
  submit(app, "second")
  expect_counter(app, "provider_calls", "2")
  healthy <- parsed()

  # Edit B with the narrow fault: B' shows once, with the not-sent notice.
  set_fault(app, "narrow")
  edit_last(app, "replacement")
  not_sent_shown(app)
  expect_identical(notices(app), 1L)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_identical(occurrences(app, "echo: replacement"), 0L)
  expect_counter(app, "provider_calls", "2")
  expect_counter(app, "restore_calls", "1")
  expect_sibling(app, "2 / 2")
  expect_read_only(app)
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
  settled(app, "echo: second")
  expect_identical(notices(app), 0L)
  expect_editable(app)
  expect_identical(occurrences(app, "replacement"), 0L)
  expect_counter(app, "restore_calls", "2")
  expect_identical(parsed()$active_leaf, "n_0002")
  sibling_key(app, "Next")
  not_sent_shown(app)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_counter(app, "restore_calls", "2")
  expect_counter(app, "provider_calls", "2")
  selected <- parsed()
  expect_identical(selected$active_leaf, "n_0003")
  expect_identical(selected$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(selected$nodes$n_0002, healthy$nodes$n_0002)
  paparazzi::pz_close(app)
  on_disk <- bytes()

  # A fresh browser reloads the not-sent selection.
  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_identical(occurrences(fresh, "replacement"), 1L)
  expect_identical(notices(fresh), 1L)
  expect_counter(fresh, "restore_calls", "0")
  expect_counter(fresh, "provider_calls", "0")
  expect_read_only(fresh)
  expect_sibling(fresh, "2 / 2")
  expect_identical(bytes(), on_disk)

  sibling_key(fresh, "Previous")
  settled(fresh, "echo: second")
  expect_counter(fresh, "restore_calls", "1")
  expect_identical(notices(fresh), 0L)
  expect_editable(fresh)
  sibling_key(fresh, "Next")
  not_sent_shown(fresh)
  expect_counter(fresh, "restore_calls", "1")
  expect_counter(fresh, "provider_calls", "0")
  paparazzi::pz_close(fresh)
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
  fa_browser_setup()
  app <- history_pz_open(app_dir)
  ready(app)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()

  # The callback throws: B' is shown once and offers Retry while read-only.
  set_fault(app, "throw")
  edit_last(app, "replacement", attach = "draft.txt")
  not_sent_shown(app)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_counter(app, "provider_calls", "2")
  expect_counter(app, "restore_calls", "1")
  expect_read_only(app)
  paparazzi::pz_expect_text(
    app,
    paparazzi::pz_regex("This message was not sent", fixed = TRUE),
    target = ".shiny-chat-readonly-message"
  )
  expect_retry(app)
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
  expect_counter(app, "restore_calls", "2")
  sibling_key(app, "Next")
  not_sent_shown(app)
  expect_counter(app, "restore_calls", "2")
  expect_counter(app, "provider_calls", "2")
  expect_retry(app)
  browsed <- parsed()
  expect_identical(browsed$active_leaf, "n_0003")
  expect_identical(browsed$nodes$n_0003, failed$nodes$n_0003)
  expect_identical(browsed$nodes$n_0002, healthy$nodes$n_0002)
  paparazzi::pz_close(app)

  # A fresh browser reloads B' (the app is healthy again): nothing is called.
  reloaded_bytes <- bytes()
  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_identical(occurrences(fresh, "replacement"), 1L)
  expect_counter(fresh, "restore_calls", "0")
  expect_counter(fresh, "provider_calls", "0")
  expect_read_only(fresh)
  expect_retry(fresh)
  expect_identical(bytes(), reloaded_bytes)

  # A refused Edit of the not-sent row keeps the draft text and attachment.
  before <- bytes()
  paparazzi::pz_evaluate(
    fresh,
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
  user_message <- paparazzi::pz_loc(
    "#chat .shiny-chat-user-message",
    which = "last"
  )
  edit_box <- ".shiny-chat-edit-box"
  editor <- ".shiny-chat-edit-box [role=textbox]"
  fresh |>
    paparazzi::pz_act_hover(user_message) |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      "button[aria-label='Edit message']",
      within = user_message
    )) |>
    paparazzi::pz_expect_visible(editor) |>
    paparazzi::pz_act_click(editor) |>
    paparazzi::pz_act_press("End") |>
    paparazzi::pz_act_type(" again")
  paparazzi::pz_evaluate(
    fresh,
    "
    window.editBox = () => document.querySelector('.shiny-chat-edit-box');
    window.editor = () => editBox()?.querySelector('[role=textbox]');
    window.draft = editor().textContent;
    "
  )
  attach_to_editor(fresh, "extra.txt")
  fresh |>
    paparazzi::pz_act_click(
      '.shiny-chat-edit-box button[aria-label="Save and resend"]'
    ) |>
    paparazzi::pz_wait_for_js("typeof heldEdit !== 'undefined'")
  paparazzi::pz_evaluate(
    fresh,
    "
    window.firstRequest = heldEdit.requestId;
    sendInput('chat_message_edit', {...heldEdit, attachments: heldEdit.attachments.map(a => ({...a, mime: 'text/markdown'}))}, {priority: 'event'});
    "
  )
  paparazzi::pz_wait_for_js(
    fresh,
    "actions.some(x => x.type === 'history_transition_complete' && x.requestId === heldEdit.requestId)"
  )
  fresh |>
    paparazzi::pz_expect_count(1L, target = edit_box) |>
    paparazzi::pz_expect_js(
      "el => el.textContent === window.draft",
      target = editor
    ) |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("extra.txt", fixed = TRUE),
      target = edit_box
    )
  expect_identical(bytes(), before)
  expect_counter(fresh, "provider_calls", "0")
  fresh |>
    paparazzi::pz_act_click(".shiny-chat-edit-cancel-outside") |>
    paparazzi::pz_expect_count(0L, target = edit_box)

  # Retry streams B'' from the stored input and attachment.
  click_retry(fresh)
  settled(fresh, "echo: replacement")
  expect_counter(fresh, "provider_calls", "1")
  expect_counter(fresh, "restore_calls", "1")
  expect_identical(notices(fresh), 0L)
  expect_editable(fresh)
  expect_sibling(fresh, "3 / 3")
  paparazzi::pz_close(fresh)
  final <- parsed()
  fb5_check_file(final, healthy, "n_0003", "n_0004", "draft.txt")
})

test_that("browser Retry recovers a narrow model fault", {
  fa_browser_setup()
  app <- history_pz_open(app_dir)
  ready(app)
  submit(app, "first")
  submit(app, "second")
  healthy <- parsed()
  set_fault(app, "narrow")
  edit_last(app, "replacement", attach = "draft.txt")
  not_sent_shown(app)
  expect_counter(app, "provider_calls", "2")
  expect_read_only(app)
  expect_retry(app)
  failed <- parsed()
  expect_length(failed$nodes$n_0003$state, 0L)

  # The reader is healthy again (fault cleared); browse Prev and Next by key.
  set_fault(app, "none")
  sibling_key(app, "Previous")
  settled(app, "echo: second")
  sibling_key(app, "Next")
  not_sent_shown(app)
  paparazzi::pz_close(app)

  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- open_conversation(fresh, healthy$id)
  not_sent_shown(fresh)
  expect_counter(fresh, "provider_calls", "0")
  expect_counter(fresh, "restore_calls", "0")
  click_retry(fresh)
  settled(fresh, "echo: replacement")
  expect_counter(fresh, "provider_calls", "1")
  paparazzi::pz_close(fresh)
  fb5_check_file(parsed(), healthy, "n_0003", "n_0004", "draft.txt")
})

test_that("browser Retry recovers after two failed siblings", {
  fa_browser_setup()
  app <- history_pz_open(app_dir)
  ready(app)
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
  paparazzi::pz_expect_exists(app, "#chat .shiny-chat-sibling-nav span")
  expect_counter(app, "restore_calls", "2")
  expect_sibling(app, "3 / 3")
  paparazzi::pz_wait_for_shiny_idle(app)
  not_sent_shown(app)
  expect_identical(occurrences(app, "replacement"), 1L)
  expect_counter(app, "provider_calls", "2")
  expect_counter(app, "restore_calls", "2")
  expect_read_only(app)
  expect_retry(app)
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
  expect_editable(app)
  expect_counter(app, "provider_calls", "3")
  expect_sibling(app, "4 / 4")
  paparazzi::pz_close(app)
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
