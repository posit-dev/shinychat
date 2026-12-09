# Real Chrome proof that an incompatible position is browsable and
# recoverable: keyboard sibling navigation between a compatible B and an
# incompatible C, a read-only composer on C, a writable one back on B, and a
# fresh reload that stays read-only on C. The file is parsed at each step.
# Driven through paparazzi; raw JavaScript is reserved for unbound inputs.

recovery_browser_setup <- function(env = parent.frame()) {
  history_dir <- withr::local_tempdir(.local_envir = env)
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh page reopens the stored conversation through the public url
    # restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )

  box <- "#chat [role=textbox]"
  composer <- "#chat .shiny-chat-input"
  readonly_message <- "#chat .shiny-chat-readonly-message"
  retry_button <- '#chat button[aria-label="Retry message"]'
  stop_button <- '#chat button[aria-label="Stop generating"]'
  not_sent <- "#chat .shiny-chat-message-not-sent"

  files <- function() {
    list.files(
      history_dir,
      "\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  helpers <- list(
    history_dir = history_dir,
    app_dir = test_path("apps/history-v2-recovery"),
    box = box,
    composer = composer,
    readonly_message = readonly_message,
    retry_button = retry_button,
    stop_button = stop_button,
    not_sent = not_sent,
    ready = function(page) {
      paparazzi::pz_expect_js(
        page,
        "el => el.getAttribute('aria-readonly') === null",
        target = box
      )
    },
    settled = function(page, text) {
      page |>
        history_pz_expect_log(text) |>
        paparazzi::pz_wait_for_shiny_idle()
    },
    submit = function(page, text) {
      history_pz_submit(page, text)
    },
    edit_last = function(page, text) {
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
    },
    # Sibling navigation is operated from the keyboard: focus, then Enter.
    sibling_key = function(page, label) {
      button <- sprintf('#chat button[aria-label="%s version"]', label)
      page |>
        paparazzi::pz_expect_enabled(button) |>
        paparazzi::pz_act_focus(button) |>
        paparazzi::pz_expect_focused(button) |>
        paparazzi::pz_act_press("Enter")
    },
    read_only = function(page) {
      paparazzi::pz_expect_exists(page, readonly_message)
    },
    editable = function(page) {
      page |>
        paparazzi::pz_expect_count(0L, target = readonly_message) |>
        paparazzi::pz_expect_js(
          "el => el.getAttribute('aria-readonly') === null",
          target = box
        )
    },
    composer_hidden = function(page, hidden) {
      paparazzi::pz_expect_js(
        page,
        sprintf(
          "el => (el.closest('[hidden]') !== null) === %s",
          tolower(hidden)
        ),
        target = composer
      )
    },
    # Flip an unbound provider input and wait for the app to absorb it.
    hold_terminal = function(page, on) {
      paparazzi::pz_evaluate(
        page,
        sprintf("Shiny.setInputValue('hold_terminal', %s)", tolower(on))
      )
      paparazzi::pz_wait_for_shiny_idle(page)
    },
    parsed = function() {
      expect_length(files(), 1L)
      jsonlite::fromJSON(files(), simplifyVector = FALSE)
    },
    bytes = function() readBin(files(), "raw", n = file.info(files())$size),
    # Counters are read once after the page is idle, so a count that is
    # still moving cannot satisfy the assertion by passing through a value.
    expect_counter = function(page, output, value) {
      paparazzi::pz_wait_for_shiny_idle(page)
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = output),
        value
      )
    }
  )
  list2env(helpers, envir = env)
  invisible(env)
}

test_that("browser browses an incompatible position and recovers on a compatible one", {
  recovery_browser_setup()

  # Seed: X, B and an edited sibling C, with B selected.
  seed <- history_pz_open(app_dir)
  ready(seed)
  submit(seed, "first")
  submit(seed, "second")
  edit_last(seed, "replacement")
  sibling_key(seed, "Previous")
  settled(seed, "echo: second")
  expect_identical(parsed()$active_leaf, "n_0002")
  expect_identical(parsed()$nodes$n_0001$children, list("n_0002", "n_0003"))
  paparazzi::pz_close(seed)

  # C's recorded turns now use a version this build does not understand.
  store <- FileConversationStore$new(dir = history_dir)
  partition <- shinychat:::conversation_partition("chat", "browser-recovery")
  raw <- store$get(partition, store$list(partition)[[1]]$id)
  raw$nodes$n_0003$state[["shinychat:turns"]]$version <- 2L
  store$put(partition, raw)
  seeded <- parsed()
  expect_identical(
    seeded$nodes$n_0003$state[["shinychat:turns"]]$version,
    2L
  )

  app <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  app <- open_conversation(app, seeded$id)
  ready(app)
  history_pz_expect_log(app, "echo: second")
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_counter(app, "provider_calls", "0")
  expect_counter(app, "restore_calls", "1")

  # Keyboard Next shows C read-only: no model applied, values applied.
  sibling_key(app, "Next")
  history_pz_expect_log(app, "echo: replacement")
  read_only(app)
  paparazzi::pz_wait_for_shiny_idle(app)
  paparazzi::pz_expect_text(
    app,
    paparazzi::pz_regex("saved model context", fixed = TRUE),
    target = readonly_message
  )
  # The composer is hidden, and the read-only block offers New chat.
  composer_hidden(app, TRUE)
  paparazzi::pz_expect_exists(app, "#chat .shiny-chat-readonly-new-chat")
  expect_counter(app, "restore_calls", "2")
  expect_counter(app, "provider_calls", "0")
  on_c <- parsed()
  expect_identical(on_c$active_leaf, "n_0003")
  expect_identical(on_c$nodes$n_0003, seeded$nodes$n_0003)

  # Back on B the composer is writable and the provider answers once.
  sibling_key(app, "Previous")
  history_pz_expect_log(app, "echo: second")
  editable(app)
  composer_hidden(app, FALSE)
  expect_counter(app, "restore_calls", "3")
  submit(app, "again")
  expect_counter(app, "provider_calls", "1")
  recovered <- parsed()
  expect_identical(recovered$nodes$n_0004$checkpoint, "valid")
  expect_identical(recovered$nodes$n_0003, seeded$nodes$n_0003)

  # C, selected again, stays read-only across a fresh reload.
  sibling_key(app, "Next")
  read_only(app)
  paparazzi::pz_wait_for_shiny_idle(app)
  paparazzi::pz_close(app)
  on_disk <- bytes()
  expect_identical(parsed()$active_leaf, "n_0003")

  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- open_conversation(fresh, seeded$id)
  read_only(fresh)
  history_pz_expect_log(fresh, "echo: replacement")
  paparazzi::pz_wait_for_shiny_idle(fresh)
  expect_counter(fresh, "provider_calls", "0")
  expect_counter(fresh, "restore_calls", "1")
  expect_identical(bytes(), on_disk)
  paparazzi::pz_close(fresh)
  expect_identical(bytes(), on_disk)
})

test_that("browser Stop settles a cancelled exchange that reloads with Retry", {
  recovery_browser_setup()

  # Two answered exchanges, then a third whose stream is stopped in the page.
  seed <- history_pz_open(app_dir)
  ready(seed)
  submit(seed, "first")
  submit(seed, "second")
  hold_terminal(seed, TRUE)
  history_pz_enter(seed, "third")
  settled(seed, "echo: third")
  paparazzi::pz_expect_visible(seed, stop_button)
  paparazzi::pz_act_click(seed, stop_button)
  read_only(seed)
  paparazzi::pz_wait_for_shiny_idle(seed)
  stopped <- parsed()
  expect_identical(stopped$active_leaf, "n_0003")
  expect_identical(stopped$nodes$n_0003$status, "cancelled")
  expect_identical(stopped$nodes$n_0003$checkpoint, "invalid")
  expect_identical(stopped$nodes$n_0003$input$segments[[1]]$content, "third")
  expect_identical(
    stopped$nodes$n_0003$messages[[1]]$segments[[1]]$content,
    "echo: third"
  )
  expect_null(stopped$nodes$n_0003$state[["shinychat:turns"]])
  expect_null(stopped$nodes$n_0003$error)
  expect_identical(stopped$nodes$n_0002$checkpoint, "valid")
  # The held producer never settles, so this session withholds Retry. These
  # are one-shot reads: polling for absence would pass vacuously.
  expect_identical(paparazzi::pz_get_count(seed, target = retry_button), 0L)
  expect_identical(paparazzi::pz_get_count(seed, target = not_sent), 0L)
  paparazzi::pz_close(seed)
  on_disk <- bytes()

  # A fresh session shows the cancelled exchange with its partial reply and
  # offers Retry without calling the provider or on_restore.
  app <- history_pz_open(app_dir)
  app <- open_conversation(app, stopped$id)
  read_only(app)
  history_pz_expect_log(app, "echo: third")
  paparazzi::pz_expect_exists(app, retry_button)
  paparazzi::pz_wait_for_shiny_idle(app)
  history_pz_expect_log(app, "echo: second")
  expect_false(grepl(
    "was interrupted",
    paparazzi::pz_get_text(app, target = readonly_message),
    fixed = TRUE
  ))
  expect_identical(paparazzi::pz_get_count(app, target = not_sent), 0L)
  expect_counter(app, "provider_calls", "0")
  expect_counter(app, "restore_calls", "0")
  expect_identical(bytes(), on_disk)

  # Retry restores the second exchange and streams a new sibling.
  hold_terminal(app, FALSE)
  paparazzi::pz_act_click(app, retry_button)
  editable(app)
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_counter(app, "provider_calls", "1")
  expect_counter(app, "restore_calls", "1")
  paparazzi::pz_close(app)
  retried <- parsed()
  leaf <- retried$active_leaf
  expect_false(identical(leaf, "n_0003"))
  expect_identical(retried$nodes[[leaf]]$parent_id, "n_0002")
  expect_identical(retried$nodes[[leaf]]$status, "ok")
  expect_identical(retried$nodes$n_0003, stopped$nodes$n_0003)
})

test_that("browser sibling browsing replaces chat content a restore callback appends", {
  skip_if_shinytest2_unavailable()
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_TEST_RESTORE_NOTE = "1",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  list2env(rcb_helpers(history_dir), environment())
  app_dir <- test_path("apps/history-v2-recovery")

  app <- shinytest2::AppDriver$new(app_dir)
  withr::defer(app$stop())
  app$wait_for_js(ready)
  app$run_js(
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
  "
  )
  submit(app, "first")
  submit(app, "second")
  edit_last(app, "replacement")
  # The edit's own restore is not under test; count browsing from here.
  baseline <- as.integer(counter(app, "restore_calls"))

  # Browsing runs on_restore once; the note it appends is replaced by the
  # replay, so it does not trail the destination's history.
  app$run_js("window.actions.length = 0")
  sibling_key(app, "Previous")
  settled(app, "echo: second")
  app$wait_for_js(sprintf(
    "document.querySelector('#restore_calls').textContent === '%d'",
    baseline + 1L
  ))
  app$wait_for_idle()
  expect_false(app$get_js(sprintf(
    "%s.includes('restore note')",
    log_text
  )))
  expect_true(app$get_js(
    "(() => {
      const notes = actions.flatMap((a, i) => JSON.stringify(a).includes('restore note') ? [i] : []);
      const clears = actions.flatMap((a, i) => a.type === 'clear' ? [i] : []);
      return notes.length > 0 && Math.max(...notes) < Math.max(...clears);
    })()"
  ))

  # Forward browsing behaves the same way.
  app$run_js("window.actions.length = 0")
  sibling_key(app, "Next")
  settled(app, "echo: replacement")
  app$wait_for_js(sprintf(
    "document.querySelector('#restore_calls').textContent === '%d'",
    baseline + 2L
  ))
  app$wait_for_idle()
  expect_false(app$get_js(sprintf(
    "%s.includes('restore note')",
    log_text
  )))
})
