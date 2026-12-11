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

# The public end-to-end app. It is apps/history-v2-failed plus a
# greeting and a visible provider context, so one session can show that a
# restored transcript gets no greeting and that the provider is called with
# the restored turns. Conventions match the other history apps: a file store
# under SHINYCHAT_HISTORY_TEST_DIR, the deterministic echo client, and one
# public chat_server(history = history_options(...)) registration.
#
# Faults are toggled from the browser through `input$fault`:
#   "none"   healthy restore callback
#   "throw"  the callback poisons the live prompt and raises
ui <- page_fillable(
  textOutput("provider_calls"),
  textOutput("provider_context"),
  textOutput("restore_calls"),
  textOutput("fault_mode"),
  chat_ui("chat", fill = TRUE, allow_attachments = TRUE)
)
server <- function(input, output, session) {
  provider_calls <- reactiveVal(0L)
  restore_calls <- reactiveVal(0L)
  provider_context <- reactiveVal("")
  fault <- reactiveVal("none")
  client <- deterministic_chat("Be brief.", reply_for = function(prompt, seq) {
    provider_calls(isolate(provider_calls()) + 1L)
    # The turns the provider sees for this request: the context before the
    # new exchange is appended.
    provider_context(paste(
      vapply(
        client$get_turns(),
        function(turn) paste0(turn@role, ":", ellmer::contents_text(turn)),
        ""
      ),
      collapse = "|"
    ))
    paste0("echo: ", prompt[[1]])
  })
  store <- FileConversationStore$new(
    dir = Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
  )
  chat <- chat_server(
    "chat",
    client,
    greeting = "Welcome",
    history = history_options(
      store = store,
      scope = "browser-public",
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    )
  )
  chat$history$on_restore(function(values) {
    restore_calls(isolate(restore_calls()) + 1L)
    if (identical(isolate(fault()), "throw")) {
      client$set_system_prompt("poisoned")
      stop("callback broken")
    }
  })
  observeEvent(input$fault, fault(input$fault))
  # Public composer control: the browser
  # drives update_chat_user_input() through these inputs the way an app
  # would from a button. prog_draft sets the draft text, prog_attach stages
  # an attachment built with chat_attachment(), and prog_submit submits once
  # with submit = TRUE.
  prog_file <- file.path(tempdir(), "programmatic.txt")
  writeLines("programmatic attachment", prog_file)
  observeEvent(input$prog_draft, {
    update_chat_user_input("chat", value = input$prog_draft)
  })
  observeEvent(input$prog_attach, {
    update_chat_user_input(
      "chat",
      attachments = list(chat_attachment(prog_file))
    )
  })
  observeEvent(input$prog_submit, {
    update_chat_user_input("chat", value = input$prog_submit, submit = TRUE)
  })
  output$provider_calls <- renderText(provider_calls())
  output$provider_context <- renderText(provider_context())
  output$restore_calls <- renderText(restore_calls())
  output$fault_mode <- renderText(fault())
}
shinyApp(ui, server)
