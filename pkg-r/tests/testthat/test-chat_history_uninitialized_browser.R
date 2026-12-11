# The never-initialized history diagnostic, end to end in real Chrome.
#
# chat_ui() now defaults to history = TRUE, which marks the composer as
# history-owned before the first history_update. An app that runs its own
# chat_ui() + chat_append() loop never sends that update, so the composer
# stays locked forever after upgrading. The diagnostic does not unlock
# anything; it tells the developer what is wrong. The app
# (apps/history-uninitialized) is exactly that app: a marked chat with no
# chat_server() and therefore no history_update ever. In client dev mode,
# Shiny's shiny:client-message listener appends the warning to the Shiny
# Client Console (shiny-error-console); the proof waits for that message,
# which is the five-second timeout condition itself, so no extra
# wall-clock wait is introduced. An initialized history chat (the public
# app) is proven not to warn through the same window.

test_that("public history: uninitialized expected history warns in the client console and Send stays blocked", {
  page <- history_pz_open(test_path("apps/history-uninitialized"))

  # Shiny only feeds the client console in client dev mode; enable it
  # before the five-second diagnostic can fire.
  paparazzi::pz_evaluate(page, "window.__SHINY_DEV_MODE__ = true")

  # While the chat waits for the server, the draft stays editable and
  # Send stays blocked.
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat .shiny-chat-btn-send').disabled === true"
  ))
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  ))

  # The warning reaches the Shiny Client Console at the diagnostic
  # timeout itself: waiting for the console message IS the timeout
  # condition, so this wait adds no wall-clock time beyond it. Console
  # messages are shiny-error-message elements in the console's light DOM.
  pub_wait_for(
    page,
    "Array.from(
      document.querySelectorAll('shiny-error-console shiny-error-message'),
    ).some(el => (el.getAttribute('message') ?? '').includes(
      'still waiting for the server to initialize chat history'
    ))"
  )

  # Exactly one warning, with the chat element id and the history-off
  # suggestion for both languages.
  console_text <- paparazzi::pz_evaluate(
    page,
    "Array.from(
      document.querySelectorAll('shiny-error-console shiny-error-message'),
      el => el.getAttribute('message') ?? ''
    ).join('\\n---\\n')"
  )
  expect_length(
    strsplit(console_text, "\n---\n", fixed = TRUE)[[1]],
    1L
  )
  expect_match(console_text, '"chat"', fixed = TRUE)
  expect_match(console_text, "chat_ui(history = FALSE)", fixed = TRUE)
  expect_match(console_text, "chat_ui(history = False)", fixed = TRUE)
  # Diagnostic, not an unlock: the wording never claims the server is
  # definitely absent.
  expect_match(console_text, "may still be", fixed = TRUE)

  # The warning changed nothing: Send is still blocked and the draft is
  # still editable.
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat .shiny-chat-btn-send').disabled === true"
  ))
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  ))
})

test_that("public history: an initialized history chat never warns", {
  pub_setup()
  page <- history_pz_open(test_path("apps/history-public"))

  paparazzi::pz_evaluate(page, "window.__SHINY_DEV_MODE__ = true")

  # The public app attaches its history owner immediately: the first
  # history_update unlocks the composer well inside the diagnostic window.
  pub_wait_unlocked(page)

  # Sit through the whole five-second diagnostic window and prove no
  # warning appeared. The marker fires exactly when the window closes, so
  # the wait is the timeout condition itself, with no extra wall-clock
  # wait.
  paparazzi::pz_evaluate(
    page,
    "
    window.__diagnosticWindowClosed = false;
    setTimeout(() => { window.__diagnosticWindowClosed = true; }, 5000);
    "
  )
  pub_wait_for(
    page,
    "window.__diagnosticWindowClosed === true && document.querySelector('shiny-error-console') === null"
  )
  expect_null(paparazzi::pz_evaluate(
    page,
    "document.querySelector('shiny-error-console')"
  ))
})
