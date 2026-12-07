# Regression app for out-of-band UI in a history chat: the app's client
# appends a side-channel notice from inside `stream_async()`, after the user's
# input is admitted and before the reply stream opens (the R analog of
# pkg-py/tests/playwright/chat/history_out_of_band). One exchange therefore
# displays three messages: the user's input, the notice, and the streamed
# reply. The conversation is stored in real files so a fresh page can restore
# it by id.
library(shiny)
library(bslib)
library(rlang)

# Load development sources in the app process when the test supplies a root.
# During R CMD check the root is empty, so this tests the installed package.
dev_package <- Sys.getenv("SHINYCHAT_TEST_DEV_PACKAGE")
if (nzchar(dev_package)) {
  pkgload::load_all(
    dev_package,
    export_all = FALSE,
    attach_testthat = FALSE,
    quiet = TRUE
  )
}
library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- page_fillable(
  chat_ui("chat", fill = TRUE, placeholder = "Type a message")
)

server <- function(input, output, session) {
  client <- deterministic_chat(
    before_stream = function(contents) {
      chat_append(
        "chat",
        htmltools::HTML('<div id="oob-marker">out-of-band notice</div>'),
        session = session
      )
    }
  )
  chat_server(
    "chat",
    client,
    history = history_options(
      store = FileConversationStore$new(
        Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
      ),
      scope = "browser-out-of-band",
      restore_mode = "url",
      title = NULL
    )
  )
}

shinyApp(ui, server)
