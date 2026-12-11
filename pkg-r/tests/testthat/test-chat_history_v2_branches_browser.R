test_that("browser browses and reloads branches with their model and app state", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh AppDriver reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-branches"))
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
  "
  )
  submit <- function(text, app = driver) {
    app$run_js(sprintf(
      "
      const box = document.querySelector('#chat [role=textbox]');
      box.focus(); document.execCommand('insertText', false, '%s');
    ",
      text
    ))
    browser <- app$get_chromote_session()
    browser$Input$dispatchKeyEvent(
      type = "keyDown",
      key = "Enter",
      code = "Enter",
      windowsVirtualKeyCode = 13L,
      nativeVirtualKeyCode = 13L
    )
    browser$Input$dispatchKeyEvent(
      type = "keyUp",
      key = "Enter",
      code = "Enter",
      windowsVirtualKeyCode = 13L,
      nativeVirtualKeyCode = 13L
    )

    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
      text
    ))
    app$wait_for_idle()
  }
  driver <- app
  submit("first")
  app$run_js("Shiny.setInputValue('choose_dataset', 'east')")
  app$wait_for_idle()
  submit("second")
  edit_last <- function(text) {
    app$run_js(
      "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
    )
    app$wait_for_js(
      "document.querySelector('#chat button[aria-label=\"Save and resend\"]') !== null"
    )
    app$run_js(sprintf(
      "
      const box = document.querySelector('#chat button[aria-label=\"Save and resend\"]').parentElement.querySelector('[role=textbox]');
      box.focus();
      const range = document.createRange();
      range.selectNodeContents(box);
      window.getSelection().removeAllRanges();
      window.getSelection().addRange(range);
      document.execCommand('insertText', false, '%s');
    ",
      text
    ))
    app$run_js(
      "
      document.querySelector('#chat button[aria-label=\"Save and resend\"]').click();
    "
    )

    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
      text
    ))
    app$wait_for_idle()
  }
  edit_last("replacement")
  app$wait_for_js(
    "actions.some(action => action.type === 'update_siblings' && Object.values(action.data).some(x => x.index === 1 && x.total === 2))"
  )
  expect_true(app$get_js(
    "actions.filter(x => x.type === 'history_edit_projection').length === 1"
  ))
  expect_true(app$get_js(
    "actions.filter(x => x.type === 'input_received').length === 2"
  ))
  expect_true(app$get_js(
    "actions.some(x => x.type === 'chunk' && x.content === 'echo: replacement')"
  ))
  expect_true(app$get_js(
    "document.querySelector('#chat [role=log]').textContent.match(/replacement/g)?.length === 2"
  ))
  files <- list.files(
    history_dir,
    pattern = "\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  record <- jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
  conv_id <- record$id
  expect_identical(record$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(record$active_leaf, "n_0003")
  expect_identical(record$nodes$n_0001$selected_child, "n_0003")
  expect_identical(record$nodes$n_0002$input$segments[[1]]$content, "second")
  expect_identical(
    record$nodes$n_0003$input$segments[[1]]$content,
    "replacement"
  )

  app$run_js("Shiny.setInputValue('choose_dataset', 'west')")
  app$wait_for_idle()
  submit("descendant")
  edit_last("newest")
  browse <- function(direction, expected, leaf, selected, position = 0L) {
    app$run_js(sprintf(
      "Array.from(document.querySelectorAll('#chat button[aria-label=\"%s version\"]')).at(%d).click()",
      direction,
      position
    ))
    app$wait_for_js(sprintf(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
      expected
    ))
    app$wait_for_idle()
    record <- jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
    expect_identical(record$active_leaf, leaf)
    expect_identical(record$nodes$n_0001$selected_child, selected)
  }
  check_restored <- function(dataset, prefix, check_next = FALSE) {
    expect_identical(app$get_value(output = "dataset"), dataset)
    expect_identical(
      app$get_value(output = "restored_context"),
      paste0(dataset, ": ", prefix)
    )
    record <- hist_v2_record_from_list(jsonlite::fromJSON(
      files[[1]],
      simplifyVector = FALSE
    ))
    expect_identical(hist_v2_resolve_values(record)$dataset, dataset)

    # Continue from a copy so the other browser's later selection does not
    # overwrite this independent continuation.
    copy <- withr::local_tempdir()
    expect_true(file.copy(
      list.files(history_dir, full.names = TRUE),
      copy,
      recursive = TRUE
    ))
    withr::local_envvar(SHINYCHAT_HISTORY_TEST_DIR = copy)
    fresh <- shinytest2::AppDriver$new(test_path("apps/history-v2-branches"))
    withr::defer(fresh$stop())
    # Mechanism change: the conversation is reached through the public url
    # restore instead of the boot-time restore_id.
    open_conversation(fresh, conv_id)
    fresh$wait_for_js(sprintf(
      "document.querySelector('#dataset').textContent === '%s'",
      dataset
    ))
    submit("continued", fresh)
    expect_identical(
      fresh$get_value(output = "provider_context"),
      paste0(dataset, ": ", prefix)
    )
    if (check_next) {
      fresh$run_js(
        "document.querySelector('#chat button[aria-label=\"Next version\"]').click()"
      )
      # The saved selection must win over the newer sibling after reload.
      fresh$wait_for_idle()
      expect_match(
        fresh$get_js("document.querySelector('#chat [role=log]').textContent"),
        "echo: descendant",
        fixed = TRUE
      )
    }
  }
  browse("Previous", "descendant", "n_0004", "n_0003", position = -1L)
  browse("Previous", "second", "n_0002", "n_0002")
  expect_false(app$get_js(
    "document.querySelector('#chat [role=log]').textContent.includes('descendant')"
  ))
  check_restored(
    "east",
    "first | echo: first | second | echo: second",
    check_next = TRUE
  )
  browse("Next", "descendant", "n_0004", "n_0003")
  check_restored(
    "west",
    "first | echo: first | replacement | echo: replacement | descendant | echo: descendant"
  )
})
