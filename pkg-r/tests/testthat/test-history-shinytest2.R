test_that("file-backed history restores after reload", {
  skip_if_shinytest2_unavailable()

  history_dir <- withr::local_tempdir()
  withr::local_envvar(SHINYCHAT_HISTORY_TEST_DIR = history_dir)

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

  app$wait_for_js(
    "document.querySelector('#chat [role=\"textbox\"]') !== null;",
    timeout = 30 * 1000
  )

  # Hold the first actual wire submission. Public v1 must render it
  # optimistically and finish without a v2 acknowledgement.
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
  expect_equal(sum(unlist(messages()) == "first"), 1)
  app$run_js("releaseFirst();")
  wait_for_message("echo: first")
  expect_equal(app$get_js("admissionActions.length"), 0)

  store <- FileConversationStore$new(history_dir)
  partition <- conversation_partition("chat", "playwright-user")
  metas <- store$list(partition)
  expect_length(metas, 1L)
  expect_identical(store$get(partition, metas[[1]]$id)$schema_version, 1L)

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
