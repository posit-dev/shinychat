# The public withdrawal app: the soft-deprecated manual history
# path. chat_server() registers the chat with history off, then
# chat_enable_history() wires file-backed history to it and returns the
# cancel() that withdraws the registration. A button exposes that cancel()
# so a browser test can press it and assert that the withdrawal keeps the
# transcript and removes Edit and the sibling controls. Conventions match the other history apps: a file
# store under SHINYCHAT_HISTORY_TEST_DIR and the deterministic echo client.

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

# chat_enable_history() is soft-deprecated; test-chat_history_public.R
# covers the warning itself, so this app silences it to keep its
# startup log clean.
options(lifecycle_verbosity = "quiet")

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- page_fillable(
  actionButton("withdraw", "Withdraw history"),
  chat_ui("chat", fill = TRUE)
)

server <- function(input, output, session) {
  client <- deterministic_chat()
  chat_server("chat", client, history = FALSE)
  withdraw_history <- chat_enable_history(
    "chat",
    client,
    options = history_options(
      store = FileConversationStore$new(
        dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
      ),
      scope = "browser-withdraw",
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    )
  )
  observeEvent(input$withdraw, withdraw_history())
}

shinyApp(ui, server)
