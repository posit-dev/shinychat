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
  # The browser profile persists across launches (chromote starts Chrome
  # without a per-process user data dir), so an origin that an earlier
  # test app served still carries its storage. A stale
  # `shinychat-current:chat` id is read by the app's first boot, before
  # any test code runs: the boot tries to restore a conversation that
  # does not exist in this run's store, the restore fails, and
  # `new_chat()` clears the app's seeded model state. Wipe the origin
  # from a probe page so the app's first boot starts from nothing.
  probe <- paparazzi::pz_open(paste0(serve$url, "/__shinychat_storage_reset__"))
  withr::defer(paparazzi::pz_close(probe), envir = env)
  paparazzi::pz_evaluate(
    probe,
    "localStorage.clear(); sessionStorage.clear()"
  )
  paparazzi::pz_close(probe)
  page <- paparazzi::pz_local_page(serve, timeout = 15, .env = env)
  # Clean up after the test: registered after pz_local_page()'s own close
  # defer, so it runs first, while the page can still evaluate. Tests that
  # close their page manually (pz_close) skip this, which is why the boot
  # probe above, not teardown, carries the guarantee.
  withr::defer(
    tryCatch(
      paparazzi::pz_evaluate(
        page,
        "localStorage.clear(); sessionStorage.clear()"
      ),
      error = function(e) NULL
    ),
    envir = env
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
