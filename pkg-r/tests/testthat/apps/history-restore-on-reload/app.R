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
  chat_server(
    "chat",
    deterministic_chat(),
    history = history_options(
      store = FileConversationStore$new(
        dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
      ),
      scope = "playwright-user",
      title = NULL
    )
  )
}

shinyApp(ui, server)
