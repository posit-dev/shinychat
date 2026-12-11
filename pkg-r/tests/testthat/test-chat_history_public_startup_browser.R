# Public history startup behavior, in real Chrome: the three startup rows
# of the producer coverage map in
# test-chat_history_public_browser.R.
#
# A default (marked) chat_ui() with a history chat_server() keeps the
#   composer blocked until the first history_update. A message typed and
#   submitted right after load is held in the composer, not lost: nothing
#   is submitted while history is outstanding, and once history is ready
#   the same draft is admitted once and answered.
# A default chat_ui() with chat_server(history = FALSE) receives
#   exactly one history_update with enabled = false, unlocks the composer,
#   shows no Edit or sibling controls, and answers input.
# A chat_ui(history = FALSE) page driven by a hand-built
#   observeEvent() + chat_append() loop (apps/history-public-manual, no
#   chat_server() at all) accepts input right after load and answers.
#
# The first two both need code running before the app connects: to hold
# the first history_update open-ended, and to catch the startup update a
# marked page receives with the first Shiny flush. Evaluating JavaScript in
# the loaded page is too late for both, so each installs a script with CDP
# Page$addScriptToEvaluateOnNewDocument() and reboots the page with the
# helper's pub_reload() (paparazzi's paparazzi::pz_nav_reload(), a real Page$reload
# that ends the outgoing session). The marked-chat hold wraps
# window.WebSocket before the page scripts run and queues every frame
# carrying a shinyChatMessage envelope until window.__releaseChatFrames()
# replays them on the socket, so the rest of Shiny (connect, outputs, busy
# state) behaves normally.

pub_box <- "#chat [role=textbox]"
pub_send_button <- '#chat button[aria-label="Send message"]'

# Type `text` into the composer without submitting (the shared helper's
# pub_send types and submits in one step), using real pointer and keyboard
# actions.
pub_type <- function(page, text) {
  page |>
    paparazzi::pz_act_click(pub_box) |>
    paparazzi::pz_act_type(text)
}

# The composer's startup block is visible on the send button: while the
# first history_update is outstanding it keeps its native `disabled`
# attribute even with text staged (see test-chat-ui-history-browser.R).
pub_expect_send_disabled <- function(page) {
  expect_true(paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.querySelector('%s')?.disabled === true",
      pub_send_button
    )
  ))
}

pub_expect_send_enabled <- function(page) {
  expect_true(paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.querySelector('%s')?.disabled === false",
      pub_send_button
    )
  ))
}

# The composer's text contains `text`.
pub_expect_draft <- function(page, text) {
  paparazzi::pz_expect_js(
    page,
    sprintf(
      "el => el.textContent.includes(%s)",
      jsonlite::toJSON(text, auto_unbox = TRUE)
    ),
    target = pub_box
  )
}

# No chat message control anywhere: neither the Edit affordance nor the
# sibling navigation of a history-enabled chat.
pub_expect_no_history_controls <- function(page) {
  for (target in c(
    '#chat button[aria-label="Edit message"]',
    "#chat .shiny-chat-sibling-nav",
    '#chat button[aria-label="Previous version"]',
    '#chat button[aria-label="Next version"]'
  )) {
    expect_identical(paparazzi::pz_get_count(page, target = target), 0L)
  }
  invisible(page)
}

# Run `script` in every new document of the app's page, and return a
# cleanup function that removes it again. The Page domain must be enabled
# first: without it, Chrome accepts the addScriptToEvaluateOnNewDocument
# command (it returns an identifier) but silently never runs the script on
# a reload, so a hold built on it would be an unnoticed no-op and its test
# would pass only by racing the startup update.
pub_on_new_document <- function(page, script) {
  session <- paparazzi::pz_chromote(page)
  session$Page$enable()
  identifier <- session$Page$addScriptToEvaluateOnNewDocument(
    source = script
  )$identifier
  function() {
    session$Page$removeScriptToEvaluateOnNewDocument(
      identifier = identifier
    )
  }
}

# Wraps window.WebSocket at document start: frames carrying a
# shinyChatMessage envelope are queued and never reach Shiny until
# window.__releaseChatFrames() replays them, in order, on the socket.
pub_hold_chat_frames <- "(() => {
  const RealWebSocket = window.WebSocket;
  const HoldWebSocket = function(url, protocols) {
    const ws = protocols === undefined
      ? new RealWebSocket(url)
      : new RealWebSocket(url, protocols);
    window.__heldChatFrames = [];
    window.__chatFramesReleased = false;
    window.__releaseChatFrames = () => {
      if (window.__chatFramesReleased) return;
      window.__chatFramesReleased = true;
      for (const frame of window.__heldChatFrames.splice(0)) {
        ws.dispatchEvent(new MessageEvent('message', {data: frame}));
      }
    };
    ws.addEventListener('message', (event) => {
      if (window.__chatFramesReleased) return;
      if (typeof event.data === 'string' && event.data.includes('shinyChatMessage')) {
        window.__heldChatFrames.push(event.data);
        event.stopImmediatePropagation();
      }
    });
    return ws;
  };
  HoldWebSocket.prototype = RealWebSocket.prototype;
  for (const state of ['CONNECTING', 'OPEN', 'CLOSING', 'CLOSED']) {
    HoldWebSocket[state] = RealWebSocket[state];
  }
  window.WebSocket = HoldWebSocket;
})()"

# Counts every history_update action the page receives, from DOMContentLoaded
# (before Shiny connects, so the startup update cannot slip past).
pub_count_history_updates <- "(() => {
  window.__historyUpdates = [];
  document.addEventListener('DOMContentLoaded', () => {
    $(document).on('shiny:message', ({message}) => {
      const action = message.custom?.shinyChatMessage?.action;
      if (action?.type === 'history_update') {
        window.__historyUpdates.push(action);
      }
    });
  });
})()"

test_that("startup: a marked chat holds the composer until history is ready, and an early message is not lost", {
  history_dir <- pub_setup()
  page <- history_pz_open(test_path("apps/history-public"))

  # Reboot with every chat frame held, so the page boots as a marked
  # composer with no history_update in sight.
  remove_hold <- pub_on_new_document(page, pub_hold_chat_frames)
  page <- pub_reload(page)

  # The composer takes the draft, but the send button keeps its native
  # `disabled` attribute: the page is blocked before the first
  # history_update. The greeting is gated behind the same update.
  page <- pub_type(page, "early bird")
  pub_expect_draft(page, "early bird")
  pub_expect_send_disabled(page)
  expect_false(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat').textContent.includes('Welcome')"
  ))

  # Enter against the blocked composer submits nothing: the draft stays in
  # the composer, nothing is rendered, and the provider is never called.
  pub_track_actions(page)
  paparazzi::pz_act_press(page, "Enter")
  pub_wait_idle(page)
  pub_expect_draft(page, "early bird")
  pub_expect_send_disabled(page)
  # The hold is genuinely intercepting: the startup history_update and the
  # greeting arrive from the reloaded session's boot and sit in the queue,
  # not lost.
  pub_wait_for(page, "window.__heldChatFrames.length >= 1")
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    0L
  )
  expect_false(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('early bird')")
  ))
  pub_wait_for(
    page,
    "document.getElementById('provider_calls').textContent === '0'"
  )
  expect_identical(pub_output(page, "provider_calls"), "0")

  # Release the held frames: the first history_update unlocks the page,
  # the greeting arrives, and the held draft survives in the composer.
  expect_true(paparazzi::pz_evaluate(
    page,
    "typeof window.__releaseChatFrames === 'function'"
  ))
  paparazzi::pz_evaluate(page, "window.__releaseChatFrames()")
  remove_hold()
  pub_expect_send_enabled(page)
  paparazzi::pz_expect_js(
    page,
    "el => el.getAttribute('aria-readonly') === null",
    target = pub_box
  )
  pub_expect_draft(page, "early bird")
  paparazzi::pz_expect_text(
    page,
    paparazzi::pz_regex("Welcome", fixed = TRUE),
    target = "#chat"
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    "actions.some(a => a.type === 'history_update')"
  ))

  # The same draft is submitted now, admitted once, and answered.
  paparazzi::pz_act_press(page, "Enter")
  pub_wait_settled(page, "echo: early bird")
  expect_identical(pub_messages(page), c("early bird", "echo: early bird"))
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'input_received').length"
    ),
    1L
  )
  expect_identical(pub_output(page, "provider_calls"), "1")
  record <- pub_wait_for_node(history_dir, "n_0001")
  expect_named(record$nodes, c("n_0000", "n_0001"))
  expect_identical(record$active_leaf, "n_0001")
  expect_identical(record$response_count, 1L)
  expect_identical(
    record$nodes$n_0001$input$segments[[1]]$content,
    "early bird"
  )
  expect_identical(record$nodes$n_0001$status, "ok")
})

test_that("startup: a history-off chat_server() sends exactly one history_update and answers with no edit controls", {
  pub_setup()
  page <- history_pz_open(test_path("apps/history-off-echo"))

  # The counter must be in place before the app connects: the marked page
  # receives its startup history_update with the first Shiny flush.
  remove_counter <- pub_on_new_document(page, pub_count_history_updates)
  page <- pub_reload(page)

  pub_wait_for(page, "window.__historyUpdates.length === 1")
  expect_true(paparazzi::pz_evaluate(
    page,
    "window.__historyUpdates[0].enabled === false"
  ))
  expect_true(paparazzi::pz_evaluate(
    page,
    "window.__historyUpdates[0].active_id === null"
  ))
  remove_counter()

  # The startup update unlocks the composer: with text staged the send
  # button is enabled and the composer is not locked.
  page <- pub_type(page, "hello")
  pub_expect_send_enabled(page)
  pub_wait_unlocked(page)

  paparazzi::pz_act_press(page, "Enter")
  pub_wait_settled(page, "echo: hello")
  expect_identical(pub_messages(page), c("hello", "echo: hello"))

  # Still exactly one history_update, and no Edit or sibling controls.
  expect_identical(
    paparazzi::pz_evaluate(page, "window.__historyUpdates.length"),
    1L
  )
  pub_expect_no_history_controls(page)
})

test_that("startup: a hand-built chat loop with chat_ui(history = FALSE) answers right after load", {
  pub_setup()
  page <- history_pz_open(test_path("apps/history-public-manual"))
  paparazzi::pz_expect_exists(page, pub_box)

  pub_track_actions(page)
  # No history_update is coming for this page: chat_ui(history = FALSE)
  # carries no mark, so the composer accepts input immediately.
  page <- pub_type(page, "manual one")
  pub_expect_send_enabled(page)
  paparazzi::pz_act_press(page, "Enter")
  pub_wait_settled(page, "echo: manual one")
  expect_identical(pub_messages(page), c("manual one", "echo: manual one"))
  pub_expect_no_history_controls(page)

  # The observeEvent() loop keeps answering, and no history machinery
  # ever announces itself.
  pub_send(page, "manual two")
  expect_identical(
    pub_messages(page),
    c("manual one", "echo: manual one", "manual two", "echo: manual two")
  )
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'history_update').length"
    ),
    0L
  )
  pub_expect_no_history_controls(page)
})
