# Real Chrome proof that a provider error is a durable, retryable checkpoint:
# the error footer and Retry are offered live and again after a fresh reload,
# and Retry against a healthy provider streams once into a new sibling. The
# file is parsed at each step. Driven through paparazzi; raw JavaScript is
# reserved for the unbound fault inputs and for counting transcript text.

errors_browser_setup <- function(env = parent.frame()) {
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
  footer <- paparazzi::pz_loc(
    "#chat .shiny-chat-message-footer-error",
    which = "first"
  )
  retry_button <- '#chat button[aria-label="Retry message"]'
  sibling_nav <- paparazzi::pz_loc(
    "#chat .shiny-chat-sibling-nav span",
    which = "first"
  )

  files <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  helpers <- list(
    history_dir = history_dir,
    app_dir = test_path("apps/history-v2-recovery"),
    box = box,
    footer = footer,
    retry_button = retry_button,
    sibling_nav = sibling_nav,
    ready = function(page) {
      paparazzi::pz_expect_js(
        page,
        "el => el.getAttribute('aria-readonly') === null",
        target = box
      )
    },
    # Flip an unbound provider input and wait for the app to absorb it.
    fault = function(page, input, on) {
      paparazzi::pz_evaluate(
        page,
        sprintf("Shiny.setInputValue('%s', %s)", input, tolower(on))
      )
      paparazzi::pz_wait_for_shiny_idle(page)
    },
    count_of = function(page, text) {
      as.integer(paparazzi::pz_evaluate(
        page,
        sprintf(
          "document.querySelector('#chat [role=log]').textContent.split(%s).length - 1",
          jsonlite::toJSON(text, auto_unbox = TRUE)
        )
      ))
    },
    parsed = function() {
      expect_length(files(), 1L)
      jsonlite::fromJSON(files(), simplifyVector = FALSE)
    },
    bytes = function() readBin(files(), "raw", n = file.info(files())$size),
    expect_counter = function(page, output, value) {
      paparazzi::pz_expect_shiny_value(
        page,
        value,
        output = output,
        compare = identical
      )
    }
  )
  list2env(helpers, envir = env)
  invisible(env)
}

test_that("browser records a provider error, restores its footer and retries it once", {
  errors_browser_setup()
  error_text <- "The response stream could not be started."

  # An answered exchange, then a provider that rejects the second.
  seed <- history_pz_open(app_dir)
  ready(seed)
  history_pz_submit(seed, "first")
  fault(seed, "provider_fault", TRUE)
  history_pz_enter(seed, "second")
  # The error footer and Retry are offered live, without a reload.
  paparazzi::pz_expect_visible(seed, footer)
  paparazzi::pz_expect_visible(seed, retry_button)
  paparazzi::pz_expect_enabled(seed, retry_button)
  expect_identical(
    paparazzi::pz_get_shiny_value(seed, output = "provider_calls"),
    "2"
  )
  history_pz_expect_log(seed, "second")
  history_pz_expect_log(seed, "echo: second", not = TRUE)
  paparazzi::pz_expect_text(seed, error_text, target = footer)
  # The failure is reported by an error notification, not as inline assistant
  # markdown in the transcript.
  paparazzi::pz_expect_exists(
    seed,
    "#shiny-notification-panel .shiny-notification-error"
  )
  history_pz_expect_log(seed, "An error occurred", not = TRUE)
  history_pz_expect_log(seed, "private-detail-4711", not = TRUE)
  paparazzi::pz_wait_for_shiny_idle(seed)
  failed <- parsed()
  expect_identical(failed$active_leaf, "n_0002")
  expect_identical(failed$nodes$n_0002$status, "error")
  expect_identical(failed$nodes$n_0002$checkpoint, "valid")
  expect_identical(failed$nodes$n_0002$error$message, error_text)
  # The input is the node's only row: no assistant row is fabricated.
  expect_length(failed$nodes$n_0002$messages, 0L)
  expect_false(grepl("private-detail-4711", rawToChar(bytes()), fixed = TRUE))
  paparazzi::pz_close(seed)
  on_disk <- bytes()

  # A fresh page shows the user bubble and the error affordance, not ordinary
  # content, and the provider is not called.
  app <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  app <- open_conversation(app, failed$id)
  history_pz_expect_log(app, "second")
  paparazzi::pz_expect_visible(app, footer)
  paparazzi::pz_expect_visible(app, retry_button)
  paparazzi::pz_wait_for_shiny_idle(app)
  paparazzi::pz_expect_text(app, error_text, target = footer)
  history_pz_expect_log(app, "echo: second", not = TRUE)
  expect_identical(
    paparazzi::pz_get_shiny_value(app, output = "provider_calls"),
    "0"
  )
  expect_identical(bytes(), on_disk)

  # With a healthy provider, Retry streams once into a new sibling.
  fault(app, "provider_fault", FALSE)
  paparazzi::pz_expect_enabled(app, retry_button)
  paparazzi::pz_act_click(app, retry_button)
  history_pz_expect_log(app, "echo: second")
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_counter(app, "provider_calls", "1")
  expect_identical(count_of(app, "echo: second"), 1L)
  paparazzi::pz_expect_text(app, "2 / 2", target = sibling_nav)
  paparazzi::pz_expect_count(app, 0L, target = footer)
  paparazzi::pz_close(app)

  retried <- parsed()
  expect_identical(retried$active_leaf, "n_0003")
  expect_identical(retried$nodes$n_0001$children, list("n_0002", "n_0003"))
  expect_identical(retried$nodes$n_0002, failed$nodes$n_0002)
  expect_identical(retried$nodes$n_0003$status, "ok")
  expect_identical(retried$nodes$n_0003$checkpoint, "valid")
  expect_identical(
    retried$nodes$n_0003$input$segments[[1]]$content,
    "second"
  )
})

test_that("browser keeps the partial reply of a failed stream live and after reload", {
  errors_browser_setup()

  seed <- history_pz_open(app_dir)
  ready(seed)
  history_pz_submit(seed, "first")
  fault(seed, "stream_fault", TRUE)
  history_pz_enter(seed, "second")
  history_pz_expect_log(seed, "echo: second")
  paparazzi::pz_expect_exists(seed, footer)
  paparazzi::pz_wait_for_shiny_idle(seed)
  # The partial reply is displayed once, and the failure is not inline text.
  expect_identical(count_of(seed, "echo: second"), 1L)
  history_pz_expect_log(seed, "private-detail-4711", not = TRUE)

  failed <- parsed()
  node <- failed$nodes$n_0002
  expect_identical(node$status, "error")
  expect_identical(node$checkpoint, "valid")
  expect_identical(
    vapply(node$messages, function(m) m$role, ""),
    "assistant"
  )
  expect_identical(node$messages[[1]]$segments[[1]]$content, "echo: second")
  expect_false(grepl("private-detail-4711", jsonlite::toJSON(failed)))
  paparazzi::pz_close(seed)

  # The same display, once, from the file.
  app <- history_pz_open(app_dir)
  app <- open_conversation(app, failed$id)
  history_pz_expect_log(app, "echo: second")
  paparazzi::pz_expect_exists(app, footer)
  paparazzi::pz_wait_for_shiny_idle(app)
  expect_identical(count_of(app, "echo: second"), 1L)
  expect_identical(
    paparazzi::pz_get_shiny_value(app, output = "provider_calls"),
    "0"
  )
  paparazzi::pz_close(app)
})
