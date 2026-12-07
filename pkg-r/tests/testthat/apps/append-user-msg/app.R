library(shiny)
library(bslib)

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

ui <- page_fillable(
  chat_ui("chat", fill = TRUE, history = FALSE)
)

server <- function(input, output, session) {
  # Append a user message from the server on init
  # (same code path as bookmark restoration via client_set_ui)
  observe({
    chat_append("chat", "A user message", role = "user")
    chat_append("chat", "An assistant reply")
  })
}

shinyApp(ui, server)
