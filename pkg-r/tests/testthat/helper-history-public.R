# Shared driver for the public end-to-end history tests: the chain in
# test-chat_history_public_browser.R and the per-producer proofs that build on
# it. Everything here goes through public surfaces only: real paparazzi
# keyboard and pointer actions, `Shiny.setInputValue()` for unbound app-level
# test controls, and the stored record parsed from SHINYCHAT_HISTORY_TEST_DIR.

pub_composer <- "document.querySelector('#chat [role=textbox]')"
# Null-safe: waits poll it while a navigated page is still loading.
pub_log_text <- "(document.querySelector('#chat [role=log]')?.textContent ?? '')"

pub_wait_for <- function(page, js, timeout = 15000) {
  paparazzi::pz_wait_for_js(page, js, timeout = timeout / 1000)
}

pub_wait_idle <- function(page) {
  paparazzi::pz_wait_for_shiny_idle(page)
}

# Composer unlocked: the first history_update has been applied.
pub_wait_unlocked <- function(page) {
  pub_wait_for(
    page,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === null")
  )
}

# Type `text` into the composer and press Enter; waits for the echo.
pub_send <- function(page, text) {
  page |>
    history_pz_enter(text) |>
    pub_wait_settled(paste0("echo: ", text))
}

# The transcript shows `text` and the response has fully settled.
pub_wait_settled <- function(page, text) {
  page |>
    history_pz_expect_log(text) |>
    pub_wait_idle() |>
    pub_wait_unlocked_or_readonly()
}

# A settled page is either writable or showing the read-only block.
pub_wait_unlocked_or_readonly <- function(page) {
  pub_wait_for(
    page,
    paste0(
      "document.querySelector('#chat .shiny-chat-readonly-message') !== null || ",
      pub_composer,
      "?.getAttribute('aria-readonly') === null"
    )
  )
}

# The first line of each message: a user message that has siblings also
# carries its sibling control's text.
pub_messages <- function(page) {
  unlist(
    paparazzi::pz_evaluate(
      page,
      "Array.from(document.querySelectorAll('#chat [role=log]')[0].children, el => el.innerText.split('\\n')[0].trim())"
    ),
    use.names = FALSE
  )
}

pub_output <- function(page, id) {
  paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.getElementById(%s).textContent",
      jsonlite::toJSON(id, auto_unbox = TRUE)
    )
  )
}

# Reload the tab and wait for the new page's Shiny session. Callers assign the
# returned page context.
pub_reload <- function(page) {
  paparazzi::pz_nav_reload(page)
}

# Record `shiny:message` chat actions on the current page (installed again
# after each reload, since a reload discards the page's JavaScript).
pub_track_actions <- function(page) {
  paparazzi::pz_evaluate(
    page,
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    "
  )
}

pub_set_fault <- function(page, mode) {
  paparazzi::pz_evaluate(
    page,
    sprintf("Shiny.setInputValue('fault', '%s')", mode)
  )
  pub_wait_for(
    page,
    sprintf("document.getElementById('fault_mode').textContent === '%s'", mode)
  )
  pub_wait_idle(page)
}

# Edit the last user message: open the editor, replace its text, and click
# Save and resend.
pub_edit_last <- function(page, text) {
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
    paparazzi::pz_act_type(text) |>
    paparazzi::pz_act_click('#chat button[aria-label="Save and resend"]')
}

# Operate a sibling button from the keyboard: focus it, then press Enter.
pub_sibling_key <- function(page, label) {
  selector <- sprintf("#chat button[aria-label=\"%s version\"]", label)
  pub_wait_for(
    page,
    sprintf(
      "document.querySelector('%s') && !document.querySelector('%s').disabled",
      selector,
      selector
    )
  )
  paparazzi::pz_act_focus(page, selector)
  expect_true(paparazzi::pz_evaluate(
    page,
    sprintf("document.activeElement === document.querySelector('%s')", selector)
  ))
  paparazzi::pz_act_press(page, "Enter")
}

# The `n / m` label of the sibling control on the latest user message.
pub_sibling_label <- function(page) {
  paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat .shiny-chat-sibling-nav span')?.textContent.trim() ?? null"
  )
}

pub_wait_sibling_label <- function(page, label) {
  pub_wait_for(
    page,
    sprintf(
      "document.querySelector('#chat .shiny-chat-sibling-nav span')?.textContent.trim() === '%s'",
      label
    )
  )
}

pub_not_sent_count <- function(page) {
  paparazzi::pz_evaluate(
    page,
    "document.querySelectorAll('.shiny-chat-message-not-sent').length"
  )
}

pub_wait_not_sent <- function(page, count = 1L) {
  pub_wait_for(
    page,
    sprintf(
      "document.querySelectorAll('.shiny-chat-message-not-sent').length === %d",
      count
    )
  )
  pub_wait_idle(page)
}

pub_has_button <- function(page, label) {
  paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.querySelector('#chat button[aria-label=\"%s\"]') !== null",
      label
    )
  )
}

pub_click_button <- function(page, label) {
  pub_wait_for(
    page,
    sprintf(
      "document.querySelector('#chat button[aria-label=\"%s\"]') !== null",
      label
    )
  )
  paparazzi::pz_act_click(
    page,
    sprintf("#chat button[aria-label=\"%s\"]", label)
  )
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
  skip_if_paparazzi_unavailable()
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
