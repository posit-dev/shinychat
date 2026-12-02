page_chat_example_path <- function(...) {
  installed_path <- system.file(
    "examples-shiny",
    ...,
    package = "shinychat"
  )
  if (nzchar(installed_path)) {
    return(installed_path)
  }

  testthat::test_path("..", "..", "inst", "examples-shiny", ...)
}

page_chat_example_names <- c(
  "page-chat-drawer-controls",
  "page-chat-navigation"
)

test_that("page-chat R examples parse and construct", {
  apps <- c(
    page_chat_example_path("page-chat-drawer-controls", "app.R"),
    page_chat_example_path("page-chat-navigation", "app.R")
  )

  for (app in apps) {
    expect_no_error(parse(file = app))

    env <- new.env(parent = globalenv())
    source(app, local = env)
    expect_s3_class(env$ui, "shiny.tag.list")
    if (basename(dirname(app)) == "page-chat-navigation") {
      html <- htmltools::renderTags(env$ui)$html
      expect_match(html, '<shiny-chat-history for="chat">', fixed = TRUE)
      expect_match(html, 'id="show_settings"', fixed = TRUE)
      expect_match(html, 'class="bi bi-gear-fill"', fixed = TRUE)
      expect_match(html, 'class="bi bi-info-circle-fill"', fixed = TRUE)
      expect_match(html, 'data-page-target="Notebook"', fixed = TRUE)
      expect_false(grepl('data-page-target="Settings"', html, fixed = TRUE))
      expect_match(html, 'id="model"', fixed = TRUE)
      expect_match(html, 'id="reasoning"', fixed = TRUE)
      expect_match(
        html,
        "AI can be wrong. Check your work.",
        fixed = TRUE
      )
      expect_match(
        paste(readLines(app, warn = FALSE), collapse = "\n"),
        "bslib::show_offcanvas",
        fixed = TRUE
      )
      expect_match(
        paste(readLines(app, warn = FALSE), collapse = "\n"),
        "chat_server(",
        fixed = TRUE
      )
    }
  }
})

test_that("page-chat navigation example mounts inline history", {
  skip_if_shinytest2_unavailable()

  app <- shinytest2::AppDriver$new(
    page_chat_example_path("page-chat-navigation"),
    name = "page-chat-navigation-example",
    width = 1440,
    height = 900,
    timeout = 30 * 1000
  )
  withr::defer(app$stop())

  app$wait_for_js(
    paste(
      "document.querySelector(",
      "'.shiny-chat-page-sidebar-panel[data-sidebar-for=\"home\"] ' +",
      "'.shiny-chat-history-inline') !== null;",
      sep = "\n"
    ),
    timeout = 30 * 1000
  )
  expect_equal(
    app$get_js(
      paste(
        "document.querySelectorAll(",
        "'.shiny-chat-page-sidebar-panel[data-sidebar-for=\"home\"] ' +",
        "'.shiny-chat-history-inline').length",
        sep = "\n"
      )
    ),
    1
  )
})

test_that("page-chat navigation example answers and lists the conversation", {
  skip_if_shinytest2_unavailable()

  app <- shinytest2::AppDriver$new(
    page_chat_example_path("page-chat-navigation"),
    name = "page-chat-navigation-answer-example",
    width = 1440,
    height = 900,
    timeout = 30 * 1000
  )
  withr::defer(app$stop())
  browser <- app$get_chromote_session()

  # The composer unlocks once the history owner's first history_update lands.
  box <- "document.querySelector('#chat [role=\"textbox\"]')"
  app$wait_for_js(
    paste0(box, "?.getAttribute('aria-readonly') === null"),
    timeout = 30 * 1000
  )
  app$run_js(paste0(
    box,
    ".focus(); document.execCommand('insertText', false, 'tide pools');"
  ))
  for (event in c("keyDown", "keyUp")) {
    browser$Input$dispatchKeyEvent(
      type = event,
      code = "Enter",
      key = "Enter",
      windowsVirtualKeyCode = 13,
      nativeVirtualKeyCode = 13
    )
  }
  log <- "document.querySelector('#chat [role=\"log\"]')"
  reply <- "Sonnet [med] replied to your message: tide pools"
  app$wait_for_js(
    paste0(log, "?.lastElementChild?.innerText === '", reply, "';"),
    timeout = 30 * 1000
  )
  expect_identical(
    unlist(app$get_js(paste0(
      "Array.from(",
      log,
      ".children, (el) => el.innerText)"
    ))),
    c("tide pools", reply)
  )

  # The exchange is listed in the home sidebar's inline history.
  items <- paste0(
    "document.querySelectorAll(",
    "'.shiny-chat-page-sidebar-panel[data-sidebar-for=\"home\"] ",
    ".shiny-chat-history-item')"
  )
  app$wait_for_js(paste0(items, ".length === 1;"), timeout = 30 * 1000)
  expect_equal(app$get_js(paste0(items, ".length")), 1)

  # The drawer content follows the submitted request.
  app$wait_for_js(
    paste0(
      "document.querySelector('#chat .shiny-chat-drawer')",
      "?.innerText.includes('Latest request: tide pools');"
    ),
    timeout = 30 * 1000
  )
  expect_true(app$get_js(
    "document.querySelector('#chat .shiny-chat-drawer').innerText.includes('Latest request: tide pools')"
  ))
})

test_that("page-chat navigation example returns home before showing artifact", {
  skip_if_shinytest2_unavailable()

  app <- shinytest2::AppDriver$new(
    page_chat_example_path("page-chat-navigation"),
    name = "page-chat-navigation-artifact-example",
    width = 1440,
    height = 900,
    timeout = 30 * 1000
  )
  withr::defer(app$stop())

  app$wait_for_js(
    "document.querySelector('shiny-chat-page #chat [role=\"textbox\"]') !== null;",
    timeout = 30 * 1000
  )
  app$click(selector = "button[data-page-target='Sources']")
  app$wait_for_idle(timeout = 30 * 1000)
  expect_identical(
    app$get_js("document.querySelector('shiny-chat-page')?.dataset.activePage"),
    "Sources"
  )

  app$click(selector = "#show_preview")
  app$wait_for_idle(timeout = 30 * 1000)
  expect_identical(
    app$get_js("document.querySelector('shiny-chat-page')?.dataset.activePage"),
    "__home__"
  )
  expect_true(
    isTRUE(app$get_js(
      "document.querySelector('#chat .shiny-chat-drawer')?.hidden === false"
    ))
  )
})

test_that("page-chat R examples are discoverable as package examples", {
  examples_dir <- page_chat_example_path()
  expect_true(dir.exists(examples_dir))
  expect_setequal(
    list.dirs(examples_dir, full.names = FALSE, recursive = FALSE),
    page_chat_example_names
  )

  for (name in page_chat_example_names) {
    example_dir <- system.file(
      "examples-shiny",
      name,
      package = "shinychat"
    )
    if (!nzchar(example_dir)) {
      example_dir <- page_chat_example_path(name)
    }
    expect_true(dir.exists(example_dir))
    expect_true(file.exists(file.path(example_dir, "app.R")))
  }
})
