library(shiny)
library(bslib)
library(rlang)

library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- page_fillable(
  textOutput("dataset"),
  textOutput("provider_context"),
  textOutput("restored_context"),
  textOutput("provider_input"),
  chat_ui("chat", fill = TRUE, allow_attachments = TRUE)
)
server <- function(input, output, session) {
  dataset <- reactiveVal("sales")
  provider_context <- reactiveVal("")
  restored_context <- reactiveVal("")
  provider_input <- reactiveVal("")
  model_context <- function() {
    paste(
      isolate(dataset()),
      paste(
        vapply(client$get_turns(), function(turn) turn@text, ""),
        collapse = " | "
      ),
      sep = ": "
    )
  }
  client <- deterministic_chat("Be brief.", reply_for = function(prompt, seq) {
    provider_context(model_context())
    files <- vapply(prompt[-1L], function(file) file@filename, "")
    provider_input(paste(c(seq, prompt[[1L]], files), collapse = ":"))
    paste0("echo: ", prompt[[1]])
  })
  store <- FileConversationStore$new(
    dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
  )
  scope <- "browser-branches"
  metas <- store$list(shinychat:::conversation_partition("chat", scope))
  shinychat:::boot_history_owner_v2(
    "chat",
    client,
    store,
    scope,
    restore_id = if (length(metas)) metas[[1]]$id,
    correlated_input = TRUE
  )
  chat <- chat_server("chat", client, history = FALSE)
  chat$history$on_save(function(values) list(dataset = dataset()))
  chat$history$on_restore(function(values) {
    dataset(values$dataset)
    restored_context(model_context())
  })
  observeEvent(input$choose_dataset, dataset(input$choose_dataset))
  observeEvent(input$test_history_action, {
    shinychat:::send_chat_action(
      "chat",
      input$test_history_action,
      session = session
    )
  })
  output$provider_input <- renderText(provider_input())
  output$dataset <- renderText(dataset())
  output$provider_context <- renderText(provider_context())
  output$restored_context <- renderText(restored_context())
}
shinyApp(ui, server)
