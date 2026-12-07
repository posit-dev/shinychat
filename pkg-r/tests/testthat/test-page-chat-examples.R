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
  page <- history_pz_open(
    page_chat_example_path("page-chat-navigation")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector(",
      "'.shiny-chat-page-sidebar-panel[data-sidebar-for=\"home\"] ' +",
      "'.shiny-chat-history-inline') !== null",
      sep = "\n"
    )
  )
  expect_equal(
    paparazzi::pz_evaluate(
      page,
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
  page <- history_pz_open(
    page_chat_example_path("page-chat-navigation")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  # The composer unlocks once the history owner's first history_update lands.
  box <- "document.querySelector('#chat [role=\"textbox\"]')"
  paparazzi::pz_wait_for_js(
    page,
    paste0(box, "?.getAttribute('aria-readonly') === null")
  )
  history_pz_enter(page, "tide pools")
  log <- "document.querySelector('#chat [role=\"log\"]')"
  reply <- "Sonnet [med] replied to your message: tide pools"
  paparazzi::pz_wait_for_js(
    page,
    paste0(log, "?.lastElementChild?.innerText === '", reply, "'")
  )
  expect_identical(
    unlist(paparazzi::pz_evaluate(
      page,
      paste0(
        "Array.from(",
        log,
        ".children, (el) => el.innerText)"
      )
    )),
    c("tide pools", reply)
  )

  # The exchange is listed in the home sidebar's inline history.
  items <- paste0(
    "document.querySelectorAll(",
    "'.shiny-chat-page-sidebar-panel[data-sidebar-for=\"home\"] ",
    ".shiny-chat-history-item')"
  )
  paparazzi::pz_wait_for_js(page, paste0(items, ".length === 1"))
  expect_equal(paparazzi::pz_evaluate(page, paste0(items, ".length")), 1)

  # The drawer content follows the submitted request.
  paparazzi::pz_wait_for_js(
    page,
    paste0(
      "document.querySelector('#chat .shiny-chat-drawer')",
      "?.innerText.includes('Latest request: tide pools')"
    )
  )
  expect_true(paparazzi::pz_evaluate(
    page,
    "document.querySelector('#chat .shiny-chat-drawer').innerText.includes('Latest request: tide pools')"
  ))
})

test_that("page-chat navigation example returns home before showing artifact", {
  page <- history_pz_open(
    page_chat_example_path("page-chat-navigation")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('shiny-chat-page #chat [role=\"textbox\"]') !== null"
  )
  paparazzi::pz_act_click(page, "button[data-page-target='Sources']")
  paparazzi::pz_wait_for_shiny_idle(page)
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelector('shiny-chat-page')?.dataset.activePage"
    ),
    "Sources"
  )

  paparazzi::pz_act_click(page, "#show_preview_sources")
  paparazzi::pz_wait_for_shiny_idle(page)
  expect_identical(
    paparazzi::pz_evaluate(
      page,
      "document.querySelector('shiny-chat-page')?.dataset.activePage"
    ),
    "__home__"
  )
  expect_true(
    isTRUE(paparazzi::pz_evaluate(
      page,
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
