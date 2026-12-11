# The startup app: chat_ui(history = FALSE) driven by a
# hand-built observeEvent() + chat_append() loop, with no chat_server()
# anywhere. Conventions match apps/history-public: the deterministic echo
# client from SHINYCHAT_DETERMINISTIC_CHAT, and real keyboard input from
# the browser test.
#
# The input handler for a hand-built chat shapes input$chat_user_input
# into ellmer contents (the typed text first), so the loop splices it
# into the client with !!! the way the chat_ui() documentation shows.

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
  chat_ui("chat", fill = TRUE, history = FALSE)
)

server <- function(input, output, session) {
  client <- deterministic_chat("Be brief.")
  observeEvent(input$chat_user_input, {
    req(input$chat_user_input)
    chat_append("chat", client$stream_async(!!!input$chat_user_input))
  })
}

shinyApp(ui, server)
