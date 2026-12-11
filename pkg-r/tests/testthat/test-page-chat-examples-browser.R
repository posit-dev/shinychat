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
