library(shiny)
library(rlang)
library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- fluidPage(
  textOutput("value"),
  textOutput("context"),
  textOutput("active"),
  chat_ui("chat")
)
server <- function(input, output, session) {
  value <- reactiveVal("initial")
  context <- reactiveVal("")
  client <- deterministic_chat(
    "Original prompt",
    reply_for = function(prompt, seq) {
      context(paste(
        client$get_system_prompt(),
        isolate(value()),
        paste(
          vapply(client$get_turns(), function(turn) turn@text, ""),
          collapse = "/"
        ),
        sep = ":"
      ))
      paste0("echo: ", prompt[[1L]])
    }
  )
  store <- FileConversationStore$new(Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR"))
  # One public registration: chat_server() boots the history owner with
  # the test's restore mode (localStorage/browser by default).
  chat <- chat_server(
    "chat",
    client,
    greeting = "Welcome",
    history = history_options(
      store = store,
      scope = "lifecycle",
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    )
  )
  chat$history$on_save(function(values) list(value = value()))
  chat$history$on_restore(function(values) value(values$value))
  observeEvent(input$choose_value, value(input$choose_value))
  observeEvent(
    input$change_prompt,
    client$set_system_prompt(input$change_prompt)
  )
  output$value <- renderText(value())
  output$context <- renderText(context())
  output$active <- renderText(paste(
    chat$history$conversation_id(),
    chat$history$title(),
    sep = ":"
  ))
}
shinyApp(ui, server)
