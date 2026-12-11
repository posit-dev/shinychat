# Real Chrome proof, against R's served bundle, that a selected `ok` +
# `invalid` input-bearing leaf (shinychat#hcep) shows denied-leaf composer
# copy (never "not sent") and recovers through Retry or Edit.
# Driven through paparazzi; raw JavaScript is reserved for unbound inputs.

dlb_setup <- function(env = parent.frame()) {
  history_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )

  readonly_message <- "#chat .shiny-chat-readonly-message"
  retry_button <- '#chat button[aria-label="Retry message"]'
  not_sent <- "#chat .shiny-chat-message-not-sent"

  dlb_parsed <- function() {
    files <- list.files(
      history_dir,
      "\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
    expect_length(files, 1L)
    jsonlite::fromJSON(files, simplifyVector = FALSE)
  }

  # Flip an unbound save-fault input and wait for the app to absorb it.
  dlb_set_save_fault <- function(page, on) {
    paparazzi::pz_evaluate(
      page,
      sprintf("Shiny.setInputValue('save_fault', %s)", tolower(on))
    )
    page |>
      paparazzi::pz_expect_shiny_value(
        if (on) "on" else "off",
        output = "fault_mode",
        compare = identical
      ) |>
      paparazzi::pz_wait_for_shiny_idle()
  }

  dlb_ready <- function(page) {
    paparazzi::pz_expect_js(
      page,
      "el => el.getAttribute('aria-readonly') === null",
      target = "#chat [role=textbox]"
    )
  }

  dlb_expect_read_only <- function(page) {
    paparazzi::pz_expect_exists(page, readonly_message)
  }

  dlb_expect_editable <- function(page) {
    page |>
      paparazzi::pz_expect_count(0L, target = readonly_message) |>
      dlb_ready()
  }

  # Leaves "second" (n_0002) as an `ok` exchange with an invalid checkpoint.
  dlb_denied_leaf <- function(page) {
    dlb_ready(page)
    history_pz_submit(page, "first")
    dlb_set_save_fault(page, TRUE)
    history_pz_submit(page, "second")
    dlb_expect_read_only(page)
    paparazzi::pz_wait_for_shiny_idle(page)
    dlb_set_save_fault(page, FALSE)
  }

  dlb_check_denied_ui <- function(page) {
    # Denied-leaf copy, not the "not sent" or unloadable-model copy.
    page |>
      paparazzi::pz_expect_text(
        paparazzi::pz_regex(
          "saved context couldn't be verified",
          fixed = TRUE
        ),
        target = readonly_message
      ) |>
      paparazzi::pz_expect_text(
        paparazzi::pz_regex("Retry or edit your message", fixed = TRUE),
        target = readonly_message
      ) |>
      paparazzi::pz_expect_text(
        paparazzi::pz_regex("not sent", fixed = TRUE),
        target = readonly_message,
        not = TRUE
      ) |>
      paparazzi::pz_expect_text(
        paparazzi::pz_regex("model context", fixed = TRUE),
        target = readonly_message,
        not = TRUE
      )
    paparazzi::pz_expect_exists(page, retry_button)
    expect_identical(paparazzi::pz_get_count(page, target = not_sent), 0L)
  }

  dlb_edit_last <- function(page, text) {
    user_message <- paparazzi::pz_loc(
      "#chat .shiny-chat-user-message",
      which = "last"
    )
    edit_button <- paparazzi::pz_loc(
      "button[aria-label='Edit message']",
      within = user_message
    )
    edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"
    page |>
      paparazzi::pz_act_hover(user_message) |>
      paparazzi::pz_act_click(edit_button) |>
      paparazzi::pz_expect_visible(edit_box) |>
      paparazzi::pz_act_click(edit_box) |>
      paparazzi::pz_act_press("Mod+a") |>
      paparazzi::pz_act_type(text) |>
      paparazzi::pz_act_click('#chat button[aria-label="Save and resend"]') |>
      history_pz_expect_log(paste0("echo: ", text)) |>
      paparazzi::pz_wait_for_shiny_idle()
  }

  list2env(
    list(
      history_dir = history_dir,
      app_dir = test_path("apps/history-v2-denied-leaf"),
      retry_button = retry_button,
      dlb_parsed = dlb_parsed,
      dlb_denied_leaf = dlb_denied_leaf,
      dlb_check_denied_ui = dlb_check_denied_ui,
      dlb_edit_last = dlb_edit_last,
      dlb_expect_editable = dlb_expect_editable
    ),
    envir = env
  )
  invisible(env)
}

test_that("browser shows denied-leaf copy and Retry recovers an ok + invalid leaf", {
  dlb_setup()
  app <- history_pz_open(app_dir)
  dlb_denied_leaf(app)

  denied <- dlb_parsed()
  expect_identical(denied$active_leaf, "n_0002")
  expect_identical(denied$nodes$n_0002$status, "ok")
  expect_identical(denied$nodes$n_0002$checkpoint, "invalid")
  expect_null(denied$nodes$n_0002$not_sent)
  dlb_check_denied_ui(app)
  paparazzi::pz_expect_shiny_value(
    app,
    "2",
    output = "provider_calls",
    compare = identical
  )

  paparazzi::pz_act_click(app, retry_button)
  dlb_expect_editable(app)
  # The denied branch is not a checkpoint, so it is not a navigable sibling.
  paparazzi::pz_expect_shiny_value(
    app,
    "3",
    output = "provider_calls",
    compare = identical
  )

  # The retried exchange settles (candidate -> valid) after the terminal
  # write; wait for the stored record to reach its final shape.
  final <- history_pz_wait_for_record(history_dir, function(record) {
    identical(record$nodes$n_0003$checkpoint, "valid")
  })
  expect_identical(final$active_leaf, "n_0003")
  expect_identical(final$nodes$n_0003$parent_id, "n_0001")
  expect_identical(final$nodes$n_0003$status, "ok")
  expect_identical(final$nodes$n_0003$checkpoint, "valid")
  expect_identical(final$nodes$n_0003$input$segments[[1]]$content, "second")
  # The denied branch is preserved untouched.
  expect_identical(final$nodes$n_0002, denied$nodes$n_0002)
  paparazzi::pz_expect_count(app, 0L, target = retry_button)

  # Typed continuation works again from the recovered position. The
  # composer stays disabled until the retried exchange fully settles
  # client-side, which can lag the stored record and the read-only state.
  paparazzi::pz_wait_for_shiny_idle(app)
  paparazzi::pz_expect_js(
    app,
    "el => !el.classList.contains('disabled')",
    target = "#chat .shiny-chat-input"
  )
  history_pz_submit(app, "third")
  expect_identical(dlb_parsed()$nodes$n_0004$parent_id, "n_0003")
})

test_that("browser Edit recovers an ok + invalid leaf through its valid parent", {
  dlb_setup()
  app <- history_pz_open(app_dir)
  dlb_denied_leaf(app)
  denied <- dlb_parsed()
  dlb_check_denied_ui(app)

  dlb_edit_last(app, "replacement")
  dlb_expect_editable(app)

  final <- dlb_parsed()
  expect_identical(final$active_leaf, "n_0003")
  expect_identical(final$nodes$n_0003$parent_id, "n_0001")
  expect_identical(final$nodes$n_0003$checkpoint, "valid")
  expect_identical(
    final$nodes$n_0003$input$segments[[1]]$content,
    "replacement"
  )
  expect_identical(final$nodes$n_0002, denied$nodes$n_0002)
})
