# Regression app for a standalone `chat_append()` stream in a history chat:
# the app streams a message from buttons, outside any exchange, releasing each
# chunk by hand so a test can look at the stored record while the stream is
# still running. The final chunk brings an HTML dependency (which sets a window
# flag when a page registers it), so a test can tell whether a fresh session
# received it. The conversation is stored in real files so a fresh page can
# restore it by id.
library(shiny)
library(bslib)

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

deps_dir <- normalizePath("deps")
us_dep <- htmltools::htmlDependency(
  name = "us-stream-dep",
  version = "1.0",
  src = c(file = deps_dir),
  script = "us-stream-dep.js"
)

ui <- page_fillable(
  actionButton("start", "Start stream"),
  actionButton("chunk1", "First chunk"),
  actionButton("chunk2", "Last chunk"),
  chat_ui("chat", fill = TRUE, placeholder = "Type a message")
)

server <- function(input, output, session) {
  chat_server(
    "chat",
    deterministic_chat(),
    history = history_options(
      store = FileConversationStore$new(
        Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR")
      ),
      scope = "browser-ui-stream",
      restore_mode = "url",
      title = NULL
    )
  )
  resolvers <- list()
  observeEvent(input$start, {
    gates <- lapply(1:2, function(i) {
      promises::promise(function(resolve, reject) resolvers[[i]] <<- resolve)
    })
    stream <- coro::generator(function() {
      for (gate in gates) {
        yield(gate)
      }
    })()
    # Keep the stream's promise out of the observer's return value: a pending
    # promise there would hold Shiny busy and delay the buttons' inputs.
    chat_append("chat", stream, session = session)
    invisible(NULL)
  })
  observeEvent(input$chunk1, resolvers[[1]]("streamed "))
  observeEvent(
    input$chunk2,
    resolvers[[2]](
      htmltools::tagList(htmltools::div(id = "us-widget", "widget"), us_dep)
    )
  )
}

shinyApp(ui, server)
