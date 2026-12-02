test_that("file-backed history restores after reload", {
  skip_if_shinytest2_unavailable()

  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )

  app <- shinytest2::AppDriver$new(
    test_path("apps/history-restore-on-reload"),
    name = "history-restore-on-reload",
    timeout = 30 * 1000
  )
  withr::defer(app$stop())
  chromote_session <- app$get_chromote_session()

  submit_message <- function(text) {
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

  wait_for_message <- function(text) {
    escaped_text <- jsonlite::toJSON(text, auto_unbox = TRUE)
    app$wait_for_js(
      sprintf(
        paste(
          "const message = document.querySelector(",
          "'#chat .shiny-chat-messages-content > :last-child');",
          "message?.innerText === %s;",
          sep = "\n"
        ),
        escaped_text
      ),
      timeout = 30 * 1000
    )
    app$wait_for_idle(timeout = 30 * 1000)
  }

  reload_app <- function() {
    app$run_js("window.location.reload(); return true;", timeout = 30 * 1000)
    app$wait_for_idle(timeout = 30 * 1000)
  }

  messages <- function() {
    app$get_js(
      paste(
        "Array.from(document.querySelectorAll(",
        "'#chat .shiny-chat-messages-content > *')).map(",
        "(element) => element.innerText);",
        sep = "\n"
      )
    )
  }

  # The composer unlocks once the first history_update arrives.
  app$wait_for_js(
    paste(
      "const box = document.querySelector('#chat [role=\"textbox\"]');",
      "box !== null && box.getAttribute('aria-readonly') === null;",
      sep = "\n"
    ),
    timeout = 30 * 1000
  )

  # Hold the first actual wire submission. The draft stays in the composer
  # and the exchange is not rendered until the server acknowledges it.
  app$run_js(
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
  submit_message("first")
  expect_true(app$get_js(
    "typeof messageId === 'string' && messageId.length > 0"
  ))
  # C: v2 renders a submission only after admission, not optimistically.
  expect_equal(sum(unlist(messages()) == "first"), 0)
  app$run_js("releaseFirst();")
  wait_for_message("echo: first")
  # C: v2 acknowledges every admitted browser submission with input_received.
  expect_identical(
    app$get_js(
      "admissionActions.map((a) => [a.type, a.id])"
    ),
    list(list("input_received", app$get_js("messageId")))
  )

  store <- FileConversationStore$new(history_dir)
  partition <- conversation_partition("chat", "playwright-user")
  metas <- store$list(partition)
  expect_length(metas, 1L)
  # C: the exchange-tree store writes schema_version 2.
  expect_identical(store$get(partition, metas[[1]]$id)$schema_version, 2L)

  reload_app()
  wait_for_message("echo: first")

  submit_message("second")
  wait_for_message("echo: second")

  reload_app()
  wait_for_message("echo: second")
  expect_identical(
    unname(unlist(messages())),
    c("first", "echo: first", "second", "echo: second")
  )
})
