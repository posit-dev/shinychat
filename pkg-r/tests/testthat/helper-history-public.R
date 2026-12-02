# Shared driver for the public end-to-end history tests (a1ds): the chain in
# test-chat_history_public_browser.R and the per-producer proofs that build on
# it. Everything here goes through public surfaces only: real keyboard
# events, button clicks, `Shiny.setInputValue()` for app-level controls, and
# the stored record parsed from SHINYCHAT_HISTORY_TEST_DIR.
#
# shinytest2 0.5.1 pitfalls (see test-chat_history_v2_bookmark_browser.R):
# `AppDriver$new()` has no URL argument; after a page reload the tracer is
# not re-injected, so `app$wait_for_idle()` and `app$get_value()` must not be
# used past a reload. This driver therefore reads outputs from the DOM and
# waits on the `shiny-busy` class, which work before and after a reload.

pub_composer <- "document.querySelector('#chat [role=textbox]')"
# Null-safe: waits poll it while a navigated page is still loading.
pub_log_text <- "(document.querySelector('#chat [role=log]')?.textContent ?? '')"

pub_wait_for <- function(app, js, timeout = 15000) {
  app$wait_for_js(js, timeout = timeout)
}

pub_wait_idle <- function(app) {
  pub_wait_for(
    app,
    "!document.documentElement.classList.contains('shiny-busy')"
  )
}

# Composer unlocked: the first history_update has been applied.
pub_wait_unlocked <- function(app) {
  pub_wait_for(
    app,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === null")
  )
}

pub_key <- function(app, type, key, code, vk, text = NULL) {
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

pub_press_enter <- function(app) {
  pub_key(app, "keyDown", "Enter", "Enter", 13L, text = "\r")
  pub_key(app, "keyUp", "Enter", "Enter", 13L)
}

# Type `text` into the composer and press Enter; waits for the echo.
pub_send <- function(app, text) {
  app$run_js(sprintf(
    "const box = %s; box.focus(); document.execCommand('insertText', false, %s);",
    pub_composer,
    jsonlite::toJSON(text, auto_unbox = TRUE)
  ))
  pub_press_enter(app)
  pub_wait_settled(app, paste0("echo: ", text))
}

# The transcript shows `text` and the response has fully settled.
pub_wait_settled <- function(app, text) {
  pub_wait_for(
    app,
    sprintf(
      "%s.includes(%s)",
      pub_log_text,
      jsonlite::toJSON(text, auto_unbox = TRUE)
    )
  )
  pub_wait_idle(app)
  pub_wait_unlocked_or_readonly(app)
}

# A settled page is either writable or showing the read-only block.
pub_wait_unlocked_or_readonly <- function(app) {
  pub_wait_for(
    app,
    paste0(
      "document.querySelector('#chat .shiny-chat-readonly-message') !== null || ",
      pub_composer,
      "?.getAttribute('aria-readonly') === null"
    )
  )
}

# The first line of each message: a user message that has siblings also
# carries its sibling control's text.
pub_messages <- function(app) {
  unlist(
    app$get_js(
      "Array.from(document.querySelectorAll('#chat [role=log]')[0].children, el => el.innerText.split('\\n')[0].trim())"
    ),
    use.names = FALSE
  )
}

pub_output <- function(app, id) {
  app$get_js(sprintf(
    "document.getElementById(%s).textContent",
    jsonlite::toJSON(id, auto_unbox = TRUE)
  ))
}

# Reload the tab with CDP `Page.reload` (the only navigation that also ends
# the outgoing Shiny session) and wait for the new page's session.
pub_reload <- function(app) {
  app$get_chromote_session()$Page$reload()
  pub_wait_for(
    app,
    "window.Shiny?.shinyapp?.isConnected() === true && document.querySelector('#chat [role=textbox]') !== null"
  )
}

# Record `shiny:message` chat actions on the current page (installed again
# after each reload, since a reload discards the page's JavaScript).
pub_track_actions <- function(app) {
  app$run_js(
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    "
  )
}

pub_set_fault <- function(app, mode) {
  app$run_js(sprintf("Shiny.setInputValue('fault', '%s')", mode))
  pub_wait_for(
    app,
    sprintf("document.getElementById('fault_mode').textContent === '%s'", mode)
  )
  pub_wait_idle(app)
}

# Edit the last user message: open the editor, replace its text, and click
# Save and resend.
pub_edit_last <- function(app, text) {
  app$run_js(
    "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
  )
  pub_wait_for(
    app,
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
    document.execCommand('insertText', false, %s);
  ",
    jsonlite::toJSON(text, auto_unbox = TRUE)
  ))
  app$run_js(
    "document.querySelector('#chat button[aria-label=\"Save and resend\"]').click()"
  )
}

# Operate a sibling button from the keyboard: focus it, then press Enter.
pub_sibling_key <- function(app, label) {
  selector <- sprintf("#chat button[aria-label=\"%s version\"]", label)
  pub_wait_for(
    app,
    sprintf(
      "document.querySelector('%s') && !document.querySelector('%s').disabled",
      selector,
      selector
    )
  )
  app$run_js(sprintf("document.querySelector('%s').focus()", selector))
  expect_true(app$get_js(sprintf(
    "document.activeElement === document.querySelector('%s')",
    selector
  )))
  pub_press_enter(app)
}

# The `n / m` label of the sibling control on the latest user message.
pub_sibling_label <- function(app) {
  app$get_js(
    "document.querySelector('#chat .shiny-chat-sibling-nav span')?.textContent.trim() ?? null"
  )
}

pub_wait_sibling_label <- function(app, label) {
  pub_wait_for(
    app,
    sprintf(
      "document.querySelector('#chat .shiny-chat-sibling-nav span')?.textContent.trim() === '%s'",
      label
    )
  )
}

pub_not_sent_count <- function(app) {
  app$get_js(
    "document.querySelectorAll('.shiny-chat-message-not-sent').length"
  )
}

pub_wait_not_sent <- function(app, count = 1L) {
  pub_wait_for(
    app,
    sprintf(
      "document.querySelectorAll('.shiny-chat-message-not-sent').length === %d",
      count
    )
  )
  pub_wait_idle(app)
}

pub_has_button <- function(app, label) {
  app$get_js(sprintf(
    "document.querySelector('#chat button[aria-label=\"%s\"]') !== null",
    label
  ))
}

pub_click_button <- function(app, label) {
  pub_wait_for(
    app,
    sprintf(
      "document.querySelector('#chat button[aria-label=\"%s\"]') !== null",
      label
    )
  )
  app$run_js(sprintf(
    "document.querySelector('#chat button[aria-label=\"%s\"]').click()",
    label
  ))
}

# The stored record under `history_dir`, parsed from its file. There is one
# conversation per store in these tests.
pub_record_files <- function(history_dir) {
  list.files(history_dir, "\\.json$", recursive = TRUE, full.names = TRUE)
}

pub_record <- function(history_dir) {
  files <- pub_record_files(history_dir)
  expect_length(files, 1L)
  jsonlite::read_json(files[[1]])
}

pub_record_bytes <- function(history_dir) {
  file <- pub_record_files(history_dir)[[1]]
  readBin(file, "raw", n = file.info(file)$size)
}

# Wait for the stored node to settle to a valid checkpoint (the exchange is
# written when the response ends, a beat after the page shows it).
pub_wait_for_node <- function(history_dir, node_id, checkpoint = "valid") {
  deadline <- Sys.time() + 15
  repeat {
    files <- pub_record_files(history_dir)
    if (length(files) == 1L) {
      record <- jsonlite::read_json(files[[1]])
      if (identical(record$nodes[[node_id]]$checkpoint, checkpoint)) {
        return(record)
      }
    }
    if (Sys.time() > deadline) {
      stop("Node did not reach checkpoint '", checkpoint, "': ", node_id)
    }
    Sys.sleep(0.05)
  }
}

# Environment shared by the apps: a fresh store directory and the
# deterministic client, with the restore mode left to the app's default
# unless given.
pub_setup <- function(restore_mode = NULL, env = parent.frame()) {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_RESTORE_MODE = restore_mode,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )
  history_dir
}
