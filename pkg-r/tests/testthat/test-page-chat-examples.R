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

test_that("page-chat R examples are discoverable as package examples", {
  examples_dir <- page_chat_example_path()
  expect_true(dir.exists(examples_dir))
  # Subset, not setequal: examples-shiny/ also ships non-page-chat
  # examples (e.g. mcp-console).
  expect_true(all(
    page_chat_example_names %in%
      list.dirs(examples_dir, full.names = FALSE, recursive = FALSE)
  ))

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
