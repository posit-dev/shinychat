for (restore_mode in c("browser", "url")) {
  test_that(
    paste(
      "drawer manages and reloads native conversations in",
      restore_mode,
      "mode"
    ),
    {
      skip_if_shinytest2_unavailable()
      withr::local_envvar(
        SHINYCHAT_HISTORY_TEST_DIR = withr::local_tempdir(),
        SHINYCHAT_TEST_RESTORE_MODE = restore_mode,
        SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
          "helper-deterministic-chat.R"
        ))
      )
      app <- shinytest2::AppDriver$new(test_path("apps/history-v2-lifecycle"))
      withr::defer(app$stop())
      click <- function(selector) {
        app$wait_for_js(sprintf(
          "!!document.querySelector(%s)",
          jsonlite::toJSON(selector, auto_unbox = TRUE)
        ))
        app$click(selector = selector)
      }
      submit <- function(text) {
        app$run_js(sprintf(
          "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('insertText', false, '%s');",
          text
        ))
        browser <- app$get_chromote_session()
        for (type in c("keyDown", "keyUp")) {
          browser$Input$dispatchKeyEvent(
            type = type,
            key = "Enter",
            code = "Enter",
            windowsVirtualKeyCode = 13L
          )
        }
        app$wait_for_js(sprintf(
          "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
          text
        ))
        app$wait_for_idle()
      }
      open_history <- function() {
        click('#chat button[aria-label="Conversation history"]')
      }
      select <- function(title) {
        app$run_js(sprintf(
          "Array.from(document.querySelectorAll('.shiny-chat-history-item-select')).find(el => el.querySelector('.shiny-chat-history-item-title').textContent === '%s').click()",
          title
        ))
        app$wait_for_idle()
      }
      active_id <- function() {
        if (restore_mode == "url") {
          app$get_js(
            "new URLSearchParams(location.search).get('shinychat_conversation_id')"
          )
        } else {
          app$get_js("localStorage.getItem('shinychat-current:chat')")
        }
      }
      menu <- function(title, action) {
        app$wait_for_js(sprintf(
          "Array.from(document.querySelectorAll('.shiny-chat-history-item-title')).some(el => el.textContent === '%s')",
          title
        ))
        app$run_js(sprintf(
          "Array.from(document.querySelectorAll('.shiny-chat-history-item')).find(el => el.querySelector('.shiny-chat-history-item-title')?.textContent === '%s').querySelector('[aria-label=\"Conversation actions\"]').click()",
          title
        ))
        app$wait_for_js("!!document.querySelector('.shiny-chat-history-menu')")
        app$run_js(sprintf(
          "Array.from(document.querySelectorAll('.shiny-chat-history-menu button')).find(el => el.textContent.trim() === '%s').click()",
          action
        ))
      }
      app$wait_for_js(
        "document.querySelector('#chat')?.textContent.includes('Welcome')"
      )
      app$run_js("Shiny.setInputValue('choose_value', 'alpha')")
      app$wait_for_idle()
      submit("A")
      a <- active_id()
      expect_true(nzchar(a))
      open_history()
      click('button[aria-label="New conversation"]')
      app$wait_for_js(
        "!document.querySelector('#chat [role=log]').textContent.includes('echo: A')"
      )
      # Mechanism change: public registration re-requests the greeting
      # after New chat (chat_server()'s history settled hook); the manual
      # boot greeted only once.
      app$wait_for_js(
        "document.querySelector('#chat').textContent.includes('Welcome')"
      )
      app$run_js("Shiny.setInputValue('choose_value', 'beta')")
      app$wait_for_idle()
      submit("B")
      b <- active_id()
      expect_false(identical(a, b))
      open_history()
      select("A")
      expect_identical(app$get_value(output = "value"), "alpha")
      expect_identical(active_id(), a)
      app$run_js(
        "Shiny.setInputValue('change_prompt', 'Captured prompt'); Shiny.setInputValue('choose_value', 'unsaved');"
      )
      app$wait_for_idle()
      open_history()
      select("B")
      expect_identical(app$get_value(output = "value"), "beta")
      open_history()
      select("A")
      expect_identical(app$get_value(output = "value"), "alpha")
      submit("continue")
      expect_match(
        app$get_value(output = "context"),
        "^Captured prompt:alpha:A/echo: A$"
      )
      app$run_js(
        "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
      )
      app$wait_for_js(
        "!!document.querySelector('#chat button[aria-label=\"Save and resend\"]')"
      )
      app$run_js(
        "const box = document.querySelector('#chat button[aria-label=\"Save and resend\"]').parentElement.querySelector('[role=textbox]'); box.focus(); const range = document.createRange(); range.selectNodeContents(box); window.getSelection().removeAllRanges(); window.getSelection().addRange(range); document.execCommand('insertText', false, 'alternate');"
      )
      click('#chat button[aria-label="Save and resend"]')
      app$wait_for_js(
        "document.querySelector('#chat [role=log]').textContent.includes('echo: alternate')"
      )
      app$wait_for_idle()
      app$run_js(
        "Shiny.setInputValue('chat_message_navigate', {index: 2, direction: 'prev', requestId: 'previous'})"
      )
      app$wait_for_js(
        "document.querySelector('#chat [role=log]').textContent.includes('echo: continue')"
      )
      app$wait_for_idle()
      open_history()
      menu("A", "Rename")
      app$run_js(
        "const input = document.querySelector('input[aria-label=\"Rename conversation\"]'); input.focus(); input.select(); document.execCommand('insertText', false, 'Renamed A');"
      )
      browser <- app$get_chromote_session()
      browser$Input$dispatchKeyEvent(
        type = "keyDown",
        key = "Enter",
        code = "Enter",
        windowsVirtualKeyCode = 13L
      )
      browser$Input$dispatchKeyEvent(
        type = "keyUp",
        key = "Enter",
        code = "Enter",
        windowsVirtualKeyCode = 13L
      )
      app$wait_for_js(
        "document.querySelector('#active').textContent.endsWith(':Renamed A')"
      )
      menu("B", "Delete")
      click('button[aria-label="Confirm delete"]')
      app$wait_for_idle()
      expect_identical(active_id(), a)
      expect_true(app$get_js(
        "document.querySelector('#chat [role=log]').textContent.includes('echo: continue')"
      ))
      app$run_js("window.location.reload(); return true;")
      app$wait_for_js(
        "document.querySelector('#chat [role=log]')?.textContent.includes('echo: continue')"
      )
      expect_identical(active_id(), a)
      expect_identical(app$get_value(output = "value"), "alpha")
      expect_identical(
        app$get_value(output = "active"),
        paste0(a, ":Renamed A")
      )
      open_history()
      app$wait_for_js(
        "!!document.querySelector('.shiny-chat-history-item-title')"
      )
      expect_identical(
        app$get_js(
          "Array.from(document.querySelectorAll('.shiny-chat-history-item-title')).map(el => el.textContent).join(',')"
        ),
        "Renamed A"
      )
      menu("Renamed A", "Delete")
      click('button[aria-label="Confirm delete"]')
      app$wait_for_js(
        "!document.querySelector('#chat [role=log]').textContent.includes('echo: continue')"
      )
      expect_null(active_id())
    }
  )
}
