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

# A native-v2 chat whose `on_save` callback can be made to raise from the
# browser (`save_fault`). A response that succeeds while `save_fault` is on
# settles to an `ok` exchange with an `invalid` checkpoint: the selected
# input-bearing denied leaf, which offers Retry/Edit through its valid parent.
ui <- page_fillable(
  textOutput("provider_calls"),
  textOutput("restore_calls"),
  textOutput("fault_mode"),
  chat_ui("chat", fill = TRUE)
)
server <- function(input, output, session) {
  provider_calls <- reactiveVal(0L)
  restore_calls <- reactiveVal(0L)
  client <- deterministic_chat("Be brief.", reply_for = function(prompt, seq) {
    provider_calls(isolate(provider_calls()) + 1L)
    paste0("echo: ", prompt[[1]])
  })
  store <- FileConversationStore$new(
    dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
  )
  chat <- chat_server(
    "chat",
    client,
    history = history_options(
      store = store,
      scope = "browser-denied-leaf",
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    )
  )
  chat$history$on_save(function(values) {
    if (isTRUE(isolate(input$save_fault))) {
      stop("on_save broken")
    }
    list(label = "x")
  })
  chat$history$on_restore(function(values) {
    restore_calls(isolate(restore_calls()) + 1L)
  })
  output$provider_calls <- renderText(provider_calls())
  output$restore_calls <- renderText(restore_calls())
  output$fault_mode <- renderText(if (isTRUE(input$save_fault)) "on" else "off")
}
shinyApp(ui, server)
