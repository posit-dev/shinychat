# Changelog

## shinychat (development version)

### Breaking changes

- [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  gain a `history` argument that defaults to `TRUE`. With history on,
  the message box stays locked until a history-enabled
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  is ready. Apps that build the chat loop by hand with
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  must now pass `history = FALSE`, or Send stays blocked after
  upgrading. A `chat_server(history = FALSE)` unlocks its message box
  right away by announcing at startup that history is disabled. If the
  message box is still waiting for the server after five seconds, the
  browser logs a warning that suggests `history = FALSE` for apps that
  manage their own loop. The warning is a diagnostic only: it also
  appears in Shiny’s Client Console in developer mode, and it never
  unlocks the message box. A slow history restore can trigger it too.

- [`chat_enable_history()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_enable_history.md)
  is now defunct and always errors. Configure history when you call
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md):
  `chat_server(id, client, history = history_options(...))`, and
  register `on_save` and `on_restore` callbacks with
  `chat$history$on_save()` and `chat$history$on_restore()`. History can
  no longer be attached after `chat_server(history = FALSE)`, so a
  `history = FALSE` chat is history-off for the whole session. There is
  no drop-in dynamic replacement: apps that attached history
  conditionally in mid-session, or used the `cancel()` function it
  returned to withdraw history, must be restructured to decide up front.
  An app with its own chat loop has no history to wire up: pass
  `chat_ui(history = FALSE)` instead.

- The deprecated `messages` argument is removed from
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md),
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md),
  [`chat_mod_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md),
  and
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).
  Supplying it now errors. Use `greeting` for a startup message, or
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  to add messages from the server. Replace
  `chat_ui("chat", messages = "Hello!")` with
  `chat_ui("chat", greeting = "Hello!")`. A greeting is dismissed when
  the conversation starts, including when the server appends or streams
  a message, so use `chat_greeting("Hello!", persistent = TRUE)` to keep
  it on screen.

### New features and improvements

- [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now exposes the active conversation’s title as `chat$history$title()`,
  a reactive that mirrors `chat$history$conversation_id()`. It is `NULL`
  until the first message is admitted, then follows the stored title
  across automatic titling, renames, restores, and conversation
  switches. ([\#471](https://github.com/posit-dev/shinychat/issues/471))

- Auto-generated conversation titles are now truncated flat at 80
  characters with no trailing ellipsis, matching the Python package. The
  first-message fallback title (at most 50 characters plus `"..."`) is
  unchanged.

- Conversation history in
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  and
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now uses an exchange tree. In this structure, a user’s message starts
  an exchange that the assistant’s replies complete. A conversation is a
  series of exchanges between the user and an LLM, organized as a tree:
  follow-up exchanges extend the current branch, while Retry or Edit
  starts a new branch just before the original exchange. History stores
  the tree so users can navigate between branches and edit past messages
  without losing the original.

  - History files written by shinychat 0.5.0 are read as they are and
    upgraded to the new format the first time a conversation is written.
    There is no downgrade: back up your history directory before
    upgrading if you might go back to 0.5.0.
  - A saved conversation reloads what the chat displayed, not a rebuild
    from the model’s turns. This holds for every outcome, including
    slash commands that answer without the model and streams your app
    transforms before display, and your message is saved once.
  - Messages, and history actions such as switching, renaming, deleting,
    and new chat, now wait until the stored conversation has loaded, so
    the message box stays locked briefly at page start.
  - `chat$clear()` always errors when history is on, even on an empty
    chat; use `chat$new_chat()`.
  - With `history_options(restore_mode = "bookmark")`, switching
    conversations now happens in place and updates `?_state_id_=`
    without reloading the page.
  - With `history_options(restore_mode = "bookmark")`, a successful
    `chat$history$save()` also takes a new server bookmark and updates
    `?_state_id_=`, so a reload restores the saved position and values.
  - With `history_options(restore_mode = "bookmark")`, browsing to a
    sibling branch now re-mints the server bookmark for the new
    selection, and the address bar keeps `?_state_id_=` only while it
    was minted for the conversation’s current selection, so a reload
    restores the branch on screen.
  - `on_save` callbacks run when a response settles, on an explicit
    `chat$history$save()`, when a submission is admitted, and to capture
    the starting state of a new conversation. Switching conversations or
    starting a new chat no longer triggers `on_save` for the
    conversation you leave. The returned list must be named and
    JSON-serializable. `on_restore` callbacks run in every restore mode,
    but not when you load or browse a position that was never sent to
    the model.
  - Before a Retry or Edit, `on_restore` callbacks receive the app
    values saved just before the original exchange.
  - If a conversation can’t continue from a position in the tree because
    its model context can’t be restored or `on_restore` failed, users
    can still browse the saved messages. They can send again after
    restoring a compatible position. An interrupted conversation can
    still be browsed, but users can’t send new messages in it.
  - If a response finishes but its saved state can’t be captured (for
    example, an `on_save` callback fails), users can’t type a follow-up
    from that exchange, because the model may not hold it. The chat says
    its saved context couldn’t be verified, and Retry or Edit restarts
    from the exchange before it. Reloading the conversation keeps that
    exchange selected and visible with the same recovery, instead of
    showing an interrupted read-only view at the exchange before it.
  - Saved app values are never migrated or repaired. Handle missing or
    renamed keys in `on_restore` (for example,
    `values$key %||% default`).
  - `chat$history$on_ready(fn)` registers a callback that runs once,
    after the initial restore-or-fresh decision has opened history and
    the greeting has been dispatched. While history loads, appended
    content is displayed but not saved, so startup work that must be
    recorded — seeding the model’s conversation, for example — belongs
    here. The callback receives a list with `restored`, `read_only`, and
    `conversation_id`; a read-only restore reports `read_only = TRUE`
    and the callback decides. It is not a replacement for `on_restore`:
    history does not replay an append that was dropped before this
    point, and the callback owns anything it starts, including a stream.
  - See Breaking changes above for the new `history = TRUE` default of
    [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
    and
    [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
    and the defunct
    [`chat_enable_history()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_enable_history.md).

- When a provider or
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  stream fails, or a slash command handler errors, the error is now
  reported only by an error notification, as in the Python package,
  instead of also being written into the chat as assistant markdown. The
  notification follows `shiny.sanitize.errors`: a generic message when
  sanitizing, the actual message otherwise. History still records the
  failed exchange with its error footer and Retry. A failed streamed
  reply (including one from a slash command that hands off to a stream)
  now keeps the partial reply it displayed, so it reloads as it appeared
  rather than with only your message.

- With
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  history enabled, pressing Stop now saves the exchange as cancelled
  instead of leaving it unfinished, so it no longer reloads as an
  interrupted, read-only conversation. The saved exchange keeps your
  message and whatever the reply displayed before Stop, including
  app-appended messages.

  - For an ordinary response from the
    [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
    ellmer client, history waits for the stopped stream to finish and
    then saves the partial reply as model context, along with any app
    values from your `on_save` callbacks. You can type a follow-up in
    the same conversation, and Retry and Edit are available as well.
    Retry and Edit become available once the stopped stream has
    finished; a stream that never finishes keeps Retry and other history
    actions unavailable until reload.
  - A stopped slash command or
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
    stream is saved as display only. So is a stop before the model
    started its reply, or when the partial reply cannot be captured or
    saved (a failure is reported by an error notification). Typing a new
    message at such an exchange is refused, as for a message that was
    not sent; Retry or Edit starts again from the exchange before it.

- Each chat now allows one foreground stream at a time, with or without
  history. See “One active stream at a time” in
  [`?chat_append`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).

  - While a stream is active,
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
    rejects a second stream, a complete message, or a tool result. This
    applies whether the active stream came from
    [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
    or from
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).
  - A rejected append logs a warning and returns a promise that rejects
    with an error of class `shinychat_stream_active`. It changes neither
    the display nor history.
  - Treat a stream as active from the call that starts it until its
    promise settles. To append a message from another observer, wait for
    that promise before calling
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).
    Back-to-back complete appends outside a stream still work as before.

- With
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  history enabled,
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  can now save app-generated messages. See “History” in
  [`?chat_append`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).

  - To keep an app-generated message with the user’s message, call
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
    after the user’s message is accepted and before the model response
    starts streaming. History saves the appended message between the
    user’s message and the response, without creating a separate
    position. If the provider fails, history keeps complete appended
    messages and any part of the reply that streamed before the failure.
    Complete messages from a slash command that hands off to the model
    are also saved with that exchange.
  - If you pass a stream to
    [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
    in that same window, wait for the returned promise to settle before
    starting the model response. The streamed message is saved as part
    of the same exchange, without closing it. If the app’s stream is
    still active when the model response tries to start, the response
    fails and the appended content is shown but not saved.
  - With no exchange open (for example, before the first user message or
    after a response ends), complete and streamed appends are saved in
    order as separate positions with no user input. The message box
    cannot send while a standalone stream runs.
  - History saves stream content only when the stream ends. A reload
    mid-stream shows no partial message, and a stream that would start a
    new conversation saves nothing until it ends. If a stream fails,
    history keeps any displayed content it can save. A failed standalone
    `role = "user"` stream still leaves a position you can continue
    from.

## shinychat 0.5.1

CRAN release: 2026-12-11

### New features and improvements

- [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now exposes the active conversation’s title as `chat$history$title()`,
  a reactive that mirrors `chat$history$conversation_id()`. It is `NULL`
  until the first response is saved, then follows the stored title
  across automatic titling, renames, restores, and conversation
  switches. ([\#471](https://github.com/posit-dev/shinychat/issues/471))

- Tool call results that render HTML now syntax-highlight code blocks,
  matching how code looks elsewhere in the chat.
  ([\#455](https://github.com/posit-dev/shinychat/issues/455))

- Text file attachments are now sent to the model via
  [`ellmer::content_document_url()`](https://ellmer.tidyverse.org/reference/content_document_file.html)
  rather than a hand-assembled `<file-attachment>` text wrapper, so
  providers that handle documents natively receive a real document. This
  raises the minimum required ellmer version to 0.5.0.
  ([\#415](https://github.com/posit-dev/shinychat/issues/415))

- Streamed responses now reveal smoothly at a typing-like pace instead
  of in abrupt server-sized chunks, with far fewer re-renders along the
  way. Bursts of text catch up quickly, the reveal never flashes a
  partial HTML tag, and stopping a response reveals any buffered text
  immediately. The trailing dot now appears only once a stream has
  stalled (or before any text has arrived), rather than hopping along
  with every update.
  ([\#411](https://github.com/posit-dev/shinychat/issues/411))

### Bug fixes

- Raw HTML in plain-string message content, including model output, is
  now sanitized. Embedded content such as frames, scripts, and
  event-handler attributes is removed, and styles in message content can
  no longer cover or reposition parts of the chat interface. Content you
  author on the server is not affected: to render a string as trusted
  HTML, wrap it in
  [`htmltools::HTML()`](https://rstudio.github.io/htmltools/reference/HTML.html),
  or pass a tag or
  [`tagList()`](https://rstudio.github.io/htmltools/reference/tagList.html).
  Only do this for content your app generates, never for model output.

- Improved compatibility with S7 1.0.0:
  [`ContentSlashCommand()`](https://posit-dev.github.io/shinychat/r/dev/reference/ContentSlashCommand.md)
  now documents its forwarded `...` correctly, and S7 load/unload/build
  hooks are used when available.
  ([\#429](https://github.com/posit-dev/shinychat/issues/429))

- A multi-call tool group now keeps the tool’s definition title after
  its calls finish, instead of switching to the first call’s result
  title. ([\#457](https://github.com/posit-dev/shinychat/issues/457))

- Expanding a running tool call’s row in a tool group now shows its
  arguments. Previously the panel stayed empty until the call finished.
  ([\#424](https://github.com/posit-dev/shinychat/issues/424))

- Stopping an in-progress response now returns focus to the chat input,
  even inside a Shiny modal. During streaming, Escape dismisses an open
  slash-command menu or history drawer first; a subsequent Escape
  cancels the response without closing the modal. (thanks
  [@taekop](https://github.com/taekop),
  [\#416](https://github.com/posit-dev/shinychat/issues/416))

- Fixed conversation history being silently lost on redeploy on Posit
  Connect when `CONNECT_CONTENT_DATA_DIR` is unavailable; it now
  correctly persists to Connect’s bookmark storage instead.

## shinychat 0.5.0

CRAN release: 2026-09-09

### API additions

- Added
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  as the new primary way to wire up server-side chat logic. Pair it with
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  by matching `id`, e.g. `chat_ui("chat")` with
  `chat_server("chat", client)`. It does the same job as
  [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  but runs directly in the caller’s session scope rather than creating
  its own module scope, and it enables many of the features under *New
  features and improvements* below automatically.
  [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  and
  [`chat_mod_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  are now soft-deprecated in favor of
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  and
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md).
  ([\#264](https://github.com/posit-dev/shinychat/issues/264))

- Added
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  for full-window chat pages with persistent chat navigation, responsive
  sidebars, and drawers. Register secondary pages with
  [`chat_nav_panel()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_nav_panel.md),
  configure sidebars with
  [`chat_sidebar()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_sidebar.md),
  and add a drawer with
  [`chat_drawer()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_drawer.md),
  controllable from the server via
  [`chat_drawer_show()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_drawer_show.md),
  [`chat_drawer_update()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_drawer_update.md),
  [`chat_drawer_hide()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_drawer_hide.md),
  and
  [`chat_drawer_toggle()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_drawer_toggle.md).
  Related additions:
  [`chat_ui_history()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui_history.md)
  for mounting conversation history outside the chat, a
  [`page_chat_theme()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat_theme.md)
  baseline theme, and `drawer`/`show_history` options on
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md).
  ([\#329](https://github.com/posit-dev/shinychat/issues/329))

  - The page shell also supports standard bslib programmatic navigation
    (e.g. [`bslib::nav_select()`](https://rstudio.github.io/bslib/reference/nav_select.html)),
    with the active page readable server-side as `input$<id>_page`.

- Added slash commands: a typeahead command palette that lets users
  trigger named shortcuts directly from the chat input (type `/` to open
  it). Commands can expand into LLM prompts, trigger server-side side
  effects (clear chat, open a modal, export transcript), or be handled
  entirely client-side via the cancelable `shiny:chat-slash-command` DOM
  event. Register commands with the `slash_command()` method of the
  object returned by
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md);
  its `echo` parameter controls whether an invocation is recorded as a
  user message and triggers a loading state.
  ([\#239](https://github.com/posit-dev/shinychat/issues/239))

- Added
  [`chat_get_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_get_greeting.md)
  for reading the current greeting (and whether the user dismissed it)
  from the server, along with a new `input$<id>_greeting_dismissed`
  event. Server-set greetings now also survive Shiny bookmarking
  round-trips.
  ([\#254](https://github.com/posit-dev/shinychat/issues/254))

### New features and improvements

- [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  gets multi-conversation history automatically: a drawer for starting
  new chats and returning to previous ones, with LLM-generated titles,
  search, rename, and delete. Conversations are persisted per-user (or a
  custom scope) via a pluggable store (the default
  `FileConversationStore` works out of the box, including on Posit
  Connect). Customize with `history = history_options(...)` — e.g. how
  the active conversation is restored across reloads (browser storage,
  URL, or Shiny bookmarking) and callbacks to keep app state synced to
  it — or opt out with `history = FALSE`. The history object also offers
  programmatic control, including a reactive conversation ID and an
  explicit [`save()`](https://rdrr.io/r/base/save.html) method. For apps
  that can’t use
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md),
  wire it up manually with
  [`chat_enable_history()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_enable_history.md).
  ([\#266](https://github.com/posit-dev/shinychat/issues/266),
  [\#307](https://github.com/posit-dev/shinychat/issues/307),
  [\#328](https://github.com/posit-dev/shinychat/issues/328))

- You can now edit and resend a message after sending it. Editing forks
  the conversation from that point — the original branch is kept as a
  sibling, and `‹ 1 / 2 ›` controls let you switch between versions at
  any time, including after reloading the page or returning from the
  history drawer. Requires history to be enabled (the default with
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)).
  ([\#269](https://github.com/posit-dev/shinychat/issues/269))

- Cancelling an in-progress response is now automatic with
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md):
  the stop button appears by default and cancellation is handled for
  you. ([\#264](https://github.com/posit-dev/shinychat/issues/264))

- Added file attachment support: users can upload images, PDFs, and text
  files alongside their messages.
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  enables attachments by default and automatically converts uploads into
  ellmer `Content` objects for the model. For
  non-[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  usage, enable with `allow_attachments = TRUE` (or a MIME allow-list).
  The maximum combined attachment size defaults to approximately 30 MB
  and can be configured via the `SHINYCHAT_MAX_ATTACHMENT_SIZE`
  environment variable.
  ([\#250](https://github.com/posit-dev/shinychat/issues/250))

  - When attachments are enabled, `input$<id>_user_input` is a list of
    ellmer `Content` objects (typed text, if present, followed by one
    object per attachment) rather than a plain string — forward it to a
    chat method by splicing with `!!!`,
    e.g. `chat$stream_async(!!!input$<id>_user_input)`. The `last_input`
    reactive returned by
    [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
    mirrors this shape.

- Web search and web fetch responses from ellmer now show their activity
  and citations directly in the chat. Readers can open a citation beside
  its claim or use the message-wide Sources pill.
  `ContentCitation@grounded_span` links each citation to the answer text
  it supports.
  ([\#280](https://github.com/posit-dev/shinychat/issues/280))

  - Citations are powered by a new `<shiny-aside>` markup convention
    that any assistant message can use to attach source details to
    specific claims — useful for custom RAG workflows. See the `Asides`
    section in
    [`?chat_append`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md).
    ([\#278](https://github.com/posit-dev/shinychat/issues/278))

- Tool call displays have been reworked to be more concise and to
  intelligently group multiple calls together. By default, calls render
  as a condensed activity row; expand a group row to see each call, then
  drill into a call for its full request/result card.
  ([\#283](https://github.com/posit-dev/shinychat/issues/283))

  - Added
    [`tool_result_display()`](https://posit-dev.github.io/shinychat/r/dev/reference/tool_result_display.md),
    a constructor for the `display` object passed as
    `extra = list(display = ...)` on an
    [`ellmer::ContentToolResult`](https://ellmer.tidyverse.org/reference/Content.html)
    (a bare named list with the same fields still works). New `label`
    and `value_preview` fields (e.g. a filename, and “1,204 rows”) are
    shown in the activity row.
  - A tool’s definition `title` (from its annotations) and its result
    `title` (from
    [`tool_result_display()`](https://posit-dev.github.io/shinychat/r/dev/reference/tool_result_display.md))
    are now shown as-is, without client-side tense conjugation — the old
    `"Running {title}"` / `"{title} failed"` templates are gone. The
    definition title shows while the call is running; for a single-call
    row, the result title (if provided) replaces it when the result
    arrives, and failures are shown via a separate status cue. If a
    title now reads oddly while running, write it in the present tense
    (e.g. “Running R code”).
  - Control grouping with the `tool_grouping` parameter of
    [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md):
    `"tool"` (default) groups calls to the same tool within a
    tool-calling loop, `"all"` groups every call in the loop together,
    and `"none"` shows one activity row per call (thinking or prose
    starts a new loop). Individual tools can override the chat-level
    setting with a `grouping` tool annotation,
    e.g. `tool(..., annotations = tool_annotations(grouping = "all"))`.
  - Set `open_style = "framed"` in
    [`tool_result_display()`](https://posit-dev.github.io/shinychat/r/dev/reference/tool_result_display.md)
    to draw a border around an open tool result’s header and contents —
    a better fit for results with a footer or fullscreen toggle.
    ([\#331](https://github.com/posit-dev/shinychat/issues/331))
  - Fully custom tool-result UI returned from a
    [`contents_shinychat()`](https://posit-dev.github.io/shinychat/r/dev/reference/contents_shinychat.md)
    method is now paired with its tool request: while the tool runs it
    appears in the activity row, and once the result arrives the custom
    UI renders as standalone output. Custom results are also preserved
    when preloading or restoring conversations.

- Added `submit_key` parameter to
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md):
  `"enter"` (default, Enter submits) or `"enter+modifier"`
  (Ctrl/Cmd+Enter submits, plain Enter inserts a line break). The input
  remains editable while a response is streaming — only submission is
  blocked, not typing.
  ([\#251](https://github.com/posit-dev/shinychat/issues/251))

- The send button is easier to customize: a new `icon_send` parameter on
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  swaps the submit icon, and a `data-state` attribute exposes the
  button’s current state for styling.
  ([\#350](https://github.com/posit-dev/shinychat/issues/350))

- Styling is more customizable via CSS custom properties: the set of
  public `--shiny-chat-*` variables has grown to cover the send button,
  history drawer, page layout, thinking display, and more, and all of
  them can now be overridden from `:root` (previously, element-level
  defaults always won).
  ([\#350](https://github.com/posit-dev/shinychat/issues/350),
  [\#355](https://github.com/posit-dev/shinychat/issues/355))

- Single tildes no longer trigger strikethrough in markdown. Text like
  `(~$1.50)` and `~/Documents` now renders as literal text; only
  `~~text~~` produces strikethrough.
  ([\#349](https://github.com/posit-dev/shinychat/issues/349),
  [\#353](https://github.com/posit-dev/shinychat/issues/353))

### Breaking changes

- [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now configures its full-window page through
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md).
  Arguments in `...` are passed to
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  instead of
  [`shiny::shinyApp()`](https://rdrr.io/pkg/shiny/man/shinyApp.html):
  use `app_options` instead of `options`, `bookmark_store` instead of
  `enableBookmarking`, and compose
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  with
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  when you need `onStart` or `uiPattern`.
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now owns the page layout, so its `title`, `icon`, and `id` configure
  the page-chat shell. Existing layouts that embed chat should use
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  directly. ([\#329](https://github.com/posit-dev/shinychat/issues/329))

- The `messages` parameter is deprecated in favor of the
  conversation-history feature: `chat_ui(messages = ...)` now warns, and
  `chat_app(messages = ...)` errors when history is enabled (the
  default). Use `greeting` for a startup message,
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  to replay messages, or `history = FALSE` if you manage state yourself.
  ([\#381](https://github.com/posit-dev/shinychat/issues/381))

- CSS classes and custom properties used by the external-link dialog,
  thinking display, and tool-result images/PDFs now use the
  `.shiny-chat-*` prefix instead of `.shinychat-*`. Update any custom
  CSS that targets these identifiers.
  ([\#285](https://github.com/posit-dev/shinychat/issues/285),
  [\#286](https://github.com/posit-dev/shinychat/issues/286))

### Changes

- [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`page_chat()`](https://posit-dev.github.io/shinychat/r/dev/reference/page_chat.md)
  no longer show an assistant icon by default. Pass
  `icon_assistant = TRUE` to restore the built-in robot icon, or supply
  your own icon as before.
  ([\#345](https://github.com/posit-dev/shinychat/issues/345))

- [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  now uses a wider default content width on large displays while
  preserving its existing width on smaller windows.
  ([\#364](https://github.com/posit-dev/shinychat/issues/364))

- The `dismissible` parameter of
  [`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md)
  has been renamed to `persistent` with an inverted value.
  `dismissible = FALSE` (greeting stays visible) is now
  `persistent = TRUE`. The old `dismissible` argument still works but
  warns. ([\#260](https://github.com/posit-dev/shinychat/issues/260))

### Bug fixes

- Fixed a security issue where model-authored Markdown could create or
  escape into shinychat’s raw-HTML islands (`<shiny-chat-raw-html>`),
  potentially injecting arbitrary HTML into the page. As part of this,
  [`output_markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/output_markdown_stream.md)/[`markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/markdown_stream.md)
  now track which parts of a mixed value are trusted server-rendered
  HTML versus untrusted text.
  ([\#287](https://github.com/posit-dev/shinychat/issues/287),
  [\#360](https://github.com/posit-dev/shinychat/issues/360))

- A response that fails before it streams anything (e.g. an exhausted
  quota, an over-long context, or a dropped connection) is now reported
  in the chat instead of leaving a loading indicator that never resolves
  and a locked composer. The
  [`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  return also gained `last_error`, a reactive holding the condition from
  the most recent failed response, since both a finished and a failed
  response report `"idle"` in `status`.
  ([\#304](https://github.com/posit-dev/shinychat/issues/304),
  [\#314](https://github.com/posit-dev/shinychat/issues/314))

- Fixed
  [`output_markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/output_markdown_stream.md)
  permanently stopping following new content after the user scrolled
  back to the bottom.
  ([\#282](https://github.com/posit-dev/shinychat/issues/282))

- Fixed expanding or collapsing a tool result yanking the chat’s scroll
  position away from what you were reading.
  ([\#348](https://github.com/posit-dev/shinychat/issues/348))

- [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  no longer renders a close button or registers a
  [`stopApp()`](https://rdrr.io/pkg/shiny/man/stopApp.html) observer
  when deployed to a server. Both are now gated on
  [`rlang::is_interactive()`](https://rlang.r-lib.org/reference/is_interactive.html),
  preventing session crashes in multi-user deployments.
  ([\#265](https://github.com/posit-dev/shinychat/issues/265))

- Fixed control-only inputs (the close button, cancel button, and
  greeting-requested signal) leaking into bookmarked state.
  ([\#258](https://github.com/posit-dev/shinychat/issues/258),
  [\#259](https://github.com/posit-dev/shinychat/issues/259))

- Fixed `set_client()` failing when the conversation contains an
  htmlwidget or
  [`tagList()`](https://rstudio.github.io/htmltools/reference/tagList.html).
  ([\#362](https://github.com/posit-dev/shinychat/issues/362),
  [\#369](https://github.com/posit-dev/shinychat/issues/369))

- Fixed suggestion cards and the greeting overflowing the chat container
  in narrow spaces such as sidebars.
  ([\#255](https://github.com/posit-dev/shinychat/issues/255))

- Fixed the copy button on code blocks not working in some embedded
  contexts. ([@thisisnic](https://github.com/thisisnic),
  [\#247](https://github.com/posit-dev/shinychat/issues/247))

## shinychat 0.4.0

CRAN release: 2026-06-01

### Experimental internal changes

- The chat UI’s rendering layer has been migrated from Lit to React.
  This significantly improves streaming performance — incoming chunks no
  longer clear previous DOM state — and makes the codebase more
  maintainable. One trade-off is that certain Shiny UI elements embedded
  in chat messages may not work as well as before (e.g., inline
  `<script>` tags are generally not supported inside a React runtime).
  If you encounter issues, please [let us
  know](https://github.com/posit-dev/shinychat/issues).

### New features and improvements

- The chat UI now displays model reasoning/thinking content as
  collapsible panels above assistant responses. Thinking content streams
  in real-time with animated topic labels. This works with providers
  that support structured thinking (e.g., Claude’s extended thinking via
  `ellmer`) and with local models that wrap reasoning in `<thinking>`
  tags. ([\#208](https://github.com/posit-dev/shinychat/issues/208))

- Added `enable_cancel` parameter to
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  to show a stop button that lets users cancel an in-progress AI
  response. Press the stop button or hit Escape to cancel.
  [`chat_mod_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  enables cancellation by default, and
  [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  handles the cancellation wiring automatically, using the stream
  cancellation features introduced in ellmer v0.4.1.
  ([\#221](https://github.com/posit-dev/shinychat/issues/221))

- Markdown lists where every item is a `<span class="suggestion">` are
  now rendered as a grid of clickable suggestion cards. Each
  suggestion’s text content becomes both the card label and the value
  sent on click. To add a short heading above the body text, set the
  `title` attribute on the span —
  e.g. `<span class="suggestion" title="Heading">Body text shown on the card.</span>`.
  Only the body text (not the title) is submitted when the card is
  clicked. Cards stream in with staggered animations and support
  keyboard navigation (arrow keys, Home/End) with roving tabindex.
  ([\#219](https://github.com/posit-dev/shinychat/issues/219))

- Added
  [`chat_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_greeting.md)
  for creating welcome messages that appear when the chat is empty.
  Greetings can be set statically via `chat_ui(greeting=)` or
  dynamically from the server with
  [`chat_set_greeting()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_set_greeting.md).
  They are automatically dismissed when the user sends their first
  message. A new `greeting_requested` input fires when the chat is
  visible, empty, and has no greeting, enabling LLM-generated welcome
  messages. `chat_mod_server(greeting=)` accepts a function for
  auto-generated greetings.
  ([\#217](https://github.com/posit-dev/shinychat/issues/217))

- Tool result cards now render images and PDFs returned by ellmer tools.
  When a tool returns
  [`content_image_file()`](https://ellmer.tidyverse.org/reference/content_image_url.html),
  [`content_image_url()`](https://ellmer.tidyverse.org/reference/content_image_url.html),
  or
  [`content_pdf_file()`](https://ellmer.tidyverse.org/reference/content_pdf_file.html),
  the result is displayed as an inline image or a PDF filename badge.
  Mixed content lists (e.g.,
  `list(ContentText("summary"), content_image_file("plot.png"))`) are
  rendered with items interleaved in order.
  ([\#225](https://github.com/posit-dev/shinychat/issues/225))

- Added `footer` parameter to
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  for displaying arbitrary HTML content below the chat input. Useful for
  disclaimers, attribution, or interactive toolbars. Styled with
  sensible defaults and customizable via `--shiny-chat-footer-font-size`
  and `--shiny-chat-footer-color` CSS custom properties.
  ([\#224](https://github.com/posit-dev/shinychat/issues/224))

- Tool result cards now support a fullscreen toggle. Set
  `full_screen = TRUE` in the `display` list (or set
  `res$full_screen <- NA` in a custom
  [`contents_shinychat()`](https://posit-dev.github.io/shinychat/r/dev/reference/contents_shinychat.md)
  method) to add a button that expands the card to fill the viewport.
  Press `Escape`, click the backdrop, or use the close button to exit
  fullscreen.

- Added `footer` field to `ToolResultDisplay` for displaying custom HTML
  content below the tool result card body.
  ([\#178](https://github.com/posit-dev/shinychat/issues/178))

- [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  now returns a `set_client(new_client, sync = TRUE)` function for
  swapping the chat client used by the module at runtime. When
  `sync = TRUE` (the default), the new client inherits the current
  conversation’s turns, system prompt, and tools so the conversation
  continues seamlessly. If a response is currently streaming, the swap
  is deferred until the stream completes.
  ([\#227](https://github.com/posit-dev/shinychat/issues/227))

- [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  now returns a `status` reactive that reports the current interaction
  state: `"idle"` when no response is in progress, or `"streaming"`
  while a response is actively being received.
  ([\#227](https://github.com/posit-dev/shinychat/issues/227))

- [`chat_restore()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_restore.md)
  now invisibly returns a cancel function that tears down all bookmark
  registrations made by that call. This is useful when swapping the chat
  client via `set_client()`, which handles the re-registration
  automatically.
  ([\#227](https://github.com/posit-dev/shinychat/issues/227))

### Improvements

- All navigating links in assistant messages now open in a new tab to
  preserve the app’s session state. Cross-origin links still show the
  confirmation dialog; same-origin links open directly.
  ([\#238](https://github.com/posit-dev/shinychat/issues/238))

### Bug fixes

- Fixed the external link confirmation dialog not rendering in Safari.
  The backdrop overlay appeared but the dialog content was invisible due
  to a Bootstrap/`<dialog>` CSS interaction.
  ([\#201](https://github.com/posit-dev/shinychat/issues/201),
  [\#238](https://github.com/posit-dev/shinychat/issues/238))

- Fixed pressing Escape to dismiss the external link dialog leaving it
  in a broken state where subsequent link clicks no longer worked.
  ([\#238](https://github.com/posit-dev/shinychat/issues/238))

- Fixed an issue where user chat messages would display the default
  assistant icon.
  ([\#162](https://github.com/posit-dev/shinychat/issues/162))

## shinychat 0.3.0

CRAN release: 2025-11-20

### Breaking changes

- [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  now returns a list of reactives for `last_input` and `last_turn`, as
  well functions to `update_user_input()`,
  [`append()`](https://rdrr.io/r/base/append.html) and `clear()` the
  chat. ([\#130](https://github.com/posit-dev/shinychat/issues/130),
  [\#143](https://github.com/posit-dev/shinychat/issues/143),
  [\#145](https://github.com/posit-dev/shinychat/issues/145))

### New features

- Added
  [`chat_restore()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_restore.md)
  which adds Shiny bookmarking hooks to save and restore the
  [ellmer](https://ellmer.tidyverse.org) chat client.
  ([\#28](https://github.com/posit-dev/shinychat/issues/28),
  [\#82](https://github.com/posit-dev/shinychat/issues/82))

- Added
  [`update_chat_user_input()`](https://posit-dev.github.io/shinychat/r/dev/reference/update_chat_user_input.md)
  for programmatically updating the user input of a chat UI element.
  ([\#78](https://github.com/posit-dev/shinychat/issues/78))

- shinychat now shows tool call request and results in the UI, and the
  feature is enabled by default in
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  and the chat module
  ([`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)).
  When using
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  with
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md),
  set `stream = "content"` when you call the `$stream_async()` method on
  the [`ellmer::Chat`](https://ellmer.tidyverse.org/reference/Chat.html)
  client to ensure tool calls are included in the chat stream output.
  Learn more in the [tool calling UI
  article](https://posit-dev.github.io/shinychat/r/articles/tool-ui.html).
  ([\#52](https://github.com/posit-dev/shinychat/issues/52))

- Added `chat_append(icon=...)` and `chat_ui(icon_assistant=...)` for
  customizing the icon that appears next to assistant responses.
  ([\#88](https://github.com/posit-dev/shinychat/issues/88))

### Improvements

- [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  now correctly restores the chat client state when refreshing the app,
  e.g. by reloading the page.
  ([\#71](https://github.com/posit-dev/shinychat/issues/71))

- External links in chat messages in
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  now open in a new tab by default, with a confirmation dialog.
  ([\#120](https://github.com/posit-dev/shinychat/issues/120))

### Bug fixes

- The chat input no longer submits incomplete text when the user has
  activated IME completions (e.g. while typing in Japanese or Chinese).
  ([\#85](https://github.com/posit-dev/shinychat/issues/85))

### Internal changes

- We consolidated the `<shiny-chat-message>` and `<shiny-user-message>`
  components into a single `<shiny-chat-message>` component with a
  `data-role` attribute to indicate whether it’s an “assistant” or
  “user” message. This likely has minimal impact on your apps, other
  than custom styles. You should update any `shiny-user-message` rules
  to use `shiny-chat-message[data-role="user"]`.
  ([\#101](https://github.com/posit-dev/shinychat/issues/101))

- The chat UI’s send input button is now identified by the class
  `.shiny-chat-btn-send`.
  ([@DeepanshKhurana](https://github.com/DeepanshKhurana),
  [\#138](https://github.com/posit-dev/shinychat/issues/138))

## shinychat 0.2.0

CRAN release: 2025-05-16

### New features and improvements

- Added new
  [`output_markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/output_markdown_stream.md)
  and
  [`markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/markdown_stream.md)
  functions to allow for streaming markdown content to the client. This
  is useful for showing Generative AI responses in real-time in a Shiny
  app, outside of a chat interface.
  ([\#23](https://github.com/posit-dev/shinychat/issues/23))

- Both
  [`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
  and
  [`output_markdown_stream()`](https://posit-dev.github.io/shinychat/r/dev/reference/output_markdown_stream.md)
  now support arbitrary Shiny UI elements inside of messages. This
  allows for gathering input from the user (e.g.,
  [`selectInput()`](https://rdrr.io/pkg/shiny/man/selectInput.html)),
  displaying of rich output (e.g.,
  [htmlwidgets](https://github.com/ramnathv/htmlwidgets) like
  [plotly](https://plotly-r.com)), and more.
  ([\#29](https://github.com/posit-dev/shinychat/issues/29))

- Added a new
  [`chat_clear()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_clear.md)
  function to clear the chat of all messages.
  ([\#25](https://github.com/posit-dev/shinychat/issues/25))

- Added
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md),
  [`chat_mod_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  and
  [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md).
  [`chat_app()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
  takes an [ellmer](https://ellmer.tidyverse.org) chat client and
  launches a simple Shiny app interface with the chat.
  [`chat_mod_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  and
  [`chat_mod_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_mod_ui.md)
  replicate the interface as a Shiny module, for easily adding a simple
  chat interface connected to a specific
  [ellmer](https://ellmer.tidyverse.org) chat client.
  ([\#36](https://github.com/posit-dev/shinychat/issues/36))

- The promise returned by
  [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  now resolves to the content streamed into the chat.
  ([\#49](https://github.com/posit-dev/shinychat/issues/49))

### Bug fixes

- [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md),
  [`chat_append_message()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append_message.md)
  and
  [`chat_clear()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_clear.md)
  now all work in Shiny modules without needing to namespace the `id` of
  the Chat component.
  ([\#37](https://github.com/posit-dev/shinychat/issues/37))

- [`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
  now logs and throws a silent error if the stream errors for any
  reason. This prevents the app from crashing if the stream is
  interrupted. You can still use
  [`promises::catch()`](https://rstudio.github.io/promises/reference/then.html)
  to handle the error in your app code if desired.
  ([\#46](https://github.com/posit-dev/shinychat/issues/46))

## shinychat 0.1.1

CRAN release: 2024-12-18

- Initial CRAN submission.
