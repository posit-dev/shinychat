test_that("held edits retain files on refusal and replay accepted files", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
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
  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(
    "document.querySelector('#chat [role=textbox]')?.getAttribute('aria-readonly') === null"
  )
  app$run_js(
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
    const composer = document.querySelector('#chat [role=textbox]');
    composer.focus();
    document.execCommand('insertText', false, 'original');
    "
  )
  app$run_js(
    "document.querySelector('#chat button[aria-label=\"Send message\"]').click()"
  )
  app$wait_for_js(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: original')"
  )
  app$wait_for_idle()
  file <- list.files(
    history_dir,
    "\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  before <- readLines(file)
  app$run_js(
    "
    document.querySelector('#chat button[aria-label=\"Edit message\"]').click();
    "
  )
  app$wait_for_js(
    "document.querySelector('.shiny-chat-edit-box input[type=file]') !== null"
  )
  app$run_js(
    "
    window.editBox = () => document.querySelector('.shiny-chat-edit-box');
    window.editor = () => editBox()?.querySelector('[role=textbox]');
    const box = editor();
    box.focus();
    document.execCommand('insertText', false, ' revised');
    window.draft = box.textContent;
    const files = new DataTransfer();
    files.items.add(new File(['hello attachment'], 'draft.txt', {type: 'text/plain'}));
    const upload = editBox().querySelector('input[type=file]');
    upload.files = files.files;
    upload.dispatchEvent(new Event('change', {bubbles: true}));
    "
  )
  app$wait_for_js("editBox().textContent.includes('draft.txt')")
  app$run_js(
    "
    window.save = () => editBox().querySelector('button[aria-label=\"Save and resend\"]').click();
    window.sendEdit = patch => sendInput('chat_message_edit', {...heldEdit, ...patch}, {priority: 'event'});
    save();
    "
  )
  app$wait_for_js("editor()?.getAttribute('aria-readonly') === 'true'")
  expect_true(app$get_js("heldEdit.attachments[0].name === 'draft.txt'"))
  app$run_js(
    "
    window.firstRequest = heldEdit.requestId;
    sendEdit({attachments: [{...heldEdit.attachments[0], mime: 'text/markdown'}]});
    "
  )
  app$wait_for_js(
    "actions.some(x => x.type === 'history_transition_complete' && x.requestId === firstRequest)"
  )
  expect_true(app$get_js(
    "editor()?.textContent === draft && editBox().textContent.includes('draft.txt')"
  ))
  expect_true(app$get_js("editor()?.getAttribute('aria-readonly') === null"))
  expect_identical(
    app$get_js(
      "actions.filter(x => x.type === 'history_transition_rejected' && x.requestId === firstRequest).map(x => x.reason).join('|')"
    ),
    "This message can no longer be resubmitted."
  )
  expect_true(app$get_js(
    "document.querySelectorAll('.shiny-notification-error').length === 1"
  ))
  expect_true(any(grepl(
    "Could not edit the saved message",
    app$get_logs()$message,
    fixed = TRUE
  )))
  expect_identical(readLines(file), before)
  expect_identical(app$get_value(output = "provider_input"), "1:original")
  app$run_js(
    "
    save();
    window.inject = action => sendInput('test_history_action', action, {priority: 'event'});
    inject({type: 'history_transition_complete', requestId: firstRequest});
    "
  )
  app$wait_for_idle()
  app$run_js(
    "inject({type: 'history_edit_projection', requestId: firstRequest, index: 0, content: 'stale', attachments: []});"
  )
  app$wait_for_idle()
  expect_true(app$get_js(
    "heldEdit.requestId !== firstRequest && editor()?.getAttribute('aria-readonly') === 'true' && editor().textContent === draft"
  ))
  app$run_js("sendEdit({});")
  app$wait_for_js(
    "actions.some(x => x.type === 'history_edit_projection' && x.requestId === heldEdit.requestId)"
  )
  app$wait_for_js(
    "document.querySelector('#provider_input').textContent.endsWith(':draft.txt')"
  )
  app$wait_for_idle()
  expect_true(app$get_js("editBox() == null"))
  record <- jsonlite::fromJSON(file, simplifyVector = FALSE)
  accepted <- record$nodes[[record$active_leaf]]
  expect_identical(accepted$input$attachments[[1]]$name, "draft.txt")
  expect_identical(
    accepted$messages[[1]]$attachments,
    accepted$input$attachments
  )
  app$run_js(sprintf(
    "inject({type: 'history_update', enabled: true, conversations: [], active_id: '%s', active_read_only: true, transition_protocol: 'completion-v2'});",
    record$id
  ))
  app$wait_for_js(
    "document.querySelector('#chat .shiny-chat-readonly') !== null"
  )
  app$run_js(
    "inject({type: 'history_transition_complete', requestId: 'unrelated'});"
  )
  app$wait_for_js("actions.some(x => x.requestId === 'unrelated')")
  expect_true(app$get_js(
    "editBox() === null && document.querySelector('#chat .shiny-chat-readonly') !== null"
  ))
  fresh <- shinytest2::AppDriver$new(app_dir)
  withr::defer(fresh$stop())
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  open_conversation(fresh, record$id)
  fresh$wait_for_js(
    "document.querySelector('#chat [role=log]').textContent.includes('draft.txt')"
  )
})
