# Public composer rows of the producer coverage map (see the header of
# test-chat_history_public_browser.R). Three previously uncovered halves:
# - input_rejected: a refused ordinary draft keeps its ATTACHMENTS (the text
#   half is covered by test-chat_history_v2_browser.R). The attachment is
#   staged through the composer's own file input and the submission is
#   refused by releasing a held wire submission with a malformed payload,
#   exactly as that test refuses a text draft.
# - attachments on input: the accepted ordinary path, which no browser test
#   staged on the composer before (the edit path is covered by
#   test-chat_history_v2_held_browser.R).
# - programmatic draft update + attachment staging, and programmatic
#   update_chat_user_input(submit = TRUE): one wire send, one admission and
#   one answer, driven through the public hook apps/history-public exposes
#   (input$prog_draft, input$prog_attach, input$prog_submit).
#
# The driver is helper-history-public.R. Nothing here uses
# wait_for_idle()/get_value() past a reload: there is no reload in this file,
# and every wait is a DOM or wire condition.

# Stage a text file through the composer's own hidden file input (the same
# DataTransfer dance test-chat_history_v2_held_browser.R uses on the edit
# box) and wait for its chip to land in the tray.
pub_stage_file <- function(app, name, content = "hello attachment") {
  app$run_js(sprintf(
    "
    const files = new DataTransfer();
    files.items.add(new File([%s], %s, {type: 'text/plain'}));
    const upload = document.querySelector('#chat input[type=file]');
    upload.files = files.files;
    upload.dispatchEvent(new Event('change', {bubbles: true}));
    ",
    jsonlite::toJSON(content, auto_unbox = TRUE),
    jsonlite::toJSON(name, auto_unbox = TRUE)
  ))
  pub_wait_tray_name(app, name)
}

# The filename shown by the chip staged in the composer tray.
pub_tray_name <- function(app) {
  app$get_js(
    "document.querySelector('#chat .shiny-chat-input-attachments .shiny-chat-text-preview-name')?.textContent ?? ''"
  )
}

pub_wait_tray_name <- function(app, name) {
  pub_wait_for(
    app,
    sprintf(
      "document.querySelector('#chat .shiny-chat-input-attachments .shiny-chat-text-preview-name')?.textContent === %s",
      jsonlite::toJSON(name, auto_unbox = TRUE)
    )
  )
}

# Count (and keep) every wire submission without holding any of them.
pub_count_wire <- function(app) {
  app$run_js(
    "
    window.wire = [];
    window.pubSend = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (name, value, options) => {
      if (name === 'chat_user_input:shinychat.userInput') wire.push(value);
      window.pubSend(name, value, options);
    };
    "
  )
}

test_that("public composer: an attachment on ordinary input reaches the wire, the transcript and the stored exchange", {
  history_dir <- pub_setup()
  app <- shinytest2::AppDriver$new(test_path("apps/history-public"))
  withr::defer(app$stop())
  pub_wait_unlocked(app)
  pub_track_actions(app)
  pub_count_wire(app)

  pub_stage_file(app, "draft.txt")
  pub_send(app, "with file")
  expect_identical(app$get_js("wire.length"), 1L)
  expect_identical(app$get_js("wire[0].text"), "with file")
  expect_identical(
    app$get_js("wire[0].attachments.map(a => a.name)"),
    list("draft.txt")
  )
  expect_true(app$get_js(
    "wire[0].attachments[0].data_url.startsWith('data:text/plain;base64,')"
  ))
  expect_identical(
    app$get_js("actions.filter(a => a.type === 'input_received').length"),
    1L
  )
  # The user message shows its attachment above the text.
  expect_identical(
    app$get_js(
      "document.querySelector('#chat [role=log] .shiny-chat-message-attachments .shiny-chat-text-preview-name')?.textContent"
    ),
    "draft.txt"
  )
  expect_true(app$get_js(paste0(pub_log_text, ".includes('with file')")))
  # The accepted send clears the tray.
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-input-attachments') === null"
  ))
  expect_identical(pub_output(app, "provider_calls"), "1")

  # The stored exchange carries the attachment on the input only.
  step <- pub_wait_for_node(history_dir, "n_0001")
  expect_identical(step$nodes$n_0001$input$segments[[1]]$content, "with file")
  expect_identical(step$nodes$n_0001$input$attachments[[1]]$name, "draft.txt")
  expect_identical(step$nodes$n_0001$input$attachments[[1]]$mime, "text/plain")
  # `input` alone owns the user's row: messages hold only the reply.
  expect_identical(step$nodes$n_0001$messages[[1]]$role, "assistant")
  expect_null(step$nodes$n_0001$messages[[1]]$attachments)
})

test_that("public composer: a refused draft keeps its text and its staged attachment", {
  history_dir <- pub_setup()
  app <- shinytest2::AppDriver$new(test_path("apps/history-public"))
  withr::defer(app$stop())
  pub_wait_unlocked(app)
  pub_send(app, "one")
  pub_wait_for_node(history_dir, "n_0001")
  bytes <- pub_record_bytes(history_dir)
  pub_track_actions(app)

  # Hold the composer's wire submission client-side (the admission test's
  # trick): nothing reaches the server until release().
  app$run_js(
    "
    window.pubSend = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (name, value, options) => {
      if (name === 'chat_user_input:shinychat.userInput') {
        window.submission = value;
        window.release = (patch = {}) => pubSend(name, {...value, ...patch}, options);
      } else {
        pubSend(name, value, options);
      }
    };
    "
  )
  pub_stage_file(app, "refused.txt", "not going anywhere")
  app$run_js(sprintf(
    "const box = %s; box.focus(); document.execCommand('insertText', false, %s);",
    pub_composer,
    jsonlite::toJSON("refused draft", auto_unbox = TRUE)
  ))
  pub_press_enter(app)
  pub_wait_for(
    app,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === 'true'")
  )

  # The held submission carries the text and the staged attachment.
  expect_identical(app$get_js("submission.text"), "refused draft")
  expect_identical(
    app$get_js("submission.attachments.map(a => a.name)"),
    list("refused.txt")
  )

  # Release it malformed: the server refuses, and the draft survives intact.
  app$run_js("release({text: 42});")
  pub_wait_for(
    app,
    "actions.some(a => a.type === 'input_rejected' && a.id === submission.client_message_id)"
  )
  pub_wait_for(
    app,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === null")
  )
  expect_identical(
    unlist(app$get_js("actions.map(a => a.type)")),
    "input_rejected"
  )
  expect_identical(
    app$get_js(paste0(pub_composer, ".innerText.trim()")),
    "refused draft"
  )
  expect_identical(pub_tray_name(app), "refused.txt")
  # Nothing was rendered, called or stored.
  expect_false(app$get_js(paste0(pub_log_text, ".includes('refused draft')")))
  expect_identical(
    app$get_js(
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    2L
  )
  expect_identical(pub_output(app, "provider_calls"), "1")
  expect_identical(pub_record_bytes(history_dir), bytes)

  # The surviving draft is still submittable, text and attachment together.
  app$run_js("Shiny.setInputValue = window.pubSend;")
  app$run_js(sprintf("%s.focus()", pub_composer))
  pub_press_enter(app)
  pub_wait_settled(app, "echo: refused draft")
  expect_identical(
    app$get_js(
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    4L
  )
  expect_identical(pub_output(app, "provider_calls"), "2")
  step <- pub_wait_for_node(history_dir, "n_0002")
  expect_identical(
    step$nodes$n_0002$input$segments[[1]]$content,
    "refused draft"
  )
  expect_identical(step$nodes$n_0002$input$attachments[[1]]$name, "refused.txt")
})

test_that("public composer: programmatic staging and submit = TRUE send, admit and answer exactly once", {
  history_dir <- pub_setup()
  app <- shinytest2::AppDriver$new(test_path("apps/history-public"))
  withr::defer(app$stop())
  pub_wait_unlocked(app)
  pub_track_actions(app)
  pub_count_wire(app)

  # Programmatic draft update: the public update_input lands in the composer.
  app$run_js("Shiny.setInputValue('prog_draft', 'staged draft')")
  pub_wait_for(
    app,
    "actions.some(a => a.type === 'update_input' && a.value === 'staged draft')"
  )
  pub_wait_for(
    app,
    paste0(pub_composer, ".innerText.trim() === 'staged draft'")
  )

  # Programmatic attachment staging: the chip lands in the composer tray.
  app$run_js("Shiny.setInputValue('prog_attach', 1)")
  pub_wait_for(
    app,
    "actions.some(a => a.type === 'update_input' && a.attachments?.[0]?.name === 'programmatic.txt')"
  )
  pub_wait_tray_name(app, "programmatic.txt")

  # The send carries the staged file, and the stored exchange keeps it.
  app$run_js(sprintf("%s.focus()", pub_composer))
  pub_press_enter(app)
  pub_wait_settled(app, "echo: staged draft")
  expect_identical(app$get_js("wire.length"), 1L)
  expect_identical(app$get_js("wire[0].text"), "staged draft")
  expect_identical(
    app$get_js("wire[0].attachments.map(a => a.name)"),
    list("programmatic.txt")
  )
  expect_identical(
    app$get_js("actions.filter(a => a.type === 'input_received').length"),
    1L
  )
  expect_identical(pub_output(app, "provider_calls"), "1")
  step <- pub_wait_for_node(history_dir, "n_0001")
  expect_identical(
    step$nodes$n_0001$input$attachments[[1]]$name,
    "programmatic.txt"
  )
  # `input` alone owns the user's row: messages hold only the reply.
  expect_identical(step$nodes$n_0001$messages[[1]]$role, "assistant")
  expect_null(step$nodes$n_0001$messages[[1]]$attachments)

  # Programmatic submit = TRUE: one wire send for the new value, admitted
  # once and answered once.
  app$run_js("Shiny.setInputValue('prog_submit', 'submitted once')")
  pub_wait_settled(app, "echo: submitted once")
  pub_wait_for(
    app,
    "actions.some(a => a.type === 'update_input' && a.submit === true && a.value === 'submitted once')"
  )
  expect_identical(app$get_js("wire.length"), 2L)
  expect_identical(app$get_js("wire[1].text"), "submitted once")
  expect_identical(app$get_js("wire[1].attachments.length"), 0L)
  expect_identical(
    app$get_js(
      "actions.filter(a => a.type === 'input_received' && a.id === wire[1].client_message_id).length"
    ),
    1L
  )
  # One answer: two exchanges in the transcript, one new provider call.
  expect_identical(
    app$get_js(
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    4L
  )
  expect_true(app$get_js(paste0(pub_log_text, ".includes('submitted once')")))
  expect_identical(pub_output(app, "provider_calls"), "2")
  step2 <- pub_wait_for_node(history_dir, "n_0002")
  expect_identical(
    step2$nodes$n_0002$input$segments[[1]]$content,
    "submitted once"
  )
  # The programmatic submit restores the composer's own draft (empty here).
  expect_identical(
    app$get_js(paste0(pub_composer, ".innerText.trim()")),
    ""
  )
})
