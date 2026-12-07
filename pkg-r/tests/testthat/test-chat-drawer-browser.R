test_that("R drawer actions render dynamic Shiny content and preserve state", {
  page <- history_pz_open(
    test_path("apps/page-chat-drawer")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  drawer_state <- function() {
    jsonlite::fromJSON(paparazzi::pz_evaluate(
      page,
      paste(
        "(() => {",
        "const panel = document.querySelector('#chat .shiny-chat-drawer');",
        "const marker = panel?.querySelector(",
        "'.drawer-dependency-marker');",
        "const input = panel?.querySelector('#drawer_text');",
        "return JSON.stringify({",
        "  hidden: panel?.hidden,",
        "  title: panel?.querySelector('h2')?.innerText,",
        "  label: panel?.querySelector('.drawer-content-label')?.innerText,",
        "  value: input?.value,",
        "  echo: panel?.querySelector('#drawer_echo')?.innerText,",
        "  border: marker ? getComputedStyle(marker).borderTopColor : null",
        "});",
        "})()",
        sep = "\n"
      )
    ))
  }

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#chat .shiny-chat-drawer') !== null"
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  initial <- drawer_state()
  expect_true(isTRUE(initial$hidden))
  expect_identical(initial$title, "Initial drawer")

  paparazzi::pz_act_click(page, "#show_drawer")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector(",
      "'#chat .shiny-chat-drawer:not([hidden]) .drawer-content-label'",
      ")?.innerText === 'Initial content'",
      sep = "\n"
    )
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  shown <- drawer_state()
  expect_false(isTRUE(shown$hidden))
  expect_identical(shown$title, "Initial drawer")
  expect_identical(shown$label, "Initial content")
  expect_identical(shown$value, "Initial")
  expect_identical(shown$border, "rgb(24, 119, 242)")

  paparazzi::pz_set_value(page, "browser value", target = "#drawer_text")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector('#chat #drawer_echo')?.innerText ===",
      jsonlite::toJSON("Echo: browser value", auto_unbox = TRUE),
      sep = "\n"
    )
  )

  paparazzi::pz_act_click(page, "#update_drawer")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector(",
      "'#chat .shiny-chat-drawer:not([hidden]) h2'",
      ")?.innerText === 'Updated drawer'",
      sep = "\n"
    )
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  updated <- drawer_state()
  expect_identical(updated$title, "Updated drawer")
  expect_identical(updated$label, "Updated content")
  expect_identical(updated$value, "Updated")
  expect_identical(updated$border, "rgb(24, 119, 242)")

  paparazzi::pz_act_click(page, "#hide_drawer")
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#chat .shiny-chat-drawer')?.hidden === true"
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  paparazzi::pz_act_click(page, "#show_preserved")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector(",
      "'#chat .shiny-chat-drawer:not([hidden]) #drawer_text'",
      ")?.value === 'Updated'",
      sep = "\n"
    )
  )
  paparazzi::pz_wait_for_shiny_idle(page)
  preserved <- drawer_state()
  expect_false(isTRUE(preserved$hidden))
  expect_identical(preserved$title, "Updated drawer")
  expect_identical(preserved$value, "Updated")

  paparazzi::pz_act_click(page, "#toggle_drawer")
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#chat .shiny-chat-drawer')?.hidden === true"
  )
  paparazzi::pz_act_click(page, "#toggle_drawer")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector(",
      "'#chat .shiny-chat-drawer:not([hidden]) #drawer_text'",
      ")?.value === 'Updated'",
      sep = "\n"
    )
  )

  paparazzi::pz_act_click(page, "button[data-page-target='settings']")
  paparazzi::pz_wait_for_shiny_idle(page)
  expect_true(
    paparazzi::pz_evaluate(
      page,
      paste(
        "document.querySelector('#chat')?.closest(",
        "'.shiny-chat-page-panel')?.hidden === true",
        sep = "\n"
      )
    )
  )

  paparazzi::pz_act_click(page, "button[data-page-home]")
  paparazzi::pz_wait_for_js(
    page,
    paste(
      "document.querySelector('shiny-chat-page')?.dataset.activePage ===",
      "'__home__' && document.querySelector(",
      "'#chat .shiny-chat-drawer:not([hidden]) #drawer_text'",
      ")?.value === 'Updated'",
      sep = "\n"
    )
  )
  paparazzi::pz_wait_for_shiny_idle(page)
  after_navigation <- drawer_state()
  expect_false(isTRUE(after_navigation$hidden))
  expect_identical(after_navigation$title, "Updated drawer")
  expect_identical(after_navigation$value, "Updated")
  expect_identical(after_navigation$echo, "Echo: Updated")
})
