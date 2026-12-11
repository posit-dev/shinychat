# A history app whose displayed content needs HTML dependencies: the model's
# tool card (its icon brings `hd-model-dep`) and a slash command's HTML
# (which brings `hd-slash-dep`). Each dependency sets a window flag when the
# page registers it, so a test can tell whether a session received it.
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
hd_dep <- function(name) {
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = deps_dir),
    script = paste0(name, ".js")
  )
}

ui <- page_fillable(
  chat_ui("chat", fill = TRUE, placeholder = "Type a message")
)

server <- function(input, output, session) {
  client <- deterministic_tool_chat(hd_dep("hd-model-dep"))
  store <- FileConversationStore$new(Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR"))
  chat <- chat_server(
    "chat",
    client,
    history = history_options(
      store = store,
      scope = "browser-v2-html-deps",
      restore_mode = "url",
      title = NULL
    )
  )
  chat$slash_command("widget", "Show a widget", function() {
    chat$append(htmltools::tagList(
      htmltools::div(id = "hd-widget", "widget"),
      hd_dep("hd-slash-dep")
    ))
  })
}

shinyApp(ui, server)
