# Exchange-tree history owner
#
# When history is enabled, one `HistoryOwnerV2` per chat in a Shiny session
# manages the working record and coordinates capture with the server transcript,
# the model client, and app callbacks.
#
# `chat_server()` goes through `enable_history()` in `chat_history_public.R`.
# `hist_v2_attach_owner()` installs the transition observers and accepts the
# settled and response hooks.
# The owner handles capture, restore, branch navigation, and store writes;
# it does not run the model. See `chat_history_v2_types.R` for the record
# and `memory-bank/exchange-tree-history.md` for the full design.
#
# For an ordinary submission, follow these events through the owner:
# 1. `admit_wire_input()` checks incoming input before the app sees it.
#    `on_user_input()` captures state and stages a pending node, then
#    commits admission before writing
#    to the store. The browser gets `input_received` for committed input even
#    if the store write fails. `phases` tracks overlapping operations,
#    including a staged edit that has already admitted a response.
# 2. `bind_stream()` associates the response with its opening node. Chunks
#    update display without persisting partial replies; the receipt also
#    folds what the stream emitted, which is the exchange's stored reply
#    whatever its outcome. Stop (`cancel_stream()`) settles the exchange as
#    a display-only cancelled terminal and revokes the receipt, so a late
#    result cannot update the record. The final drain of an ordinary input
#    stream then promotes that terminal to a checkpoint (`capture_stopped()`).
#    `append_ui()` and `begin_ui_stream()` share `ui_append_kind()` to route
#    programmatic content to an open exchange, an inputless position, or
#    display only. Complete appends inside a slash scope use the same pending
#    buffer as other UI for that exchange.
# 3. `conclude_exchange()` stores the exchange's displayed messages
#    (`captured_display()`: pending UI plus the emitted reply; the accepted
#    input replays from `input`), independent of the model capture.
#    `conclude_position()` records the outcome and
#    validates captured model state with `hist_v2_check_serializable()`.
#    When model capture succeeds and `on_save` callbacks are registered,
#    the node stays a candidate until `settle_response()` captures app values
#    after a Shiny flush. The owner attempts to send outcome metadata before
#    the terminal write and announces the saved history only after it succeeds.
#
# `get_record()` and `put_record()` bridge the typed working record and the
# store's detached, JSON-compatible lists, partitioned by chat ID and scope.
#
# Restore checks saved state before applying it and suppresses capture during
# replay. Edit, Retry, and Regenerate rewind to the saved parent before
# dispatching replacement input. `run_restore_callbacks()` passes each callback
# its own copy of the restored app values. The `isolated` flag prevents source
# writes independently of restrictions on continuing the conversation.
#
# Start at Owner attachment for registration and the initial restore
# decision. The sections in `HistoryOwnerV2` follow the main chat operations;
# its private helpers cover capture, restored state, and the store boundary.

# --- Owner lookup ----------------------------------------------------------

history_owner_key <- function(id) {
  paste0(id, ".history-owner")
}

# Resolve the active history owner for a chat: the v2 owner when one is
# attached, NULL otherwise.
resolve_history_owner <- function(session, id) {
  get_session_chat_bookmark_info(session, history_owner_key(id))
}

# A single positive, non-NA number: the `max_store_mb` contract.
hist_v2_is_positive_number <- function(x) {
  is.numeric(x) && length(x) == 1L && !is.na(x) && x > 0
}

# The context passed to `chat$history$on_ready()` callbacks: the initial
# restore-or-fresh decision that opened history for the session. Never
# re-sent for later conversation switches, New chat, or deletions.
hist_v2_ready_context <- function(restored, read_only, conversation_id) {
  structure(
    list(
      restored = restored,
      read_only = read_only,
      conversation_id = conversation_id
    ),
    class = "shinychat_history_ready"
  )
}

# --- Working record and chat operations -----------------------------------

HistoryOwnerV2 <- R6::R6Class(
  "HistoryOwnerV2",
  public = list(
    partition = NULL,
    record = NULL,

    initialize = function(
      chat_id,
      client,
      store,
      scope,
      session,
      title = NULL,
      restore_mode = "none",
      awaiting_initial_decision = FALSE,
      max_store_mb = NULL,
      settled_hook = NULL,
      response_hooks = NULL
    ) {
      if (!is.null(settled_hook) && !is.function(settled_hook)) {
        rlang::abort(
          "`settled_hook` must be a function of the settled (restored) state, or NULL.",
          class = "shinychat_error_invalid_input"
        )
      }
      private$settled_hook <- settled_hook
      private$response_starter <- response_hooks$start
      private$response_busy <- response_hooks$busy
      private$response_commit <- response_hooks$commit
      private$title_option <- title
      private$restore_mode <- restore_mode
      private$phases$initializing <- if (awaiting_initial_decision) TRUE
      private$chat_id <- chat_id
      private$client <- client
      private$metadata_revision <- shiny::reactiveVal(0L)
      private$store <- store
      private$session <- session
      # Namespace the partition's chat ID to find records saved by the
      # module. Wire and session helpers namespace the raw ID themselves.
      # `set_partition()` handles a scope that resolves later.
      self$partition <- if (is.null(scope)) {
        NULL
      } else {
        conversation_partition(resolve_id(chat_id, session), scope)
      }
      private$phases$responding <- NULL
      private$save_callbacks <- list()
      private$restore_callbacks <- list()
      private$ready_callbacks <- list()
      if (!is.null(max_store_mb) && !hist_v2_is_positive_number(max_store_mb)) {
        rlang::abort(
          "`max_store_mb` must be NULL or a single positive number.",
          class = "shinychat_error_invalid_input"
        )
      }
      # Bytes must stay a double: as.integer() overflows R's 32-bit integer
      # range at max_store_mb >= 2048, yielding NA.
      private$max_store_bytes <- if (!is.null(max_store_mb)) {
        as.double(max_store_mb) * 1024 * 1024
      } else {
        NULL
      }
    },

    get_client = function() private$client,

    # Read the active conversation ID and selected node together. With no
    # selection or an isolated view, return NULL so no bookmark is stamped.
    bookmark_pointer = function() {
      record <- self$record
      if (
        is.null(record) ||
          is.null(record@active_leaf) ||
          !private$source_writable()
      ) {
        return(NULL)
      }
      list(conversation_id = record@id, node_id = record@active_leaf)
    },

    # An owner with a deferred scope is already attached, but has no storage
    # partition. Install it once the scope resolves, before the initial
    # restore decision can read from the store.
    set_partition = function(scope) {
      if (!is.null(self$partition)) {
        rlang::abort(
          "The history partition for this chat is already set.",
          class = "shinychat_error_invalid_input"
        )
      }
      self$partition <- conversation_partition(
        resolve_id(private$chat_id, private$session),
        scope
      )
      invisible()
    },

    # Admission waits for both the storage partition and the initial
    # restore decision.
    ready = function() {
      !private$in_phase("initializing") && !is.null(self$partition)
    },

    finish_initial_decision = function() {
      # Report the initial result once. A reset during a failed initial
      # restore does not report separately.
      if (private$in_phase("initializing")) {
        private$phases$initializing <- NULL
        private$notify_settled(!is.null(self$record))
        # The public `on_ready` callbacks fire once, at the end of the flush
        # that finished the decision. A string scope decides synchronously
        # during attachment, and `chat$history$on_ready()` registers after
        # `chat_server()` returns, so dispatch must wait one flush to see
        # those registrations; a deferred scope decides inside a flush and
        # dispatches at its end, like `dispatch_restore()`. The context is
        # read at dispatch time, after the same flush has run the restore's
        # `on_restore` callbacks, so `read_only` also sees an
        # `app_restore_failed` restriction a failing callback installed.
        private$session$onFlushed(
          function() private$notify_ready(),
          once = TRUE
        )
      }
      invisible()
    },

    replace_client = function(client, sync) {
      if (!sync) {
        private$model_attached <- FALSE
      }
      private$client <- client
      invisible()
    },

    # --- Save, switch, and restore conversations ----------------------------

    save_on_disconnect = function() private$save_live_model(),

    # Save does not require idle: settlement of another node can leave a
    # coherent selected checkpoint. The ExtendedTask's busy state is irrelevant.
    save = function() {
      record <- self$record
      # A pending active leaf refuses unless it is the record's genuinely
      # empty draft root (no input, no messages): an explicitly saved draft
      # is durable, matching Python's `save_current_locked()`. Every other
      # pending position keeps its refusal -- staged slash candidates and
      # streamed or input-bearing positions are non-root children or carry
      # content, and an in-flight root stream has already moved the fresh
      # root off its valid checkpoint (`open_ui_stream()`) or holds the
      # responding phase, which the `idle()` gate refuses. The root is
      # looked up only for a pending leaf, like Python's `root_id`, so a
      # corrupt tree aborts there and a settled leaf never touches it.
      leaf <- if (is.null(record)) NULL else record@nodes[[record@active_leaf]]
      empty_draft_root <- !is.null(leaf) &&
        identical(leaf@status, "pending") &&
        identical(record@active_leaf, hist_v2_root_id(record)) &&
        is.null(leaf@input) &&
        length(leaf@messages) == 0L
      if (
        is.null(record) ||
          !private$idle(
            except = c(
              "initializing",
              "staging",
              "settling",
              "ui_streaming"
            )
          ) ||
          !private$model_attached ||
          !private$source_writable() ||
          !is.null(private$restriction) ||
          !identical(leaf@checkpoint, "valid") ||
          (identical(leaf@status, "pending") && !empty_draft_root)
      ) {
        return(invisible(FALSE))
      }
      if (hist_v2_has_children(record, record@active_leaf)) {
        private$run_save_callbacks()
      } else {
        record <- private$capture_live_model(record)
        record <- private$capture_values(record, record@active_leaf)
      }
      private$put_record(record)
      self$record <- record
      # Only a successful write reaches here, so a `FALSE` save or a
      # storage error never mints. The bookmark is the same one a settled
      # response takes; its failures warn rather than fail the save.
      private$mint_bookmark()
      invisible(TRUE)
    },

    conversation_id = function() {
      private$metadata_revision()
      if (!is.null(self$record)) self$record@id
    },

    title = function() {
      private$metadata_revision()
      if (!is.null(self$record)) self$record@title
    },

    switch_to = function(id) {
      private$check_lifecycle()
      if (identical(id, shiny::isolate(self$conversation_id()))) {
        return(invisible())
      }
      record <- private$get_record(id)
      if (is.null(record)) {
        rlang::abort("Conversation to restore was not found.")
      }
      self$save_on_disconnect()
      self$restore(id, record)
      # Bookmark mode's address-bar table: the in-session switch
      # soft-updates the address bar to the restored conversation's stored
      # state id -- `NULL` when it has none or when it was minted for a
      # different node than the restored selection, which clears any stale
      # `?_state_id_` query. `restore()` aborts before this on failure, so
      # a failed switch sends nothing here.
      if (private$bookmark_mode()) {
        private$send_navigate(private$bookmark_url_for_selection(), id)
      }
    },

    new_chat = function(failed_restore = FALSE, greeting = FALSE) {
      private$check_lifecycle()
      private$save_live_model(on_capture_error = function(e) {
        rlang::warn(
          "Could not capture the latest model state before New chat; keeping the saved conversation.",
          parent = e
        )
        NULL
      })
      private$reset_chat(failed_restore = failed_restore, greeting = greeting)
    },

    # The attachment-time bookmark handler's recovery from a restore that failed
    # late: the record was already applied in memory and on screen, so
    # discard it -- never through new_chat(), whose save would publish
    # the very selection the handler is discarding (and, on a store that
    # is still failing, throw before the reset runs). `failed_restore`
    # keeps the soft navigation that clears the stale query without a
    # reload.
    recover_failed_restore = function() {
      private$check_lifecycle()
      private$reset_chat(failed_restore = TRUE)
    },

    delete = function(id) {
      private$check_lifecycle()
      private$delete_record(id)
      if (identical(id, shiny::isolate(self$conversation_id()))) {
        private$reset_chat()
      } else {
        private$send_navigation_update()
      }
      invisible()
    },

    rename = function(id, title) {
      title <- normalize_title(title)
      if (!is.null(title)) {
        private$write_title(id, title, "user")
      }
      invisible()
    },

    restore = function(id, record = private$get_record(id), node_id = NULL) {
      if (is.null(record)) {
        rlang::abort("Conversation to restore was not found.")
      }
      # Work with a display-only projection when the source record requires
      # isolation. Never write this projection back to the source.
      isolated <- hist_v2_record_requires_isolation(record)
      if (isolated) {
        record <- hist_v2_isolated_view(record)
      }
      # Remember the selected node before applying a bookmark pointer. A
      # writable restore only saves when the pointer changes the selection.
      stored_leaf <- record@active_leaf
      if (!is.null(node_id)) {
        node <- record@nodes[[node_id]]
        # An isolated view keeps invalid terminals only as ancestors of
        # checkpoints, where they are not destinations, so accept one only
        # on a non-isolated record.
        if (
          is.null(node) ||
            !(hist_v2_node_is_restorable(node) ||
              (!isolated && hist_v2_node_restorable_invalid_terminal(node)))
        ) {
          rlang::abort(
            paste0(
              "The saved conversation position '",
              node_id,
              "' does not exist or is not a restorable position."
            ),
            class = "shinychat_error_invalid_record"
          )
        }
        record <- hist_v2_set_active_leaf(record, node_id)
      }
      leaf <- record@nodes[[record@active_leaf]]
      # An entry this client cannot apply refuses before anything is mutated.
      hist_v2_check_known_state_entries(record, record@active_leaf, "restore")
      # NULL when the values are another language's (display-only
      # interchange): `on_restore` is skipped and the view restricted.
      values <- hist_v2_restorable_values(record)
      # Malformed state aborts here, before anything is mutated; only
      # well-formed context the live client cannot rebuild is unavailable.
      unavailable <- private$model_context_cause(record, record@active_leaf)
      prompt <- if (is.null(unavailable)) {
        hist_v2_resolve_system_prompt(record)
      }
      foreign_values <- is.null(values) &&
        !hist_v2_node_restores_as_terminal(leaf)

      private$phases$replaying <- TRUE
      on.exit(private$phases$replaying <- NULL, add = TRUE)
      private$model_attached <- FALSE
      if (is.null(unavailable)) {
        replayed <- private$model_turns(record, record@active_leaf)
        if (!is.null(prompt)) {
          private$client$set_system_prompt(if (nzchar(prompt)) prompt else NULL)
        }
        private$client$set_turns(replayed)
      } else {
        # Never seed a partial reconstruction, and never apply the recorded
        # prompt: the display and values are restored, the model is not.
        private$client$set_turns(list())
      }
      self$record <- record
      private$phases$responding <- NULL
      private$isolated <- isolated
      private$restriction <- NULL
      if (!is.null(unavailable)) {
        private$mark_restriction("model_unavailable")
        # Warn developers after restore; the navigation update gives the
        # client the read-only reason.
        on.exit(
          rlang::warn(sprintf(
            "Chat history restored a conversation read-only: its saved model context is unavailable (%s). The conversation can be viewed but not continued.",
            unavailable
          )),
          add = TRUE
        )
      }
      if (foreign_values) {
        private$mark_restriction("app_restore_failed")
        on.exit(hist_v2_warn_foreign_values(), add = TRUE)
      }
      # A queued restore belongs to the record it replaced. A not-sent
      # selection installs none of its own, so drop it before describing
      # the new selection.
      private$phases$restoring_values <- NULL

      private$replay_display(record)
      private$send_metadata()
      private$model_attached <- is.null(unavailable)
      private$send_navigation_update()
      # Save a changed selection only for a writable record. A bookmark may
      # select another node in an isolated view without changing the source.
      if (
        !is.null(node_id) &&
          !identical(node_id, stored_leaf) &&
          private$source_writable()
      ) {
        private$put_record(record)
      }
      if (hist_v2_node_restores_as_terminal(leaf) || foreign_values) {
        return(invisible())
      }
      operation <- new.env(parent = emptyenv())
      operation$record_id <- record@id
      private$phases$restoring_values <- operation
      private$session$onFlushed(
        function() {
          private$dispatch_restore(values, operation)
        },
        once = TRUE
      )
      invisible()
    },

    # A bookmark pointer names the conversation and can name a node. A
    # legacy stamp names only the conversation: let `restore()` use the
    # stored selection or, for a record requiring isolation, the selection
    # in its isolated view. Explicitly requesting the non-restorable stored
    # node would fail instead of showing that view. The initial restore
    # decision reports failures and opens an empty chat without falling back
    # to the browser or URL.
    restore_pointer = function(conversation_id, node_id = NULL) {
      record <- private$get_record(conversation_id)
      if (is.null(record)) {
        rlang::abort("Bookmark conversation is unavailable.")
      }
      self$restore(conversation_id, record, node_id)
    },

    # The empty-history announcement for correlated input: the partition's
    # conversations with no active one, so the client can release admission.
    announce_empty = function() {
      send_chat_action(
        private$chat_id,
        list(
          type = "history_update",
          enabled = TRUE,
          conversations = private$list_records(),
          active_id = NULL
        ),
        session = private$session
      )
    },

    # Registration after the restore flush does not replay saved values.
    add_restore_callback = function(fn) {
      private$restore_callbacks <- c(private$restore_callbacks, list(fn))
      invisible()
    },

    add_save_callback = function(fn) {
      private$save_callbacks <- c(private$save_callbacks, list(fn))
      invisible()
    },

    # Registered before or after the initial decision: the dispatch reads
    # the list at the end of the flush that finished the decision.
    add_ready_callback = function(fn) {
      private$ready_callbacks <- c(private$ready_callbacks, list(fn))
      invisible()
    },

    # --- Branch navigation and replacement requests -----------------------

    navigate = function(index, direction, request_id) {
      record <- self$record
      if (is.null(record)) {
        hist_v2_reject_transition("unavailable")
      }
      private$check_lifecycle()
      if (!rlang::is_string(direction) || !direction %in% c("prev", "next")) {
        hist_v2_reject_transition("target")
      }
      id <- private$locate_input(record, index, validate = FALSE)
      if (is.null(id)) {
        hist_v2_reject_transition("target")
      }
      siblings <- hist_v2_checkpoint_siblings(record, id)
      position <- match(id, names(siblings))
      next_position <- position + if (direction == "prev") -1L else 1L
      if (!isTRUE(next_position >= 1L && next_position <= length(siblings))) {
        hist_v2_reject_transition("target")
      }
      destination <- siblings[[next_position]]
      not_sent <- hist_v2_node_not_sent(record@nodes[[destination]])
      unavailable <- NULL
      foreign_values <- FALSE
      # Unknown state aborts first, like malformed state below: neither is a
      # refusal, so both reach the generic transition failure.
      hist_v2_check_known_state_entries(record, destination, "rewind")
      # Malformed state and capture failures abort here, before any
      # mutation, and propagate to the generic transition failure rather
      # than a refusal.
      if (!not_sent) {
        # Classify before any mutation: malformed state aborts, and
        # well-formed context the live client cannot rebuild leaves the
        # target browsable but display-only for the model.
        unavailable <- private$model_context_cause(record, destination)
        values <- hist_v2_restorable_values(record, destination)
        foreign_values <- is.null(values)
        prompt <- if (is.null(unavailable)) {
          private$prompt_to_apply(record, destination)
        }
      }
      # Capture the outgoing model before the destination can restrict it.
      if (private$model_attached && private$can_capture_outgoing()) {
        record <- private$capture_live_model(record)
      }
      record <- hist_v2_set_active_leaf(record, destination)
      # Browsing an isolated view leaves the model and source untouched.
      display_only <- not_sent || !is.null(unavailable) || private$isolated
      private$phases$replaying <- TRUE
      on.exit(private$phases$replaying <- NULL)
      # What a failure has to undo. `changed` is set before the live model,
      # saved selection, or on-screen position can differ from the outgoing
      # one; `callback_failed` is set only when an `on_restore` callback
      # threw. Failures are classified by these, never by the step that
      # happened to be running: only a callback failure restricts the view.
      changed <- FALSE
      callback_failed <- FALSE
      tryCatch(
        {
          if (display_only) {
            # Nothing is applied to the model, so persist first: a failed put
            # leaves the display and the record on the outgoing node.
            if (private$source_writable()) {
              private$put_record(record)
            }
            self$record <- record
            changed <- TRUE
            if (!is.null(unavailable)) {
              private$mark_restriction("model_unavailable")
            }
          } else {
            changed <- TRUE
            private$apply_model(record, destination, prompt)
            private$put_record(record)
            self$record <- record
          }
          # Order is model, then app values, then display, as in Python:
          # content a callback adds to the chat is replaced by the replay
          # rather than left trailing the restored history. A selected
          # not-sent position has no app values to restore.
          restore_error <- NULL
          if (!not_sent) {
            # Values apply to the app even when the model does not.
            if (!is.null(unavailable)) {
              private$model_attached <- FALSE
            } else if (!display_only) {
              private$model_attached <- TRUE
            }
            # Another language's values are never handed to the app; the
            # destination stays browsable behind the same restriction a
            # failed callback installs.
            if (foreign_values) {
              private$mark_restriction("app_restore_failed")
              hist_v2_warn_foreign_values()
            } else {
              # A failed callback does not stop the replay: the selected
              # destination stays browsable behind its restriction.
              restore_error <- tryCatch(
                {
                  shiny::withReactiveDomain(
                    private$session,
                    shiny::isolate(private$run_restore_callbacks(values))
                  )
                  NULL
                },
                error = identity
              )
              callback_failed <- !is.null(restore_error)
            }
          }
          # The callback failure is the one to report: it is why the view is
          # restricted, and a display failure here must not hide it.
          replay_error <- tryCatch(
            {
              private$replay_display(record)
              NULL
            },
            error = identity
          )
          if (!is.null(restore_error)) {
            stop(restore_error)
          }
          if (!is.null(replay_error)) {
            stop(replay_error)
          }
          # Recovery needs the app values restored too.
          if (!display_only && !foreign_values) {
            private$finish_recovery()
          }
        },
        error = function(e) {
          if (callback_failed) {
            # The destination was selected and saved; the app's own state is
            # what failed, so it stays browsable behind its restriction.
            private$mark_restriction("app_restore_failed")
            private$send_metadata()
            private$send_navigation_update()
            private$sync_bookmark_after_navigation()
          } else if (changed) {
            # A model, store, or display failure leaves the view and the live
            # model split between the outgoing and destination positions.
            # Clear to an empty draft, as Python's failed-restore cleanup
            # does, instead of publishing either half. The saved record stays
            # as the last successful write left it.
            private$abandon_failed_navigation()
          } else {
            # Nothing was applied: the outgoing position is still the only one.
            private$send_metadata()
            private$send_navigation_update()
          }
          stop(e)
        }
      )
      private$send_metadata()
      private$send_navigation_update()
      private$sync_bookmark_after_navigation()
      invisible(TRUE)
    },

    edit = function(
      index,
      content,
      request_id,
      exchange_id = NULL,
      attachments = NULL
    ) {
      record <- self$record
      private$check_resubmit_gate(record, index)
      target <- private$locate_input(record, index)
      # The shared edit transport sends an index, but no exchange ID.
      if (
        is.null(target) ||
          (!is.null(exchange_id) && !identical(target, exchange_id)) ||
          !rlang::is_string(content) ||
          (!nzchar(trimws(content)) && !length(attachments))
      ) {
        hist_v2_reject_transition("target")
      }
      private$stage_resubmit(
        record,
        target,
        content,
        attachments,
        index,
        request_id
      )
    },

    # Retry the selected terminal incomplete node (not sent, or cancelled by
    # Stop), the selected input-bearing invalid leaf whatever its status (a
    # denied leaf), or any failed row on the active path: a new sibling built
    # from its stored input. Only `kind = "retry"` is accepted; regenerate (no
    # client sends it) stays refused.
    resubmit = function(index, kind, request_id) {
      record <- self$record
      private$check_resubmit_gate(record, index, kind)
      if (!identical(kind, "retry")) {
        hist_v2_reject_transition("target")
      }
      target <- private$locate_input(record, index)
      if (
        is.null(target) ||
          !(private$retry_target(record, target))
      ) {
        hist_v2_reject_transition("target")
      }
      input <- record@nodes[[target]]@input
      segments <- map_chr(
        input@segments,
        function(segment) as.character(segment[["content"]] %||% "")
      )
      content <- paste(segments, collapse = "\n")
      attachments <- input@attachments
      if (!nzchar(trimws(content)) && !length(attachments)) {
        hist_v2_reject_transition("target")
      }
      private$stage_resubmit(
        record,
        target,
        content,
        attachments,
        index,
        request_id
      )
    },

    # --- Input admission and response ownership ----------------------------

    # The input handlers call this before publishing input to the app.
    on_user_input = function(
      user_input,
      on_commit = function() NULL,
      source = "input",
      attachments = NULL
    ) {
      if (private$in_phase("replaying")) {
        return(invisible(FALSE))
      }
      if (private$in_phase("stopping")) {
        rlang::abort(
          "Cannot send a message while a stopped response is still finishing."
        )
      }
      if (!private$source_writable()) {
        rlang::abort(
          "Cannot continue an interrupted conversation. Start a new chat instead."
        )
      }
      if (
        private$in_phase("restoring_values") || !is.null(private$restriction)
      ) {
        rlang::abort("Cannot continue before app values are restored.")
      }
      if (private$in_phase("initializing")) {
        rlang::abort("Cannot send a message before history initialization.")
      }
      text <- hist_v2_input_text(user_input)
      record <- self$record
      if (!private$continuation_allowed()) {
        rlang::abort(
          "Cannot continue from an exchange without a valid checkpoint."
        )
      }
      created <- is.null(record)
      if (is.null(record)) {
        record <- new_hist_v2_record(
          title = hist_v2_fallback_title(text),
          client_info = get_client_info(private$client)
        )
      }
      capture_error <- NULL
      start_id <- record@active_leaf
      first_input <- !any(map_lgl(
        record@nodes,
        function(node) !is.null(node@input)
      ))
      # Python's first-input starting capture also requires a valid start
      # (`is_checkpoint`). An invalid inputless start is not promoted or
      # re-captured: the new node captures the app values at admission and
      # the model at completion, against the recorded ancestors.
      capture_start <- first_input &&
        identical(record@nodes[[start_id]]@checkpoint, "valid")
      # A record that standalone UI created is still titled with the
      # placeholder; the first typed message names it like any other chat.
      if (
        first_input &&
          !created &&
          is.null(record@title_source) &&
          identical(record@title, HIST_V2_PLACEHOLDER_TITLE)
      ) {
        record@title <- hist_v2_fallback_title(text)
      }
      input_message <- new_hist_v2_stored_message(
        role = "user",
        segments = list(list(content = text, content_type = "markdown")),
        attachments = attachments
      )
      # Only an interior predecessor needs the child before capture. Keep
      # the new tree local until the required capture and validation succeed.
      capture_on_child <- hist_v2_has_children(record, start_id)
      if (capture_on_child) {
        record <- hist_v2_open_exchange(record, input = input_message)
      }
      capture_id <- record@active_leaf
      if (capture_start) {
        # The starting model frame is required, at an interior start and a
        # childless one alike: if it cannot be read or serialized, neither
        # owner accepts the input, and nothing has been committed. Automatic
        # app capture is best-effort. If on_save fails, discard the whole
        # frame and admit anyway.
        starting_model <- private$capture_starting_model(record, capture_id)
        hist_v2_check_serializable(starting_model)
        frame <- tryCatch(
          {
            captured <- private$capture_values(starting_model, capture_id)
            hist_v2_check_serializable(captured)
            captured
          },
          error = identity
        )
        if (inherits(frame, "error")) {
          if (
            !capture_on_child &&
              is.null(record@nodes[[start_id]]@state[["shinychat:turns"]])
          ) {
            record@nodes[[start_id]]@checkpoint <- "invalid"
          }
          capture_error <- frame
        } else {
          record <- frame
        }
      } else if (capture_on_child) {
        # At an interior position, only the new exchange can record model
        # drift. On the linear path R records later drift at completion,
        # against the unchanged predecessor frame.
        record <- private$capture_live_model(record, capture_id)
      }
      if (!capture_on_child) {
        record <- hist_v2_open_exchange(record, input = input_message)
      }
      if (!capture_start) {
        record <- tryCatch(
          {
            captured <- private$capture_values(record, record@active_leaf)
            hist_v2_check_serializable(captured)
          },
          error = function(e) {
            capture_error <<- e
            record
          }
        )
      }
      snapshot <- hist_v2_detach_record(record)

      admission_turns <- length(get_turns_recorded(private$client))
      self$record <- record
      private$invalidate_metadata()
      private$phases$responding <- record@active_leaf
      private$pending_ui <- NULL
      private$revoke_stream()
      private$pending_input_source <- source
      private$admission_client <- private$client
      private$admission_turns <- admission_turns
      on_commit()
      private$put_record(record, snapshot)
      # A reload during the first response can reopen the saved conversation.
      # If admission's write failed, the terminal path can announce it later.
      if (created) {
        private$send_navigation_update(
          "Could not announce the new conversation"
        )
      }
      if (!is.null(capture_error)) {
        notify_error(
          if (capture_start) {
            "Could not capture starting conversation state (on_save)"
          } else {
            "Could not capture conversation values at admission (on_save)"
          },
          capture_error
        )
      }
      invisible(TRUE)
    },

    admit_wire_input = function(payload, decode, source = "input") {
      id <- if (is.list(payload)) payload[["client_message_id"]]
      if (!rlang::is_string(id) || !nzchar(id)) {
        return(NULL)
      }
      value <- NULL
      committed <- FALSE
      error <- tryCatch(
        {
          attachments <- if (identical(source, "input")) {
            filter_wire_attachments(payload[["attachments"]])
          }
          validate_attachments(attachments)
          value <- decode(attachments)
          self$on_user_input(
            value,
            on_commit = function() {
              committed <<- TRUE
            },
            source = source,
            attachments = attachments
          )
          NULL
        },
        error = identity
      )
      send_chat_action(
        private$chat_id,
        list(
          type = if (committed) "input_received" else "input_rejected",
          id = id
        ),
        session = private$session
      )
      if (!committed) {
        if (!is.null(error)) {
          shiny::withReactiveDomain(
            private$session,
            notify_error("Could not send message", error)
          )
        }
        return(NULL)
      }
      if (!is.null(error)) {
        shiny::withReactiveDomain(
          private$session,
          notify_error("Could not save conversation", error)
        )
      }
      value
    },

    # Publish only a complete terminal frame; content can survive a failed capture.
    on_response = function(ownership) {
      if (private$in_phase("replaying")) {
        return(invisible())
      }
      node_id <- private$phases$responding
      if (is.null(node_id) || is.null(self$record)) {
        # Nothing admitted is awaiting this response: replayed or stale
        # completions must not manufacture exchanges or reopen a completed
        # one.
        return(invisible())
      }
      node <- self$record@nodes[[node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        private$phases$responding <- NULL
        return(invisible())
      }
      private$conclude_exchange(
        node_id,
        "ok",
        NULL,
        ownership$client,
        ownership
      )
    },

    # A provider or handler failure does not undo admission. Capture the
    # terminal model state and record the input and a safe error message.
    # `error` names the phase (`HIST_V2_ERROR_*`); other text maps to the
    # generic message. Without a stream association, use the live client.
    on_response_error = function(
      error = HIST_V2_ERROR_GENERIC,
      ownership = NULL
    ) {
      node_id <- private$phases$responding
      if (is.null(node_id) || is.null(self$record)) {
        return(invisible())
      }
      node <- self$record@nodes[[node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        private$phases$responding <- NULL
        return(invisible())
      }
      client <- if (is.null(ownership)) private$client else ownership$client
      private$conclude_exchange(
        node_id,
        "error",
        error,
        client,
        ownership
      )
    },

    defer_slash_client_swap = function(swap) {
      identity <- private$stream_identity
      if (
        is.null(identity) ||
          !private$in_phase("responding") ||
          !identical(private$pending_input_source, "slash")
      ) {
        return(FALSE)
      }
      # The producer, not the app's ordinary append task, owns this request.
      identity$swap <- swap
      TRUE
    },

    bind_stream = function(client, source = "input") {
      node_id <- private$phases$responding
      if (
        is.null(node_id) ||
          !identical(client, private$client) ||
          !identical(source, private$pending_input_source) ||
          !is.null(private$stream_identity)
      ) {
        return(NULL)
      }
      identity <- new.env(parent = emptyenv())
      identity$client <- client
      identity$admitted_turns <- private$admitted_parent_turns(client)
      private$stream_identity <- identity
      current <- function() {
        identical(private$phases$responding, node_id) &&
          identical(private$stream_identity, identity) &&
          private$still_attached()
      }
      list(
        client = client,
        admitted_turns = identity$admitted_turns,
        exchange_id = node_id,
        owner = self,
        set_open = function(open) {
          identity$open <- open
          # Once the display stream has opened, the exchange no longer admits
          # out-of-band UI, even after the stream ends and before its
          # terminal capture.
          if (open) {
            identity$started <- TRUE
          }
        },
        # The first stream item separates a stream the provider rejected
        # outright (`HIST_V2_ERROR_STREAM_START`) from one that failed after
        # delivering content (`HIST_V2_ERROR_STREAM_TERMINAL`). `open` cannot:
        # the display stream is opened before the provider is first read.
        note_chunk = function() identity$chunked <- TRUE,
        streamed = function() isTRUE(identity$chunked),
        # Display this stream has actually emitted, folded as a UI stream
        # folds its message. A failed exchange keeps it; it is never read
        # from the client and a revoked receipt adds nothing.
        note_emitted = function(delta) {
          if (!current()) {
            return(invisible())
          }
          partial <- identity$partial
          if (is.null(partial)) {
            partial <- new.env(parent = emptyenv())
            partial$role <- delta$role
            partial$icon <- delta$icon
            partial$segments <- list()
            partial$deps <- list()
            identity$partial <- partial
          }
          private$ui_stream_merge(partial, delta)
        },
        partial = function() private$stream_partial(identity),
        # The final settlement of whatever pulls this receipt's producer, or
        # an exit where no pull will start. No pull is outstanding after
        # this, so it releases a Stop's `stopping` gate for this receipt.
        # It is not proof that the producer is quiescent. `final` is TRUE
        # only for the settlement of a stream that fulfilled after running
        # (never a no-pull exit or a rejection): the one drain that may
        # capture a continuable Stop (`capture_stopped()`) before the gate
        # is released. Idempotent.
        drained = function(final = FALSE) {
          identity$drained <- TRUE
          private$release_stopping(identity, capture = isTRUE(final))
        },
        finish = function() {
          # Called by the terminal response path, after capture/publication
          # has run. Stop, detachment, and later admissions revoke it.
          swap <- identity$swap
          identity$swap <- NULL
          if (!current()) {
            return(invisible())
          }
          private$phases$responding <- NULL
          if (!is.null(swap)) {
            tryCatch(swap(), error = function(e) {
              notify_error("Could not replace chat client", e)
            })
          }
        },
        current = current
      )
    },

    dispatch_slash = function(invoke) {
      record_id <- self$record@id
      node_id <- private$phases$responding
      # A synchronous handler can replace the live client without replacing
      # the admitted dispatch. A claimed stream still binds its own client.
      current <- function() {
        !is.null(self$record) &&
          identical(self$record@id, record_id) &&
          identical(private$phases$responding, node_id) &&
          identical(private$pending_input_source, "slash") &&
          private$still_attached()
      }
      scope <- new.env(parent = emptyenv())
      scope$identity <- new.env(parent = emptyenv())
      scope$current <- current
      previous <- private$slash_scope
      private$slash_scope <- scope
      outcome <- tryCatch(invoke(), finally = private$slash_scope <- previous)
      if (!current()) {
        return(outcome$error)
      }
      error <- outcome$error
      result <- outcome$value
      tryCatch(
        {
          if (!is.null(error)) {
            # A stream the handler started can still be pulling its
            # producer. Gate client-rewriting transitions until it drains,
            # as after Stop, before the conclusion publishes metadata.
            private$enter_stopping(
              private$stream_identity,
              private$phases$responding
            )
            # The handler failure is reported by notification, not inline.
            private$end_open_stream()
            self$on_response_error(HIST_V2_ERROR_GENERIC)
          } else if (is.null(private$stream_identity)) {
            deferred <- isTRUE(scope$deferred) ||
              inherits(result, "coro_generator_instance") ||
              (promises::is.promising(result) &&
                !identical(
                  attr(result, "shinychat_slash_display"),
                  scope$identity
                ))
            if (!deferred) {
              ownership <- self$bind_stream(private$client, source = "slash")
              if (!is.null(ownership)) {
                # No producer: the handler already returned.
                ownership$drained()
                self$on_response(ownership)
              }
            } else if (!is.null(scope$pending_prefix)) {
              # No producer claimed these appends before handler return.
              # A later native claim sees only the generic pending prefix.
              private$pending_ui <- if (scope$pending_prefix > 0L) {
                pending <- private$pending_ui
                pending$messages <- pending$messages[seq_len(
                  scope$pending_prefix
                )]
                pending
              }
            }
          }
        },
        error = function(e) notify_error("Could not save conversation", e)
      )
      error
    },

    # --- Programmatic display and streams ----------------------------------

    # The caller has already checked the display reservation. NULL leaves the
    # append to the ordinary stream path, which also reports conversion errors
    # for generic display. Inside a slash handler, emission errors propagate
    # synchronously to the handler instead.
    append_ui = function(response, role, icon) {
      kind <- private$ui_append_kind()
      if (is.null(kind)) {
        return(NULL)
      }
      slash <- identical(kind, "slash")
      scope <- private$slash_scope
      if (
        inherits(response, "coro_generator_instance") ||
          promises::is.promising(response)
      ) {
        if (slash) {
          scope$deferred <- TRUE
        }
        return(NULL)
      }
      captured <- if (slash) {
        private$emit_complete_message(response, role, icon)
      } else {
        tryCatch(
          private$emit_complete_message(response, role, icon),
          error = function(e) NULL
        )
      }
      if (is.null(captured)) {
        return(NULL)
      }
      if (identical(kind, "inputless")) {
        # The message is already displayed; a save failure does not reject it.
        tryCatch(
          private$record_inputless_ui(captured),
          error = function(e) notify_error("Could not save conversation", e)
        )
      } else if (
        !slash || (scope$current() && is.null(private$stream_identity))
      ) {
        node_id <- private$phases$responding
        if (slash && is.null(scope$pending_prefix)) {
          scope$pending_prefix <- length(private$pending_ui_for(node_id))
        }
        private$buffer_pending_ui(node_id, captured)
      }
      result <- private$completed_append(response)
      if (slash) {
        # The append promise is not evidence of deferred handler work.
        attr(result, "shinychat_slash_display") <- scope$identity
      }
      result
    },

    # Association for a stream appended outside any exchange's own response
    # (an app's `chat_append()` of a generator or promise). The stream is
    # standalone UI, associated with the position it occupies, and nothing it
    # displays is stored until it ends: a chunk never writes the store, and
    # the node a non-root stream opens persists only as a pending node
    # with no messages. Returns `NULL` when the append must stay display-only
    # (a view that must not record, or the window after an exchange's reply
    # has streamed); otherwise a handle with `update(delta)`, `note_chunk()`
    # and an idempotent `finish(status)`. `start` is the stream's start-chunk
    # payload. The association is not an ownership receipt and does not touch
    # the display reservation, which `chat_append_stream()` owns.
    #
    # - Into an open exchange before its reply streams, the finished message is
    #   out-of-band UI for that exchange (as `append_ui()`) and never
    #   concludes it.
    # - With no exchange open, it occupies an inputless position: the fresh
    #   record's root (unpublished while streaming) or a pending child of
    #   the selected node.
    begin_ui_stream = function(role, start = NULL) {
      kind <- private$ui_append_kind(stream = TRUE)
      if (is.null(kind)) {
        return(NULL)
      }
      state <- new.env(parent = emptyenv())
      state$kind <- kind
      state$role <- role
      state$icon <- start$icon
      state$segments <- list()
      state$deps <- list()
      state$chunked <- FALSE
      state$done <- FALSE
      private$ui_stream_merge(state, start)
      opened <- tryCatch(
        private$open_ui_stream(state),
        error = function(e) {
          shiny::withReactiveDomain(
            private$session,
            notify_error("Could not record the streamed message", e)
          )
          FALSE
        }
      )
      if (!opened) {
        return(NULL)
      }
      list(
        update = function(delta) private$ui_stream_merge(state, delta),
        note_chunk = function() state$chunked <- TRUE,
        finish = function(status) private$finish_ui_stream(state, status)
      )
    },

    has_live_slash = function() {
      identical(private$pending_input_source, "slash") &&
        private$in_phase("responding")
    },

    # Stop ends the display, settles the open exchange as `cancelled`, and
    # revokes the receipt so a late producer result cannot write.
    # A bound stream that has not drained may still be pulling its
    # producer, which can mutate the shared client, so the owner enters
    # `stopping` for that exact receipt until the stream's final settlement
    # calls `drained()`. A producer that never settles keeps client-rewriting
    # transitions (including Retry of the cancelled exchange) refused until
    # reload.
    cancel_stream = function() {
      identity <- private$stream_identity
      node_id <- private$phases$responding
      stopping <- private$enter_stopping(identity, node_id)
      private$end_open_stream()
      settled <- private$settle_cancelled(node_id, identity)
      if (stopping && settled) {
        # Only an ordinary input stream that actually opened can be captured
        # when it drains; the display-only terminal just written stays the
        # fallback for every other case.
        identity$continuable <- identical(
          private$pending_input_source,
          "input"
        ) &&
          isTRUE(identity$started)
      }
      private$revoke_stream()
      private$phases$responding <- NULL
      if (stopping || settled) {
        private$publish_transition_state()
      }
      invisible()
    },

    # Whether a stopped stream may still be pulling its producer.
    is_stopping = function() private$in_phase("stopping"),

    # The ordinary response task went idle. A drain inside that task
    # published while the task still counted as busy, which withholds Retry
    # from a selected terminal position; describe it again now.
    response_idle = function() {
      if (private$publish_when_idle && private$still_attached()) {
        private$publish_when_idle <- FALSE
        private$publish_transition_state()
      }
      invisible()
    },

    # Revoke stream state and unregister the owner. The session-end cleanup
    # in `hist_v2_attach_owner()` also removes the Shiny observers and
    # hooks. Detachment does not stop background provider work.
    detach = function() {
      private$phases$restoring_values <- NULL
      private$phases$ui_streaming <- NULL
      # An unregistered owner gates nothing; a late drain finds no entry.
      private$phases$stopping <- NULL
      private$revoke_stream()
      # Session end clears the registration even when the session is closed.
      registered <- private$still_attached(allow_closed = TRUE)
      private$detached <- TRUE
      if (registered) {
        set_session_chat_bookmark_info(
          private$session,
          history_owner_key(private$chat_id),
          NULL
        )
      }
      invisible()
    }
  ),
  private = list(
    chat_id = NULL,
    detached = FALSE,
    client = NULL,
    # Whether the live model is synchronized with the selected record
    # position, independent of owner attachment. Swapping in a synchronized
    # client preserves this flag; it does not establish synchronization.
    model_attached = FALSE,
    store = NULL,
    session = NULL,
    max_store_bytes = NULL,
    metadata_revision = NULL,
    title_option = NULL,
    restore_mode = NULL,
    settled_hook = NULL,
    lossy_import_warned = character(0),

    # Out-of-band UI held for the open exchange, never part of a stored
    # snapshot: `list(record_id, node_id, messages)`, replaced by the next
    # admission and cleared when the exchange concludes.
    pending_ui = NULL,

    # A selected denied leaf offers Retry only once the response task is
    # idle, but its terminal write or settlement can publish while that task
    # still counts as busy (so the browser saw no Retry). Describe the
    # selection again when the task goes idle.
    republish_denied_when_idle = function() {
      if (
        private$selected_invalid_input() &&
          !is.null(private$response_busy) &&
          shiny::isolate(private$response_busy())
      ) {
        private$publish_when_idle <- TRUE
      }
      invisible()
    },

    # Active owner phases; the empty set is idle. Several can coexist:
    # replay can queue a values restore, an edit can admit a response before
    # leaving staging, and a UI stream can occupy an open exchange.
    # The restoring_values, staging, responding, and ui_streaming entries
    # carry the restore operation, admission token, open node ID, and
    # standalone stream state, respectively. `stopping` lists stopped
    # receipts whose streams have not drained (see `cancel_stream()`).
    # The ExtendedTask is separate.
    phases = list(),

    in_phase = function(phase) !is.null(private$phases[[phase]]),

    idle = function(except = character()) {
      all(names(private$phases) %in% except)
    },

    still_attached = function(allow_closed = FALSE) {
      !private$detached &&
        (allow_closed || !private$session$isClosed()) &&
        identical(resolve_history_owner(private$session, private$chat_id), self)
    },

    pending_ui_current = function() {
      pending <- private$pending_ui
      !is.null(pending) &&
        !is.null(self$record) &&
        identical(pending$record_id, self$record@id) &&
        identical(pending$node_id, private$phases$responding)
    },

    pending_ui_for = function(node_id) {
      if (
        private$pending_ui_current() &&
          identical(private$pending_ui$node_id, node_id)
      ) {
        private$pending_ui$messages
      }
    },

    buffer_pending_ui = function(node_id, message) {
      private$pending_ui <- list(
        record_id = self$record@id,
        node_id = node_id,
        messages = c(private$pending_ui_for(node_id), list(message))
      )
    },

    # The reply has not started streaming: the exchange is open and either no
    # stream is bound to it or the bound one has not opened the display. A
    # stream that has opened and then finished holds the exchange only until
    # its terminal capture, so it no longer admits UI either.
    accepts_pending_ui = function() {
      node_id <- private$phases$responding
      if (
        private$in_phase("replaying") ||
          is.null(node_id) ||
          is.null(self$record) ||
          private$session$isClosed()
      ) {
        return(FALSE)
      }
      node <- self$record@nodes[[node_id]]
      identity <- private$stream_identity
      !is.null(node) &&
        identical(node@status, "pending") &&
        (is.null(identity) || !isTRUE(identity$started))
    },

    # Standalone UI can open an inputless position only when no exchange is
    # open and, when a record exists, the selected node can serve as its
    # parent. A completed node may be a checkpoint or a candidate still
    # waiting for app capture (the move invalidates the latter). Unfinished,
    # invalid, and not-sent nodes cannot be parents. These leaf checks, not
    # the UI stream marker or the ExtendedTask, determine parent eligibility.
    accepts_inputless_ui = function() {
      if (
        !self$ready() ||
          !private$idle(except = c("settling", "ui_streaming")) ||
          !private$source_writable() ||
          !is.null(private$restriction) ||
          private$session$isClosed()
      ) {
        return(FALSE)
      }
      record <- self$record
      if (is.null(record)) {
        return(TRUE)
      }
      leaf <- record@nodes[[record@active_leaf]]
      !identical(leaf@status, "pending") &&
        leaf@checkpoint %in% c("valid", "candidate") &&
        !hist_v2_node_not_sent(leaf)
    },

    # Write one completed standalone message as a durable inputless position:
    # open it (a new record's root, else a child of the selected node), retain
    # the message, capture role-specific state, persist, then publish
    # navigation and the bookmark for the position the UI actually occupies.
    record_inputless_ui = function(message) {
      opened <- private$open_inputless_position()
      private$settle_inputless_position(
        opened$record,
        opened$node_id,
        list(message),
        message@role,
        "ok",
        NULL
      )
    },

    # The inputless position the next standalone UI occupies: a new record's
    # root, else a pending child of the selected node. Returns the record and
    # the node without storing either, so a failure leaves nothing behind.
    open_inputless_position = function() {
      record <- self$record
      if (is.null(record)) {
        record <- new_hist_v2_record(
          title = HIST_V2_PLACEHOLDER_TITLE,
          client_info = get_client_info(private$client)
        )
        node_id <- hist_v2_root_id(record)
      } else {
        # A finished candidate predecessor never gets its settlement: the
        # selected node moves off it, and `settle_response()` only settles a
        # candidate.
        previous <- record@active_leaf
        if (identical(record@nodes[[previous]]@checkpoint, "candidate")) {
          record@nodes[[previous]]@checkpoint <- "invalid"
        }
        record <- hist_v2_open_inputless_exchange(record)
        node_id <- record@active_leaf
      }
      list(record = record, node_id = node_id)
    },

    # Finish an opened inputless position with its terminal content and write
    # it. `messages` is everything the position displays (possibly nothing, for
    # a stream that failed before it showed anything). An assistant position
    # captures the live model context and settles like a response, whatever
    # its status; a user position is generic UI that owns no model turn and
    # inherits state. A failed user position stays a usable position: nothing
    # model-side was captured that could be wrong.
    settle_inputless_position = function(
      record,
      node_id,
      messages,
      role,
      status,
      error
    ) {
      private$conclude_position(
        node_id,
        status,
        error,
        messages = c(record@nodes[[node_id]]@messages, messages),
        capture = if (identical(role, "assistant")) {
          function(record) {
            private$capture_model(record, node_id)
          }
        },
        record = record
      )
    },

    ui_append_kind = function(stream = FALSE) {
      scope <- private$slash_scope
      if (!is.null(scope)) {
        # Unowned streams in any slash scope are display-only, even if the
        # scope is stale or already bound and complete appends can fall through.
        if (stream) {
          return(NULL)
        }
        if (scope$current() && is.null(private$stream_identity)) {
          return("slash")
        }
      }
      if (private$accepts_pending_ui()) {
        return("pending")
      }
      if (private$accepts_inputless_ui()) {
        return("inputless")
      }
      NULL
    },

    # Open the node for an inputless stream before displaying its content.
    # Persist a non-root node as pending, without messages. Keep a fresh root
    # in memory and block input until the stream ends. If the pending write
    # fails, report it but let the stream continue to its terminal write.
    open_ui_stream = function(state) {
      if (identical(state$kind, "pending")) {
        state$record_id <- self$record@id
        state$node_id <- private$phases$responding
        private$phases$ui_streaming <- state
        return(TRUE)
      }
      opened <- private$open_inputless_position()
      record <- opened$record
      node_id <- opened$node_id
      # An empty root is a valid starting checkpoint; one a stream is
      # occupying is not a place to continue from.
      record@nodes[[node_id]]@checkpoint <- "candidate"
      persist_marker <- !is.null(self$record)
      self$record <- record
      state$record_id <- record@id
      state$node_id <- node_id
      private$phases$ui_streaming <- state
      if (persist_marker) {
        tryCatch(
          private$put_record(),
          error = function(e) {
            shiny::withReactiveDomain(
              private$session,
              notify_error("Could not save conversation", e)
            )
          }
        )
      }
      TRUE
    },

    # Fold one chunk into the stream's working message, in memory only. String
    # chunks of one content type join; blocks stand alone. An empty string (the
    # start shell) adds nothing.
    ui_stream_merge = function(state, delta) {
      if (is.null(delta)) {
        return(invisible())
      }
      for (seg in delta$segments) {
        if ("type" %in% names(seg)) {
          state$segments <- c(state$segments, list(seg))
          next
        }
        if (!nzchar(seg$content)) {
          next
        }
        n <- length(state$segments)
        last <- if (n > 0L) state$segments[[n]]
        if (
          !is.null(last) &&
            !"type" %in% names(last) &&
            identical(last$content_type, seg$content_type)
        ) {
          state$segments[[n]]$content <- paste0(last$content, seg$content)
        } else {
          state$segments <- c(
            state$segments,
            list(list(content = seg$content, content_type = seg$content_type))
          )
        }
      }
      state$deps <- unique(c(state$deps, delta$deps))
      invisible()
    },

    # The assistant message an owned stream displayed before it failed, or
    # `NULL` when it displayed nothing (including a failure before its first
    # chunk).
    stream_partial = function(identity) {
      if (!is.null(identity) && !is.null(identity$partial)) {
        private$ui_stream_message(identity$partial)
      }
    },

    # The working message as stored, or `NULL` when the stream displayed
    # nothing that could be restored.
    ui_stream_message = function(state) {
      shown <- map_lgl(
        state$segments,
        function(seg) "type" %in% names(seg) || nzchar(seg$content)
      )
      if (!any(shown)) {
        return(NULL)
      }
      new_hist_v2_captured_message(
        state$role,
        segments_with_html_deps(state$segments, state$deps),
        icon = state$icon
      )
    },

    # Whether `state` may still write: it is the same record's same position,
    # in the owner that is current, and the view may record. A stale
    # association (record replaced, session closed, replay, source isolation)
    # writes nothing.
    ui_stream_current = function(state) {
      record <- self$record
      if (
        is.null(record) ||
          !identical(record@id, state$record_id) ||
          private$in_phase("replaying") ||
          !private$still_attached() ||
          !private$source_writable()
      ) {
        return(FALSE)
      }
      node <- record@nodes[[state$node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        return(FALSE)
      }
      if (identical(state$kind, "pending")) {
        identical(private$phases$responding, state$node_id)
      } else {
        identical(record@active_leaf, state$node_id) &&
          !private$in_phase("responding")
      }
    },

    # The one terminal step of a UI stream: it always releases the
    # association, and a failed save is reported, never raised into the
    # stream. A stream that ended while its position was not current leaves
    # what it displayed uncaptured.
    finish_ui_stream = function(state, status) {
      if (state$done) {
        return(invisible())
      }
      state$done <- TRUE
      on.exit(
        if (identical(private$phases$ui_streaming, state)) {
          private$phases$ui_streaming <- NULL
        }
      )
      if (!private$ui_stream_current(state)) {
        return(invisible())
      }
      message <- private$ui_stream_message(state)
      error <- if (identical(status, "error")) {
        if (state$chunked) {
          HIST_V2_ERROR_STREAM_TERMINAL
        } else {
          HIST_V2_ERROR_STREAM_START
        }
      }
      tryCatch(
        if (identical(state$kind, "pending")) {
          if (!is.null(message)) {
            private$buffer_pending_ui(state$node_id, message)
          }
        } else {
          private$settle_inputless_position(
            self$record,
            state$node_id,
            if (!is.null(message)) list(message) else list(),
            state$role,
            if (identical(status, "ok")) "ok" else "error",
            error
          )
        },
        error = function(e) {
          shiny::withReactiveDomain(
            private$session,
            notify_error("Could not save conversation", e)
          )
        }
      )
      invisible()
    },

    # Display one complete message and return its stored form, with the HTML
    # dependencies it collected on the first string segment.
    emit_complete_message = function(response, role, icon) {
      msg <- emit_chat_message(
        private$chat_id,
        list(role = role, content = contents_shinychat_wrapped(response)),
        chunk = FALSE,
        icon = icon,
        session = private$session
      )
      new_hist_v2_captured_message(
        msg$role,
        segments_with_html_deps(msg$segments, attr(msg, "html_deps")),
        icon = msg$icon
      )
    },

    completed_append = function(response) {
      promises::promise_resolve(
        if (is.character(response)) {
          paste(response, collapse = "")
        } else {
          list(response)
        }
      )
    },

    # --- Conversation transitions and app callbacks ------------------------

    # Readiness is an admission check, not a lifecycle or navigation gate.
    # Any active phase refuses, including `stopping` after Stop; the
    # ExtendedTask's busy state is an additional gate for ordinary input.
    check_lifecycle = function() {
      if (
        !private$idle(except = "initializing") ||
          (!is.null(private$response_busy) && private$response_busy())
      ) {
        hist_v2_reject_transition("unavailable")
      }
    },

    notify_settled = function(restored) {
      hook <- private$settled_hook
      if (is.null(hook)) {
        return(invisible())
      }
      tryCatch(
        hook(restored),
        error = function(e) {
          rlang::warn("Could not run the history settled hook", parent = e)
        }
      )
      invisible()
    },

    # Dispatch the public `on_ready` callbacks once for the initial
    # decision, after admission has opened and the settled hook (the
    # greeting) has run. Callbacks run in registration order. As in
    # `notify_settled()`, an ordinary failure from one callback warns with
    # the original error and the remaining callbacks (and the flush) still
    # run. Nothing earlier is replayed and the callback owns what it starts;
    # `on_restore` is never called here.
    notify_ready = function() {
      if (!length(private$ready_callbacks)) {
        return(invisible())
      }
      record <- self$record
      context <- hist_v2_ready_context(
        restored = !is.null(record),
        read_only = !private$continuation_allowed(),
        conversation_id = if (!is.null(record)) record@id
      )
      for (callback in private$ready_callbacks) {
        tryCatch(
          # The dispatch runs outside a flush context, so callbacks get the
          # owner's session as their reactive domain (chat_append() without
          # `session=` works) and reads are isolated, like
          # `dispatch_restore()`: startup work must not create reactive
          # dependencies here.
          shiny::withReactiveDomain(
            private$session,
            shiny::isolate(callback(context))
          ),
          error = function(e) {
            rlang::warn(
              "Could not run the history on_ready callback",
              parent = e
            )
          }
        )
      }
      invisible()
    },

    save_live_model = function(on_capture_error = stop) {
      record <- self$record
      if (
        !private$source_writable() ||
          !is.null(private$restriction) ||
          !private$model_attached ||
          is.null(record) ||
          hist_v2_has_children(record, record@active_leaf) ||
          !identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
      ) {
        return(invisible(FALSE))
      }
      captured <- tryCatch(
        {
          result <- private$capture_live_model(record)
          if (!identical(result, record)) {
            list(record = result, snapshot = hist_v2_detach_record(result))
          }
        },
        error = on_capture_error
      )
      if (is.null(captured)) {
        return(invisible(FALSE))
      }
      private$put_record(captured$record, captured$snapshot)
      self$record <- captured$record
      invisible(TRUE)
    },

    # Discard a navigation that failed after it began to change the live
    # model, the saved selection, or the screen, without saving: a save would
    # publish the position being abandoned. Best-effort, so the failure that
    # got us here stays the one reported.
    abandon_failed_navigation = function() {
      tryCatch(
        private$reset_chat(failed_restore = TRUE),
        error = function(e) {
          rlang::warn(
            "Could not clear the chat after a failed navigation",
            parent = e
          )
        }
      )
      invisible()
    },

    reset_chat = function(failed_restore = FALSE, greeting = FALSE) {
      private$client$set_turns(list())
      chat_clear(
        private$chat_id,
        greeting = greeting,
        session = private$session
      )
      chat_set_greeting(private$chat_id, NULL, session = private$session)
      self$record <- NULL
      private$model_attached <- FALSE
      private$isolated <- FALSE
      private$restriction <- NULL
      # A queued restore belongs to the conversation being left; without this
      # it would still look current and apply that record's values to the new
      # one.
      private$phases$restoring_values <- NULL
      # Bookmark mode's address-bar table: an intentional New chat or
      # delete of the active record clears the query and reloads, so the
      # browser lets go of the old bookmark entirely; a failed-restore
      # recovery clears the stale `?_state_id_` query without a reload, so
      # the recovered empty chat and the failure notification survive.
      if (private$bookmark_mode()) {
        private$send_navigate(NULL, NULL, reload = !failed_restore)
      }
      private$send_navigation_update()
      # An initial restore failure reports once from finish_initial_decision().
      if (!private$in_phase("initializing")) {
        private$notify_settled(FALSE)
      }
      invisible()
    },

    write_title = function(id, title, source) {
      record <- private$get_record(id)
      if (
        is.null(record) || (source != "user" && !is.null(record@title_source))
      ) {
        return(invisible())
      }
      if (private$source_isolated_record(record)) {
        if (identical(source, "user")) {
          hist_v2_reject_transition("read_only")
        }
        return(invisible())
      }
      record@title <- title
      record@title_source <- source
      private$put_record(record, title_only = TRUE)
      if (!is.null(self$record) && identical(self$record@id, id)) {
        self$record@title <- title
        self$record@title_source <- source
      }
      private$send_navigation_update()
    },

    retitle = function(record) {
      option <- private$title_option
      if (is.null(option) || !is.null(record@title_source)) {
        return(invisible())
      }
      valid_responses <- map_lgl(
        record@nodes,
        function(node) {
          !is.null(node@input) &&
            node@status == "ok" &&
            node@checkpoint == "valid"
        }
      )
      if (sum(valid_responses) != 1L) {
        return(invisible())
      }
      turns <- hist_v2_resolve_turns(record)
      promise <- generate_title(
        if (is.function(option)) option,
        private$client,
        turns
      )
      id <- record@id
      result <- promises::then(promise, function(title) {
        if (
          !is.null(title) &&
            !private$session$isClosed() &&
            identical(id, shiny::isolate(self$conversation_id()))
        ) {
          private$write_title(id, title, "llm")
        }
      })
      promises::catch(result, function(e) {
        rlang::warn("Could not save conversation title", parent = e)
      })
    },

    response_starter = NULL,
    response_busy = NULL,
    response_commit = NULL,

    validate_prompt = function(prompt) {
      if (!is.null(prompt) && !rlang::is_string(prompt)) {
        rlang::abort("Invalid model system prompt.")
      }
    },

    # The live model must be readable (prompt and recorded turns) before a
    # restore may clear `app_restore_failed`.
    validate_live_model = function() {
      private$validate_prompt(private$client$get_system_prompt())
      get_turns_recorded(private$client)
      invisible()
    },

    model_turns = function(record, node_id) {
      lapply(
        hist_v2_resolve_turns(record, node_id),
        ellmer::contents_replay,
        tools = private$client$get_tools()
      )
    },

    replay_display = function(record) {
      chat_clear(private$chat_id, session = private$session)
      chat_set_greeting(private$chat_id, NULL, session = private$session)
      for (message in hist_v2_display_messages(record)) {
        restore_history_message(
          private$chat_id,
          message,
          session = private$session
        )
      }
    },

    # When recovering, resolve the target's whole prompt rather than
    # rewinding relative to a selection whose live model is untrusted.
    prompt_to_apply = function(record, node_id) {
      if (private$live_model_trustworthy()) {
        private$rewind_prompt(record, node_id)
      } else {
        hist_v2_resolve_system_prompt(record, node_id) %||% ""
      }
    },

    rewind_prompt = function(record, node_id) {
      prompt <- hist_v2_resolve_system_prompt(record, node_id)
      if (!identical(prompt, hist_v2_resolve_system_prompt(record))) {
        prompt
      }
    },

    apply_model = function(
      record,
      node_id,
      prompt = hist_v2_resolve_system_prompt(record, node_id)
    ) {
      turns <- private$model_turns(record, node_id)
      if (!is.null(prompt)) {
        private$client$set_system_prompt(if (nzchar(prompt)) prompt else NULL)
      }
      private$client$set_turns(turns)
    },

    admit_staged = function(node_id, on_commit) {
      record <- self$record
      if (
        !identical(private$phases$staging$node_id, node_id) ||
          !identical(record@active_leaf, node_id)
      ) {
        rlang::abort("Staged exchange is not the active submission.")
      }
      # Consume the token once; the edit stays in staging through dispatch.
      private$phases$staging$node_id <- NULL
      parent <- record@nodes[[node_id]]@parent_id
      record <- private$capture_live_model(record, node_id)
      for (id in hist_v2_path_node_ids(record, parent)) {
        if (identical(record@nodes[[id]]@checkpoint, "candidate")) {
          record@nodes[[id]]@checkpoint <- "invalid"
        }
      }
      record <- tryCatch(
        {
          candidate <- private$capture_values(record, node_id)
          hist_v2_check_serializable(candidate)
        },
        error = function(e) {
          notify_error(
            "Could not capture conversation values at admission (on_save)",
            e
          )
          record
        }
      )
      turns <- get_turns_recorded(private$client)
      private$put_record(record)
      self$record <- record
      private$phases$responding <- node_id
      private$pending_ui <- NULL
      private$revoke_stream()
      private$pending_input_source <- "input"
      private$admission_client <- private$client
      private$admission_turns <- length(turns)
      on_commit()
    },

    fail_staged = function(node_id, persist, restore_failed) {
      private$phases$responding <- NULL
      # The failed attempt is final, so the metadata below must not read it
      # as a live producer when it decides whether Retry is available.
      private$phases$staging <- NULL
      if (restore_failed) {
        private$mark_restriction("app_restore_failed")
      }
      record <- hist_v2_finish_exchange(
        self$record,
        node_id,
        "error",
        HIST_V2_ERROR_NOT_SENT
      )
      record@nodes[[node_id]]@checkpoint <- "invalid"
      record@nodes[[node_id]]@not_sent <- TRUE
      self$record <- record
      save_error <- if (persist) {
        tryCatch(private$put_record(), error = identity)
      }
      saved <- !inherits(save_error, "error")
      if (!saved) {
        shiny::withReactiveDomain(
          private$session,
          notify_error(
            "This message was not sent and could not be saved. It may not survive reload.",
            save_error
          )
        )
      }
      # `remove_loading` re-enables input, so send it on exit, after
      # attempting to publish the read-only and `preparation_failed` state.
      on.exit(
        send_chat_action(
          private$chat_id,
          list(type = "remove_loading"),
          session = private$session
        )
      )
      private$send_navigation_update("Could not announce the failed message")
      private$send_metadata("Could not describe the failed message")
      saved
    },

    admission_client = NULL,
    admission_turns = 0L,
    stream_identity = NULL,
    slash_scope = NULL,
    pending_input_source = NULL,
    # Set when a drain republished while the response task was still busy.
    publish_when_idle = FALSE,
    save_callbacks = list(),
    restore_callbacks = list(),
    ready_callbacks = list(),
    isolated = FALSE,
    restriction = NULL,

    selected_not_sent = function() {
      record <- self$record
      !is.null(record) &&
        hist_v2_node_not_sent(record@nodes[[record@active_leaf]])
    },

    # The selected input-bearing invalid leaf, whatever its status: typed
    # follow-up is denied and Retry/Edit through its valid parent is the
    # recovery. Includes (but is wider than) the selected not-sent position.
    selected_invalid_input = function() {
      record <- self$record
      !is.null(record) &&
        hist_v2_node_denies_typed_followup(record@nodes[[record@active_leaf]])
    },

    live_model_trustworthy = function() {
      !private$isolated &&
        is.null(private$restriction) &&
        !private$selected_invalid_input()
    },

    # First reason wins: a later failure never replaces the reason a
    # restriction was installed for.
    mark_restriction = function(reason) {
      stopifnot(reason %in% HIST_V2_RESTRICTION_REASONS)
      if (is.null(private$restriction)) {
        private$restriction <- reason
      }
      invisible()
    },

    # A restriction blocks continuation. A writable record needs a valid
    # checkpoint at the selected node, except that an invalid inputless
    # position (a standalone append whose capture or settlement failed) has
    # no Retry/Edit target and would otherwise strand typed input. Typed
    # input continues from it without promoting it, as in Python. Invalid
    # response nodes stay blocked.
    continuation_allowed = function() {
      record <- self$record
      if (private$isolated || !is.null(private$restriction)) {
        return(FALSE)
      }
      if (is.null(record)) {
        return(TRUE)
      }
      leaf <- record@nodes[[record@active_leaf]]
      identical(leaf@checkpoint, "valid") ||
        (identical(leaf@checkpoint, "invalid") && is.null(leaf@input))
    },

    source_writable = function() {
      !private$isolated
    },

    # Unlike browsing, Retry/Edit can recover from `model_unavailable`
    # only when it targets the selected denied leaf (a not-sent position or
    # any other input-bearing invalid leaf).
    restriction_allows_resubmit = function(target) {
      !identical(private$restriction, "model_unavailable") ||
        (rlang::is_string(target) &&
          private$selected_invalid_input() &&
          identical(target, self$record@active_leaf))
    },

    # A restriction clears only after a compatible target's model was applied
    # and `on_restore` ran, and then only if the live model validates. A
    # validation failure keeps the displayed target but never authorizes
    # continuation (an unmarked view is marked `model_unavailable`).
    finish_recovery = function() {
      validated <- tryCatch(
        {
          private$validate_live_model()
          TRUE
        },
        error = function(e) {
          private$mark_restriction("model_unavailable")
          rlang::warn(
            "Chat history could not validate the restored model; the conversation remains read-only.",
            parent = e
          )
          FALSE
        }
      )
      if (validated) {
        private$restriction <- NULL
      }
      invisible(validated)
    },

    # Side-effect-free classification of the recorded model context at a
    # node. Returns NULL when the live client can rebuild it, or a
    # developer-only cause when it is well-formed but unusable (an
    # unsupported turns version, or turns the live client cannot replay).
    # Malformed state anywhere on the node's path aborts instead.
    model_context_cause = function(record, node_id, replay = TRUE) {
      # Foreign values are the app's concern, not the model's; foreign turns
      # or a foreign prompt make the context unavailable.
      hist_v2_restorable_values(record, node_id)
      turns <- tryCatch(
        {
          private$validate_prompt(
            hist_v2_resolve_system_prompt(record, node_id)
          )
          hist_v2_resolve_turns(record, node_id)
        },
        shinychat_error_model_context_unsupported = function(e) e
      )
      if (inherits(turns, "error")) {
        return(conditionMessage(turns))
      }
      if (!replay) {
        return(NULL)
      }
      tryCatch(
        {
          private$model_turns(record, node_id)
          NULL
        },
        error = function(e) {
          sprintf(
            "recorded turns could not be replayed: %s",
            conditionMessage(e)
          )
        }
      )
    },

    # --- Rewind preflight and replacement admission ------------------------

    can_capture_outgoing = function() {
      record <- self$record
      private$live_model_trustworthy() &&
        !hist_v2_has_children(record, record@active_leaf) &&
        identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
    },

    check_resubmit_gate = function(record, index, kind = "edit") {
      if (
        is.null(record) ||
          is.null(private$response_starter) ||
          !private$idle(except = "initializing") ||
          private$response_busy()
      ) {
        hist_v2_reject_transition("unavailable")
      }
      if (private$isolated) {
        hist_v2_reject_transition("read_only")
      }
      # `app_restore_failed` is resolved by restoring the valid parent;
      # `model_unavailable` only for the selected denied leaf. Anything
      # else stays read-only.
      if (!is.null(private$restriction)) {
        target <- tryCatch(
          private$locate_input(record, index),
          error = function(e) NULL
        )
        if (
          !private$restriction_allows_resubmit(target) ||
            (identical(kind, "retry") &&
              rlang::is_string(target) &&
              record@nodes[[target]]@status %in% c("error", "cancelled") &&
              !hist_v2_node_not_sent(record@nodes[[target]]) &&
              !(identical(target, record@active_leaf) &&
                hist_v2_node_denies_typed_followup(record@nodes[[target]])))
        ) {
          hist_v2_reject_transition("read_only")
        }
      }
    },

    # The active-path node whose input sits at the user-message `index`.
    locate_input = function(record, index, validate = TRUE) {
      if (validate && !rlang::is_integerish(index, n = 1L, finite = TRUE)) {
        hist_v2_reject_transition("target")
      }
      display <- hist_v2_display_path(record)
      for (i in seq_along(display$nodes)) {
        if (
          !is.null(display$nodes[[i]]@input) &&
            isTRUE(index == display$offsets[[i]])
        ) {
          return(names(display$nodes)[[i]])
        }
      }
      NULL
    },

    # Side-effect-free validation of everything a resubmit would restore:
    # malformed state anywhere on the active path (the abandoned target
    # included) fails before any mutation. Returns the parent's values and
    # the prompt to apply to the live model.
    preflight_rewind = function(record, parent) {
      hist_v2_check_known_state_entries(record, record@active_leaf, "rewind")
      # The whole active path is checked for malformed state; only the
      # parent's context is applied, so only it must be replayable.
      private$model_context_cause(record, record@active_leaf, replay = FALSE)
      unavailable <- private$model_context_cause(record, parent)
      if (!is.null(unavailable)) {
        rlang::abort(
          sprintf("The parent's model context is unavailable: %s", unavailable),
          class = "shinychat_error_model_context_unsupported"
        )
      }
      values <- hist_v2_restorable_values(record, parent)
      if (is.null(values)) {
        rlang::abort(
          "The parent's app values were written by another shinychat language.",
          class = "shinychat_error_model_context_unsupported"
        )
      }
      prompt <- private$prompt_to_apply(record, parent)
      list(values = values, prompt = prompt)
    },

    # Only the selected denied leaf (a not-sent row or any other
    # input-bearing invalid leaf) preflights its parent before offering
    # Retry/Edit (the wire's `active_can_resubmit`). Unlike the request gate,
    # this can offer Retry during replay so restore and navigate can publish
    # the new selection before replay exits.
    can_resubmit = function() {
      if (
        !private$selected_invalid_input() ||
          private$isolated ||
          is.null(private$response_starter) ||
          !private$idle(except = c("initializing", "replaying")) ||
          (!is.null(private$response_busy) &&
            shiny::isolate(private$response_busy()))
      ) {
        return(FALSE)
      }
      record <- self$record
      parent <- record@nodes[[record@active_leaf]]@parent_id
      if (
        is.null(parent) ||
          !identical(record@nodes[[parent]]@checkpoint, "valid")
      ) {
        return(FALSE)
      }
      tryCatch(
        {
          private$preflight_rewind(record, parent)
          TRUE
        },
        error = function(e) FALSE
      )
    },

    # The shape of a Retry target; the gate already ruled on restrictions.
    retry_target = function(record, target) {
      node <- record@nodes[[target]]
      # Retry is the recovery from the selected denied leaf, even when its
      # response was `ok`; a not-sent position is retryable only there.
      if (hist_v2_node_denies_typed_followup(node)) {
        if (identical(target, record@active_leaf)) {
          return(TRUE)
        }
        if (hist_v2_node_not_sent(node)) {
          return(FALSE)
        }
      }
      node@status %in% c("error", "cancelled") && !is.null(node@input)
    },

    # The one staged path shared by Edit and Retry: stage a new sibling under
    # the target's valid parent, restore that parent, and admit the sibling.
    stage_resubmit = function(
      record,
      target,
      content,
      attachments,
      index,
      request_id
    ) {
      parent <- record@nodes[[target]]@parent_id
      if (!identical(record@nodes[[parent]]@checkpoint, "valid")) {
        hist_v2_reject_transition("parent")
      }
      replacement <- tryCatch(
        {
          attachments <- filter_wire_attachments(attachments)
          validate_attachments(attachments)
          if (length(attachments)) {
            files <- contents_from_attachments(attachments)
            if (nzchar(content)) c(list(content), files) else files
          } else {
            content
          }
        },
        error = function(e) hist_v2_reject_transition("target", e)
      )
      outgoing <- record@active_leaf
      recovering <- !private$live_model_trustworthy()
      tryCatch(
        {
          prepared <- private$preflight_rewind(record, parent)
          values <- prepared$values
          prompt <- prepared$prompt
          # Never capture a not-sent node or a model that a restriction
          # marks untrusted into the record.
          if (private$model_attached && private$can_capture_outgoing()) {
            record <- private$capture_live_model(record, outgoing)
          }
        },
        # Unsupported model context is a safe refusal whether it comes
        # from parent preflight or outgoing capture. Other errors use the
        # generic transition failure path.
        shinychat_error_model_context_unsupported = function(e) {
          hist_v2_reject_transition("unavailable", e)
        }
      )

      input <- new_hist_v2_stored_message(
        "user",
        list(list(content = content, content_type = "markdown")),
        attachments = attachments
      )
      record <- hist_v2_open_exchange(record, input, parent)
      staged <- record@active_leaf
      self$record <- hist_v2_set_active_leaf(record, staged)
      private$phases$staging <- list(node_id = staged)
      on.exit(private$phases$staging <- NULL, add = TRUE)
      tryCatch(
        {
          projected <- tryCatch(
            {
              send_chat_action(
                private$chat_id,
                list(
                  type = "history_edit_projection",
                  requestId = request_id,
                  index = index,
                  content = content,
                  attachments = attachments %||% list(),
                  exchange_id = staged
                ),
                session = private$session
              )
              TRUE
            },
            error = identity
          )
          if (inherits(projected, "error")) {
            # A failed projection send is a delivery failure like any other
            # preparation failure: the staged attempt stays selected as its
            # not-sent position and is never rolled back to the original
            # branch (Python retains it the same way). The projection is the
            # first fallible step, so this not-sent persist in `fail_staged()`
            # is the attempt's first durable write.
            saved <- private$fail_staged(staged, TRUE, FALSE)
            if (!saved) {
              rlang::abort(
                "Could not save the failed edit",
                class = "shinychat_failed_edit_not_saved",
                parent = projected
              )
            }
            stop(projected)
          }
          durable <- FALSE
          restore_failed <- FALSE
          tryCatch(
            {
              private$put_record()
              durable <- TRUE
              private$apply_model(self$record, parent, prompt)
              shiny::withReactiveDomain(
                private$session,
                shiny::isolate(tryCatch(
                  private$run_restore_callbacks(values),
                  error = function(e) {
                    restore_failed <<- TRUE
                    stop(e)
                  }
                ))
              )
              private$validate_live_model()
              # Only a restore that applied the parent and validated the live
              # model resolves `app_restore_failed`.
              private$restriction <- NULL
              private$admit_staged(staged, function() {
                private$response_commit(replacement)
              })
            },
            error = function(e) {
              saved <- private$fail_staged(staged, durable, restore_failed)
              if (!saved) {
                rlang::abort(
                  "Could not save the failed edit",
                  class = "shinychat_failed_edit_not_saved",
                  parent = e
                )
              }
              stop(e)
            }
          )
          private$send_metadata("Could not update saved message metadata.")
          # A recovered selection is no longer read-only or retryable.
          if (recovering) {
            private$send_navigation_update()
          }
          tryCatch(
            private$response_starter(replacement),
            error = function(e) {
              # A failed terminal write must not replace the starter's error.
              tryCatch(
                self$on_response_error(HIST_V2_ERROR_GENERIC),
                error = function(save_error) {
                  notify_error("Could not save conversation", save_error)
                }
              )
              stop(e)
            }
          )
        },
        shinychat_history_rejected = function(e) {
          rlang::abort("History edit failed after staging.", parent = e)
        }
      )
      invisible(TRUE)
    },

    run_restore_callbacks = function(values, current = NULL) {
      for (fn in private$restore_callbacks) {
        if (!is.null(current) && !current()) {
          break
        }
        # Values are already JSON-normalized, but callbacks can mutate a
        # list by reference. Give each callback its own copy.
        fn(rlang::duplicate(values))
      }
    },

    dispatch_restore = function(values, operation) {
      current <- function() {
        identical(private$phases$restoring_values, operation) &&
          !is.null(self$record) &&
          identical(self$record@id, operation$record_id) &&
          private$still_attached()
      }
      if (!current()) {
        return(invisible())
      }
      on.exit({
        if (current()) {
          private$phases$restoring_values <- NULL
        }
      })
      tryCatch(
        shiny::withReactiveDomain(
          private$session,
          shiny::isolate(private$run_restore_callbacks(values, current))
        ),
        error = function(e) {
          if (current()) {
            private$mark_restriction("app_restore_failed")
            private$send_metadata()
            private$send_navigation_update()
          }
          rlang::warn("Could not restore app values (on_restore)", parent = e)
        }
      )
    },

    # --- App capture after a response --------------------------------------

    # Queue the reactive app-values settlement of a finished candidate node.
    schedule_settlement = function(node_id, record_id, request_flush = FALSE) {
      private$phases$settling <- TRUE
      private$session$onFlushed(
        function() {
          shiny::withReactiveDomain(
            private$session,
            tryCatch(
              private$settle_response(node_id, record_id),
              error = function(e) {
                notify_error("Could not settle conversation", e)
              }
            )
          )
        },
        once = TRUE
      )
      if (request_flush) {
        session <- private$session$rootScope()
        if (inherits(session, "ShinySession")) {
          session$requestFlush()
        }
      }
      invisible()
    },

    settle_response = function(node_id, record_id) {
      on.exit(private$phases$settling <- NULL)
      record <- self$record
      if (
        !private$still_attached() ||
          is.null(record) ||
          !identical(record@id, record_id)
      ) {
        return(invisible())
      }
      node <- record@nodes[[node_id]]
      if (
        is.null(node) ||
          !(node@status %in% c("ok", "error", "cancelled")) ||
          !identical(node@checkpoint, "candidate")
      ) {
        return(invisible())
      }
      skipped <- hist_v2_has_children(record, node_id)
      captured <- if (!skipped) {
        tryCatch(
          {
            captured <- private$capture_values(record, node_id)
            hist_v2_check_serializable(captured)
          },
          error = identity
        )
      }
      failed <- inherits(captured, "error")
      valid <- !skipped && !failed
      if (valid) {
        record <- captured
      }
      record@nodes[[node_id]]@checkpoint <- if (valid) "valid" else "invalid"
      record@response_count <- record@response_count + 1L
      private$put_record(record)
      self$record <- record
      private$phases$settling <- NULL
      private$send_metadata()
      if (valid && identical(node@status, "ok")) {
        private$retitle(record)
      }
      private$send_navigation_update()
      private$republish_denied_when_idle()
      if (valid && identical(node@status, "ok")) {
        private$mint_bookmark()
      }
      if (failed) {
        notify_error(
          "Could not capture settled conversation values (on_save)",
          captured
        )
      }
      invisible()
    },

    # --- Browser updates and server bookmarks ------------------------------

    # Bookmark the current selection after the checkpoint write, then
    # record the new server bookmark state ID.
    # `onBookmarked()` is registered on the root session (module proxies
    # forbid it) and cancelled once `doBookmark()` returns; `doBookmark()`
    # reads inputs, and this can run from a promise handler with no reactive
    # context, so it runs isolated. A failed settle or bookmark never
    # reaches the response stream: it warns, and a freshly minted state
    # directory the record did not adopt is deleted.
    # Returns, invisibly, whether a new state id was published to the
    # address bar; the response and save triggers ignore it.
    mint_bookmark = function() {
      if (!private$bookmark_mode() || private$session$isClosed()) {
        return(invisible(FALSE))
      }
      pointer <- self$bookmark_pointer()
      if (is.null(pointer)) {
        return(invisible(FALSE))
      }
      published <- FALSE
      tryCatch(
        {
          cancel <- private$session$rootScope()$onBookmarked(function(url) {
            state_id <- extract_state_id(url)
            if (is.null(state_id)) {
              return()
            }
            result <- tryCatch(
              private$settle_bookmark_state_id(
                pointer$conversation_id,
                pointer$node_id,
                state_id
              ),
              error = function(e) {
                delete_bookmark_state(state_id)
                rlang::warn(
                  "Could not save the conversation bookmark",
                  parent = e
                )
                NULL
              }
            )
            if (is.null(result)) {
              return()
            }
            if (!is.null(result$delete_state_id)) {
              delete_bookmark_state(result$delete_state_id)
            }
            if (isTRUE(result$updated)) {
              published <<- TRUE
              private$navigate_to_bookmark(
                paste0("?_state_id_=", state_id),
                pointer$conversation_id
              )
            }
          })
          on.exit(cancel(), add = TRUE)
          shiny::isolate(private$session$doBookmark())
        },
        error = function(e) {
          rlang::warn("Could not bookmark the conversation", parent = e)
        }
      )
      invisible(published)
    },

    # The address-bar URL for the current selection: the stored state id
    # only when it was minted for the active leaf, else `NULL` (clear).
    # A record with a state id but no node id is unknown, so it clears.
    bookmark_url_for_selection = function() {
      record <- self$record
      state_id <- record@bookmark_state_id
      if (
        !is.null(state_id) &&
          !is.null(record@active_leaf) &&
          identical(record@bookmark_node_id, record@active_leaf)
      ) {
        paste0("?_state_id_=", state_id)
      }
    },

    # Keep the address bar truthful after branch navigation moved
    # `active_leaf`: re-mint for the new selection and, when that does not
    # publish, clear the query rather than leave a pointer at the old node.
    # An isolated or read-only view has no pointer and leaves the URL alone.
    sync_bookmark_after_navigation = function() {
      if (
        !private$bookmark_mode() ||
          private$session$isClosed() ||
          is.null(self$bookmark_pointer())
      ) {
        return(invisible())
      }
      if (!isTRUE(private$mint_bookmark())) {
        private$send_navigate(NULL, self$record@id)
      }
      invisible()
    },

    # Settle a minted server bookmark state id: persist it only when
    # the bookmark's pointer is still this session's active record at the
    # same selected node, and only from a writable source (an interrupted
    # viewer never settles). Returns the state id that is now safe
    # to delete: the replaced one after a successful update, or the newly
    # minted one when the settle is stale (the caller deletes it). A
    # persist failure rolls the in-memory record back and propagates.
    settle_bookmark_state_id = function(conversation_id, node_id, state_id) {
      rec <- self$record
      if (
        !private$source_writable() ||
          is.null(rec) ||
          !identical(rec@id, conversation_id) ||
          !identical(rec@active_leaf, node_id)
      ) {
        return(list(updated = FALSE, delete_state_id = state_id))
      }
      old <- rec@bookmark_state_id
      old_node <- rec@bookmark_node_id
      self$record@bookmark_state_id <- state_id
      self$record@bookmark_node_id <- node_id
      tryCatch(
        private$put_record(),
        error = function(e) {
          self$record@bookmark_state_id <- old
          self$record@bookmark_node_id <- old_node
          stop(e)
        }
      )
      list(
        updated = TRUE,
        delete_state_id = if (!is.null(old) && !identical(old, state_id)) {
          old
        }
      )
    },

    # Bookmark mode's address-bar action after a settle: `url` is
    # already formatted (`"?_state_id_=<id>"`) or `NULL` to clear the query;
    # never a reload. The mint trigger calls this after
    # `settle_bookmark_state_id()` reports `updated = TRUE`.
    navigate_to_bookmark = function(url, conversation_id) {
      private$send_navigate(url, conversation_id)
      invisible()
    },

    invalidate_metadata = function() {
      private$metadata_revision(
        shiny::isolate(private$metadata_revision()) + 1L
      )
    },

    # Whether this owner keeps the address bar in sync through server
    # bookmarks: it owns the bookmark navigation table -- the switch,
    # new-chat, delete and failed-restore sites send through
    # `send_navigate()`, as does the mint trigger after settling a bookmark.
    bookmark_mode = function() {
      identical(private$restore_mode, "bookmark")
    },

    # The address-bar action: `url` is a query
    # string like `"?_state_id_=<id>"` (NULL clears the query);
    # `reload = TRUE` asks the browser to reload the page, so a stale
    # bookmark state is dropped entirely; otherwise the client replaces
    # the address bar state without a reload (a reload would discard the
    # recovered draft and the failure notification).
    send_navigate = function(url, active_id, reload = FALSE) {
      send_chat_action(
        private$chat_id,
        list(
          type = "history_navigate",
          url = url,
          active_id = active_id,
          reload = isTRUE(reload)
        ),
        session = private$session
      )
      invisible()
    },

    send_navigation_update = function(
      warning_message = "Could not send history navigation update"
    ) {
      tryCatch(
        {
          private$invalidate_metadata()
          active_id <- shiny::isolate(self$conversation_id())
          if (identical(private$restore_mode, "url")) {
            send_chat_action(
              private$chat_id,
              list(
                type = "history_navigate",
                url = if (!is.null(active_id)) {
                  paste0("?shinychat_conversation_id=", active_id)
                },
                active_id = active_id
              ),
              session = private$session
            )
          }
          update <- list(
            type = "history_update",
            enabled = TRUE,
            conversations = private$list_records(),
            active_id = active_id,
            active_read_only = !private$live_model_trustworthy(),
            active_can_resubmit = private$can_resubmit()
          )
          if (private$isolated) {
            update$active_read_only_reason <- "interrupted"
          } else if (!is.null(private$restriction)) {
            update$active_read_only_reason <- private$restriction
          }
          send_chat_action(private$chat_id, update, session = private$session)
        },
        error = function(e) rlang::warn(warning_message, parent = e)
      )
      invisible()
    },

    send_metadata = function(
      warning_message = "Could not send exchange metadata"
    ) {
      tryCatch(
        {
          record <- self$record
          display <- hist_v2_display_path(record)
          children_by_id <- hist_v2_children_by_id(record)
          data <- list()
          siblings <- list()
          for (i in seq_along(display$nodes)) {
            node <- display$nodes[[i]]
            id <- names(display$nodes)[[i]]
            index <- as.character(display$offsets[[i]])
            if (!is.null(node@input)) {
              parent <- record@nodes[[node@parent_id]]
              parent_editable <- identical(parent@checkpoint, "valid")
              not_sent <- hist_v2_node_not_sent(node)
              # The selected input-bearing invalid leaf that is not already
              # a known terminal incomplete position (an `ok` or provider
              # `error` exchange whose checkpoint is untrusted).
              denied_leaf <- !not_sent &&
                identical(id, record@active_leaf) &&
                hist_v2_node_denies_typed_followup(node)
              failed <- identical(node@status, "error")
              entry <- list(
                status = node@status,
                parent_editable = parent_editable,
                retryable = if (not_sent || denied_leaf) {
                  identical(id, record@active_leaf) && private$can_resubmit()
                } else {
                  # The click checks producer state and preflights the parent.
                  (failed || identical(node@status, "cancelled")) &&
                    parent_editable &&
                    private$live_model_trustworthy() &&
                    !private$in_phase("stopping")
                },
                # Stored text is untrusted: project it on the way out, never
                # rewriting the record.
                # A cancelled terminal has no failure to explain.
                error_message = if (not_sent && failed) {
                  HIST_V2_ERROR_NOT_SENT
                } else if (failed) {
                  hist_v2_project_error_message(
                    if (!is.null(node@error)) node@error@message
                  )
                }
              )
              if (not_sent) {
                entry$preparation_failed <- TRUE
              }
              if (denied_leaf) {
                entry$follow_up_denied <- TRUE
              }
              data[[index]] <- entry
            }
            if (
              !is.null(node@parent_id) &&
                length(children_by_id[[node@parent_id]]) > 1L
            ) {
              children <- names(hist_v2_checkpoint_siblings(
                record,
                id,
                children_by_id
              ))
              if (id %in% children && length(children) > 1L) {
                siblings[[index]] <- list(
                  index = match(id, children) - 1L,
                  total = length(children)
                )
              }
            }
          }
          if (length(data)) {
            send_chat_action(
              private$chat_id,
              list(type = "update_exchange_metadata", data = data),
              session = private$session
            )
          }
          if (length(siblings)) {
            send_chat_action(
              private$chat_id,
              list(type = "update_siblings", data = siblings),
              session = private$session
            )
          }
        },
        error = function(e) rlang::warn(warning_message, parent = e)
      )
      invisible()
    },

    # --- Model and app state capture ---------------------------------------

    capture_starting_model = function(record, node_id) {
      hist_v2_check_capture_target(record, node_id)
      turns <- get_turns_recorded(private$client)
      # The starting frame is a snapshot, even on a non-root node.
      private$capture_model(
        record,
        node_id,
        turns = turns,
        turns_entry = hist_v2_turns_entry_for(NULL, turns)
      )
    },

    capture_live_model = function(record, node_id = record@active_leaf) {
      hist_v2_check_capture_target(record, node_id)
      turns <- get_turns_recorded(private$client)
      turns_unchanged <- identical(
        lapply(turns, hist_v2_canonical_turn_json),
        lapply(
          hist_v2_resolve_turns(record, node_id),
          hist_v2_canonical_turn_json
        )
      )
      prompt_unchanged <- identical(
        private$client$get_system_prompt() %||% "",
        hist_v2_resolve_system_prompt(record, node_id) %||% ""
      )
      if (turns_unchanged && prompt_unchanged) {
        return(record)
      }
      # A prompt-only change keeps the node's existing turn state.
      private$capture_model(
        record,
        node_id,
        turns = if (!turns_unchanged) turns
      )
    },

    model_turns_entry = function(record, node_id, turns) {
      parent_id <- record@nodes[[node_id]]@parent_id
      # Checkpoint validity governs continuation, not the turn baseline.
      baseline <- if (!is.null(parent_id)) {
        hist_v2_recorded_turns_baseline(record, parent_id)
      }
      hist_v2_turns_entry_for(baseline, turns)
    },

    capture_model = function(
      record,
      node_id,
      client = private$client,
      turns = get_turns_recorded(client),
      turns_entry = private$model_turns_entry(record, node_id, turns)
    ) {
      hist_v2_check_capture_target(record, node_id)
      if (!is.null(turns)) {
        record <- hist_v2_set_state_entry(record, node_id, turns_entry)
      }

      prompt <- client$get_system_prompt()
      private$validate_prompt(prompt)
      hist_v2_capture_system_prompt(record, node_id, prompt)
    },

    capture_values = function(record, node_id) {
      if (!length(private$save_callbacks)) {
        return(record)
      }
      hist_v2_check_capture_target(record, node_id)
      hist_v2_sparse_values_entry(
        record,
        node_id,
        hist_v2_canonical_values(private$run_save_callbacks())
      )
    },

    run_save_callbacks = function() {
      shiny::isolate(Reduce(
        function(values, fn) call_on_save(fn, values),
        private$save_callbacks,
        init = list()
      ))
    },

    end_open_stream = function(content = "") {
      identity <- private$stream_identity
      if (private$in_phase("responding") && isTRUE(identity$open)) {
        identity$open <- FALSE
        chat_append_message(
          private$chat_id,
          list(role = "assistant", content = content),
          chunk = "end",
          operation = "append",
          session = private$session
        )
      }
    },

    # Gate client-rewriting transitions for a bound receipt whose stream has
    # not reached its final settlement. Each entry names the exact record,
    # node, and receipt identity; only that receipt's `drained()` removes it,
    # so a later exchange with the same node ID cannot release it. A receipt
    # that already drained (Stop after completion) or no bound receipt (Stop
    # before the stream binds, so no producer pull can start) adds nothing.
    enter_stopping = function(identity, node_id) {
      if (
        is.null(identity) ||
          isTRUE(identity$drained) ||
          is.null(node_id) ||
          is.null(self$record)
      ) {
        return(FALSE)
      }
      entries <- Filter(
        function(entry) !identical(entry$identity, identity),
        private$phases$stopping
      )
      private$phases$stopping <- c(
        entries,
        list(list(
          record_id = self$record@id,
          node_id = node_id,
          identity = identity
        ))
      )
      TRUE
    },

    # A drain clears the matching entry and republishes transition state.
    # Only the final settlement of a continuable Stop (`capture`) first
    # attempts the model capture; the gate is released after that attempt,
    # whatever its outcome, so continuation is published only once the
    # checkpoint is known. The client is never written or cleared.
    release_stopping = function(identity, capture = FALSE) {
      entries <- private$phases$stopping
      matched <- Filter(
        function(entry) identical(entry$identity, identity),
        entries
      )
      if (!length(matched)) {
        return(invisible(FALSE))
      }
      if (capture && isTRUE(identity$continuable)) {
        identity$continuable <- FALSE
        shiny::withReactiveDomain(
          private$session,
          tryCatch(
            private$capture_stopped(matched[[1]]),
            error = function(e) {
              notify_error("Could not capture the stopped response", e)
            }
          )
        )
      }
      remaining <- Filter(
        function(entry) !identical(entry$identity, identity),
        private$phases$stopping
      )
      private$phases$stopping <- if (length(remaining)) remaining
      if (is.null(private$phases$stopping) && private$still_attached()) {
        private$publish_transition_state()
        private$publish_when_idle <- !is.null(private$response_busy) &&
          shiny::isolate(private$response_busy())
      }
      invisible(TRUE)
    },

    # The final drain of an ordinary Stop promotes the cancelled terminal to
    # an ordinary checkpoint: the client's context, which ellmer has by now
    # closed off with the partial assistant turn, is captured through the
    # normal model path, and app values follow reactive settlement
    # (`settle_response()`). Every identity must still match: record, node
    # (this receipt's childless, still-selected cancelled terminal), receipt
    # and client. The captured tail must be the accepted input followed by
    # an assistant outcome; with no pull ever made, the client holds only
    # parent context and the node stays display-only without a report. A
    # failure in capture or in the write leaves the `cancelled` + `invalid`
    # terminal that Stop wrote (and its display) in memory and in the store,
    # and is reported. Returns whether the promoted record was written.
    capture_stopped = function(entry) {
      identity <- entry$identity
      node_id <- entry$node_id
      record <- self$record
      node <- if (!is.null(record)) record@nodes[[node_id]]
      client <- identity$client
      if (
        !private$still_attached() ||
          is.null(node) ||
          !identical(record@id, entry$record_id) ||
          !identical(node@status, "cancelled") ||
          !identical(node@checkpoint, "invalid") ||
          is.null(node@input) ||
          !identical(record@active_leaf, node_id) ||
          hist_v2_has_children(record, node_id) ||
          !identical(client, private$client) ||
          !private$source_writable()
      ) {
        return(FALSE)
      }
      if (
        !private$stopped_tail_matches(client, identity$admitted_turns, node)
      ) {
        return(FALSE)
      }
      turns <- get_turns_recorded(client)
      captured <- private$capture_model(record, node_id, client, turns)
      hist_v2_check_serializable(captured)
      settle <- length(private$save_callbacks) > 0L
      captured@nodes[[node_id]]@checkpoint <- if (settle) {
        "candidate"
      } else {
        "valid"
      }
      if (!settle) {
        captured@response_count <- captured@response_count + 1L
      }
      self$record <- captured
      written <- tryCatch(
        {
          private$put_record()
          TRUE
        },
        error = function(e) {
          self$record <- record
          notify_error("Could not save the stopped response", e)
          FALSE
        }
      )
      if (!written) {
        return(FALSE)
      }
      private$model_attached <- TRUE
      if (settle) {
        private$schedule_settlement(node_id, record@id)
      }
      TRUE
    },

    # Whether the client turns after the admitted context open with the
    # accepted user input and end with an assistant turn. A stream that
    # never pulled (parent context only) or a client the producer rewrote
    # does not match; the node then stays display-only, which is not an
    # error.
    stopped_tail_matches = function(client, admitted_turns, node) {
      turns <- client$get_turns()
      count <- length(turns)
      ok <- count >= admitted_turns + 2L &&
        identical(turns[[admitted_turns + 1L]]@role, "user") &&
        identical(turns[[count]]@role, "assistant")
      if (ok) {
        sent <- paste(
          unlist(
            lapply(turns[[admitted_turns + 1L]]@contents, function(content) {
              if (S7::S7_inherits(content, ellmer::ContentText)) {
                content@text
              }
            }),
            use.names = FALSE
          ),
          collapse = "\n"
        )
        accepted <- paste(
          map_chr(node@input@segments, function(segment) {
            as.character(segment[["content"]] %||% "")
          }),
          collapse = "\n"
        )
        ok <- identical(sent, accepted)
      }
      ok
    },

    # Stop's immediate terminal write: `cancelled` with an invalid checkpoint,
    # holding only what R displayed for the exchange (its pending UI and the
    # partial reply the receipt folded). The accepted input replays from
    # `input`, as for any terminal incomplete position. Nothing is read from
    # or captured for the client or the app here: the producer may still be
    # pulling, so this write is display-only and Retry restores the valid
    # parent. An ordinary input stream is promoted to a checkpoint when it
    # drains (`capture_stopped()`); every other producer keeps this terminal.
    # Returns whether the exchange was settled. A failed write is reported,
    # never raised.
    settle_cancelled = function(node_id, identity) {
      record <- self$record
      node <- if (!is.null(record) && !is.null(node_id)) {
        record@nodes[[node_id]]
      }
      if (
        is.null(node) ||
          !identical(node@status, "pending") ||
          is.null(node@input) ||
          !private$source_writable()
      ) {
        return(FALSE)
      }
      record <- hist_v2_finish_exchange(record, node_id, "cancelled", NULL)
      record@nodes[[node_id]]@messages <- private$captured_display(
        node_id,
        identity = identity
      )
      record@nodes[[node_id]]@checkpoint <- "invalid"
      self$record <- record
      private$pending_ui <- NULL
      tryCatch(
        private$put_record(),
        error = function(e) {
          shiny::withReactiveDomain(
            private$session,
            notify_error("Could not save the stopped response", e)
          )
        }
      )
      TRUE
    },

    publish_transition_state = function() {
      if (!is.null(self$record)) {
        private$send_metadata()
      }
      private$send_navigation_update()
    },

    revoke_stream = function() {
      identity <- private$stream_identity
      if (!is.null(identity)) {
        identity$swap <- NULL
      }
      private$stream_identity <- NULL
    },

    admitted_parent_turns = function(client) {
      if (identical(client, private$admission_client)) {
        private$admission_turns
      } else {
        length(get_turns_recorded(client))
      }
    },

    # Conclude an exchange from its captured display and its model capture,
    # which are independent facts correlated here. The display is what the
    # exchange actually showed: out-of-band UI buffered for it plus the reply
    # its receipt folded as the stream emitted it, whatever the outcome. The
    # accepted input replays from `input` and is not part of it. Model turns
    # never reconstruct display.
    #
    # The model capture records whatever context the client holds. A context
    # that shrank below the one admitted for the exchange (compaction,
    # truncation, a replacement client's smaller start) is not a capture
    # failure: `hist_v2_turns_entry_for()` stores any non-prefix context as
    # a complete snapshot of the live turns, as Python does. Only a real
    # capture or serialization failure invalidates the checkpoint.
    conclude_exchange = function(
      node_id,
      status,
      error,
      client,
      ownership,
      turns = get_turns_recorded(client),
      turns_entry = private$model_turns_entry(record, node_id, turns)
    ) {
      record <- self$record
      private$conclude_position(
        node_id,
        status,
        error,
        messages = private$captured_display(node_id, ownership),
        capture = function(record) {
          private$capture_model(
            record,
            node_id,
            client,
            turns,
            turns_entry
          )
        },
        record = record,
        client = client,
        ownership = ownership
      )
    },

    # The messages an exchange displayed after its accepted input, in commit
    # order: buffered pending UI, then the reply its receipt folded as
    # emitted (none when it displayed nothing). Without a receipt, the
    # owner's open stream association supplies the reply.
    captured_display = function(
      node_id,
      ownership = NULL,
      identity = private$stream_identity
    ) {
      reply <- if (is.null(ownership)) {
        private$stream_partial(identity)
      } else {
        ownership$partial()
      }
      c(private$pending_ui_for(node_id), Filter(Negate(is.null), list(reply)))
    },

    # Finish and publish one position. The terminal display is composed by
    # `captured_display()`: the buffered pending UI plus the receipt's
    # emitted-display fold, stored for every terminal outcome; state is
    # committed only after validation.
    conclude_position = function(
      node_id,
      status,
      error,
      messages,
      capture,
      record,
      client = private$client,
      ownership = NULL
    ) {
      inputless <- is.null(record@nodes[[node_id]]@input)
      captures_model <- !is.null(capture)
      skipped <- captures_model && hist_v2_has_children(record, node_id)
      record <- hist_v2_finish_exchange(record, node_id, status, error)
      frame <- tryCatch(
        {
          record@nodes[[node_id]]@messages <- messages
          if (captures_model && !skipped) {
            captured <- capture(record)
            hist_v2_check_serializable(captured)
          } else {
            record
          }
        },
        error = identity
      )
      failed <- inherits(frame, "error")
      if (!failed) {
        record <- frame
      }
      complete <- !failed && !skipped
      settle <- complete &&
        captures_model &&
        length(private$save_callbacks) > 0L
      record@nodes[[node_id]]@checkpoint <- if (!complete) {
        "invalid"
      } else if (settle) {
        "candidate"
      } else {
        "valid"
      }
      if (!is.null(ownership) && !ownership$current()) {
        return(invisible())
      }
      if (captures_model && !settle) {
        record@response_count <- record@response_count + 1L
      }
      self$record <- record
      if (captures_model && !skipped) {
        private$model_attached <- !failed &&
          (inputless || identical(client, private$client))
      }
      if (!inputless) {
        private$pending_ui <- NULL
        if (is.null(ownership)) {
          private$phases$responding <- NULL
        } else {
          on.exit(ownership$finish())
        }
      }
      if (settle) {
        if (inputless) {
          private$schedule_settlement(node_id, record@id, request_flush = TRUE)
        } else {
          # Register after the terminal write attempt, including on failure,
          # but before releasing the receipt. Slash handlers can finish
          # outside an ExtendedTask and need to request the next flush.
          on.exit(
            private$schedule_settlement(
              node_id,
              record@id,
              request_flush = identical(private$pending_input_source, "slash")
            ),
            add = TRUE,
            after = FALSE
          )
        }
      }

      # Announce the outcome before the write, but announce the saved
      # conversation only after the store accepts it.
      position <- if (inputless) "appended message" else "concluded exchange"
      private$send_metadata(paste("Could not describe the", position))
      private$put_record()
      valid <- complete && !settle
      reply_ok <- !inputless && identical(status, "ok")
      if (valid && reply_ok) {
        private$retitle(record)
      }
      private$send_navigation_update(paste("Could not announce the", position))
      private$republish_denied_when_idle()
      if (valid && (inputless || reply_ok)) {
        private$mint_bookmark()
      }
      if (failed) {
        if (!inputless) {
          stop(frame)
        }
        notify_error(
          "Could not capture conversation state for the appended message",
          frame
        )
      }
      invisible()
    },

    # --- Record repository and eviction -----------------------------------

    # Read a typed record without writing back any in-memory upgrade.
    # Warn about lossy imports once per conversation per owner.
    get_record = function(id) {
      private$parse_stored_record(id, private$store$get(self$partition, id))
    },

    parse_stored_record = function(id, raw) {
      if (is.null(raw)) {
        return(NULL)
      }
      if (check_schema_version(raw$schema_version) == 1L) {
        imported <- hist_v2_import_v1_record(raw)
        private$warn_lossy_import(id, imported$warnings)
        # The importer checks the active path; validate inactive branches too.
        hist_v2_validate_parents(imported$record@nodes)
        hist_v2_root_id(imported$record)
        return(imported$record)
      }
      hist_v2_record_from_list(raw)
    },

    warn_lossy_import = function(id, warnings) {
      if (length(warnings) && !id %in% private$lossy_import_warned) {
        private$lossy_import_warned <- c(private$lossy_import_warned, id)
        rlang::warn(
          paste(warnings, collapse = "\n"),
          class = "shinychat_lossy_import"
        )
      }
      invisible()
    },

    # This session may own an unresolved record while its response is in
    # flight. For another conversation, use the stored leaf to detect a
    # source we must not overwrite.
    source_isolated_record = function(record) {
      current <- self$record
      if (!is.null(current) && identical(current@id, record@id)) {
        return(!private$source_writable())
      }
      hist_v2_record_requires_isolation(record)
    },

    put_record = function(
      record = self$record,
      snapshot = hist_v2_detach_record(record),
      title_only = FALSE
    ) {
      if (is.null(record) || is.null(self$partition)) {
        return(invisible())
      }
      if (private$source_isolated_record(record)) {
        rlang::abort(
          "Cannot write an interrupted read-only conversation.",
          class = "shinychat_error_source_isolated"
        )
      }
      # Stores take plain JSON-compatible lists. Admission and live saves
      # can supply a snapshot validated at their earlier capture boundary.
      force(snapshot)
      private$store$put(self$partition, snapshot)
      private$published(title_only)
      invisible()
    },

    list_records = function() {
      private$store$list(self$partition)
    },

    # A title-only put does not sweep the partition. Otherwise eviction is
    # best-effort: a failure after a successful put must not fail the save.
    published = function(title_only) {
      if (title_only) {
        return(invisible())
      }
      tryCatch(
        private$evict_if_needed(),
        error = function(e) {
          rlang::warn(
            sprintf(
              "Could not evict conversations after saving: %s",
              conditionMessage(e)
            ),
            parent = e
          )
        }
      )
      invisible()
    },

    delete_record = function(id, evict = FALSE) {
      raw <- tryCatch(
        private$store$get(self$partition, id),
        error = function(e) {
          if (evict && private$bookmark_mode()) {
            stop(e)
          }
          NULL
        }
      )
      record <- NULL
      if (!evict) {
        # Check the stored leaf even when the current session has a valid
        # position in memory: another session may still write this record.
        record <- tryCatch(
          private$parse_stored_record(id, raw),
          error = function(e) NULL
        )
        if (
          !private$source_writable() ||
            (!is.null(record) && hist_v2_record_requires_isolation(record))
        ) {
          hist_v2_reject_transition("read_only")
        }
      }
      # Both schemas keep the bookmark ID at the top level. Use it without
      # importing records during eviction, or when a readable list cannot
      # be parsed as a record but can still be removed.
      state_id <- if (!is.null(record)) {
        record@bookmark_state_id
      } else if (is.list(raw)) {
        version <- raw[["schema_version"]]
        if (evict || (is.numeric(version) && isTRUE(version == 2L))) {
          raw[["bookmark_state_id"]]
        }
      }
      private$store$delete(self$partition, id)
      if (!is.null(state_id)) {
        delete_bookmark_state(state_id)
      }
    },

    # Delete other conversations oldest-first to stay within the budget.
    # Eviction can warn but cannot undo or fail the completed save.
    evict_if_needed = function() {
      max_bytes <- private$max_store_bytes
      if (is.null(max_bytes) || is.null(self$partition)) {
        return(invisible())
      }
      active_id <- if (!is.null(self$record)) self$record@id
      metas <- private$list_records()
      total <- sum(map_dbl(metas, function(m) m$size_bytes))
      if (total <= max_bytes) {
        return(invisible())
      }
      for (meta in rev(metas)) {
        if (identical(meta$id, active_id)) {
          next
        }
        total <- total - meta$size_bytes
        tryCatch(
          private$delete_record(meta$id, evict = TRUE),
          error = function(e) {
            rlang::warn(
              paste0(
                "Could not evict conversation ",
                meta$id,
                ": ",
                conditionMessage(e)
              ),
              parent = e
            )
          }
        )
        if (total <= max_bytes) {
          break
        }
      }
      if (total > max_bytes) {
        cli::cli_warn(
          "Chat history for this conversation exceeds {.arg max_store_mb} on its own; all other conversations in this history partition were evicted but the store remains over budget.",
          .frequency = "once",
          .frequency_id = paste0(
            "shinychat_history_over_budget_",
            private$chat_id
          )
        )
      }
      invisible()
    }
  )
)

# The admitted input is a bare string, or (when uploads are enabled) a
# splat-ready unnamed list: the text string first when non-empty, then one
# ellmer Content per attachment.
hist_v2_input_text <- function(user_input) {
  if (is.character(user_input)) {
    parts <- user_input
  } else if (is.list(user_input)) {
    is_text <- map_lgl(user_input, is.character)
    parts <- unlist(user_input[is_text], use.names = FALSE)
  } else {
    rlang::abort(
      "Unsupported chat user input payload.",
      class = "shinychat_error_invalid_input"
    )
  }
  text <- paste(parts, collapse = "\n")
  if (length(parts) == 0L) {
    text <- ""
  }
  if (is.na(text)) {
    rlang::abort(
      "Chat user input text is missing.",
      class = "shinychat_error_invalid_input"
    )
  }
  text
}

# The title of a conversation no accepted input has named yet.
HIST_V2_PLACEHOLDER_TITLE <- "New chat"

hist_v2_fallback_title <- function(text) {
  text <- trimws(text)
  if (!nzchar(text)) {
    return(HIST_V2_PLACEHOLDER_TITLE)
  }
  if (nchar(text) <= MAX_FALLBACK_LEN) {
    return(text)
  }
  paste0(substr(text, 1L, MAX_FALLBACK_LEN - 3L), "...")
}

# --- Owner attachment ------------------------------------------------------

# Attach one owner to a chat and install its Shiny observers and hooks for
# restore, history commands, bookmarks, and session end. Chat handlers
# find the owner through `resolve_history_owner()`.
#
# `decide_initial()` starts the initial restore decision once the partition
# is known: during attachment for a string scope, or in a one-time observer
# for a deferred scope. That observer installs the partition before starting
# the decision. Admission waits for the decision to finish, which may first
# require the browser or URL restore input. Delete only needs the partition.
#
# A server bookmark stamp for this chat takes precedence in every restore
# mode. An invalid or unusable stamp reports a restore failure; it does not
# fall back to the browser or URL.
#
# @param id The chat element ID (same ID passed to `chat_server()`).
# @param client An [ellmer::Chat] object.
# @param store A [ConversationStore] instance (the v2 owner persists
#   detached schema-2 snapshots).
# @param scope Storage namespace for conversations: a single string used
#   immediately; a `function(session)` called with the Shiny session, or
#   `NULL` to defer to `session$user` (when non-NULL) and then the
#   `<id>_history_browser_token` input. Admission waits for the scope and
#   initial restore decision.
# @param session The Shiny session.
# @param title Title policy as in `history_options()`.
# @param restore_mode Source of the initial conversation ID: "none",
#   "browser", "url", or "bookmark" (which requires
#   `bookmarkStore = "server"`; no browser or URL restore input is needed,
#   and bookmark navigation keeps the address bar in sync).
# @param max_store_mb Maximum total storage in megabytes for this chat's
#   history partition;
#   `NULL` disables eviction. Oldest other conversations are evicted after a
#   publish once the partition exceeds it; the active record never is.
# @returns Invisibly, `NULL`. The owner unregisters itself on session end
#   and on a failed synchronous initial decision; there is no manual
#   detachment handle.
hist_v2_attach_owner <- function(
  id,
  client,
  store,
  scope,
  session = shiny::getDefaultReactiveDomain(),
  title = NULL,
  restore_mode = c("none", "browser", "url", "bookmark"),
  max_store_mb = NULL,
  settled_hook = NULL,
  response_hooks = NULL
) {
  restore_mode <- match.arg(restore_mode)
  # Bookmark navigation needs a server-side state ID for the address bar.
  if (
    identical(restore_mode, "bookmark") &&
      !identical(
        shiny::getShinyOption("bookmarkStore", default = "disable"),
        "server"
      )
  ) {
    rlang::abort(
      "restore_mode = 'bookmark' requires bookmarkStore = 'server' in the Shiny app options."
    )
  }
  if (!is.function(title) && !is.null(title) && !identical(title, "auto")) {
    rlang::abort('`title` must be "auto", a function(recorded_turns), or NULL.')
  }
  check_ellmer_chat(client)
  if (!inherits(store, "ConversationStore")) {
    rlang::abort("`store` must be a ConversationStore instance.")
  }
  # A string scope is used now; a function or NULL defers the partition
  # (and so the initial decision) to the `history_v2_scope` observer.
  scope_is_string <- rlang::is_string(scope) && !is.na(scope)
  if (!scope_is_string && !is.function(scope) && !is.null(scope)) {
    rlang::abort(
      "`scope` must be NULL, a single string, or a function(session).",
      class = "shinychat_error_invalid_input"
    )
  }
  if (is.null(session)) {
    rlang::abort(
      "A session is required. Call hist_v2_attach_owner() within a server function."
    )
  }

  # One owner per chat: a v2 owner already registered for this chat blocks
  # a second one.
  existing <- resolve_history_owner(session, id)
  if (!is.null(existing)) {
    rlang::abort(
      sprintf("Chat '%s' already has an active history owner.", id),
      class = "shinychat_error_owner_exists"
    )
  }

  # Read this chat's server bookmark stamp at attachment, before creating
  # the owner. A pointer (or an invalid stamp) supersedes the browser and
  # URL restore inputs. Lookup of the conversation still needs a partition.
  stamp_key <- paste0(id, "_history_exchange_pointer")
  bookmark <- NULL
  rc <- session$restoreContext
  if (!is.null(rc) && isTRUE(rc$active)) {
    legacy_key <- paste0(id, "_history_conversation_id")
    # Module onBookmark values are namespaced, but restoreContext is the
    # root context, so apply session$ns(); the bare-key fallback covers
    # sessions that do not namespace their values (MockShinySession).
    bookmark <- hist_v2_parse_bookmark_pointer(
      rc$values[[session$ns(stamp_key)]] %||% rc$values[[stamp_key]],
      rc$values[[session$ns(legacy_key)]] %||% rc$values[[legacy_key]]
    )
  }
  bookmark_applies <- !is.null(bookmark) &&
    (!is.null(bookmark$pointer) || isTRUE(bookmark$invalid))

  owner <- HistoryOwnerV2$new(
    chat_id = id,
    client = client,
    store = store,
    scope = if (scope_is_string) scope else NULL,
    session = session,
    title = title,
    restore_mode = restore_mode,
    awaiting_initial_decision = TRUE,
    max_store_mb = max_store_mb,
    settled_hook = settled_hook,
    response_hooks = response_hooks
  )

  # Keep the observer handles for detachment. The initial restore decision
  # may install the browser or URL restore observer.
  edit_effect <- NULL
  resubmit_effect <- NULL
  navigate_effect <- NULL
  lifecycle_effects <- list()
  restore_effect <- NULL
  scope_observer <- NULL

  # --- Initial restore decision --------------------------------------------

  # Decide whether to open a saved conversation or an empty chat. Browser
  # and URL modes without a bookmark stamp finish only when the one-time
  # restore observer receives its input.
  decide_initial <- function() {
    if (bookmark_applies) {
      # A bookmark decision applies in every restore_mode: the pointer
      # opens its conversation before any input can arrive. Invalid or
      # unusable pointers fail loudly with no fallback -- one error
      # notification, an empty writable chat, and the browser/url inputs
      # ignored. An invalid stamp or a missing conversation aborts before
      # mutating anything; a restore that fails late (its publish) has
      # already applied the record, so the handler resets to the empty
      # chat the announcement describes.
      if (isTRUE(bookmark$invalid)) {
        notify_error(
          "Could not load conversation",
          simpleError("Bookmark pointer is invalid.")
        )
        owner$announce_empty()
      } else {
        tryCatch(
          owner$restore_pointer(
            bookmark$pointer$conversation_id,
            bookmark$pointer$node_id
          ),
          error = function(e) {
            notify_error("Could not load conversation", e)
            # The publish of a moved selection fails after the record is in
            # memory and on screen: discard it without saving (the save
            # would publish the selection this handler is discarding, and a
            # store that is still failing would throw before the reset
            # runs). `failed_restore` marks this as a recovery, so bookmark
            # mode clears the stale `?_state_id_` query without a reload
            # instead of the hard reload an intentional New chat sends.
            if (!is.null(owner$record)) {
              tryCatch(
                owner$recover_failed_restore(),
                error = function(e) NULL
              )
            }
            owner$announce_empty()
          }
        )
      }
      # The recovery inside a failed restore reported nothing itself: the
      # decision reports once, after the branches above finish.
      owner$finish_initial_decision()
    } else if (restore_mode %in% c("browser", "url")) {
      # Wait for the restore input itself and report the decision on exit.
      suffix <- if (restore_mode == "url") {
        "_history_url_id"
      } else {
        "_history_current_id"
      }
      restore_input <- paste0(id, suffix)
      restore_effect <<- shiny::observe(
        {
          on.exit(owner$finish_initial_decision())
          candidate <- session$input[[restore_input]]
          if (rlang::is_string(candidate) && nzchar(candidate)) {
            tryCatch(owner$restore(candidate), error = function(e) {
              notify_error("Could not restore conversation", e)
              owner$new_chat()
            })
          } else {
            owner$announce_empty()
          }
        },
        autoDestroy = FALSE,
        priority = 2
      )
      restore_effect <<- shiny::bindEvent(
        restore_effect,
        session$input[[restore_input]],
        once = TRUE
      )
    } else {
      # "none" and bookmark modes with no bookmark: the empty history
      # announcement is the decision.
      owner$announce_empty()
      owner$finish_initial_decision()
    }
    invisible()
  }

  # Register the owner so chat input and response handlers can find it.
  set_session_chat_bookmark_info(session, history_owner_key(id), owner)
  lifecycle <- list(
    select = function(payload, request_id) owner$switch_to(payload$id),
    new = function(payload, request_id) owner$new_chat(),
    rename = function(payload, request_id) {
      owner$rename(payload$id, payload$title)
    },
    delete = function(payload, request_id) owner$delete(payload$id)
  )
  message <- list(
    edit = function(payload, request_id) {
      owner$edit(
        payload$index,
        payload$content,
        request_id,
        payload$exchange_id,
        payload$attachments
      )
    },
    resubmit = function(payload, request_id) {
      owner$resubmit(payload$index, payload$kind, request_id)
    },
    navigate = function(payload, request_id) {
      owner$navigate(payload$index, payload$direction, request_id)
    }
  )
  observe_transitions <- function(prefix, actions) {
    lapply(names(actions), function(operation) {
      input_name <- paste0(id, "_", prefix, "_", operation)
      action <- actions[[operation]]
      requests <- if (operation %in% c("edit", "resubmit")) {
        new.env(parent = emptyenv())
      }
      effect <- shiny::observe(
        {
          payload <- session$input[[input_name]]
          hist_v2_run_history_transition(
            id,
            session,
            payload,
            function(request_id) {
              if (!is.null(requests)) {
                if (exists(request_id, requests, inherits = FALSE)) {
                  return(invisible())
                }
                requests[[request_id]] <- TRUE
              }
              action(payload, request_id)
            },
            owner = owner,
            operation = operation,
            require_ready = operation != "delete"
          )
        },
        autoDestroy = FALSE
      )
      shiny::bindEvent(effect, session$input[[input_name]])
    })
  }
  transition_effects <- c(
    observe_transitions("history", lifecycle),
    observe_transitions("message", message)
  )
  # A stopped ordinary response drains inside its ExtendedTask, so the
  # owner describes the cancelled position again once the task is idle.
  if (!is.null(response_hooks$busy)) {
    transition_effects <- c(
      transition_effects,
      list(shiny::observe(
        {
          if (!response_hooks$busy()) {
            shiny::isolate(owner$response_idle())
          }
        },
        label = "history_v2_response_idle",
        autoDestroy = FALSE
      ))
    )
  }

  # Bookmark stamp: when the app saves server bookmarks, stamp this
  # chat's current pointer into each bookmark state's values. `NULL` from
  # `bookmark_pointer()` (no record, no selection, or an isolated view)
  # writes nothing, so an older stamp in a re-used state is left as it was.
  # The attachment-time restore decision reads this key back; the legacy
  # `<id>_history_conversation_id`
  # stamp stays read-only.
  stamp_cancel <- NULL
  if (
    identical(
      shiny::getShinyOption("bookmarkStore", default = "disable"),
      "server"
    )
  ) {
    stamp_cancel <- session$onBookmark(function(state) {
      hist_v2_stamp_bookmark_pointer(owner, stamp_key, state)
    })
  }

  # --- Session end and owner detachment -----------------------------------

  # On session end, save model changes before detaching. Explicit detachment
  # skips this save and only removes the owner and its hooks.
  unregister_end <- session$onSessionEnded(function() {
    on.exit(detach())
    if (!identical(resolve_history_owner(session, id), owner)) {
      return(invisible())
    }
    tryCatch(owner$save_on_disconnect(), error = function(e) {
      rlang::warn("Could not save conversation on disconnect", parent = e)
    })
  })
  # Detach the owner: remove the session association by destroying every
  # observer and lifecycle hook built around the owner, revoke its stream
  # state, and remove the owner registration. Detaching does not stop any
  # background work the provider is still running for this chat.
  detach <- function() {
    unregister_end()
    if (!is.null(stamp_cancel)) {
      stamp_cancel()
    }
    for (effect in transition_effects) {
      effect$destroy()
    }
    if (!is.null(restore_effect)) {
      restore_effect$destroy()
    }
    if (!is.null(scope_observer)) {
      scope_observer$destroy()
    }
    owner$detach()
  }

  # A deferred scope comes from the supplied function, or from the signed-in
  # user or browser token if no function was supplied. The observer checks
  # the result, sets the partition, starts the initial restore decision, and
  # then removes itself.
  resolve_scope <- function() {
    if (is.function(scope)) {
      scope(session)
    } else if (!is.null(session$user)) {
      as.character(session$user)
    } else {
      token <- session$input[[paste0(id, "_history_browser_token")]]
      shiny::req(rlang::is_string(token) && nzchar(token))
      token
    }
  }
  # The synchronous decision can call app code through the settled hook;
  # it must run with the owner registered and ready to detach on error.
  if (scope_is_string) {
    tryCatch(decide_initial(), error = function(e) {
      detach()
      stop(e)
    })
  } else {
    scope_observer <- shiny::observe(
      {
        scope_value <- resolve_scope()
        if (!rlang::is_string(scope_value) || !nzchar(scope_value)) {
          rlang::abort(
            sprintf(
              "The history scope for chat '%s' resolved to an invalid value.",
              id
            ),
            class = "shinychat_error_invalid_input"
          )
        }
        owner$set_partition(scope_value)
        decide_initial()
        scope_observer$destroy()
      },
      label = "history_v2_scope",
      autoDestroy = FALSE
    )
  }
  invisible(NULL)
}


# --- History transition replies -------------------------------------------

hist_v2_reject_transition <- function(reason, parent = NULL) {
  rlang::abort(reason, class = "shinychat_history_rejected", parent = parent)
}


hist_v2_run_history_transition <- function(
  id,
  session,
  payload,
  action,
  owner,
  operation = "edit",
  require_ready = TRUE
) {
  heading <- switch(
    operation,
    navigate = "Could not switch to the saved version",
    select = "Could not open conversation",
    new = "Could not start a new chat",
    rename = "Could not rename conversation",
    delete = "Could not delete conversation",
    resubmit = "Could not retry the saved message",
    "Could not edit the saved message"
  )
  request_id <- if (is.list(payload)) payload[["requestId"]]
  if (
    operation %in%
      c("edit", "resubmit", "navigate") &&
      (!rlang::is_string(request_id) || !nzchar(trimws(request_id)))
  ) {
    return(invisible())
  }
  send <- function(type, ...) {
    if (rlang::is_string(request_id)) {
      tryCatch(
        send_chat_action(
          id,
          list(type = type, requestId = request_id, ...),
          session = session
        ),
        error = function(e) NULL
      )
    }
  }
  on.exit(send("history_transition_complete"), add = TRUE)
  tryCatch(
    {
      # Delete needs a partition but need not wait for the initial restore.
      available <- if (require_ready) {
        owner$ready()
      } else {
        !is.null(owner$partition)
      }
      if (!available) {
        hist_v2_reject_transition("unavailable")
      }
      action(request_id)
    },
    shinychat_history_rejected = function(e) {
      reason <- if (operation == "navigate") {
        "This saved version cannot be shown right now."
      } else if (!operation %in% c("edit", "resubmit")) {
        # A record requiring isolation may still be in use by another session.
        if (identical(e$message, "read_only") && operation == "rename") {
          "This interrupted conversation is read-only, so it cannot be renamed."
        } else if (identical(e$message, "read_only") && operation == "delete") {
          "This interrupted conversation is read-only, so it cannot be deleted."
        } else {
          "This conversation action is unavailable right now. Please try again."
        }
      } else {
        switch(
          e$message,
          target = "This message can no longer be resubmitted.",
          parent = paste(
            "This message cannot be resubmitted because its previous",
            "state checkpoint is unavailable."
          ),
          read_only = "This conversation is read-only, so this message cannot be resubmitted.",
          "This message cannot be resubmitted right now. Please try again."
        )
      }
      send("history_transition_rejected", reason = reason)
      shiny::showNotification(reason, type = "error", session = session)
      rlang::warn(heading, parent = e)
    },
    shinychat_failed_edit_not_saved = function(e) invisible(NULL),
    error = function(e) notify_error(heading, e)
  )
}

# Run one on_save callback, treating a NULL return as "values unchanged"
call_on_save <- function(fn, values) {
  result <- fn(values)
  if (is.null(result)) {
    rlang::warn(
      "An `on_save` callback returned NULL; values are unchanged. Did you forget to return the modified list?"
    )
    return(values)
  }
  result
}

# Pipe a stream's completion through the active history owner.
#
# `chat_append_stream()` calls this for every stream it returns. Without an
# ownership object -- history disabled, or a stream the owner never
# admitted -- the stream value passes through unchanged. With ownership,
# once the stream settles and the ownership is still current, the owner
# captures the completed exchange through `owner$on_response()`; a capture
# failure notifies the user without failing the stream. A stream error
# propagates without capturing or notifying.
#
# The stream's ownership object identifies the owner; `id` and `session`
# are not used to look it up.
chat_history_on_response <- function(
  id,
  stream_promise,
  session = shiny::getDefaultReactiveDomain(),
  ownership = NULL
) {
  if (is.null(ownership)) {
    return(stream_promise)
  }
  owner <- ownership$owner
  if (is.null(owner)) {
    return(stream_promise)
  }

  promises::then(stream_promise, function(value) {
    if (!ownership$current()) {
      return(value)
    }
    tryCatch(
      owner$on_response(ownership),
      error = function(e) {
        notify_error("Could not save conversation", e)
      }
    )
    value
  })
}
