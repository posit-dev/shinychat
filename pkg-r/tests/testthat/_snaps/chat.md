# Chat component markup

    Code
      chat_ui("chat")
    Output
      <shiny-chat-container class="html-fill-item html-fill-container" data-require-bs-caller="chat_ui" data-require-bs-version="5" data-shinychat-history fill icon-assistant="" id="chat" max-attachment-size="31457280" placeholder="Enter a message..." style="--_chat-width:min(clamp(680px, 50vw, 760px), 100%);height:auto;">
        <shiny-chat-messages></shiny-chat-messages>
        <shiny-chat-input id="chat_user_input" placeholder="Enter a message..."></shiny-chat-input>
        <shiny-chat-drawer width="400px"></shiny-chat-drawer>
      </shiny-chat-container>

# chat_ui() emits tool-grouping only when non-default

    Code
      chat_ui("chat", tool_grouping = "all")
    Output
      <shiny-chat-container class="html-fill-item html-fill-container" data-require-bs-caller="chat_ui" data-require-bs-version="5" data-shinychat-history fill icon-assistant="" id="chat" max-attachment-size="31457280" placeholder="Enter a message..." style="--_chat-width:min(clamp(680px, 50vw, 760px), 100%);height:auto;" tool-grouping="all">
        <shiny-chat-messages></shiny-chat-messages>
        <shiny-chat-input id="chat_user_input" placeholder="Enter a message..."></shiny-chat-input>
        <shiny-chat-drawer width="400px"></shiny-chat-drawer>
      </shiny-chat-container>

# chat_ui() errors for an invalid tool_grouping value

    Code
      chat_ui("chat", tool_grouping = "invalid")
    Condition
      Error in `chat_ui()`:
      ! `tool_grouping` must be one of "tool", "none", or "all", not "invalid".

# chat_ui() validates history

    Code
      chat_ui("chat", history = NA)
    Condition
      Error in `chat_ui()`:
      ! `history` must be `TRUE` or `FALSE`.

---

    Code
      chat_ui("chat", history = "yes")
    Condition
      Error in `chat_ui()`:
      ! `history` must be `TRUE` or `FALSE`.

# chat_ui(messages = ) is removed

    Code
      chat_ui("chat", messages = list("Foo"))
    Condition
      Error:
      ! The `messages` argument of `chat_ui()` was deprecated in shinychat 0.5.0 and is now defunct.
      i Startup messages can't be recorded by the conversation-history feature.
      i Use `greeting` for a startup message, or `chat_append()` to add messages from the server.

