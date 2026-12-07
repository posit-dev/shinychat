# Regression app for standalone `chat_append()` in a history chat: nothing
# was submitted, and the app appends complete messages from buttons, outside
# any exchange. The assistant and the programmatic user message each bring an
# HTML dependency (which sets a window flag when a page registers it), so a
# test can tell whether a fresh session received it. The conversation is
# stored in real files so a fresh page can restore it by id.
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

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

deps_dir <- normalizePath("deps")
sa_dep <- function(name) {
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = deps_dir),
    script = paste0(name, ".js")
  )
}

ui <- page_fillable(
  actionButton("append_assistant", "Append assistant"),
  actionButton("append_user", "Append user"),
  chat_ui("chat", fill = TRUE, placeholder = "Type a message")
)

server <- function(input, output, session) {
  chat_server(
    "chat",
    deterministic_chat(),
    history = history_options(
      store = FileConversationStore$new(
        Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
      ),
      scope = "browser-standalone-append",
      restore_mode = "url",
      title = NULL
    )
  )
  observeEvent(input$append_assistant, {
    chat_append(
      "chat",
      htmltools::tagList(
        htmltools::div(id = "sa-assistant", "standalone assistant"),
        sa_dep("sa-assistant-dep")
      ),
      session = session
    )
  })
  observeEvent(input$append_user, {
    chat_append(
      "chat",
      htmltools::tagList(
        htmltools::div(id = "sa-user", "standalone user"),
        sa_dep("sa-user-dep")
      ),
      role = "user",
      session = session
    )
  })
}

shinyApp(ui, server)
