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
  # One public registration: chat_server() boots the history owner.
  chat <- chat_server(
    "chat",
    client,
    history = history_options(
      store = store,
      scope = scope,
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    )
  )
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
