# Real-Chrome checks for the chat_ui() history mark, using paparazzi.
#
# - apps/append-user-msg is hand-built (observeEvent + chat_append) and
#   passes history = FALSE to chat_ui(): its composer must accept a typed
#   message right after load, with no history server coming to unlock it.
# - apps/history-off-echo pairs a default (marked) chat_ui() with a
#   chat_server(..., history = FALSE): the startup history_update must
#   unlock the composer and the echo client must answer.
#
# While the history mark is unreleased, the send button keeps its native
# `disabled` attribute even with text staged in the composer (an empty
# composer always shows a disabled send button), so the unlock check
# stages text first.
#
# Typing is real keyboard input, not injected DOM edits, so in the marked
# scenario the text is staged only after the startup history_update has
# cleared the composer's aria-readonly attribute: a locked composer
# filters every doc-changing editor transaction, so keystrokes cannot
# stage text there the way the old execCommand() injection could.

# Stage `text` in the composer without submitting (the shared helper's
# history_pz_enter() types and submits in one step).
chat_ui_stage <- function(page, text) {
  page |>
    paparazzi::pz_act_click("#chat [role=textbox]") |>
    paparazzi::pz_act_press("Mod+a") |>
    paparazzi::pz_act_type(text)
}

send_button_target <- '#chat button[aria-label="Send message"]'

# With text staged, the send button is disabled while the history mark is
# waiting for its startup history_update, and enabled once the composer is
# unlocked.
expect_send_button_unlocked <- function(page) {
  page |>
    paparazzi::pz_expect_js("el => !el.disabled", target = send_button_target)
  expect_true(paparazzi::pz_evaluate(
    page,
    sprintf(
      "(() => { const button = document.querySelector(%s); return button !== null && !button.disabled; })()",
      jsonlite::toJSON(send_button_target, auto_unbox = TRUE)
    )
  ))
}

expect_log_includes <- function(page, text) {
  page |>
    paparazzi::pz_expect_js(
      sprintf(
        "el => el.textContent.includes(%s)",
        jsonlite::toJSON(text, auto_unbox = TRUE)
      ),
      target = "#chat [role=log]"
    )
  expect_true(paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes(%s)",
      jsonlite::toJSON(text, auto_unbox = TRUE)
    )
  ))
}

submit_and_expect_reply <- function(page, text, reply = NULL) {
  chat_ui_stage(page, text)
  expect_send_button_unlocked(page)
  page |> paparazzi::pz_act_press("Enter")
  expect_log_includes(page, text)
  if (!is.null(reply)) {
    expect_log_includes(page, reply)
  }
  page |> paparazzi::pz_wait_for_shiny_idle()
}

test_that("history-off chat_ui() accepts a typed message right after load", {
  page <- history_pz_open(test_path("apps/append-user-msg"))

  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=textbox]') !== null"
    )
  # No history server is coming for this hand-built chat: the composer
  # must be unlocked without waiting for any history_update.
  submit_and_expect_reply(page, "typed right after load")
})

test_that("history-off chat_server() unlocks a marked chat at startup", {
  skip_if_not_installed("ellmer")

  page <- history_pz_open(
    test_path("apps/history-off-echo"),
    envvars = c(
      SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
        "helper-deterministic-chat.R"
      ))
    )
  )

  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=textbox]') !== null"
    )
  # chat_ui() is marked (history defaults to TRUE), so the composer starts
  # locked; the history-off chat_server()'s startup history_update must
  # release it as soon as the app connects.
  page |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
    )
  submit_and_expect_reply(page, "hello", reply = "echo: hello")
})
