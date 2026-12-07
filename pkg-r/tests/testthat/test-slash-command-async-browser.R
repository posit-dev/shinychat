# Type a slash command into the chat input and submit it. The palette item is
# clicked directly (rather than selecting via Enter) because Enter selects the
# first *filtered* item, which may be a different command whose name also
# matches the query (e.g. typing "/work" also matches "/worksync").
submit_slash_command <- function(page, command) {
  command_json <- jsonlite::toJSON(paste0("/", command), auto_unbox = TRUE)

  page |>
    paparazzi::pz_act_click("#chat [role=textbox]") |>
    paparazzi::pz_act_type(paste0("/", command))
  paparazzi::pz_wait_for_js(
    page,
    sprintf(
      "Array.from(document.querySelectorAll('.shiny-chat-slash-palette-name')).some(el => el.textContent === %s)",
      command_json
    )
  )
  paparazzi::pz_evaluate(
    page,
    sprintf(
      "Array.from(document.querySelectorAll('.shiny-chat-slash-palette-item')).find(el => el.querySelector('.shiny-chat-slash-palette-name')?.textContent === %s)?.click()",
      command_json
    )
  )
  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('.shiny-chat-slash-palette') === null"
  )
  # Confirm the intended command is what's actually in the editor before
  # submitting.
  paparazzi::pz_wait_for_js(
    page,
    sprintf(
      "document.querySelector('#chat [role=\"textbox\"]')?.innerText.trim() === %s",
      command_json
    )
  )
  page |>
    paparazzi::pz_act_press("Enter") |>
    paparazzi::pz_wait_for_shiny_idle()
}

expected_response <-
  "Why did the chicken cross the road? To get to the other side!"

wait_for_response <- function(page, timeout = 15) {
  tryCatch(
    {
      paparazzi::pz_wait_for_js(
        page,
        sprintf(
          paste(
            "Array.from(document.querySelectorAll(",
            "'#chat .shiny-chat-messages-content > *')).some(",
            "(el) => el.innerText.includes(%s))",
            sep = "\n"
          ),
          jsonlite::toJSON(expected_response, auto_unbox = TRUE)
        ),
        timeout = timeout
      )
      TRUE
    },
    error = function(e) FALSE
  )
}

message_list_text <- function(page) {
  paparazzi::pz_evaluate(
    page,
    paste(
      "Array.from(document.querySelectorAll(",
      "'#chat .shiny-chat-messages-content > *')).map(",
      "(element) => element.innerText)",
      sep = "\n"
    )
  )
}

test_that("slash-command handler can append a synchronous response", {
  page <- history_pz_open(test_path("apps/slash-command-async-stream"))

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#chat [role=\"textbox\"]') !== null"
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  submit_slash_command(page, "worksync")

  appeared <- wait_for_response(page)
  expect_true(
    appeared,
    info = sprintf(
      "The sync slash-command response never appeared. Message list: %s",
      paste(unlist(message_list_text(page)), collapse = " | ")
    )
  )
})

test_that("slash-command handler can stream an async response (issue #336)", {
  page <- history_pz_open(test_path("apps/slash-command-async-stream"))

  paparazzi::pz_wait_for_js(
    page,
    "document.querySelector('#chat [role=\"textbox\"]') !== null"
  )
  paparazzi::pz_wait_for_shiny_idle(page)

  submit_slash_command(page, "work")

  # The response takes ~1s to stream (0.5s initial sleep + per-chunk sleeps).
  # With the bug, `remove_loading` force-finalizes the streaming message the
  # moment the handler returns, so every chunk is dropped and the text never
  # appears.
  appeared <- wait_for_response(page)
  expect_true(
    appeared,
    info = sprintf(
      paste(
        "The async slash-command response never appeared in the chat.",
        "Message list contents at timeout: %s"
      ),
      paste(unlist(message_list_text(page)), collapse = " | ")
    )
  )
})
