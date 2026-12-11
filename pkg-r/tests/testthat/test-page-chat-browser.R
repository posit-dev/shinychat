test_that("page_chat navigation and sidebars work in a real Shiny app", {
  page <- history_pz_open(
    test_path("apps/page-chat-drawer")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  page_state <- function() {
    jsonlite::fromJSON(paparazzi::pz_evaluate(
      page,
      paste(
        "(() => {",
        "const root = document.querySelector('shiny-chat-page');",
        "const aside = root?.querySelector('.shiny-chat-page-sidebar');",
        "const panels = Array.from(",
        "root?.querySelectorAll('.shiny-chat-page-panel') || []);",
        "const controls = root?.querySelector('.shiny-chat-page-controls');",
        "return JSON.stringify({",
        "  active: root?.dataset.activePage,",
        "  asideHidden: aside?.hidden,",
        "  sidebarKey: aside?.dataset.sidebarKey,",
        "  sidebarOpen: aside?.dataset.sidebarOpen,",
        "  sidebarWidth: aside?.dataset.sidebarWidth,",
        "  toggleExpanded: root?.querySelector(",
        "    '.shiny-chat-page-sidebar-toggle')?.getAttribute('aria-expanded'),",
        "  visiblePanels: panels.filter((panel) => !panel.hidden).length,",
        "  controls: controls?.parentElement?.className,",
        "  toolbarInput: root?.querySelector(",
        "    '.shiny-chat-page-toolbar input')?.id,",
        "  toolbarValue: root?.querySelector(",
        "    '.shiny-chat-page-toolbar input')?.value,",
        "  visibleToolbarContentCount: root?.querySelectorAll(",
        "    '.shiny-chat-page-toolbar-scoped > .shiny-chat-page-toolbar-content')?.length,",
        "  toolbarSourceHidden: root?.querySelector(",
        "    '.shiny-chat-page-toolbar-sources')?.hidden",
        "});",
        "})()",
        sep = "\n"
      )
    ))
  }

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('shiny-chat-page #chat [role=\"textbox\"]') !== null"
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  initial <- page_state()
  expect_identical(initial$active, "__home__")
  expect_false(initial$asideHidden)
  expect_identical(initial$sidebarKey, "home")
  expect_identical(initial$sidebarOpen, "open")
  expect_identical(initial$sidebarWidth, "280px")
  expect_identical(initial$toggleExpanded, "true")
  expect_equal(initial$visiblePanels, 1)
  expect_match(initial$controls, "mount-desktop", fixed = TRUE)
  expect_identical(initial$toolbarInput, "home_toolbar")
  expect_equal(initial$visibleToolbarContentCount, 1)
  expect_true(initial$toolbarSourceHidden)
  paparazzi::pz_evaluate(
    page,
    "document.querySelector('#home_toolbar').value = 'home toolbar state';"
  )

  paparazzi::pz_act_click(page, "button[data-page-target='settings']")
  paparazzi::pz_wait_for_shiny_idle(page)

  settings <- page_state()
  expect_identical(settings$active, "settings")
  expect_true(settings$asideHidden)
  expect_identical(settings$sidebarKey, "page-2")
  expect_identical(settings$sidebarOpen, "closed")
  expect_identical(settings$sidebarWidth, "320px")
  expect_identical(settings$toggleExpanded, "false")
  expect_equal(settings$visiblePanels, 1)
  expect_identical(settings$toolbarInput, "settings_toolbar")
  expect_equal(settings$visibleToolbarContentCount, 1)
  paparazzi::pz_evaluate(
    page,
    "document.querySelector('#settings_toolbar').value = 'settings toolbar state';"
  )
  expect_true(
    paparazzi::pz_evaluate(
      page,
      paste(
        "document.querySelector(",
        "'button[data-page-target=\"settings\"]')?.getAttribute('aria-current')",
        sep = "\n"
      )
    ) ==
      "page"
  )

  paparazzi::pz_act_click(page, ".shiny-chat-page-sidebar-toggle")
  paparazzi::pz_wait_for_shiny_idle(page)
  opened <- page_state()
  expect_false(opened$asideHidden)
  expect_identical(opened$toggleExpanded, "true")

  paparazzi::pz_act_click(page, "button[data-page-target='about']")
  paparazzi::pz_wait_for_shiny_idle(page)
  about <- page_state()
  expect_identical(about$active, "about")
  expect_true(about$asideHidden)
  expect_null(about$sidebarKey)
  expect_null(about$sidebarOpen)
  expect_equal(about$visiblePanels, 1)
  expect_null(about$toolbarInput)
  expect_equal(about$visibleToolbarContentCount, 0)

  paparazzi::pz_act_click(page, "button[data-page-home]")
  paparazzi::pz_wait_for_shiny_idle(page)
  home <- page_state()
  expect_identical(home$active, "__home__")
  expect_false(home$asideHidden)
  expect_identical(home$sidebarKey, "home")
  expect_identical(home$sidebarOpen, "open")
  expect_identical(home$toolbarInput, "home_toolbar")
  expect_identical(home$toolbarValue, "home toolbar state")
  expect_equal(home$visibleToolbarContentCount, 1)

  paparazzi::pz_act_click(page, "button[data-page-target='empty']")
  paparazzi::pz_wait_for_shiny_idle(page)
  empty <- page_state()
  expect_identical(empty$toolbarInput, NULL)
  expect_equal(empty$visibleToolbarContentCount, 0)
  expect_equal(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#home_toolbar').length"
    ),
    1
  )
  expect_equal(
    paparazzi::pz_evaluate(
      page,
      "document.querySelectorAll('#settings_toolbar').length"
    ),
    1
  )

  paparazzi::pz_act_click(page, "button[data-page-target='settings']")
  paparazzi::pz_wait_for_shiny_idle(page)
  settings_return <- page_state()
  expect_identical(settings_return$toolbarInput, "settings_toolbar")
  expect_identical(settings_return$toolbarValue, "settings toolbar state")
  expect_equal(settings_return$visibleToolbarContentCount, 1)

  paparazzi::pz_device(page, width = 700, height = 900)
  paparazzi::pz_wait_for_shiny_idle(page)
  narrow <- page_state()
  expect_match(narrow$controls, "mount-mobile", fixed = TRUE)

  paparazzi::pz_act_click(page, ".shiny-chat-page-sidebar-toggle")
  paparazzi::pz_wait_for_shiny_idle(page)
  mobile <- jsonlite::fromJSON(paparazzi::pz_evaluate(
    page,
    paste(
      "(() => {",
      "const root = document.querySelector('shiny-chat-page');",
      "const aside = root?.querySelector('.shiny-chat-page-sidebar');",
      "return JSON.stringify({",
      "  menuOpen: root?.hasAttribute('data-mobile-menu-open'),",
      "  role: aside?.getAttribute('role'),",
      "  focused: document.activeElement === aside",
      "});",
      "})()",
      sep = "\n"
    )
  ))
  expect_true(isTRUE(mobile$menuOpen))
  expect_identical(mobile$role, "dialog")
  expect_true(isTRUE(mobile$focused))

  paparazzi::pz_evaluate(
    page,
    paste(
      "document.dispatchEvent(new KeyboardEvent('keydown', {",
      "  key: 'Escape', bubbles: true",
      "}));",
      sep = "\n"
    )
  )
  paparazzi::pz_wait_for_shiny_idle(page)
  closed <- jsonlite::fromJSON(paparazzi::pz_evaluate(
    page,
    paste(
      "(() => {",
      "const root = document.querySelector('shiny-chat-page');",
      "const toggle = root?.querySelector('.shiny-chat-page-sidebar-toggle');",
      "return JSON.stringify({",
      "  menuOpen: root?.hasAttribute('data-mobile-menu-open'),",
      "  focused: document.activeElement === toggle",
      "});",
      "})()",
      sep = "\n"
    )
  ))
  expect_false(isTRUE(closed$menuOpen))
  expect_true(isTRUE(closed$focused))
})

nav_visibility_state <- function(page) {
  jsonlite::fromJSON(paparazzi::pz_evaluate(
    page,
    paste(
      "(() => {",
      "const root = document.querySelector('shiny-chat-page');",
      "const controls = {};",
      "root?.querySelectorAll('.shiny-chat-page-nav button[data-page-target]')",
      "  .forEach((button) => {",
      "    controls[button.dataset.pageTarget] = button.hidden;",
      "  });",
      "return JSON.stringify({",
      "  active: root?.dataset.activePage,",
      "  input: document.querySelector('#page_value')?.textContent.trim(),",
      "  controls: controls,",
      "});",
      "})()",
      sep = "\n"
    )
  ))
}

nav_visibility_wait_active <- function(page, value) {
  paparazzi::pz_wait_for_js(
    page,
    sprintf(
      "document.querySelector('shiny-chat-page')?.dataset.activePage === '%s'",
      value
    )
  )
}

nav_visibility_wait_input <- function(page, value) {
  paparazzi::pz_wait_for_js(
    page,
    sprintf(
      "document.querySelector('#page_value')?.textContent.trim() === '%s'",
      value
    )
  )
}

nav_visibility_open_offcanvas <- function(page) {
  paparazzi::pz_act_click(page, "#nav_controls")
  paparazzi::pz_wait_for_js(
    page,
    "!!document.querySelector('.offcanvas.show #select_about')"
  )
}

test_that("page_chat supports bslib nav_select in a real Shiny app", {
  page <- history_pz_open(
    test_path("apps/page-chat-nav-visibility")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  # The input binding round-trips the initial home value to the server.
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#page_value')?.textContent.trim() === '__home__'"
  )
  nav_visibility_open_offcanvas(page)
  initial <- nav_visibility_state(page)
  expect_identical(initial$active, "__home__")
  # The nav_panel_hidden() control is pre-rendered but hidden.
  expect_true(isTRUE(initial$controls$secret))
  expect_false(isTRUE(initial$controls$about))
  expect_false(isTRUE(initial$controls$nested))

  # nav_select drives the page and the server-visible input value.
  paparazzi::pz_act_click(page, "#select_about")
  nav_visibility_wait_active(page, "about")
  nav_visibility_wait_input(page, "about")

  # Menu children are selectable.
  paparazzi::pz_act_click(page, "#select_nested")
  nav_visibility_wait_active(page, "nested")
  nav_visibility_wait_input(page, "nested")

  # Hidden panels stay selectable; the control remains hidden.
  paparazzi::pz_act_click(page, "#select_secret")
  nav_visibility_wait_active(page, "secret")
  nav_visibility_wait_input(page, "secret")
  secret <- nav_visibility_state(page)
  expect_true(isTRUE(secret$controls$secret))

  # Hiding a selected pre-hidden page returns home.
  paparazzi::pz_act_click(page, "#hide_secret")
  nav_visibility_wait_active(page, "__home__")
  nav_visibility_wait_input(page, "__home__")

  # nav_select returns home via the reserved value.
  paparazzi::pz_act_click(page, "#select_nested")
  nav_visibility_wait_active(page, "nested")
  paparazzi::pz_act_click(page, "#select_home")
  nav_visibility_wait_active(page, "__home__")
  nav_visibility_wait_input(page, "__home__")
})

test_that("page_chat supports bslib nav_hide/nav_show in a real Shiny app", {
  page <- history_pz_open(
    test_path("apps/page-chat-nav-visibility")
  )
  paparazzi::pz_device(page, width = 1440, height = 900)

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#page_value')?.textContent.trim() === '__home__'"
  )
  nav_visibility_open_offcanvas(page)

  # Hiding a non-active page hides only its nav control.
  paparazzi::pz_act_click(page, "#hide_about")
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector(\"button[data-page-target='about']\")?.hidden === true"
  )
  hidden <- nav_visibility_state(page)
  expect_identical(hidden$active, "__home__")
  expect_false(isTRUE(hidden$controls$nested))

  # nav_show reveals the control without selecting the page.
  paparazzi::pz_act_click(page, "#show_about")
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector(\"button[data-page-target='about']\")?.hidden === false"
  )
  expect_identical(nav_visibility_state(page)$active, "__home__")

  # Hiding the active page returns home and the input value follows.
  paparazzi::pz_act_click(page, "#select_about")
  nav_visibility_wait_active(page, "about")
  paparazzi::pz_act_click(page, "#hide_about")
  nav_visibility_wait_active(page, "__home__")
  nav_visibility_wait_input(page, "__home__")
  paparazzi::pz_act_click(page, "#show_about")
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector(\"button[data-page-target='about']\")?.hidden === false"
  )

  # nav_show(select = TRUE) reveals the hidden panel's control and selects it.
  paparazzi::pz_act_click(page, "#show_secret_select")
  nav_visibility_wait_active(page, "secret")
  nav_visibility_wait_input(page, "secret")
  revealed <- nav_visibility_state(page)
  expect_false(isTRUE(revealed$controls$secret))

  # Error cases (hiding home, unknown target) leave the app fully functional.
  paparazzi::pz_act_click(page, "#select_home")
  nav_visibility_wait_active(page, "__home__")
  paparazzi::pz_act_click(page, "#hide_home")
  paparazzi::pz_act_click(page, "#hide_unknown")
  paparazzi::pz_wait_for_shiny_idle(page)
  after_errors <- nav_visibility_state(page)
  expect_identical(after_errors$active, "__home__")
  expect_false(isTRUE(after_errors$controls$about))
  expect_false(isTRUE(after_errors$controls$nested))

  paparazzi::pz_act_click(page, "#select_nested")
  nav_visibility_wait_active(page, "nested")
  nav_visibility_wait_input(page, "nested")
})
