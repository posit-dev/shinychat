test_that("file-backed history restores after reload", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )

  page <- history_pz_open(test_path("apps/history-restore-on-reload"))

  messages <- function() {
    unlist(paparazzi::pz_evaluate(
      page,
      "Array.from(document.querySelectorAll('#chat .shiny-chat-messages-content > *'), el => el.innerText)"
    ))
  }

  # The composer unlocks once the first history_update arrives.
  pub_wait_unlocked(page)

  # Hold the first actual wire submission. The draft stays in the composer
  # and the exchange is not rendered until the server acknowledges it.
  paparazzi::pz_evaluate(
    page,
    "
    window.admissionActions = [];
    $(document).on('shiny:message', (event) => {
      const action = event.message.custom?.shinyChatMessage?.action;
      if (action?.type === 'input_received' || action?.type === 'input_rejected') {
        admissionActions.push(action);
      }
    });
    const send = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = function holdFirst(name, value, options) {
      if (name === 'chat_user_input:shinychat.userInput') {
        window.messageId = value.client_message_id;
        window.releaseFirst = () => send(name, value, options);
        Shiny.setInputValue = send;
      } else {
        send(name, value, options);
      }
    };
  "
  )
  history_pz_enter(page, "first")
  pub_wait_for(
    page,
    "typeof messageId === 'string' && messageId.length > 0"
  )
  # v2 renders a submission only after admission, not optimistically.
  expect_equal(sum(messages() == "first"), 0)
  paparazzi::pz_evaluate(page, "releaseFirst();")
  history_pz_expect_last_log(page, "echo: first")
  paparazzi::pz_wait_for_shiny_idle(page)
  # v2 acknowledges every admitted browser submission with input_received.
  expect_identical(
    paparazzi::pz_evaluate(page, "admissionActions.map((a) => [a.type, a.id])"),
    list(list(
      "input_received",
      paparazzi::pz_evaluate(page, "messageId")
    ))
  )

  store <- FileConversationStore$new(history_dir)
  partition <- conversation_partition("chat", "playwright-user")
  metas <- store$list(partition)
  expect_length(metas, 1L)
  # the exchange-tree store writes schema_version 2.
  expect_identical(store$get(partition, metas[[1]]$id)$schema_version, 2L)

  page <- paparazzi::pz_nav_reload(page)
  history_pz_expect_last_log(page, "echo: first")

  history_pz_submit(page, "second")

  page <- paparazzi::pz_nav_reload(page)
  history_pz_expect_last_log(page, "echo: second")
  pub_wait_idle(page)
  expect_identical(
    unname(messages()),
    c("first", "echo: first", "second", "echo: second")
  )
})
