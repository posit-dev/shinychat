# Open a live chat application in the browser

Create a simple Shiny app for live chatting using an
[ellmer::Chat](https://ellmer.tidyverse.org/reference/Chat.html) object.
Note that these functions will mutate the input `client` object as you
chat because your turns will be appended to the history.

The app created by `chat_app()` is suitable for interactive use by a
single user. For multi-user Shiny apps, use
[`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
and `chat_server()` and be sure to create a new chat client for each
user session.

## Usage

``` r
chat_app(
  client,
  ...,
  title = NULL,
  icon = NULL,
  window_title = NULL,
  id = "chat",
  greeting = NULL,
  history = TRUE,
  bookmark_store = "url",
  app_options = list(),
  messages = deprecated()
)

chat_server(
  id,
  client,
  greeting = NULL,
  history = TRUE,
  bookmark_on_input = lifecycle::deprecated(),
  bookmark_on_response = lifecycle::deprecated(),
  session = shiny::getDefaultReactiveDomain()
)
```

## Arguments

- client:

  A chat object created by ellmer, e.g.
  [`ellmer::chat_openai()`](https://ellmer.tidyverse.org/reference/chat_openai.html)
  and friends.

- ...:

  Named arguments passed to
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md).

- title:

  The title displayed in the page header. If `NULL` (the default), a
  `"{model} ({provider})"` title is derived from `client`.

- icon:

  Optional UI displayed before `title`. See
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md).

- window_title:

  The browser-window title. If `NULL` (the default), uses
  `"shinychat | {model} | {date}"` derived from `client`.

- id:

  The ID shared by
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  and `chat_server()`.

- greeting:

  Optional greeting to set when the module initializes. Accepts a static
  value (string,
  [`htmltools::HTML()`](https://rstudio.github.io/htmltools/reference/HTML.html),
  [`htmltools::tagList()`](https://rstudio.github.io/htmltools/reference/tagList.html),
  or
  [`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md))
  or a **function** that generates the greeting dynamically. See the
  **Greeting** section below for details.

- history:

  Conversation history configuration. `TRUE` (default) enables history
  with default settings; `FALSE` disables it; pass a
  [`history_options()`](https://posit-dev.github.io/shinychat/r/dev/reference/history_options.md)
  object to customise storage, identity, titling, or restore behaviour.

  With history on, messages and history actions (switching, renaming,
  deleting, new chat) wait until the stored conversation has loaded, so
  the message box stays locked briefly at page start. By default,
  conversations are scoped to `session$user` when the session is
  authenticated and otherwise to a per-browser token. Apps that run
  their own chat loop with
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  instead of `chat_server()` should pass `chat_ui(history = FALSE)`.

- bookmark_store:

  The bookmarking store to use for the app. Passed to
  `enableBookmarking` in
  [`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html).
  Defaults to `"url"`, which uses the URL to store the chat state.
  URL-based bookmarking is limited in size; use `"server"` to store the
  state on the server side without size limitations; or disable
  bookmarking by setting this to `"disable"`.

- app_options:

  A list passed to the `options` argument of
  [`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html).

- messages:

  **\[deprecated\]** Removed; supplying `messages` is an error. Use
  `greeting` for a startup message, or
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  to add messages from the server.

- bookmark_on_input:

  A logical value determines if the bookmark should be updated when the
  user submits a message. Default is `TRUE`.

- bookmark_on_response:

  A logical value determines if the bookmark should be updated when the
  response stream completes. Default is `TRUE`.

- session:

  The Shiny session. Defaults to the current reactive domain.

## Value

- `chat_app()` returns a
  [`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html)
  object.

- `chat_server()` includes the shinychat server logic, and returns an
  environment containing:

  - `last_input`: A reactive value containing the last user input (a
    string when attachments are disabled, a list of ellmer `Content`
    objects when enabled).

  - `last_turn`: A reactive value containing the last assistant turn.

  - `update_user_input()`: A function to update the chat input or submit
    a new user input. Takes the same arguments as
    [`update_chat_user_input()`](https://posit-dev.github.io/shinychat/r/dev/reference/update_chat_user_input.md),
    except for `id` and `session`, which are supplied automatically.

  - [`append()`](https://rdrr.io/r/base/append.html): A function to
    append a new message to the chat UI. Takes the same arguments as
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md),
    except for `id` and `session`, which are supplied automatically.

  - `clear()`: A function to clear the chat client turns and the chat
    UI. It optionally takes a list of `messages` used to initialize the
    chat after clearing. `messages` should be a list of messages, where
    each message is a list with `role` and `content` fields. The
    `client_history` argument controls how the chat client's history is
    updated after clearing. It can be one of: `"clear"` the chat
    history; `"set"` the chat history to `messages`; `"append"`
    `messages` to the existing chat history; or `"keep"` the existing
    chat history. `clear()` always errors when conversation history is
    enabled, even on an empty chat; use `new_chat()` instead.

  - `new_chat()`: A function to start a new conversation by clearing the
    chat client's turns and chat UI, resetting the active conversation,
    and updating the history drawer. The conversation you leave is
    already stored; nothing extra is written. It is available only when
    conversation history is enabled. `new_chat(greeting = TRUE)` also
    clears the greeting and requests a new one. `new_chat()` errors
    while a response is streaming, or before the stored conversation has
    loaded at page start; wait for it to complete or stop it first.

  - `set_greeting()`: A function to set, stream, or clear the chat
    greeting. Pass a
    [`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md)
    object, a plain string, or `NULL` to clear. Streaming greetings run
    inside an
    [shiny::ExtendedTask](https://rdrr.io/pkg/shiny/man/ExtendedTask.html)
    so the session stays responsive; if called while a greeting is
    already streaming, the new greeting is queued. If the greeting has
    already been dismissed, calling `set_greeting()` updates the content
    but does not make it visible again; call `clear(greeting = TRUE)`
    first to show a new greeting after dismissal.

  - `status`: A reactive value indicating the current chat interaction
    state. Returns `"idle"` when no response is in progress, or
    `"streaming"` while a response is actively being received.

  - `history`: A namespace for managing conversation-history callbacks
    and persistence. `saved <- chat_module$history$save()` saves only
    the existing active conversation and returns whether it was saved.
    In `restore_mode = "bookmark"`, a successful save also takes a new
    server bookmark and updates the address bar. Storage errors
    propagate to the caller; a failed bookmark warns instead.
    `history$on_save(fn)` and `history$on_restore(fn)` register
    `function(values)` callbacks. `on_save` runs when a response
    settles, on an explicit
    [`save()`](https://rdrr.io/r/base/save.html), and when a submission
    is admitted before the model call. It does not run when you leave a
    conversation. The first submission captures starting values once, on
    the starting position if it has no children, or on the new exchange
    otherwise. To save values, return a named, JSON-serializable list:
    no functions, environments, `NaN`, or infinite numbers. A callback
    that returns `NULL` is warned about and treated as returning the
    values unchanged. At a position that already has children, an
    explicit save still runs the callbacks, but does not validate or
    store their return values or capture new model state. What happens
    to a callback error depends on what triggered the capture. During
    automatic capture — when a submission is admitted or a response
    settles — the error is contained: the chat shows an error
    notification, a warning is logged, and the submission or response
    proceeds, but no app values are recorded for the affected position.
    If values could not be captured when a response settled, or at the
    first submission from a position with no saved model state, that
    position is marked as having no valid checkpoint, and a settled
    response's position cannot be continued from. An explicit
    [`save()`](https://rdrr.io/r/base/save.html) does not contain
    errors: callback errors, like the serialization and storage errors,
    propagate to the caller. `on_restore` runs after a stored
    conversation becomes active, in every restore mode, with saved
    values. It also runs when a Retry or Edit restores the parent
    position before a replacement attempt, receiving the app values
    saved there. It does not run when you load or browse a position that
    was never sent to the model, because no app values were saved for
    it. Callbacks run in registration order. Saved values are never
    migrated, so handle missing keys (for example,
    `values$key %||% default`). An `on_restore` callback that errors
    puts the conversation into read-only mode (`app_restore_failed`):
    the restored conversation stays browsable, but new messages, Edit,
    and Retry are blocked until a later restore of a valid position
    succeeds. During a Retry or Edit, the replacement attempt is not
    sent when the restore callback fails. This read-only mode is used
    for `on_restore` callback failures, and also when the saved values
    were written by another shinychat language (then `on_restore` is not
    called); problems with the saved model context or the store during
    restore are handled separately and are not caused by `on_restore`.
    `history$on_ready(fn)` registers a callback that runs once, after
    the initial restore-or-fresh decision has opened history and the
    greeting has been dispatched. While history loads, appended content
    is displayed but not saved, so startup work that must be recorded —
    seeding the model's conversation, for example — belongs here
    instead. The callback receives a list with three fields: `restored`
    (`TRUE` when a saved conversation was restored, `FALSE` for a fresh
    chat, including a restore that failed and recovered), `read_only`
    (`TRUE` when the active conversation can't be continued, such as a
    restored conversation whose app state could not be restored; the
    callback decides what to do), and `conversation_id` (`NULL` for a
    fresh chat). Welcome text belongs in `greeting`; it is not recorded
    in the conversation. It runs for the initial decision only, not for
    a later New chat, deletion, or conversation switch, and it is never
    a replacement for `on_restore`: history does not replay an append
    that was dropped before this point, and the callback owns anything
    it starts, including a stream. Multiple callbacks run in
    registration order; a callback that errors warns and the remaining
    callbacks still run.

  - `last_error`: A reactive value holding the condition from the most
    recent response if it failed, and `NULL` otherwise. Both a finished
    and a failed response read as `"idle"` in `status`, so this is what
    tells them apart. Responses only: a greeting streams from its own
    task, and an error raised by a slash command handler is reported as
    a notification, so neither appears here.

  - `client`: The current chat client object (an active binding that
    always reflects the latest client, even after `set_client()` is
    called).

  - `history$conversation_id()`: A reactive expression returning the
    active conversation ID: `NULL` when history is disabled or the chat
    is still an empty draft, otherwise the ID allocated on the first
    user submission – before the model call – that the saved
    conversation record carries. The ID is stable across retries,
    restores, conversation switches, and `set_client()` calls. The ID is
    also handed to the client (via its `conversation_id` binding, when
    supported), which records it as the `gen_ai.conversation.id`
    attribute on its own OpenTelemetry spans.

  - `history$title()`: A reactive expression returning the active
    conversation's title, mirroring `history$conversation_id()`: `NULL`
    when history is disabled or the chat is an empty draft. Once the
    first message is admitted it is the fallback title derived from that
    message, even with `history_options(title = NULL)`; it then updates
    when the active conversation is renamed or automatically retitled,
    and follows restores, conversation switches, and `set_client()`
    calls. It is `NULL` again after a new chat or after deleting the
    active conversation. Like any reactive, it requires a reactive
    context; use
    [`shiny::isolate()`](https://rdrr.io/pkg/shiny/man/isolate.html)
    outside one.

  - `set_client(new_client, sync = TRUE)`: Replace the chat client used
    by the module. When `sync` is `TRUE` (the default), the new client
    inherits conversation turns, system prompt, and tools from the
    previous client so the conversation continues seamlessly. Set
    `sync = FALSE` to use the new client as-is. With conversation
    history enabled, the swap keeps the active conversation on screen
    and its ID and title unchanged, runs no `on_restore` callbacks, and
    writes nothing to the store; with `sync = FALSE` the new client is
    detached from the stored conversation until you start or restore
    another one. If a response is currently streaming, the swap is
    deferred until the stream completes. If called multiple times while
    streaming, only the most recent new client is used.

  - `slash_command(name, description, handler, ..., echo, force)`:
    Register a slash command. `handler` is required: pass a function
    (taking 0 or 1 argument), or `NULL` for a client-side command
    handled in JavaScript via the `shiny:chat-slash-command` DOM event.
    A handler that takes one argument receives a
    [ContentSlashCommand](https://posit-dev.github.io/shinychat/r/dev/reference/ContentSlashCommand.md)
    object (not a plain string). See
    [ContentSlashCommand](https://posit-dev.github.io/shinychat/r/dev/reference/ContentSlashCommand.md)
    for details on how to use this object to preserve the original
    command text across bookmarks. `echo` controls whether invoking the
    command is echoed as a user message and awaits a response; it
    defaults to `TRUE` when a handler is given and `FALSE` otherwise
    (set `echo = FALSE` for a handler that only performs side effects).
    Returns a function that removes the command. Errors if a command
    with the same name is already registered unless `force = TRUE`.

## Functions

- `chat_app()`: A simple Shiny app for live chatting. Note that this app
  is suitable for interactive use by a single user; do not use
  `chat_app()` in a multi-user Shiny app context.

- `chat_server()`: Wire up batteries-included chat server logic in a
  Shiny session. Pair with
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  by passing it the same `id`; see *Pairing with `chat_server()`* in
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  for the top-level and module-based patterns.

## Migration

`...` now configures
[`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
instead of
[`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html). Pass
Shiny app options through `app_options`, and use `bookmark_store`
instead of `enableBookmarking`. To customize `onStart` or `uiPattern`,
compose
[`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
and `chat_server()` manually.

This is a breaking change: `...` no longer accepts arguments for
[`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html),
including `options`, `enableBookmarking`, `onStart`, and `uiPattern`.

## Greeting

When `greeting` is a **function**, it is called each time the
`greeting_requested` event fires — on first view when the chat is empty,
and again after `clear(greeting = TRUE)`. With conversation history
enabled, the greeting instead waits for the history decision: it shows
once when the chat starts empty (not when a stored conversation is
restored) and again after `new_chat()` or after deleting the active
conversation (a fresh chat), and the client's request does nothing.
Deleting a different conversation does not show it again. The function
should return a
[`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md)
(typically wrapping a stream). Static values (strings,
[`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md)
objects) are set once at init and do not regenerate.

The function signature determines what is passed. Currently the only
recognized argument is `client`.

**`function(client)`** (recommended). A clone of the `client` with its
turn history wiped is passed as `client`. This avoids manually creating
and configuring a separate client:

    chat_server("chat", client, greeting = function(client) {
      stream <- client$stream_async("Generate a short welcome message.")
      chat_greeting(stream)
    })

**`function()`** (zero arguments). You create and manage your own
client:

    chat_server("chat", client, greeting = function() {
      greeter <- ellmer::chat_openai(model = "gpt-4o")
      stream <- greeter$stream_async("Generate a short welcome message.")
      chat_greeting(stream)
    })

**Static value.** Set once; does not regenerate after `clear()`:

    chat_server("chat", client, greeting = "## Welcome!\n\nHow can I help?")

The returned `set_greeting()` helper is available for cases where you
need to set a greeting outside the greeting lifecycle.

## Examples

``` r
if (FALSE) { # \dontrun{
# Interactive in the console ----
client <- ellmer::chat_anthropic()
chat_app(client)

# Inside a Shiny app ----
library(shiny)
library(bslib)
library(shinychat)

ui <- page_fillable(
  titlePanel("shinychat example"),

  layout_columns(
    card(
      card_header("Chat with Claude"),
      chat_ui(
        "claude",
        greeting = "Hi! Use this chat interface to chat with Anthropic's `claude-sonnet-5-5`."
      )
    ),
    card(
      card_header("Chat with ChatGPT"),
      chat_ui(
        "openai",
        greeting = "Hi! Use this chat interface to chat with OpenAI's `gpt-4o`."
      )
    )
  )
)

server <- function(input, output, session) {
  claude <- ellmer::chat_anthropic(model = "claude-sonnet-5-5") # Requires ANTHROPIC_API_KEY
  openai <- ellmer::chat_openai(model = "gpt-4o") # Requires OPENAI_API_KEY

  chat_server("claude", claude)
  chat_server("openai", openai)
}

shinyApp(ui, server)
} # }
```
