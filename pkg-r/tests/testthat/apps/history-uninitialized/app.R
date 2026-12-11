# The never-initialized history app: chat_ui() declares the
# history-owning markup attribute (its default history = TRUE) but no
# chat_server() or chat_enable_history() ever attaches an owner, so no
# history_update is ever sent. The browser legitimately keeps waiting for
# the server, which is exactly the condition the client-side five-second
# diagnostic warns about. test-chat_history_uninitialized_browser.R uses
# this app to prove the warning reaches the Shiny Client Console in client
# dev mode while the composer stays editable and Send stays blocked.

library(shiny)
library(bslib)

library(shinychat)

ui <- page_fillable(
  # Client dev mode from page load: Shiny's shiny:client-message listener
  # appends warnings to the Shiny Client Console (shiny-error-console)
  # only when this flag is set, and setting it in markup avoids a race
  # with the five-second diagnostic during slow browser startup.
  tags$script("window.__SHINY_DEV_MODE__ = true"),
  chat_ui("chat", fill = TRUE, history = TRUE)
)

server <- function(input, output, session) {}

shinyApp(ui, server)
