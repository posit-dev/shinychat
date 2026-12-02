library(shiny)
library(bslib)
library(rlang)

library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

# A native-v2 chat over a file store the test seeds and reloads. The test
# rewrites a stored turns entry so that one position's model context is
# unavailable; counters show what the app did with it.
ui <- page_fillable(
  textOutput("dataset"),
  textOutput("provider_calls"),
  textOutput("restore_calls"),
  chat_ui("chat", fill = TRUE)
)
server <- function(input, output, session) {
  dataset <- reactiveVal("sales")
  provider_calls <- reactiveVal(0L)
  restore_calls <- reactiveVal(0L)
  # `hold_terminal` leaves the next stream unfinished after its reply, so the
  # test can press Stop and leave an interrupted record behind.
  # `provider_fault` makes the provider reject the request outright (the call
  # still counts), so the test can record a provider error and then heal it.
  client <- deterministic_chat(
    "Be brief.",
    reply_for = function(prompt, seq) {
      provider_calls(isolate(provider_calls()) + 1L)
      if (isTRUE(isolate(input$provider_fault))) {
        stop("provider is down: private-detail-4711")
      }
      paste0("echo: ", prompt[[1]])
    },
    tail_for = function(seq) {
      if (isTRUE(isolate(input$hold_terminal))) {
        promises::promise(function(resolve, reject) NULL)
      } else {
        ""
      }
    }
  )
  store <- FileConversationStore$new(
    dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
  )
  scope <- "browser-recovery"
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
  })
  output$dataset <- renderText(dataset())
  output$provider_calls <- renderText(provider_calls())
  output$restore_calls <- renderText(restore_calls())
}
shinyApp(ui, server)
