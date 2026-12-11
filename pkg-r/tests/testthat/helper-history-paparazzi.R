skip_if_paparazzi_unavailable <- function() {
  testthat::skip_on_cran()
  testthat::skip_if_not_installed("paparazzi")
  testthat::skip_if_not_installed("chromote")

  chrome <- tryCatch(
    chromote::find_chrome(),
    error = function(...) NULL
  )
  if (
    is.null(chrome) ||
      length(chrome) == 0 ||
      is.na(chrome[[1]]) ||
      !file.exists(chrome[[1]])
  ) {
    testthat::skip("A Chrome or Chromium executable is required.")
  }
}

history_pz_dev_root <- function() {
  if (
    testthat::is_checking() ||
      !requireNamespace("pkgload", quietly = TRUE) ||
      !pkgload::is_dev_package("shinychat")
  ) {
    return("")
  }
  normalizePath(test_path("..", ".."), winslash = "/", mustWork = TRUE)
}

history_pz_open <- function(
  app_dir,
  envvars = character(),
  env = parent.frame()
) {
  skip_if_paparazzi_unavailable()
  serve <- paparazzi::pz_serve_shiny(
    app_dir,
    envvars = c(
      envvars,
      SHINYCHAT_TEST_DEV_PACKAGE = history_pz_dev_root()
    ),
    timeout = 15
  )
  withr::defer(
    tryCatch(serve$stop(), error = function(e) NULL),
    envir = env
  )
  # Each page gets its own browser context, so no localStorage or
  # sessionStorage survives from earlier tests or earlier R processes (a
  # stale `shinychat-current:chat` id would make the app's first boot try
  # to restore a conversation missing from this run's store). The context
  # closes with the calling test's frame, after the page.
  browser_context <- paparazzi::pz_local_browser_context(.env = env)
  page <- paparazzi::pz_local_page(
    serve,
    browser_context = browser_context,
    timeout = 15,
    .env = env
  )
  page
}

# Pages opened from an app path own their PaparazziServe handle.
history_pz_logs <- function(page) {
  page$app$logs()
}

history_pz_goto_query <- function(page, query) {
  base_url <- sub("[?#].*$", "", paparazzi::pz_get_url(page))
  paparazzi::pz_nav_goto(page, paste0(base_url, "?", query))
}

history_pz_open_conversation <- function(page, id) {
  history_pz_goto_query(
    page,
    paste0(
      "shinychat_conversation_id=",
      utils::URLencode(id, reserved = TRUE)
    )
  )
}

history_pz_expect_log <- function(page, text, not = FALSE) {
  page |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex(text, fixed = TRUE),
      target = "#chat [role=log]",
      not = not
    )
}

history_pz_expect_last_log <- function(page, text) {
  page |>
    paparazzi::pz_expect_text(
      text,
      target = "#chat [role=log] > :last-child"
    )
}

history_pz_enter <- function(page, text) {
  page |>
    paparazzi::pz_act_click("#chat [role=textbox]") |>
    paparazzi::pz_act_press("Mod+a") |>
    paparazzi::pz_act_type(text) |>
    paparazzi::pz_act_press("Enter")
}

history_pz_submit <- function(page, text) {
  page |>
    history_pz_enter(text) |>
    history_pz_expect_last_log(paste0("echo: ", text)) |>
    paparazzi::pz_wait_for_shiny_idle()
}

history_pz_records <- function(history_dir) {
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  records <- lapply(files, jsonlite::fromJSON, simplifyVector = FALSE)
  stats::setNames(records, vapply(records, function(r) r$id, ""))
}

history_pz_wait_for_record <- function(
  history_dir,
  predicate,
  timeout = 15
) {
  deadline <- Sys.time() + timeout
  repeat {
    records <- tryCatch(
      history_pz_records(history_dir),
      error = function(...) list()
    )
    if (length(records) == 1L && isTRUE(predicate(records[[1]]))) {
      return(records[[1]])
    }
    if (Sys.time() > deadline) {
      details <- paste(
        capture.output(str(records, max.level = 4)),
        collapse = "\n"
      )
      stop(
        "Stored record did not reach the expected state\n",
        details,
        call. = FALSE
      )
    }
    Sys.sleep(0.05)
  }
}
