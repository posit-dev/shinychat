library(shiny)
library(bslib)
library(rlang)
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
