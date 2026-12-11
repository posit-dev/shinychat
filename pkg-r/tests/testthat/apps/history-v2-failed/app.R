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

# Faults are toggled from the browser through a reactiveVal-backed control:
#   "none"   healthy restore callback
#   "narrow" the callback succeeds but leaves get_system_prompt unreadable
#   "throw"  the callback poisons the live prompt and raises
#   "projection" the history_edit_projection send itself fails on the wire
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
    restore_calls(isolate(restore_calls()) + 1L)
    dataset(values$dataset)
    mode <- isolate(fault())
    if (identical(mode, "throw")) {
      client$set_system_prompt("poisoned")
      stop("callback broken")
    }
    set_reader(if (identical(mode, "narrow")) function() 42 else reader)
  })
  observeEvent(input$fault, {
    fault(input$fault)
    # The projection fault makes the history owner's own projection send
    # fail on the wire, without touching the restore callback. Patch the
    # real session object (a module-style proxy would refuse assignment)
    # and unlock the locked method binding first.
    if (identical(input$fault, "projection")) {
      target <- session
      if (inherits(target, "session_proxy")) {
        target <- .subset2(target, "parent")
      }
      sender <- target$sendCustomMessage
      unlockBinding("sendCustomMessage", target)
      target$sendCustomMessage <- function(type, message) {
        if (identical(message$action$type, "history_edit_projection")) {
          stop("projection delivery failed")
        }
        sender(type, message)
      }
      lockBinding("sendCustomMessage", target)
    }
  })
  observeEvent(fault(), {
    if (identical(fault(), "none")) set_reader(reader)
  })
  output$dataset <- renderText(dataset())
  output$provider_calls <- renderText(provider_calls())
  output$restore_calls <- renderText(restore_calls())
  output$fault_mode <- renderText(fault())
}
shinyApp(ui, server)
