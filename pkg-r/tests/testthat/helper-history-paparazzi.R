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
  viewport = NULL,
  env = parent.frame()
) {
  skip_if_paparazzi_unavailable()
  page <- paparazzi::pz_local_page(
    app_dir,
    envvars = c(
      envvars,
      SHINYCHAT_TEST_DEV_PACKAGE = history_pz_dev_root()
    ),
    timeout = 15,
    .env = env
  )
  if (!is.null(viewport)) {
    history_pz_set_viewport(page, viewport[[1]], viewport[[2]])
  }
  page
}

# Resize the emulated viewport (width, height in CSS pixels).
history_pz_set_viewport <- function(page, width, height) {
  page$page$session$Emulation$setDeviceMetricsOverride(
    width = width,
    height = height,
    deviceScaleFactor = 1,
    mobile = FALSE
  )
  invisible(page)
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
