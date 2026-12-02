library(shiny)
library(rlang)

library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- fluidPage(
  theme = bslib::bs_theme(version = 5),

  if (identical(Sys.getenv("SHINYCHAT_VALUES_EARLY"), "yes")) {
    tags$script(HTML(
      "
      document.addEventListener('DOMContentLoaded', () => {
        $(document).one('shiny:connected', ({socket}) => {
          queueMicrotask(() => socket.send(JSON.stringify({method: 'update', data: {
            'chat_user_input:shinychat.userInput': {text: 'early', client_message_id: 'early'}
          }})));
        });
      });
    "
    ))
  },
  selectInput("dataset", "Dataset", c("sales", "east")),
  textOutput("restore_count"),
  textOutput("provider_context"),
  htmltools::tagAppendAttributes(
    chat_ui("chat"),
    `data-shinychat-history-transition-protocol` = "completion-v2"
  )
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
