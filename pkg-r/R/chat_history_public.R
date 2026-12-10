#' Configure chat history options
#'
#' @param restore_mode How a previous conversation is reloaded when the page
#'   opens. `"browser"` (the default) stores the active conversation ID in
#'   `localStorage` so it survives page reloads. `"url"` stores the ID as a
#'   plain `?shinychat_conversation_id=<id>` query parameter so the active
#'   conversation is visible in the address bar and users can share or bookmark
#'   specific conversations; no server bookmarking configuration is required.
#'   `"bookmark"` participates in Shiny server bookmarking: after every LLM
#'   response a fresh server bookmark is minted and the address bar updates to
#'   `?_state_id_=...`. Requires `bookmarkStore = "server"` in the Shiny app
#'   options. Switching conversations happens in place: the chat updates and
#'   the address bar follows to that conversation's bookmark URL, without
#'   reloading the page.
#'   `"none"` disables automatic restore entirely.
#' @param store Storage backend: `"auto"` (default: memory in dev, file in
#'   production), `"memory"`, `"file"`, or a [ConversationStore] R6 instance.
#'   `"auto"` emits a once-per-session message announcing which backend was
#'   chosen; set `options(shinychat.history_options.store_auto.quiet = TRUE)`
#'   to silence it.
#' @param scope Storage namespace for conversations. A string, a
#'   `function(session)` returning a string, or `NULL` (default: uses
#'   `session$user` if authenticated, otherwise a per-browser token). With a
#'   per-browser token, history actions and messages wait until the browser
#'   has sent its token.
#'   Pass a shared string to allow multiple users to share history — for
#'   example `session$groups[[1]]` to scope by group, or a constant like
#'   `"global"` to share across all users.
#' @param title Title generation strategy. `"auto"` (default) for LLM-generated
#'   titles, a `function(recorded_turns)` for custom titles, or `NULL` to skip
#'   LLM titling (the conversation keeps its fallback title: the first user
#'   message capped at 50 characters, ending in `"..."` when truncated, or
#'   `"New chat"` when there is none).
#' @param max_store_mb Maximum total storage in megabytes per chat history
#'   partition. Oldest conversations are evicted when the limit is exceeded.
#'   Defaults to `100`.
#' @returns A configuration object for the `history` argument of
#'   [chat_server()].
#' @export
history_options <- function(
  restore_mode = c("browser", "url", "none", "bookmark"),
  store = "auto",
  scope = NULL,
  title = "auto",
  max_store_mb = 100
) {
  restore_mode <- match.arg(restore_mode)
  if (!is.function(title) && !is.null(title) && !identical(title, "auto")) {
    rlang::abort(
      '`title` must be "auto", a function(recorded_turns), or NULL.'
    )
  }
  structure(
    list(
      restore_mode = restore_mode,
      store = store,
      scope = scope,
      title = title,
      max_store_mb = max_store_mb
    ),
    class = "chat_history_config"
  )
}

#' Enable conversation history for a chat (defunct)
#'
#' @description
#' **Defunct.** Calling `chat_enable_history()` always errors. History is on
#' by default in [chat_server()], which takes the same [history_options()]:
#' `chat_server(id, client, history = history_options(...))`.
#'
#' History must be configured when [chat_server()] runs. A chat that was
#' announced to the browser as history-off by `chat_server(history = FALSE)`
#' can't have history attached afterwards, and there is no replacement
#' dynamic-attachment or withdrawal API. Code that attached history
#' conditionally in mid-session, or called the returned `cancel()` function to
#' withdraw it, must be restructured: decide up front and call
#' [chat_server()] with `history = history_options(...)` or `history = FALSE`.
#' To keep `on_save` and `on_restore` callbacks, register them with
#' `chat$history$on_save()` and `chat$history$on_restore()` on the object
#' returned by [chat_server()].
#'
#' Apps that run their own chat loop with [chat_ui()] and [chat_append()] have
#' no history to wire up: pass `chat_ui(history = FALSE)` there.
#'
#' @param ... Ignored. Any call errors.
#' @returns Never returns; always signals an error.
#' @export
chat_enable_history <- function(...) {
  lifecycle::deprecate_stop(
    "0.6.0",
    "chat_enable_history()",
    "chat_server(history = )",
    details = c(
      i = "Configure history up front with `chat_server(id, client, history = history_options(...))`.",
      i = "Register `on_save` and `on_restore` callbacks with `chat$history$on_save()` and `chat$history$on_restore()`.",
      i = "There is no dynamic replacement: attaching history in mid-session or withdrawing it with the returned `cancel()` requires restructuring your app."
    )
  )
}

# Attach the v2 history owner for one chat (internal; `chat_server()` lands here).
enable_history <- function(
  id,
  client,
  options,
  on_save = NULL,
  on_restore = NULL,
  session = shiny::getDefaultReactiveDomain(),
  settled_hook = NULL,
  response_hooks = NULL
) {
  if (!inherits(options, "chat_history_config")) {
    rlang::abort("`options` must be a `history_options()` object.")
  }
  check_ellmer_chat(client)
  if (is.null(session)) {
    rlang::abort(
      "A session is required. Call chat_server() within a server function."
    )
  }

  history_inputs <- paste0(
    id,
    c(
      "_history_browser_token",
      "_history_current_id",
      "_history_url_id",
      "_history_select",
      "_history_new",
      "_history_rename",
      "_history_delete",
      "_message_edit",
      "_message_navigate",
      "_message_resubmit"
    )
  )
  excluded <- session$getBookmarkExclude()
  to_add <- setdiff(history_inputs, excluded)
  if (length(to_add) > 0) {
    session$setBookmarkExclude(c(excluded, to_add))
  }

  store <- resolve_store(options$store)
  detach_owner <- hist_v2_attach_owner(
    id,
    client,
    store,
    scope = options$scope,
    session = session,
    title = options$title,
    restore_mode = options$restore_mode,
    max_store_mb = options$max_store_mb,
    settled_hook = settled_hook,
    response_hooks = response_hooks
  )

  owner <- resolve_history_owner(session, id)
  if (!is.null(on_save)) {
    owner$add_save_callback(on_save)
  }
  if (!is.null(on_restore)) {
    owner$add_restore_callback(on_restore)
  }

  cancel <- function() {
    detach_owner()
    send_chat_action(
      id,
      list(
        type = "history_update",
        enabled = FALSE,
        conversations = list(),
        active_id = NULL
      ),
      session = session
    )
  }
  invisible(cancel)
}
