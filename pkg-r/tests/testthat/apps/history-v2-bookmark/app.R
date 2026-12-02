library(shiny)
library(rlang)
library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

# Server bookmarks save under `<appDir>/shiny_bookmarks` by default, which
# would write into the repo. Route Shiny's save/load through a directory the
# test created up front, and name it as `bookmarkSaveDir` so the package's
# state-directory cleanup (`delete_bookmark_state()`) looks there too.
bookmark_dir <- Sys.getenv("SHINYCHAT_BOOKMARK_DIR")
state_dir_interface <- function(id, callback) {
  state_dir <- file.path(bookmark_dir, id)
  dir.create(state_dir, recursive = TRUE, showWarnings = FALSE)
  callback(state_dir)
}
shiny::enableBookmarking("server")
shiny::shinyOptions(
  bookmarkSaveDir = bookmark_dir,
  save.interface = state_dir_interface,
  load.interface = state_dir_interface
)

ui <- function(request) {
  bslib::page_fluid(
    bookmarkButton(),
    textOutput("active"),
    chat_ui("chat")
  )
}
server <- function(input, output, session) {
  client <- deterministic_chat("Original prompt")
  store <- FileConversationStore$new(Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR"))
  chat <- chat_server("chat", client, history = FALSE, greeting = "Welcome")
  shinychat:::boot_history_owner_v2(
    "chat",
    client,
    store,
    scope = "bookmark",
    correlated_input = TRUE,
    restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "bookmark")
  )
  output$active <- renderText(paste(
    chat$history$conversation_id(),
    chat$history$title(),
    sep = ":"
  ))
}
shinyApp(ui, server)
