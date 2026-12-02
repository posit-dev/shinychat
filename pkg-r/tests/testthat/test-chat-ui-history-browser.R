# S-7: browser checks for the chat_ui() history mark.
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

type_message <- function(app, text) {
  app$run_js(
    sprintf(
      paste(
        "const input = document.querySelector('#chat [role=\"textbox\"]');",
        "input.focus();",
        "document.execCommand('insertText', false, %s);",
        sep = "\n"
      ),
      jsonlite::toJSON(text, auto_unbox = TRUE)
    )
  )
}

press_enter <- function(app) {
  chromote_session <- app$get_chromote_session()
  chromote_session$Input$dispatchKeyEvent(
    type = "keyDown",
    code = "Enter",
    key = "Enter",
    windowsVirtualKeyCode = 13,
    nativeVirtualKeyCode = 13
  )
  chromote_session$Input$dispatchKeyEvent(
    type = "keyUp",
    code = "Enter",
    key = "Enter",
    windowsVirtualKeyCode = 13,
    nativeVirtualKeyCode = 13
  )
  app$wait_for_idle(timeout = 30 * 1000)
}

# With text staged, the send button is disabled while the history mark is
# waiting for its startup history_update, and enabled once the composer is
# unlocked.
send_button_unlocked <- paste(
  "(() => {",
  "  const button = document.querySelector(",
  "    '#chat button[aria-label=\"Send message\"]'",
  "  );",
  "  return button !== null && !button.disabled;",
  "})()",
  sep = "\n"
)

chat_log_includes <- function(text) {
  sprintf(
    "document.querySelector('#chat [role=\"log\"]').textContent.includes(%s);",
    jsonlite::toJSON(text, auto_unbox = TRUE)
  )
}

submit_and_expect_reply <- function(app, text, reply = NULL) {
  type_message(app, text)
  app$wait_for_js(send_button_unlocked, timeout = 30 * 1000)
  expect_true(app$get_js(send_button_unlocked))
  press_enter(app)
  app$wait_for_js(chat_log_includes(text), timeout = 30 * 1000)
  expect_true(app$get_js(chat_log_includes(text)))
  if (!is.null(reply)) {
    app$wait_for_js(chat_log_includes(reply), timeout = 30 * 1000)
    expect_true(app$get_js(chat_log_includes(reply)))
  }
}

test_that("history-off chat_ui() accepts a typed message right after load", {
  skip_if_shinytest2_unavailable()

  app <- shinytest2::AppDriver$new(
    test_path("apps/append-user-msg"),
    name = "append-user-msg-history",
    timeout = 30 * 1000
  )
  withr::defer(app$stop())

  app$wait_for_js(
    "document.querySelector('#chat [role=\"textbox\"]') !== null;",
    timeout = 30 * 1000
  )
  # No history server is coming for this hand-built chat: the composer
  # must be unlocked without waiting for any history_update.
  submit_and_expect_reply(app, "typed right after load")
})

test_that("history-off chat_server() unlocks a marked chat at startup", {
  skip_if_shinytest2_unavailable()
  skip_if_not_installed("ellmer")

  withr::local_envvar(
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )

  app <- shinytest2::AppDriver$new(
    test_path("apps/history-off-echo"),
    name = "history-off-echo",
    timeout = 30 * 1000
  )
  withr::defer(app$stop())

  app$wait_for_js(
    "document.querySelector('#chat [role=\"textbox\"]') !== null;",
    timeout = 30 * 1000
  )
  # chat_ui() is marked (history defaults to TRUE), so the composer starts
  # locked; the history-off chat_server()'s startup history_update must
  # release it as soon as the app connects.
  submit_and_expect_reply(app, "hello", reply = "echo: hello")
})
