# Real-Chrome proof that held edits retain their draft text and attachment
# when refused, and that an accepted edit replays the uploaded file. Driven
# through paparazzi; raw JavaScript is reserved for Shiny wire interception
# and malformed or injected packets.
test_that("held edits retain files on refusal and replay accepted files", {
  history_dir <- withr::local_tempdir()
  files_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # The fresh page reopens the conversation through the public url restore
    # (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-branches")
  box <- "#chat [role=textbox]"
  edit_box <- ".shiny-chat-edit-box"
  editor <- ".shiny-chat-edit-box [role=textbox]"
  save_button <- '.shiny-chat-edit-box button[aria-label="Save and resend"]'
  readonly_chat <- "#chat .shiny-chat-readonly"

  app <- history_pz_open(app_dir)
  paparazzi::pz_expect_js(
    app,
    "el => el.getAttribute('aria-readonly') === null",
    target = box
  )
  # Wire interception: record chat actions and hold the edit packet.
  paparazzi::pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    window.sendInput = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (key, value, options) => {
      if (key === 'chat_message_edit') window.heldEdit = value;
      else sendInput(key, value, options);
    };
    "
  )
  history_pz_submit(app, "original")
  file <- list.files(
    history_dir,
    "\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  before <- readLines(file)

  user_message <- paparazzi::pz_loc(
    "#chat .shiny-chat-user-message",
    which = "last"
  )
  app |>
    paparazzi::pz_act_hover(user_message) |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      "button[aria-label='Edit message']",
      within = user_message
    )) |>
    paparazzi::pz_expect_exists(".shiny-chat-edit-box input[type=file]") |>
    paparazzi::pz_expect_visible(editor) |>
    paparazzi::pz_act_click(editor) |>
    paparazzi::pz_act_press("End") |>
    paparazzi::pz_act_type(" revised")
  paparazzi::pz_evaluate(
    app,
    "
    window.editBox = () => document.querySelector('.shiny-chat-edit-box');
    window.editor = () => editBox()?.querySelector('[role=textbox]');
    window.draft = editor().textContent;
    "
  )
  attachment <- file.path(files_dir, "draft.txt")
  writeBin(charToRaw("hello attachment"), attachment)
  app |>
    paparazzi::pz_set_files(
      attachment,
      target = ".shiny-chat-edit-box input[type=file]"
    ) |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("draft.txt", fixed = TRUE),
      target = edit_box
    ) |>
    paparazzi::pz_act_click(save_button) |>
    paparazzi::pz_expect_js(
      "el => el.getAttribute('aria-readonly') === 'true'",
      target = editor
    )
  paparazzi::pz_evaluate(
    app,
    "
    window.sendEdit = patch => sendInput('chat_message_edit', {...heldEdit, ...patch}, {priority: 'event'});
    "
  )
  expect_true(paparazzi::pz_evaluate(
    app,
    "heldEdit.attachments[0].name === 'draft.txt'"
  ))

  # A malformed replay (wrong mime type) is refused and the edit is released.
  paparazzi::pz_evaluate(
    app,
    "
    window.firstRequest = heldEdit.requestId;
    sendEdit({attachments: [{...heldEdit.attachments[0], mime: 'text/markdown'}]});
    "
  )
  paparazzi::pz_wait_for_js(
    app,
    "actions.some(x => x.type === 'history_transition_complete' && x.requestId === firstRequest)"
  )
  app |>
    paparazzi::pz_expect_js(
      "el => el.textContent === window.draft",
      target = editor
    ) |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("draft.txt", fixed = TRUE),
      target = edit_box
    ) |>
    paparazzi::pz_expect_js(
      "el => el.getAttribute('aria-readonly') === null",
      target = editor
    )
  expect_identical(
    paparazzi::pz_evaluate(
      app,
      "actions.filter(x => x.type === 'history_transition_rejected' && x.requestId === firstRequest).map(x => x.reason).join('|')"
    ),
    "This message can no longer be resubmitted."
  )
  paparazzi::pz_expect_count(app, 1L, target = ".shiny-notification-error")
  expect_true(any(grepl(
    "Could not edit the saved message",
    history_pz_logs(app),
    fixed = TRUE
  )))
  expect_identical(readLines(file), before)
  expect_identical(
    paparazzi::pz_get_shiny_value(app, output = "provider_input"),
    "1:original"
  )

  # Injected stale completion/projection packets do not release a new hold.
  paparazzi::pz_act_click(app, save_button)
  paparazzi::pz_evaluate(
    app,
    "
    window.inject = action => sendInput('test_history_action', action, {priority: 'event'});
    inject({type: 'history_transition_complete', requestId: firstRequest});
    "
  )
  paparazzi::pz_wait_for_shiny_idle(app)
  paparazzi::pz_evaluate(
    app,
    "inject({type: 'history_edit_projection', requestId: firstRequest, index: 0, content: 'stale', attachments: []});"
  )
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_true(paparazzi::pz_evaluate(
    app,
    "heldEdit.requestId !== firstRequest && editor()?.getAttribute('aria-readonly') === 'true' && editor().textContent === draft"
  ))

  # The held edit, replayed unchanged, is accepted with the uploaded file.
  paparazzi::pz_evaluate(app, "sendEdit({});")
  paparazzi::pz_wait_for_js(
    app,
    "actions.some(x => x.type === 'history_edit_projection' && x.requestId === heldEdit.requestId)"
  )
  app |>
    paparazzi::pz_expect_js(
      "el => el.textContent.endsWith(':draft.txt')",
      target = "#provider_input"
    ) |>
    paparazzi::pz_wait_for_shiny_idle() |>
    paparazzi::pz_expect_count(0L, target = edit_box)
  record <- jsonlite::fromJSON(file, simplifyVector = FALSE)
  accepted <- record$nodes[[record$active_leaf]]
  expect_identical(accepted$input$attachments[[1]]$name, "draft.txt")
  # `input` alone owns the attachment row.
  expect_null(accepted$messages[[1]]$attachments)

  # After a read-only update, an unrelated completion leaves no edit box.
  paparazzi::pz_evaluate(
    app,
    sprintf(
      "inject({type: 'history_update', enabled: true, conversations: [], active_id: '%s', active_read_only: true});",
      record$id
    )
  )
  paparazzi::pz_expect_exists(app, readonly_chat)
  paparazzi::pz_evaluate(
    app,
    "inject({type: 'history_transition_complete', requestId: 'unrelated'});"
  )
  paparazzi::pz_wait_for_js(
    app,
    "actions.some(x => x.requestId === 'unrelated')"
  )
  expect_true(paparazzi::pz_evaluate(
    app,
    "editBox() === null && document.querySelector('#chat .shiny-chat-readonly') !== null"
  ))

  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- open_conversation(fresh, record$id)
  history_pz_expect_log(fresh, "draft.txt")
})
