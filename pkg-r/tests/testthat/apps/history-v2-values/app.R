library(shiny)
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

ui <- fluidPage(
  theme = bslib::bs_theme(version = 5),

  if (identical(Sys.getenv("SHINYCHAT_VALUES_EARLY"), "yes")) {
    tags$script(HTML(
      "
      document.addEventListener('DOMContentLoaded', () => {
        $(document).one('shiny:connected', ({socket}) => {
          // Only the flagged load sends the early packet: a fresh browser's
          // first, conversation-less load must not write a stray record.
          if (sessionStorage.getItem('sendEarly') !== 'yes') return;
          sessionStorage.removeItem('sendEarly');
          let released = false;
          // The raw packet must not beat the connect-time history decision
          // (the server refuses inputs until it completes), so release it on
          // the session's first history_update action. The restored session's
          // update goes out during the restore flush, before the restore
          // callbacks settle, so the packet's provider call still sees the
          // restored values.
          $(document).on('shiny:message', ({message}) => {
            const action = message.custom?.shinyChatMessage?.action;
            if (released || action?.type !== 'history_update') return;
            released = true;
            socket.send(JSON.stringify({method: 'update', data: {
              'chat_user_input:shinychat.userInput': {text: 'early', client_message_id: 'early'}
            }}));
          });
        });
      });
    "
    ))
  },
  selectInput("dataset", "Dataset", c("sales", "east")),
  textOutput("restore_count"),
  textOutput("provider_context"),
  # chat_ui() adds data-shinychat-history itself.
  chat_ui("chat")
)

server <- function(input, output, session) {
  dataset <- reactiveVal("sales")
  restored <- reactiveVal(0L)
  provider_context <- reactiveVal("")
  client <- deterministic_chat(
    reply_for = function(prompt, seq) {
      provider_context(paste(
        isolate(restored()),
        isolate(dataset()),
        paste(
          vapply(client$get_turns(), function(turn) turn@text, ""),
          collapse = " | "
        )
      ))
      paste0("echo: ", prompt[[1]])
    }
  )
  store <- FileConversationStore$new(Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR"))
  scope <- "browser-values"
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
  observeEvent(chat$status(), {
    if (chat$status() == "idle" && nzchar(provider_context())) {
      dataset("east")
      updateSelectInput(session, "dataset", selected = "east")
    }
  })
  chat$history$on_save(function(values) list(dataset = dataset()))
  chat$history$on_restore(function(values) {
    restored(restored() + 1L)
    selected <- if (is.null(values$dataset)) "sales" else values$dataset
    dataset(selected)
    updateSelectInput(session, "dataset", selected = selected)
  })
  output$restore_count <- renderText(restored())
  output$provider_context <- renderText(provider_context())
}

shinyApp(ui, server)
