# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Fixed

* With conversation history in bookmark restore mode (`restore_mode="bookmark"`), browsing to a sibling branch no longer leaves the address bar pointing at the previously saved branch: the bookmark is re-minted after the navigation, and the address bar keeps a `?_state_id_=` URL only while it was minted for the conversation's current selection. Reloading after navigating between branches now restores the branch on screen instead of the one saved last. Switching conversations in place likewise adopts the target's bookmark URL only when it was minted for the restored selection.

### New features

* `@chat.history.on_ready` registers a callback that runs once the initial history decision is made and the chat accepts programmatic work. While history decides between restoring a saved conversation and starting a fresh one, `Chat.append_message()` warns and discards its message and the stream methods raise, so startup work such as seeding a model conversation belongs here. The callback receives a `shinychat.types.HistoryReady` with `restored`, `read_only`, and `conversation_id`; it runs after the configured greeting resolves, for the initial decision only, and it is not a replacement for `on_restore` (a fresh chat has nothing to restore, and starting it never calls `on_restore`). Callbacks may be sync or async and run in registration order; an ordinary error warns and the remaining callbacks still run. (#492)

## [0.8.0] - 2026-12-11

### Breaking changes

* Conversation history has been rewritten so that saved model context and application values follow the selected exchange and branch. Existing conversations continue to load and are converted to a new format when next saved. If possible, we recommend backing up the complete conversation history directory before upgrading: converted history cannot be read by shinychat v0.7.2, so downgrading requires restoring your backup and discarding any later changes. Apps with custom conversation stores must support the new record format. See [Conversation history](#conversation-history) below for an overview and [Migrating to v0.8.0](docs/migrating-to-0.8.0.qmd) for upgrade instructions. (#431, #433, #437)

* `Chat.history.enable()` now requires a `client` and raises `ValueError` without one. This supersedes the 0.6.0 note that suggested wiring history up manually for apps that don't use `client=`. A `Chat` without a client has no history to wire up and unlocks the message box on its own; pass `history=False` to be explicit.

* Removed the deprecated `messages` parameter from `Chat()`, `Chat.ui()`, and `chat_ui()`. Passing it now raises `TypeError`. Use `greeting` for a startup message, or `Chat.append_message()` to add messages from the server. See the [migration guide](docs/migrating-to-0.8.0.qmd).

### New features

* `Chat.history.title()` is a new reactive read of the active conversation's title. It is `None` until the conversation is first saved, then follows user renames, automatic retitling, restores, and conversation switches. (#471)
* Tool-result cards with a visible image now arrive **open by default — whether the image is in the result itself or in custom display content, with or without display metadata** (covering, for example, querychat's visualize cards), and their request display starts collapsed, so the visual is front and center and the code is one click away. The details disclosure mirrors the policy: closed when an image is showing, open otherwise. Set `open = False` in `ToolResultDisplay()` or use the `basic` tool-display override to opt out. As part of this change, `ToolResultDisplay`'s `open` field is now tri-state: the default `None` applies the content-type policy, while an explicit `True` or `False` always wins.
* `ToolResultDisplay` gains a `details` slot for a collapsible disclosure in the drill-down card — secondary content, such as executed code, that should stay one click away. Pass content directly (a string renders as Markdown, with language-fenced code blocks syntax-highlighted; use `HTML()` or tags for raw HTML), or a `ToolResultDetails` dict to also set the disclosure `summary` label and initial `open` state. The disclosure renders with the same chrome as the card's "Tool call" section, between the request and result sections.
* Tool-result cards for MCP Console `send` calls are now gated on the server's `_meta` identity (`io.modelcontextprotocol/serverInfo`, forwarded verbatim by chatlas/mcptools) and composed from the `send` request arguments: a title from the note's first line or the language, a language icon, and framed styling. The executed code renders as a syntax-highlighted block in the card's collapsible details slot (labeled "Code"), and the raw request display is hidden, since the code is the meaningful part of a `send` request. A bare `display` key still takes precedence.
* Text file attachments now use the model provider's native document support when available. (#415)
* Tool call results that render HTML now syntax-highlight code blocks, matching how code looks elsewhere in the chat. (#455)
* With conversation history enabled, a sent message stays in the (locked) message box until the app has accepted it, and only then moves into the chat. If the app rejects the message ("Message not sent"), it never appears in the chat, and your text and attachments are still in the message box, which becomes editable again. `Chat.update_user_input()` calls that change the message box while a message waits are applied after it is accepted, or discarded if it is not. (#453)
* With conversation history enabled, a message you add with `Chat.append_message()` or `Chat.append_message_stream()` and `role="user"` now comes back after a reload or restore. It is saved as display content, never as a message the user sent, so it adds no model turn, does no provider work, never runs `@chat.history.on_save`, and cannot be edited or retried. A user-role message appended while a response is streaming stays display content of that exchange.

### Changes

* `chat_ui()` and `Chat.ui()` gain `history: bool = True`, matching R's `chat_ui(history=)`. With history on, the message box stays locked until a server-side history owner is ready. A `Chat` with `client=` provides one, and a `Chat` without a client or with `history=False` unlocks the message box on its own. Pass `history=False` to `chat_ui()` only when no server-side `Chat` backs the message box, so it isn't left waiting for history. If the message box is still waiting after five seconds, the browser logs a warning that suggests this. The warning is a diagnostic: it never unlocks the message box, and a slow history restore can trigger it too.
* `libsass` is no longer a required dependency. The default `page_chat()` theme now ships as precompiled CSS, so installing shinychat no longer compiles `libsass` from source on platforms without a wheel (such as ARM Linux). Passing a different `preset` or Sass variables to `page_chat_theme()`, or building a custom `shiny.ui.Theme`, still compiles Sass at runtime and requires `libsass`; install it with `pip install "shinychat[theme]"`. (#478)

* Streamed responses now appear smoothly instead of in abrupt chunks. Stopping a response reveals any remaining text immediately, and the trailing activity dot appears only while waiting for more text. (#411)

* `Chat.append_message_stream()` now starts its stream before returning. Calling `append_message()` or starting another stream while a response is streaming now raises `RuntimeError` instead of queuing the message. Apps that send follow-up messages should wait for the stream to finish; see the [migration guide](docs/migrating-to-0.8.0.qmd). (#417, #418)

### Conversation history

* Editing, retrying, and switching branches now restore both the model context and the application values saved for that position. `@chat.history.on_save` can run multiple times per exchange; keep callbacks lightweight. Use `@chat.history.on_restore` to restore Shiny inputs and provide defaults when no values were saved. With bookmark restore enabled, switching conversations no longer reloads the page, so apps must restore inputs in this callback. See the [migration guide](docs/migrating-to-0.8.0.qmd). (#433, #437)

* The chat now waits for history to finish restoring before accepting submissions. Apps must also wait before appending messages: during restore, `Chat.append_message()` warns and discards the message, while `Chat.append_message_stream()` and `Chat.message_stream_context()` raise `RuntimeError`. Use `Chat(greeting=...)` for welcome text. (#433)

* Streamed responses are saved after they finish, fail, or are cancelled. An abrupt server shutdown can still lose the unfinished question and answer. If a conversation was interrupted or its saved model or application state cannot be restored, you can browse saved messages read-only and start a new chat to continue. History errors now show a user-friendly message, with details reported to app authors as Python warnings. (#433, #437, #439)

* If model state cannot be saved before sending a message, the message is not sent or resent automatically, and previous history is kept. Starting a new chat now works even if the current model state cannot be saved; previously, that failure could prevent the reset. The app receives a warning, and previously saved history is kept. (#433, #439)

* When standalone generic UI (for example, an appended greeting or note) precedes the first typed message, that message's saved starting frame now captures the model context and application values at the moment you submit it, not the older values from before the UI. Retrying or editing the first message and restoring after a disconnect now use the values and model context the app actually had.

* With conversation history enabled, you can no longer type a follow-up from a message whose model context or application values could not be saved, even if the response itself completed. The response keeps its outcome, but the saved position isn't known to include it, so a follow-up could silently leave it out of later model context. The message box explains this, and **Retry** or editing the message continues from the valid message before it. If no valid message precedes it, start a new chat. The R package also refuses the follow-up. Reloading the conversation keeps a finished response in this state (completed, or ended by an error after displaying a reply) selected and visible, with the same **Retry** and Edit recovery, instead of showing an interrupted read-only view at the message before it.

* Failed or cancelled responses now show a Retry control immediately, without reopening the conversation. Read-only conversations do not show it. (#444)

* `Chat.clear_messages()` now raises `ValueError` when conversation history is enabled. Use `await chat.client.new_chat()` to start a new conversation instead. With `history=False` or no client, `clear_messages()` still clears the displayed messages. (#445)

* With conversation history enabled, deleting the active conversation is now a fresh chat, the same as **New chat**: the configured greeting resolves again, as it already did in R. Deleting a different conversation still leaves the active chat alone.

* With conversation history enabled, a failing callable greeting no longer fails the chat. At startup, after **New chat** (`chat.client.new_chat()`), and after deleting the active conversation, shinychat now warns with the original error and continues without a greeting, as the R package does. Cancellation and storage failures still propagate.

### Bug fixes

* Raw HTML in plain-string message content, including model output, is now sanitized. Embedded content such as frames, scripts, and event-handler attributes is removed, and styles in message content can no longer cover or reposition parts of the chat interface. Content you author on the server is not affected: to render a string as trusted HTML, wrap it in `shiny.ui.HTML()`, or pass a tag or `TagList`. Only do this for content your app generates, never for model output.

* A multi-call tool group now keeps the tool's definition title after its calls finish, instead of switching to the first call's result title. (#457)

* Expanding a running tool call's row in a tool group now shows its arguments. Previously the panel stayed empty until the call finished. (#424)

* Stopping an in-progress response now returns focus to the chat input, even inside a Shiny modal. During streaming, Escape dismisses an open slash-command menu or history drawer first; a subsequent Escape cancels the response without closing the modal. (thanks @taekop, #416)

* Cancelling a response no longer leaves later messages stuck waiting for it to finish. (#418)

## [0.7.2] - 2026-09-18

### Bug fixes

* Fixed conversation history crashing every Shiny session after the first on Posit Connect when falling back to server bookmark storage (`RuntimeError: Directory ... already exists; cannot overwrite existing bookmark directory`).

## [0.7.1] - 2026-09-09

### New features

* Added `chat.client.new_chat()` for starting a new conversation when conversation history is enabled, optionally re-resolving the greeting (`greeting=True`). (#399)

* Added a `show_thinking_after_s` parameter to `chat_ui()`/`Chat.ui()` to only show thinking that runs longer than the given number of seconds, avoiding flicker from brief thinking with fast models. (#403)

### Breaking changes

* `chat.client.clear()` now errors when conversation history is enabled (the default with `Chat(client=...)`); use `await chat.client.new_chat()` to start a new conversation instead. (#399)

### Bug fixes

* Fixed file attachments losing their previews when a conversation is restored from history. (#394)

* Fixed restored conversations sending duplicated attachment content back to the model. (#401)

* Fixed tool icons disappearing from collapsed tool call groups. (#402)

* Fixed several `page_chat()` layout issues, including mobile viewport and drawer behavior and a resize feedback loop when resizing the drawer. (#395, #398, #400)

## [0.7.0] - 2026-09-04

### API additions

* Several features under *New features* below — most notably message editing — build on the conversation history that `Chat(client=...)` (the recommended setup) enables automatically.

* Added `page_chat()` for full-window chat pages with persistent chat navigation, responsive sidebars, and drawers, including a Shiny Express adapter. Register secondary pages with `chat_nav_panel()`, configure sidebars with `chat_sidebar()`, and add a drawer with `chat_drawer()`, controllable from the server via `chat.drawer.show()`, `.update()`, `.hide()`, and `.toggle()`. Related additions: `chat_ui_history()` for mounting conversation history outside the chat, a `page_chat_theme()` baseline theme, and `drawer`/`show_history` options on `chat_ui()`. (#329)
    * The page shell also supports standard Shiny programmatic navigation (e.g. `shiny.ui.update_navset()`), with the active page readable server-side as `input["<id>_page"]()`.

* Added `chat.get_greeting()` for reading the current greeting (and whether the user dismissed it) from the server, along with a new `{id}_greeting_dismissed` input event. Server-set greetings now also survive bookmarking round-trips. (#254)

### New features

* You can now edit and resend a message after sending it. Editing forks the conversation from that point — the original branch is kept as a sibling, and `‹ 1 / 2 ›` controls let you switch between versions at any time, including after reloading the page or returning from the history drawer. Requires history to be enabled (the default when using `client=`). (#269)

* Conversation history gained a stable, reactive conversation ID via `chat.history.conversation_id()` (also emitted on OpenTelemetry spans as `gen_ai.conversation.id`, so telemetry can group model work by conversation) and a programmatic `chat.history.save()` for saving the active conversation on demand. (#307, #328)

* Chatlas web search and web fetch responses now show their activity and citations directly in the chat. Readers can open a citation beside its claim or use the message-wide Sources pill. `ContentCitation.grounded_span` links each citation to the answer text it supports. (#280)
    * Citations are powered by a new `<shiny-aside>` markup convention that any assistant message can use to attach source details to specific claims — useful for custom RAG workflows. See the `Asides` callout in the `append_message` and `append_message_stream` documentation. (#278)

* Tool call displays have been reworked to be more concise and to intelligently group multiple calls together. By default, calls render as a condensed activity row; expand a group row to see each call, then drill into a call for its full request/result card. (#283)
    * `ToolResultDisplay` gained `label` (a short per-call identifying value, e.g. a filename or query) and `value_preview` (a terse peek at the result, e.g. "1,204 rows"), both shown in the activity row and expanded call list.
    * A tool's definition `title` (from its annotations) and its result `title` (from `ToolResultDisplay`) are now shown as-is, without client-side tense conjugation — the old `"Running {title}"` / `"{title} failed"` templates are gone. The definition title shows while the call is running; for a single-call row, the result title (if provided) replaces it when the result arrives, and failures are shown via a separate status cue. If a title now reads oddly while running, write it in the present tense (e.g. "Running code").
    * Control grouping with the `tool_grouping` parameter of `chat_ui()` / `Chat.ui()`: `"tool"` (default) groups calls to the same tool within a tool-calling loop, `"all"` groups every call in the loop together, and `"none"` shows one activity row per call (thinking or prose starts a new loop). Individual tools can override the chat-level setting via a `grouping` tool annotation — for chatlas tools, set it under `annotations={"extra": {"grouping": ...}}`.
    * Set `open_style="framed"` on a tool result display to draw a border around an open tool result's header and contents — a better fit for results with a footer or fullscreen toggle. (#331)
    * Fully custom `ContentToolResult` UI returned through a `message_content()` or `message_content_chunk()` handler now pairs with its tool request: while the tool runs it appears in the activity row, and once the result arrives the custom UI renders as standalone output. This works for streamed messages, static preloads, and restored conversations without changes to existing handlers.

* The send button is easier to customize: a new `icon_send` parameter on `chat_ui()`/`Chat.ui()` swaps the submit icon, and a `data-state` attribute exposes the button's current state for styling. (#350)

* Styling is more customizable via CSS custom properties: the set of public `--shiny-chat-*` variables has grown to cover the send button, history drawer, page layout, thinking display, and more, and all of them can now be overridden from `:root` (previously, element-level defaults always won). (#350, #355)

* Single tildes no longer trigger strikethrough in markdown. Text like `(~$1.50)` and `~/Documents` now renders as literal text; only `~~text~~` produces strikethrough. (#349, #353)

### Breaking changes

* The `messages` parameter is deprecated in favor of the conversation-history feature. `Chat(messages=...)` now errors when history is enabled (the default), and `chat_ui(messages=...)` warns. Use `greeting` for a startup message, `Chat.append_message()` to replay messages, or `history=False` if you manage state yourself. (#381)

* CSS classes and custom properties used by the external-link dialog, thinking display, and tool-result images/PDFs now use the `.shiny-chat-*` prefix instead of `.shinychat-*`. Update any custom CSS that targets these identifiers. (#285, #286)

### Changes

* `chat_ui()` / `Chat.ui()` and `page_chat()` no longer show an assistant icon by default. Pass `icon_assistant=True` to restore the built-in robot icon, or supply your own icon as before. (#345)

* `chat_ui()` and `Chat.ui()` now use a wider default content width on large displays while preserving their existing width on smaller windows. (#364)

* The history drawer now orders conversations by creation time instead of last update, so simply opening an older conversation no longer moves it to the top of the list. (#372)

* `FileConversationStore` now writes conversation records atomically and tolerates damaged journal entries (with a warning), so a failed save can no longer leave a conversation half-written. (#359)

### Bug fixes

* Fixed a security issue where model-authored Markdown could create or escape into shinychat's raw-HTML islands (`<shiny-chat-raw-html>`), potentially injecting arbitrary HTML into the page. As part of this, `MarkdownStream` now tracks which parts of a mixed value (e.g. `TagList("## markdown", div("html"))`) are trusted server-rendered HTML versus untrusted text. (#287, #360)

* Attachment data URLs must now use the declared MIME type and a valid base64 header. PDF previews are also restricted to PDF content and rendered in a sandboxed iframe, preventing mismatched attachment data from being interpreted as active HTML. (#325)

* Fixed slash command handlers that stream a response asynchronously never showing the response: the loading indicator vanished and the turn looked finished, but no message appeared. (#336, #354)

* Fixed expanding or collapsing a tool result yanking the chat's scroll position away from what you were reading. (#348)

* Fixed chat history failing to initialize over plain HTTP (non-localhost) deployments, where `crypto.randomUUID()` is unavailable. (#367, #368)

* Fixed the greeting being shown while a conversation history restore was still pending: on hosted deployments, reloading into an existing conversation could show the greeting for the full restore latency before it was replaced. (#371)

* Fixed `Attachment.from_path()`/`from_url()` resolving some text file extensions (e.g. `.md`, `.qmd`, `.rmd`) to the wrong MIME type depending on the platform. (#366)

* Fixed a `Chat` reconstructed with the same ID (e.g. after dynamic UI re-renders) leaving the previous instance's history handlers active, causing both to race on the same chat. (#365)

* Fixed `append_message()` calls made inside a bare `message_stream_context()` never reaching the browser. (#358)

* Fixed control-only inputs (the cancel button, slash command triggers, and the greeting-requested signal) leaking into bookmarked state. (#258, #259)

* Fixed Pydantic serializer warnings when saving rich chat messages with HTML dependencies. (#330)

* Fixed the chat input reserving space for the attachment button when attachments are disabled. (#256, #257)

* Fixed focus jumping back to the chat input instead of staying on a newly staged attachment. (#352, #356)

* Fixed `MarkdownStream` permanently stopping following new content after the user scrolled back to the bottom. (#282)

## [0.6.1] - 2026-08-14

### Bug fixes

* Conversation history now rejects records written with unsupported future schema versions instead of attempting an unsafe downgrade.

* Fixed a race between the chat greeting and conversation history restore: reloading a page that restored a previous conversation could briefly flash the app's greeting, and starting a new chat after a session began with a restored conversation could fail to show any greeting at all. Greeting resolution now defers to history's own restore decision instead of racing the client's independent greeting request.

* Restoring a bookmark that contains a malformed message (for instance one written by an incompatible shinychat version) now warns and skips just that message, instead of raising and dropping every message after it.

* Fixed conversation history and bookmarks failing to serialize a chatlas `ContentToolResult` when its supported dictionary-form `extra["display"]` contains HTML. Dictionary displays are now normalized through `ToolResultDisplay` before JSON serialization. (Related to #295)

## [0.6.0] - 2026-07-06

### New features

* `Chat(client=...)` now gets multi-conversation history automatically: a drawer for starting new chats and returning to previous ones, with LLM-generated titles, search, rename, and delete. Conversations are persisted per-user (or a custom scope) via a pluggable store — the default `FileConversationStore` finds a redeploy-safe location automatically on Posit Connect. Customize with `Chat(history=HistoryOptions(...))`, or opt out entirely with `history=False`. For apps that don't use `client=`, wire it up manually with `chat.history.enable()`. (#266)
    * `HistoryOptions(restore_mode=...)` controls how the active conversation is remembered across page reloads: `"browser"` (default) via `localStorage`, `"url"` via a `?shinychat_conversation_id=` query parameter, `"bookmark"` via full Shiny server bookmarking (requires `bookmark_store="server"`, and also restores raw input controls), or `"none"` to disable. Use `@chat.history.on_save` / `@chat.history.on_restore` to keep other app state (tabs, filters, model choice) synced to the active conversation. (#266)

* File attachment support: users can upload images, PDFs, and text files alongside chat messages via a file picker button, drag-and-drop, or clipboard paste. Enable with `chat_ui(allow_attachments=True)` or pass a list of MIME types to restrict accepted file types. When using `client=`, attachments are enabled automatically and converted to the appropriate chatlas content types. For manual wiring, declare a second `list[Attachment]` parameter on your `@chat.on_user_submit` handler and use `attachment_to_content()` to convert each attachment. The maximum combined attachment size defaults to approximately 30 MB and can be configured via the `SHINYCHAT_MAX_ATTACHMENT_SIZE` environment variable.

### Changes

* The `dismissible` parameter of `chat_greeting()` has been renamed to `persistent` with an inverted value. `dismissible=False` (greeting stays visible) is now `persistent=True`. The old `dismissible` argument still works but warns. (#260)

### Bug fixes

* Fixed suggestion cards and the greeting overflowing the chat container in narrow spaces such as sidebars. (#255)

## [0.5.1] - 2026-06-15

### Bug fixes

* `pydantic` is now a hard dependency. (#252)


## [0.5.0] - 2026-06-15

### New features

* `Chat()` now accepts an optional `client=` parameter. When provided, streaming, cancellation, bookmarking, and greeting handling are wired up automatically — no manual plumbing required. The `chat.client` property exposes a `ChatClient` wrapper with `.value` (the raw chatlas client), `.set()` for swapping models mid-session, and `.clear()` for resetting the conversation with flexible history management.

* Added slash commands: a typeahead command palette that lets users trigger named shortcuts directly from the chat input. Type `/` to open the palette, filter by typing, and pick a command with arrow keys or click. Commands can expand into LLM prompts, trigger server-side side effects (clear chat, open a modal, export transcript), or be handled entirely client-side via the cancelable `shiny:chat-slash-command` DOM event. Register commands with `chat.slash_command()`, which accepts 0- or 1-argument async handlers; 1-argument handlers receive the text typed after the command name as `user_input`. The `echo` parameter controls whether an invocation is recorded as a user message and triggers a loading state. Echoed commands are faithfully restored on bookmark/restore. (#239)

* Added `submit_key` parameter to `chat_ui()` and `Chat.ui()`: `"enter"` (default, Enter submits) or `"enter+modifier"` (Ctrl/Cmd+Enter submits, plain Enter inserts a line break). The input remains editable while a response is streaming — only submission is blocked, not typing. (#251)

### Improvements

* Bookmarking now correctly restores assistant messages that mix content types within a single message — for example a reply that combines markdown, a raw-HTML widget, and reasoning. Previously, restoring such a message could lose formatting or interactive components.

* All navigating links in assistant messages now open in a new tab to preserve the app's session state. Cross-origin links still show the confirmation dialog; same-origin links open directly. (#238)

### Breaking changes

* `Chat.user_input()` now returns a `UserInput` named tuple (`text`, `attachments`) instead of just the submitted text string. Existing code that treats `chat.user_input()` as a string should be updated to read `result.text` (or destructure `text, attachments`) after the `None` check.

* Removed the deprecated `format` and `token_limits` parameters from `.messages()`, the `tokenizer` parameter from `Chat()`, and the `.transform_user_input()` decorator. These features overreached into LLM provider responsibilities; use your provider (e.g., chatlas, LangChain) to manage conversation formatting, token limits, and input transformation instead. Calling any of these now raises a `TypeError` with migration guidance. (#245)

### Bug fixes

* Fixed the copy button on code blocks not working in some embedded contexts. (@thisisnic, #247)

* Fixed the external link confirmation dialog not rendering in Safari. The backdrop overlay appeared but the dialog content was invisible due to a Bootstrap/`<dialog>` CSS interaction. (#201, #238)

* Fixed pressing Escape to dismiss the external link dialog leaving it in a broken state where subsequent link clicks no longer worked. (#238)

* Fixed a bug where `<thinking>` tags inside fenced code blocks (` ``` `) or inline backtick spans were incorrectly treated as model reasoning content and hidden from the visible output. Also fixes a chunk-boundary false positive where a chunk ending with a non-newline character followed by a chunk beginning with `<thinking>` would enter thinking mode. (#235)

## [0.4.0] - 2026-05-26

### New features

* The chat UI now displays model reasoning/thinking content as collapsible panels above assistant responses. Thinking content streams in real-time with animated topic labels. This works with providers that support structured thinking (e.g., Claude's extended thinking via `chatlas`) and with local models that wrap reasoning in `<thinking>` tags. (#208)

* Added `chat_greeting()` for creating welcome messages that appear when the chat is empty. Greetings can be set statically via `chat_ui(greeting=)` or dynamically with `Chat.set_greeting()`, and are dismissed when the user sends their first message. A new `{id}_greeting_requested` input fires when the chat is visible, empty, and has no greeting, enabling LLM-generated welcome messages. (#217)

* Added `enable_cancel` parameter to `chat_ui()` and `Chat.ui()` to show a stop button that lets users cancel an in-progress AI response. Press the stop button or hit Escape to cancel. Wire up the `input.<id>_cancel` event to a `chatlas.StreamController` (introduced in chatlas v0.18.0) to connect the UI to your chat provider. (#221)

* Added `footer` parameter to `chat_ui()` and `Chat.ui()` for displaying arbitrary HTML content below the chat input. Useful for disclaimers, attribution, or interactive toolbars. Styled with sensible defaults and customizable via `--shiny-chat-footer-font-size` and `--shiny-chat-footer-color` CSS custom properties. (#224)

* The chat input now supports history navigation: press Up/Down arrow keys when the input is empty to cycle through previously sent messages. Editing a recalled message locks navigation until the input is cleared. (#222)

### Improvements

* Tool result cards now render images and PDFs returned by chatlas tools. When a tool returns `ContentImageInline`, `ContentImageRemote`, or `ContentPDF`, the result is displayed as an inline image or a PDF filename badge. Mixed content lists (e.g., `[ContentText("summary"), content_image_file("plot.png")]`) are rendered with items interleaved in order. Standalone image and PDF content items in turn history are also rendered correctly. (#225)

* Markdown lists where every item is a `<span class="suggestion">` are now rendered as a grid of clickable suggestion cards. Each suggestion's text content becomes both the card label and the value sent on click. To add a short heading above the body text, set the `title` attribute on the span — e.g. `<span class="suggestion" title="Heading">Body text shown on the card.</span>`. Only the body text (not the title) is submitted when the card is clicked. Cards stream in with staggered animations and support keyboard navigation (arrow keys, Home/End) with roving tabindex. (#219)

* Updated minimum `chatlas` version to `>=0.15.0`. (#208)

### Bug fixes

* Fixed a circular import error triggered when `import shinychat` ran before `shiny` had fully initialized. (#212)

* Fixed extra newlines appearing when copying user message text. (#209)


## [0.3.2] - 2026-05-21

### Bug fixes

* Updated for compatibility with htmltools 0.7.0. `split_html_islands` now recognizes the new `TagifiedTag` / `TagifiedTagList` sibling classes when deciding which children carry the `data-shinychat-react` attribute, and `Tool*Component.tagify()` implementations are annotated with `htmltools.Tagified` and return fully-tagified output per the new Tagifiable contract. (#226)

## [0.3.1] - 2026-04-30

### Bug fixes

* Fixed an issue where Shiny UI components (e.g., inputs) passed to `MarkdownStream`'s `content` parameter could fail to initialize, especially on WebKit-based browsers. (#205)

## [0.3.0] - 2026-04-29

### Experimental internal changes

* The chat UI's rendering layer has been migrated from Lit to React. This significantly improves streaming performance — incoming chunks no longer clear previous DOM state — and makes the codebase more maintainable. One trade-off is that certain Shiny UI elements embedded in chat messages may not work as well as before (e.g., inline `<script>` tags are generally not supported inside a React runtime). If you encounter issues, please [let us know](https://github.com/posit-dev/shinychat/issues).

### New features

* Tool result cards now support a fullscreen toggle. Set `full_screen=True` in `ToolResultDisplay()` to add a button that expands the card to fill the viewport. Press `Escape`, click the backdrop, or use the close button to exit fullscreen. (#179)

* Added `footer` parameter to `ToolResultDisplay` for displaying custom HTML content below the tool result card body. (#178)

### Breaking changes

* Removed the deprecated `transform_user` and `transform_assistant` parameters from `.messages()`. As a result, `.messages()` now _always_ returns transformed content (i.e., the result of applying `.transform_user_input()` / `.transform_assistant_response()`, if any), meaning it's better reflection of UI state than LLM-facing message state. This change reflects a greater change in philosophy that `shinychat` shouldn't be managing LLM message state (a backend framework like `chatlas`, `langchain`, `pydantic`, etc. should do this instead). (#193)

* Removed the deprecated `transform` parameter from `.user_input()`. `.user_input()` now always returns the currently stored user message content, which matches the simplified transform handling used by `.messages()`. (#193)

* `ChatMessageDict` (returned by `.messages()`) may now include an `html_deps` key containing serialized `HTMLDependency` dicts. Code that unpacks or iterates these dicts with a fixed set of keys should be updated to handle the new field. (#193)

### Improvements

* Streaming messages now support mid-stream content type transitions. When the content type changes during streaming, previous content is preserved as a frozen segment, maintaining HTML islands and Shiny bindings. (#199)

* Replaced the custom auto-scroll implementation with the `use-stick-to-bottom` library for smoother stick-to-bottom behavior during streaming. A centered "scroll to bottom" button now appears when the user scrolls away from the bottom. (#195)

* Migrated Google provider from the deprecated `google-generativeai` SDK to `google-genai`. (#174)


### Bug fixes

* Fixed some issues with bookmarking. (#188, #192, #193)

* Fixed chat message content touching the right edge of the container. (#197)

* Fixed content inside tool cards (e.g., widgets, plots) not re-laying out when the card is collapsed or expanded. (#180)

* Fixed the chat UI crashing on non-HTTPS contexts (e.g., RStudio Server over plain HTTP) due to `crypto.randomUUID()` being unavailable outside secure contexts. (#186, #187)

* Fixed pyright 1.1.409 compatibility by adding missing `__all__` exports. (#200)

## [0.2.9] - 2026-02-09

### Improvements

* Improved scroll to bottom behavior with tool requests/results. (#157)
* Constrain images in markdown content with max-width: 100%. (#168)

### Maintenance

* Fixed an issue where user chat messages would display the default assistant icon. (#162)

* shinychat now requires Python 3.10 or later and, optionally, langchain 1.0.0 or newer. (#156)

## [0.2.8] - 2025-09-11

### Bug fixes

* Allow `chatlas.types.ToolResultDisplay` to be imported without `pydantic`.

## [0.2.7] - 2025-09-11

### Bug fixes

* Only import `pydantic` if `chatlas` is relevant.

## [0.2.6] - 2025-09-11

### Bug fixes

* `pydantic` is (once again) a soft dependency (included in the `providers` extra).

## [0.2.5] - 2025-09-11

### Bug fixes

* `chatlas` is (once again) a soft dependency (included in the `providers` extra).

## [0.2.4] - 2025-09-10

### Bug fixes

* Fixed an issue (introduced in v0.2.0) where statically rendered messages with HTML dependencies weren't being handled properly. (#134)

## [0.2.3] - 2025-09-10

### Bug fixes

* `message_content()` and `message_content_chunk()` correctly extract content from a `chatlas.Turn`. (#133)

## [0.2.2] - 2025-09-10

### Improvements

* `message_content()` and `message_content_chunk()` can now take `ChatMessage()` as input. (#132)

## [0.2.1] - 2025-09-10

### New features

* `Chat.chat_ui(messages=...)` now supports any type also supported by `message_content()`. (#131)
* `ChatMessage()` can now be constructed outside of a Shiny session. (#131)

## [0.2.0] - 2025-09-10

### New features

* New and improved UI for tool calls that occur via [chatlas](https://posit-dev.github.io/chatlas/). As a reminder, tool call displays are enabled by setting `content="all"` in chatlas' `.stream()` (or `.stream_async()`) method. See the tests under the `pkg-py/tests/playwright/tools` directory for inspiration of what is now possible with custom tool displays via the new `ToolResultDisplay` class. (#107)

* Added new `message_content()` and `message_content_chunk()` generic (`singledispatch`) functions. These functions aren't intended to be called directly by users, but instead, provide an opportunity to teach `Chat.append_message()`/`Chat.append_message_stream()` to extract message contents from different types of objects. (#96)

* External links in chat messages in `chat_ui()` now open in a new tab by default, with a confirmation dialog. (#120)

### Bug fixes

* The chat input no longer submits incomplete text when the user has activated IME completions (e.g. while typing in Japanese or Chinese). (#85)

### Deprecations

* Numerous `Chat()` features have been deprecated in preparation for future removal to simplify the API (#91)
  * `Chat(messages=...)` was deprecated. Use `chat.ui(messages=...)` instead.
  * `Chat(tokenizer=...)` was deprecated. This is only relevant for `.messages(token_limits=...)` which is also now deprecated.
  * All parameters to `.messages()` were deprecated. This reflects an overall change philosophy for maintaining the conversation history sent to the LLM -- `Chat` should no longer be responsible for maintaining it -- another stateful object (perhaps the one provided by chatlas, LangChain, etc.) should be used instead. That said, `.messages()` is still useful if you want to access UI message state.
  * The `.transform_user_input` and `.transform_assistant_response` decorators were deprecated. Instead, transformation of input/responses should be done manually and independently of `Chat`.
  * As a result of the previous deprecations, `.user_input(transform=...)` was also deprecated.

* We consolidated the `<shiny-chat-message>` and `<shiny-user-message>` components into a single `<shiny-chat-message>` component with a `data-role` attribute to indicate whether it's an "assistant" or "user" message. This likely has minimal impact on your apps, other than custom styles. You should update any `shiny-user-message` rules to use `shiny-chat-message[data-role="user"]`. (#101)

## [0.1.0] - 2025-08-07

This first release of the `shinychat` package simply copies the `Chat` and `MarkdownStream` components exactly as they are in version 1.4.0 of `shiny`. Future versions of `shiny` will import these components from `shinychat`. By maintaining these components via a separate library, we can ship features more quickly and independently of `shiny`.
