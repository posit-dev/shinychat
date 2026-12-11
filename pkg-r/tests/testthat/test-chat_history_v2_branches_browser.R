# Real-Chrome proof for branch browsing, edits, and per-branch app state,
# driven through paparazzi. The app stores its record in a temporary
# directory; a fresh page reopens the stored conversation through the public
# url restore (?shinychat_conversation_id), not a boot-time restore_id.
test_that("browser browses and reloads branches with their model and app state", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-branches")
  app <- history_pz_open(app_dir)
  box <- "#chat [role=textbox]"
  log <- "#chat [role=log]"
  paparazzi::pz_expect_js(
    app,
    "el => el.getAttribute('aria-readonly') === null",
    target = box
  )
  # Raw JavaScript is reserved for wire interception and unbound inputs.
  paparazzi::pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
  "
  )

  edit_last <- function(page, text) {
    user_message <- paparazzi::pz_loc(
      "#chat .shiny-chat-user-message",
      which = "last"
    )
    edit_button <- paparazzi::pz_loc(
      "button[aria-label='Edit message']",
      within = user_message
    )
    edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"
    save_button <- '#chat button[aria-label="Save and resend"]'
    page |>
      paparazzi::pz_act_hover(user_message) |>
      paparazzi::pz_act_click(edit_button) |>
      paparazzi::pz_expect_visible(edit_box) |>
      paparazzi::pz_expect_exists(save_button) |>
      paparazzi::pz_act_click(edit_box) |>
      paparazzi::pz_act_press("Mod+a") |>
      paparazzi::pz_act_type(text) |>
      paparazzi::pz_act_click(save_button) |>
      history_pz_expect_log(paste0("echo: ", text)) |>
      paparazzi::pz_wait_for_shiny_idle()
  }
  # Sibling navigation is operated from the keyboard: focus, then Enter.
  # `position` picks among several sibling navs the way the log orders them.
  sibling_key <- function(page, label, position = 0L) {
    selector <- sprintf('#chat button[aria-label="%s version"]', label)
    which <- if (position == -1L) "last" else "first"
    button <- paparazzi::pz_loc(selector, which = which)
    page |>
      paparazzi::pz_expect_enabled(button) |>
      paparazzi::pz_act_focus(button) |>
      paparazzi::pz_expect_focused(button) |>
      paparazzi::pz_act_press("Enter")
  }
  record_path <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  browse <- function(page, direction, expected, leaf, selected, position = 0L) {
    page |>
      sibling_key(direction, position) |>
      history_pz_expect_log(paste0("echo: ", expected)) |>
      paparazzi::pz_wait_for_shiny_idle()
    history_pz_wait_for_record(
      history_dir,
      function(record) {
        identical(record$active_leaf, leaf) &&
          identical(record$nodes$n_0001$selected_child, selected)
      }
    )
  }
  check_restored <- function(dataset, prefix, check_next = FALSE) {
    paparazzi::pz_expect_shiny_value(
      app,
      dataset,
      output = "dataset",
      compare = identical
    )
    paparazzi::pz_expect_shiny_value(
      app,
      paste0(dataset, ": ", prefix),
      output = "restored_context",
      compare = identical
    )
    record <- hist_v2_record_from_list(jsonlite::fromJSON(
      record_path(),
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
    fresh <- history_pz_open(app_dir)
    fresh <- open_conversation(fresh, conv_id)
    paparazzi::pz_expect_text(fresh, dataset, target = "#dataset")
    history_pz_submit(fresh, "continued")
    paparazzi::pz_expect_shiny_value(
      fresh,
      paste0(dataset, ": ", prefix),
      output = "provider_context",
      compare = identical
    )
    if (check_next) {
      fresh |>
        paparazzi::pz_act_click('#chat button[aria-label="Next version"]') |>
        paparazzi::pz_wait_for_shiny_idle()
      # The saved selection must win over the newer sibling after reload.
      history_pz_expect_log(fresh, "echo: descendant")
    }
  }

  history_pz_submit(app, "first")
  paparazzi::pz_evaluate(app, "Shiny.setInputValue('choose_dataset', 'east')")
  paparazzi::pz_wait_for_shiny_idle(app)
  history_pz_submit(app, "second")
  edit_last(app, "replacement")
  paparazzi::pz_wait_for_js(
    app,
    "actions.some(action => action.type === 'update_siblings' && Object.values(action.data).some(x => x.index === 1 && x.total === 2))"
  )
  paparazzi::pz_expect_js(
    app,
    "() => actions.filter(x => x.type === 'history_edit_projection').length === 1"
  )
  paparazzi::pz_expect_js(
    app,
    "() => actions.filter(x => x.type === 'input_received').length === 2"
  )
  paparazzi::pz_expect_js(
    app,
    "() => actions.some(x => x.type === 'chunk' && x.content === 'echo: replacement')"
  )
  paparazzi::pz_expect_js(
    app,
    "el => (el.textContent.match(/replacement/g) || []).length === 2",
    target = log
  )
  record <- history_pz_wait_for_record(
    history_dir,
    function(record) {
      identical(record$nodes$n_0001$children, list("n_0002", "n_0003")) &&
        identical(record$active_leaf, "n_0003")
    }
  )
  conv_id <- record$id
  expect_identical(record$nodes$n_0001$selected_child, "n_0003")
  expect_identical(record$nodes$n_0002$input$segments[[1]]$content, "second")
  expect_identical(
    record$nodes$n_0003$input$segments[[1]]$content,
    "replacement"
  )

  paparazzi::pz_evaluate(app, "Shiny.setInputValue('choose_dataset', 'west')")
  paparazzi::pz_wait_for_shiny_idle(app)
  history_pz_submit(app, "descendant")
  edit_last(app, "newest")
  browse(app, "Previous", "descendant", "n_0004", "n_0003", position = -1L)
  browse(app, "Previous", "second", "n_0002", "n_0002")
  history_pz_expect_log(app, "descendant", not = TRUE)
  check_restored(
    "east",
    "first | echo: first | second | echo: second",
    check_next = TRUE
  )
  browse(app, "Next", "descendant", "n_0004", "n_0003")
  check_restored(
    "west",
    "first | echo: first | replacement | echo: replacement | descendant | echo: descendant"
  )
})
