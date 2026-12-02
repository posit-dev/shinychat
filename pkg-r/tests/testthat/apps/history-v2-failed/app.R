library(shiny)
library(bslib)
library(rlang)

library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

# Faults are toggled from the browser through a reactiveVal-backed control:
#   "none"   healthy restore callback
#   "narrow" the callback succeeds but leaves get_system_prompt unreadable
#   "throw"  the callback poisons the live prompt and raises
ui <- page_fillable(
  textOutput("dataset"),
  textOutput("provider_calls"),
  textOutput("restore_calls"),
  textOutput("fault_mode"),
  chat_ui("chat", fill = TRUE, allow_attachments = TRUE)
)
server <- function(input, output, session) {
  dataset <- reactiveVal("sales")
  provider_calls <- reactiveVal(0L)
  restore_calls <- reactiveVal(0L)
  fault <- reactiveVal("none")
  client <- deterministic_chat("Be brief.", reply_for = function(prompt, seq) {
    provider_calls(isolate(provider_calls()) + 1L)
    paste0("echo: ", prompt[[1]])
  })
  reader <- client$get_system_prompt
  set_reader <- function(fn) {
    unlockBinding("get_system_prompt", client)
    client$get_system_prompt <- fn
    lockBinding("get_system_prompt", client)
  }
  store <- FileConversationStore$new(
    dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
  )
  scope <- "browser-failed"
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
    restore_calls(isolate(restore_calls()) + 1L)
    dataset(values$dataset)
    mode <- isolate(fault())
    if (identical(mode, "throw")) {
      client$set_system_prompt("poisoned")
      stop("callback broken")
    }
    set_reader(if (identical(mode, "narrow")) function() 42 else reader)
  })
  observeEvent(input$fault, fault(input$fault))
  observeEvent(fault(), {
    if (identical(fault(), "none")) set_reader(reader)
  })
  output$dataset <- renderText(dataset())
  output$provider_calls <- renderText(provider_calls())
  output$restore_calls <- renderText(restore_calls())
  output$fault_mode <- renderText(fault())
}
shinyApp(ui, server)
