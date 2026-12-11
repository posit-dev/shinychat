# Deprecated chat module functions

**\[deprecated\]**

These functions are deprecated as of shinychat 0.5.0. Use
[`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
and
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
instead, pairing them by `id` as described in *Pairing with
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)*
in
[`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md).

## Usage

``` r
chat_mod_ui(
  id,
  ...,
  client = deprecated(),
  messages = deprecated(),
  allow_attachments = TRUE
)

chat_mod_server(
  id,
  client,
  greeting = NULL,
  history = TRUE,
  bookmark_on_input = lifecycle::deprecated(),
  bookmark_on_response = lifecycle::deprecated()
)
```

## Arguments

- id:

  The chat module ID.

- ...:

  Extra HTML attributes to include on the chat element

- client:

  Deprecated. The client state is now managed by
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

- messages:

  **\[deprecated\]** Removed; supplying `messages` is an error. Use
  `greeting` for a startup message, or
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  to add messages from the server.

- allow_attachments:

  Controls the file-attachment affordance (an attach button, plus
  clipboard paste and drag-and-drop) in the chat input. `NULL` (default)
  defers to
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md),
  which enables attachments automatically. Pass `TRUE` to accept all
  supported types (PNG, JPEG, GIF, WebP, PDF, and common text/code files
  such as Markdown, plain text, CSV, JSON, and source files), `FALSE` to
  disable, or a character vector of MIME types to restrict what is
  accepted (each must be one of the supported types).

  `input$<id>_user_input` is always a list of ellmer
  [ellmer::Content](https://ellmer.tidyverse.org/reference/Content.html)
  objects: the typed text (when not empty) followed by one content per
  attachment, whatever this argument is set to - a list even when no
  files were attached. Splice it into a chat method's `...` with `!!!`,
  e.g. `client$stream_async(!!!input$<id>_user_input)`. (No
  [`rlang::inject()`](https://rlang.r-lib.org/reference/inject.html) is
  needed: ellmer's chat methods collect `...` with dynamic dots.)

  The maximum combined size of all attachments in a single message is
  controlled globally by the `SHINYCHAT_MAX_ATTACHMENT_SIZE` environment
  variable (a raw byte count; defaults to approximately 30 MB). Files
  that would push the total over this cap are rejected in the browser
  with a notice.

- greeting:

  See
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

- history:

  Whether a history-enabled
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  will drive this chat. When `TRUE` (the default), the message box stays
  locked until the server says history is ready. Use `FALSE` when you
  write the chat loop yourself with
  `observeEvent(input$<id>_user_input)` and
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).
  `show_history` stays as is: it only controls the drawer button.

- bookmark_on_input:

  See
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

- bookmark_on_response:

  See
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

## Value

- `chat_mod_ui()` returns the UI for a shinychat module.

- `chat_mod_server()` returns the value of
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

## Functions

- `chat_mod_server()`: A Shiny module server for chat (deprecated). Use
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  instead.
