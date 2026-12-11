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

#' Enable conversation history for a chat
#'
#' @description
#' `r lifecycle::badge("deprecated")`
#'
#' Manual history wiring is deprecated. History is on by default in
#' [chat_server()], which takes the same [history_options()]:
#' `chat_server(id, client, history = history_options(...))`. Call
#' `chat_enable_history()` only after `chat_server(id, client, history = FALSE)`
#' for the same chat; it errors (class
#' `shinychat_error_history_requires_chat_server`) when `chat_server()` has not
#' registered the chat in this session. Apps that run their own chat loop with
#' [chat_ui()] and [chat_append()] cannot use it: pass `chat_ui(history =
#' FALSE)` there.
#'
#' @param id The chat element ID.
#' @param client An [ellmer::Chat] object.
#' @param ... Reserved for future use.
#' @param on_save An optional `function(values)` called when a response
#'   settles, on an explicit `chat$history$save()`, and when a submission is
#'   admitted before the model call. It does not run when the user leaves a
#'   conversation. The first submission captures starting values once, on the
#'   starting position if it has no children, or on the new exchange otherwise.
#'   Callbacks receive a list and run in registration order. To save values,
#'   return a named, JSON-serializable list: no functions, environments, `NaN`,
#'   or infinite numbers. A callback that returns `NULL` is warned about and
#'   treated as returning the values unchanged. At a position that already has
#'   children, an explicit save still runs the callbacks but does not validate
#'   or store their return values or capture new model state.
#'   What happens to a callback error depends on what triggered the capture.
#'   During automatic capture — when a submission is admitted or a response
#'   settles — the error is contained: the chat shows an error notification,
#'   a warning is logged, and the submission or response proceeds, but no app
#'   values are recorded for the affected position. If values could not be
#'   captured when a response settled, or at the first submission from a
#'   position with no saved model state, that position is marked as having
#'   no valid checkpoint, and a settled response's position cannot be
#'   continued from. An explicit
#'   `chat$history$save()` does not contain errors: callback errors, like the
#'   serialization and storage errors, propagate to the caller of `save()`.
#' @param on_restore An optional `function(values)` called when a conversation
#'   is loaded — after it becomes active, on page-load restore and on in-session
#'   switches, in every `restore_mode`. It also runs when a Retry or Edit
#'   restores the parent position before a replacement attempt, receiving the
#'   app values saved there. It does not run when you load or browse a
#'   position that was never sent to the model, because no app values were
#'   saved for it. Use it to sync auxiliary UI state (tabs,
#'   model selectors, etc.) to match the restored conversation. Call the
#'   appropriate `updateXxx()` functions here. Receives the `values` list
#'   captured by `on_save`. Multiple callbacks may be registered; they are
#'   called in registration order. Saved values are never migrated, so
#'   callbacks must handle missing or renamed keys (for example,
#'   `values$key %||% default`).
#'   An `on_restore` callback that errors puts the conversation into
#'   read-only mode (`app_restore_failed`): the restored conversation stays
#'   browsable, but new messages, Edit, and Retry are blocked until a later
#'   restore of a valid position succeeds. During a Retry or Edit, the
#'   replacement attempt is not sent when the restore callback fails. This
#'   read-only mode is used for `on_restore` callback failures, and also
#'   when the saved values were written by another shinychat language (then
#'   `on_restore` is not called); problems with the saved model context or
#'   the store during restore are handled separately and are not caused by
#'   `on_restore`.
#' @param options A [history_options()] object controlling storage, identity,
#'   titling, and restore behaviour.
#' @param restore_ui `r lifecycle::badge("deprecated")` Has no effect.
#'   [chat_server()]'s `set_client()` keeps the active conversation on screen.
#' @param session The Shiny session.
#' @returns Invisibly, a function that cancels all history registrations.
#' @export
chat_enable_history <- function(
  id,
  client,
  ...,
  on_save = NULL,
  on_restore = NULL,
  options = history_options(),
  restore_ui = lifecycle::deprecated(),
  session = shiny::getDefaultReactiveDomain()
) {
  lifecycle::deprecate_soft(
    "0.6.0",
    "chat_enable_history()",
    "chat_server(history = )"
  )
  if (lifecycle::is_present(restore_ui)) {
    lifecycle::deprecate_warn(
      "0.6.0",
      "chat_enable_history(restore_ui)",
      details = "set_client() keeps the active conversation on screen; the argument has no effect."
    )
  }
  rlang::check_dots_empty()
  if (is.null(session)) {
    rlang::abort(
      "A session is required. Call chat_enable_history() within a server function."
    )
  }
  response_hooks <- get_session_chat_bookmark_info(session, chat_server_key(id))
  if (is.null(response_hooks)) {
    cli::cli_abort(
      c(
        "{.fn chat_enable_history} requires {.fn chat_server} for chat {.val {id}}.",
        i = "Use {.code chat_server(id, client, history = history_options(...))}, or call {.code chat_server(id, client, history = FALSE)} before {.fn chat_enable_history}."
      ),
      class = "shinychat_error_history_requires_chat_server"
    )
  }
  enable_history(
    id,
    client,
    options,
    on_save = on_save,
    on_restore = on_restore,
    session = session,
    response_hooks = response_hooks
  )
}

# The userData key for the response callbacks supplied by chat_server().
chat_server_key <- function(id) {
  paste0(id, ".chat-server")
}

# Attach the v2 history owner for one chat (internal; `chat_server()` and
# `chat_enable_history()` both land here).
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
      "A session is required. Call chat_enable_history() within a server function."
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
