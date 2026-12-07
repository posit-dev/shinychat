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
# The driver is helper-history-public.R and helper-history-paparazzi.R: real
# paparazzi pointer, keyboard and file-input actions. Raw JavaScript is kept
# for Shiny wire interception and the unbound programmatic test inputs.
# There is no reload in this file, and every wait is a DOM or wire condition.

pub_tray_name_target <- "#chat .shiny-chat-input-attachments .shiny-chat-text-preview-name"

# Stage a real temporary text file through the composer's own hidden file
# input and wait for its chip to land in the tray.
pub_stage_file <- function(
  page,
  name,
  content = "hello attachment",
  env = parent.frame()
) {
  path <- file.path(withr::local_tempdir(.local_envir = env), name)
  writeBin(charToRaw(content), path)
  page |>
    paparazzi::pz_set_files(path, target = "#chat input[type=file]") |>
    pub_wait_tray_name(name)
}

# The filename shown by the chip staged in the composer tray.
pub_tray_name <- function(page) {
  paparazzi::pz_evaluate(
    page,
    paste0(
      "document.querySelector(",
      jsonlite::toJSON(pub_tray_name_target, auto_unbox = TRUE),
      ")?.textContent ?? ''"
    )
  )
}

pub_wait_tray_name <- function(page, name) {
  paparazzi::pz_expect_js(
    page,
    sprintf(
      "el => el.textContent === %s",
      jsonlite::toJSON(name, auto_unbox = TRUE)
    ),
    target = pub_tray_name_target
  )
}

# Count (and keep) every wire submission without holding any of them.
pub_count_wire <- function(page) {
  paparazzi::pz_evaluate(
    page,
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

# Focus the composer (keeping its draft) and press Enter.
pub_press_composer_enter <- function(page) {
  page |>
    paparazzi::pz_act_focus("#chat [role=textbox]") |>
    paparazzi::pz_expect_focused("#chat [role=textbox]") |>
    paparazzi::pz_act_press("Enter")
}

test_that("public composer: an attachment on ordinary input reaches the wire, the transcript and the stored exchange", {
  history_dir <- pub_setup()
  page <- history_pz_open(test_path("apps/history-public"))
  pub_wait_unlocked(page)
  pub_track_actions(page)
  pub_count_wire(page)

  pub_stage_file(page, "draft.txt")
  pub_send(page, "with file")
  expect_identical(paparazzi::pz_evaluate(page, "wire.length"), 1L)
  expect_identical(paparazzi::pz_evaluate(page, "wire[0].text"), "with file")
  expect_identical(
    unlist(paparazzi::pz_evaluate(
      page,
      "wire[0].attachments.map(a => a.name)"
    )),
    "draft.txt"
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    "wire[0].attachments[0].data_url.startsWith('data:text/plain;base64,')"
  ))
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'input_received').length"
    ),
    1L
  )
  # The user message shows its attachment above the text.
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelector('#chat [role=log] .shiny-chat-message-attachments .shiny-chat-text-preview-name')?.textContent"
    ),
    "draft.txt"
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('with file')")
  ))
  # The accepted send clears the tray.
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat .shiny-chat-input-attachments') === null"
  ))
  expect_identical(pub_output(page, "provider_calls"), "1")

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
  page <- history_pz_open(test_path("apps/history-public"))
  pub_wait_unlocked(page)
  pub_send(page, "one")
  pub_wait_for_node(history_dir, "n_0001")
  bytes <- pub_record_bytes(history_dir)
  pub_track_actions(page)

  # Hold the composer's wire submission client-side (the admission test's
  # trick): nothing reaches the server until release().
  paparazzi::pz_evaluate(
    page,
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
  pub_stage_file(page, "refused.txt", "not going anywhere")
  history_pz_enter(page, "refused draft")
  pub_wait_for(
    page,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === 'true'")
  )

  # The held submission carries the text and the staged attachment.
  expect_identical(
    paparazzi::pz_evaluate(page, "submission.text"),
    "refused draft"
  )
  expect_identical(
    unlist(paparazzi::pz_evaluate(
      page,
      "submission.attachments.map(a => a.name)"
    )),
    "refused.txt"
  )

  # Release it malformed: the server refuses, and the draft survives intact.
  paparazzi::pz_evaluate(page, "release({text: 42});")
  pub_wait_for(
    page,
    "actions.some(a => a.type === 'input_rejected' && a.id === submission.client_message_id)"
  )
  pub_wait_for(
    page,
    paste0(pub_composer, "?.getAttribute('aria-readonly') === null")
  )
  expect_identical(
    unlist(paparazzi::pz_evaluate(page, "actions.map(a => a.type)")),
    "input_rejected"
  )
  expect_identical(
    paparazzi::pz_evaluate(page, paste0(pub_composer, ".innerText.trim()")),
    "refused draft"
  )
  expect_identical(pub_tray_name(page), "refused.txt")
  # Nothing was rendered, called or stored.
  expect_false(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('refused draft')")
  ))
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    2L
  )
  expect_identical(pub_output(page, "provider_calls"), "1")
  expect_identical(pub_record_bytes(history_dir), bytes)

  # The surviving draft is still submittable, text and attachment together.
  paparazzi::pz_evaluate(page, "Shiny.setInputValue = window.pubSend;")
  pub_press_composer_enter(page)
  pub_wait_settled(page, "echo: refused draft")
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    4L
  )
  expect_identical(pub_output(page, "provider_calls"), "2")
  step <- pub_wait_for_node(history_dir, "n_0002")
  expect_identical(
    step$nodes$n_0002$input$segments[[1]]$content,
    "refused draft"
  )
  expect_identical(step$nodes$n_0002$input$attachments[[1]]$name, "refused.txt")
})

test_that("public composer: programmatic staging and submit = TRUE send, admit and answer exactly once", {
  history_dir <- pub_setup()
  page <- history_pz_open(test_path("apps/history-public"))
  pub_wait_unlocked(page)
  pub_track_actions(page)
  pub_count_wire(page)

  # Programmatic draft update: the public update_input lands in the composer.
  paparazzi::pz_evaluate(
    page,
    "Shiny.setInputValue('prog_draft', 'staged draft')"
  )
  pub_wait_for(
    page,
    "actions.some(a => a.type === 'update_input' && a.value === 'staged draft')"
  )
  pub_wait_for(
    page,
    paste0(pub_composer, ".innerText.trim() === 'staged draft'")
  )

  # Programmatic attachment staging: the chip lands in the composer tray.
  paparazzi::pz_evaluate(page, "Shiny.setInputValue('prog_attach', 1)")
  pub_wait_for(
    page,
    "actions.some(a => a.type === 'update_input' && a.attachments?.[0]?.name === 'programmatic.txt')"
  )
  pub_wait_tray_name(page, "programmatic.txt")

  # The send carries the staged file, and the stored exchange keeps it.
  pub_press_composer_enter(page)
  pub_wait_settled(page, "echo: staged draft")
  expect_identical(paparazzi::pz_evaluate(page, "wire.length"), 1L)
  expect_identical(paparazzi::pz_evaluate(page, "wire[0].text"), "staged draft")
  expect_identical(
    unlist(paparazzi::pz_evaluate(
      page,
      "wire[0].attachments.map(a => a.name)"
    )),
    "programmatic.txt"
  )
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'input_received').length"
    ),
    1L
  )
  expect_identical(pub_output(page, "provider_calls"), "1")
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
  paparazzi::pz_evaluate(
    page,
    "Shiny.setInputValue('prog_submit', 'submitted once')"
  )
  pub_wait_settled(page, "echo: submitted once")
  pub_wait_for(
    page,
    "actions.some(a => a.type === 'update_input' && a.submit === true && a.value === 'submitted once')"
  )
  expect_identical(paparazzi::pz_evaluate(page, "wire.length"), 2L)
  expect_identical(
    paparazzi::pz_evaluate(page, "wire[1].text"),
    "submitted once"
  )
  expect_identical(
    paparazzi::pz_evaluate(page, "wire[1].attachments.length"),
    0L
  )
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "actions.filter(a => a.type === 'input_received' && a.id === wire[1].client_message_id).length"
    ),
    1L
  )
  # One answer: two exchanges in the transcript, one new provider call.
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#chat [role=log]')[0].children.length"
    ),
    4L
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    paste0(pub_log_text, ".includes('submitted once')")
  ))
  expect_identical(pub_output(page, "provider_calls"), "2")
  step2 <- pub_wait_for_node(history_dir, "n_0002")
  expect_identical(
    step2$nodes$n_0002$input$segments[[1]]$content,
    "submitted once"
  )
  # The programmatic submit restores the composer's own draft (empty here).
  expect_identical(
    paparazzi::pz_evaluate(page, paste0(pub_composer, ".innerText.trim()")),
    ""
  )
})
