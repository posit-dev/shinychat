# Minimal history-off app for the chat_ui() history-mark browser tests.
#
# A default (marked) chat_ui("chat") is paired with a history-off
# chat_server(): the server's startup history_update(enabled = FALSE) must
# unlock the composer immediately -- no user-visible history is restored --
# and the deterministic echo client must answer a submitted message.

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
  chat_ui("chat", fill = TRUE)
)

server <- function(input, output, session) {
  client <- deterministic_chat()
  chat_server("chat", client, history = FALSE)
}

shinyApp(ui, server)
