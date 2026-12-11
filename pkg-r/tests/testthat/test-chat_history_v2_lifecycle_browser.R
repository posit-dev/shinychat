# Real-Chrome lifecycle proof for the v2 history drawer using paparazzi.
# Raw JavaScript is reserved for localStorage, URLs, and unbound test inputs.

lifecycle_history_row <- function(title) {
  paparazzi::pz_loc(
    ".shiny-chat-history-item",
    match = paparazzi::pz_js(sprintf(
      "el => el.querySelector('.shiny-chat-history-item-title')?.textContent === %s",
      jsonlite::toJSON(title, auto_unbox = TRUE)
    ))
  )
}

# The drawer slides in; wait for its animation to finish so later clicks
# land on settled controls.
lifecycle_open_history <- function(page) {
  page |>
    paparazzi::pz_act_click(
      '#chat button[aria-label="Conversation history"]'
    ) |>
    paparazzi::pz_expect_visible(".shiny-chat-history-drawer") |>
    paparazzi::pz_wait_for_js(
      "document.querySelector('.shiny-chat-history').getAnimations({subtree: true}).every(a => a.playState !== 'running')"
    )
}

lifecycle_select <- function(page, title) {
  page |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      ".shiny-chat-history-item-select",
      within = lifecycle_history_row(title)
    )) |>
    paparazzi::pz_wait_for_shiny_idle()
}

lifecycle_menu <- function(page, title, action) {
  page |>
    paparazzi::pz_act_hover(lifecycle_history_row(title)) |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      "[aria-label='Conversation actions']",
      within = lifecycle_history_row(title)
    )) |>
    paparazzi::pz_expect_visible(".shiny-chat-history-menu") |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      ".shiny-chat-history-menu button",
      match = action
    ))
}

lifecycle_edit_latest <- function(page, text) {
  user_message <- paparazzi::pz_loc(
    "#chat .shiny-chat-user-message",
    which = "last"
  )
  edit_button <- paparazzi::pz_loc(
    "button[aria-label='Edit message']",
    within = user_message
  )
  edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"

  page |>
    paparazzi::pz_act_hover(user_message) |>
    paparazzi::pz_act_click(edit_button) |>
    paparazzi::pz_expect_visible(edit_box) |>
    paparazzi::pz_act_click(edit_box) |>
    paparazzi::pz_act_press("Mod+a") |>
    paparazzi::pz_act_type(text) |>
    paparazzi::pz_act_click('#chat button[aria-label="Save and resend"]') |>
    history_pz_expect_log(paste0("echo: ", text)) |>
    paparazzi::pz_wait_for_shiny_idle()
}

for (restore_mode in c("browser", "url")) {
  test_that(
    paste(
      "drawer manages and reloads native conversations in",
      restore_mode,
      "mode"
    ),
    {
      page <- history_pz_open(
        test_path("apps/history-v2-lifecycle"),
        envvars = c(
          SHINYCHAT_HISTORY_TEST_DIR = withr::local_tempdir(),
          SHINYCHAT_TEST_RESTORE_MODE = restore_mode,
          SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
            "helper-deterministic-chat.R"
          ))
        )
      )
      active_id <- function() {
        if (restore_mode == "url") {
          paparazzi::pz_evaluate(
            page,
            "new URLSearchParams(location.search).get('shinychat_conversation_id')"
          )
        } else {
          paparazzi::pz_evaluate(
            page,
            "localStorage.getItem('shinychat-current:chat')"
          )
        }
      }
      set_input <- function(name, value) {
        paparazzi::pz_evaluate(
          page,
          sprintf(
            "Shiny.setInputValue(%s, %s)",
            jsonlite::toJSON(name, auto_unbox = TRUE),
            jsonlite::toJSON(value, auto_unbox = TRUE)
          )
        )
        paparazzi::pz_wait_for_shiny_idle(page)
      }

      page |>
        paparazzi::pz_expect_text(
          paparazzi::pz_regex("Welcome", fixed = TRUE),
          target = "#chat"
        )
      set_input("choose_value", "alpha")
      history_pz_submit(page, "A")
      a <- active_id()
      expect_true(nzchar(a))
      lifecycle_open_history(page)
      page |>
        paparazzi::pz_act_click('button[aria-label="New conversation"]') |>
        history_pz_expect_log("echo: A", not = TRUE)
      # Mechanism change: public registration re-requests the greeting
      # after New chat (chat_server()'s history settled hook); the manual
      # boot greeted only once.
      page |>
        paparazzi::pz_expect_text(
          paparazzi::pz_regex("Welcome", fixed = TRUE),
          target = "#chat"
        )
      set_input("choose_value", "beta")
      history_pz_submit(page, "B")
      b <- active_id()
      expect_false(identical(a, b))
      lifecycle_open_history(page)
      lifecycle_select(page, "A")
      page |>
        paparazzi::pz_expect_shiny_value(
          "alpha",
          output = "value",
          compare = identical
        )
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = "value"),
        "alpha"
      )
      expect_identical(active_id(), a)
      paparazzi::pz_evaluate(
        page,
        "Shiny.setInputValue('change_prompt', 'Captured prompt'); Shiny.setInputValue('choose_value', 'unsaved');"
      )
      paparazzi::pz_wait_for_shiny_idle(page)
      lifecycle_open_history(page)
      lifecycle_select(page, "B")
      page |>
        paparazzi::pz_expect_shiny_value(
          "beta",
          output = "value",
          compare = identical
        )
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = "value"),
        "beta"
      )
      lifecycle_open_history(page)
      lifecycle_select(page, "A")
      page |>
        paparazzi::pz_expect_shiny_value(
          "alpha",
          output = "value",
          compare = identical
        )
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = "value"),
        "alpha"
      )
      history_pz_submit(page, "continue")
      expect_match(
        paparazzi::pz_get_shiny_value(page, output = "context"),
        "^Captured prompt:alpha:A/echo: A$"
      )
      lifecycle_edit_latest(page, "alternate")
      page |>
        paparazzi::pz_act_click(
          '#chat button[aria-label="Previous version"]'
        ) |>
        history_pz_expect_log("echo: continue") |>
        paparazzi::pz_wait_for_shiny_idle()
      lifecycle_open_history(page)
      lifecycle_menu(page, "A", "Rename")
      page |>
        paparazzi::pz_act_click('input[aria-label="Rename conversation"]') |>
        # Mod+a and paparazzi::pz_act_select_text() do not select an <input>'s value.
        paparazzi::pz_act_press("End") |>
        paparazzi::pz_act_press("Shift+Home") |>
        paparazzi::pz_act_type("Renamed A") |>
        paparazzi::pz_act_press("Enter") |>
        paparazzi::pz_expect_shiny_value(
          paste0(a, ":Renamed A"),
          output = "active",
          compare = identical
        )
      lifecycle_menu(page, "B", "Delete")
      page |>
        paparazzi::pz_act_click('button[aria-label="Confirm delete"]') |>
        paparazzi::pz_wait_for_shiny_idle()
      expect_identical(active_id(), a)
      expect_true(paparazzi::pz_evaluate(
        page,
        "document.querySelector('#chat [role=log]').textContent.includes('echo: continue')"
      ))
      page <- paparazzi::pz_nav_reload(page)
      history_pz_expect_log(page, "echo: continue")
      expect_identical(active_id(), a)
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = "value"),
        "alpha"
      )
      expect_identical(
        paparazzi::pz_get_shiny_value(page, output = "active"),
        paste0(a, ":Renamed A")
      )
      lifecycle_open_history(page)
      paparazzi::pz_wait_for_js(
        page,
        "!!document.querySelector('.shiny-chat-history-item-title')"
      )
      expect_identical(
        paparazzi::pz_evaluate(
          page,
          "Array.from(document.querySelectorAll('.shiny-chat-history-item-title')).map(el => el.textContent).join(',')"
        ),
        "Renamed A"
      )
      lifecycle_menu(page, "Renamed A", "Delete")
      page |>
        paparazzi::pz_act_click('button[aria-label="Confirm delete"]') |>
        history_pz_expect_log("echo: continue", not = TRUE)
      # The transcript clears before the navigation update that drops the
      # conversation id, so wait for the browser to let go of it.
      paparazzi::pz_wait_for_js(
        page,
        "new URLSearchParams(window.location.search).get('shinychat_conversation_id') === null && localStorage.getItem('shinychat-current:chat') === null"
      )
      expect_null(active_id())
    }
  )
}
