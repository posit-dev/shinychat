# Native v2 exchange-tree history owner.
#
# This owner is booted by public registration (`chat_server()` /
# `chat_enable_history()` in R/chat_history_public.R). It owns one chat's
# transcript capture: admission opens a pending exchange node, response
# completion performs terminal model capture and persists a detached
# plain-list snapshot through the store boundary. One active owner per chat.

history_owner_key <- function(id) {
  paste0(id, ".history-owner")
}

# Resolve the active history owner for a chat: the v2 owner when one is
# booted, NULL otherwise.
resolve_history_owner <- function(session, id) {
  get_session_chat_bookmark_info(session, history_owner_key(id))
}

HistoryOwnerV2 <- R6::R6Class(
  "HistoryOwnerV2",
  public = list(
    partition = NULL,
    record = NULL,
    is_replaying = FALSE,

    initialize = function(
      chat_id,
      client,
      store,
      scope,
      session,
      title = NULL,
      restore_mode = "none",
      awaiting_initial_decision = FALSE,
      max_store_mb = NULL
    ) {
      private$title_option <- title
      private$restore_mode <- restore_mode
      private$awaiting_initial_decision <- awaiting_initial_decision
      private$chat_id <- chat_id
      private$client <- client
      private$metadata_revision <- shiny::reactiveVal(0L)
      private$store <- store
      private$session <- session
      # The partition's chat id is module-namespaced the way v1's
      # controller resolved it, so conversations saved from a module are
      # found after the upgrade. `private$chat_id` stays raw: the wire and
      # userData helpers namespace it themselves. A `NULL` scope
      # defers the partition to `set_partition()` once the scope resolves.
      self$partition <- if (is.null(scope)) {
        NULL
      } else {
        conversation_partition(resolve_id(chat_id, session), scope)
      }
      private$pending_node_id <- NULL
      private$save_callbacks <- list()
      if (
        !is.null(max_store_mb) &&
          (!is.numeric(max_store_mb) ||
            length(max_store_mb) != 1L ||
            is.na(max_store_mb) ||
            max_store_mb <= 0)
      ) {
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

    # One atomic pointer snapshot for a live v2 record: the active
    # conversation and its selected leaf, read together. `NULL` when there
    # is no record, no leaf, or this session is an isolated viewer — an
    # interrupted viewer never stamps a bookmark (stricter than
    # Python at stamp time, identical at settle).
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

    # Settle a minted server bookmark state id: persist it only when
    # the bookmark's pointer is still this session's active record at the
    # same selected leaf, and only from a writable source (an interrupted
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
      self$record@bookmark_state_id <- state_id
      tryCatch(
        private$persist(),
        error = function(e) {
          self$record@bookmark_state_id <- old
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

    # Bookmark state cleanup (E1) hooks here: the function receives each
    # evicted conversation ID, before the record leaves the store.
    set_evict_hook = function(fn) {
      if (!is.null(fn) && !is.function(fn)) {
        rlang::abort(
          "`fn` must be a function of the evicted conversation ID, or NULL.",
          class = "shinychat_error_invalid_input"
        )
      }
      private$evict_hook <- fn
      invisible()
    },

    # The deferred partition: a boot whose scope resolves later
    # constructs the owner with `scope = NULL` and no partition. Exactly
    # one `set_partition()` installs it, once the scope is known; a second
    # call is a caller error.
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

    # Closed until the partition is known and the initial decision has
    # finished (Python `require_admission`).
    ready = function() {
      !private$awaiting_initial_decision && !is.null(self$partition)
    },

    # The settled hook reports the initial restore decision (TRUE
    # only when a conversation was restored) and every later reset to an
    # empty chat. The initial report is latched, so a hook registered
    # after the boot -- as `chat_server()` will -- still receives it.
    set_settled_hook = function(fn) {
      if (!is.null(fn) && !is.function(fn)) {
        rlang::abort(
          "`fn` must be a function of the settled (restored) state, or NULL.",
          class = "shinychat_error_invalid_input"
        )
      }
      private$settled_hook <- fn
      private$deliver_settled_initial()
      invisible()
    },

    finish_initial_decision = function() {
      private$awaiting_initial_decision <- FALSE
      # The single end of the initial decision (Python `finish_initial`):
      # exactly one report, TRUE only when a conversation was restored. A
      # reset during the decision (a failed-restore recovery) has already
      # been absorbed: `settled_initial` is still NULL, so only this
      # report fires.
      if (is.null(private$settled_initial)) {
        private$settled_initial <- !is.null(self$record)
        private$settled_delivered <- FALSE
        private$deliver_settled_initial()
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

    save_on_disconnect = function() private$save_live_model(),

    save = function() {
      record <- self$record
      if (
        is.null(record) ||
          self$is_replaying ||
          !private$model_attached ||
          !private$source_writable() ||
          !is.null(private$restriction) ||
          !is.null(private$restore_operation) ||
          !is.null(private$pending_node_id) ||
          identical(record@nodes[[record@active_leaf]]@status, "pending") ||
          !identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
      ) {
        return(invisible(FALSE))
      }
      captured <- private$capture_live_model(record)
      captured <- private$capture_values(captured, captured@active_leaf)
      private$persist(captured)
      self$record <- captured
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
      raw <- private$read_raw(id)
      if (is.null(raw)) {
        rlang::abort("Conversation to restore was not found.")
      }
      self$save_on_disconnect()
      self$restore(id, raw)
      # Bookmark mode's address-bar table: the in-session switch
      # soft-updates the address bar to the restored conversation's stored
      # state id -- `NULL` when it has none, which clears any stale
      # `?_state_id_` query. `restore()` aborts before this on failure, so
      # a failed switch sends nothing here.
      if (private$bookmark_mode()) {
        state_id <- self$record@bookmark_state_id
        private$send_navigate(
          if (!is.null(state_id)) paste0("?_state_id_=", state_id),
          id
        )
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

    # The boot bookmark handler's recovery from a restore that failed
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
      # The record is read before it leaves the store: the removed
      # conversation's server bookmark state directory is orphaned once
      # the record is gone, so it is cleaned up here (E1; an unreadable
      # record cleans nothing, and the delete itself proceeds).
      raw <- tryCatch(private$read_raw(id), error = function(e) NULL)
      # An unresolved source may still belong to a producer elsewhere, so it
      # is never removed from here (administrative removal is separate). The
      # stored copy decides even for the active record: this session's view
      # may be healthy while another tab's producer left the stored leaf
      # unresolved, and that producer's next write would resurrect it.
      if (!private$source_writable() || private$stored_unresolved(id, raw)) {
        v2_reject_transition("read_only")
      }
      private$store$delete(self$partition, id)
      state_id <- if (!is.null(raw)) raw$bookmark_state_id
      if (!is.null(state_id)) {
        delete_bookmark_state(state_id)
      }
      if (identical(id, shiny::isolate(self$conversation_id()))) {
        private$reset_chat()
      } else {
        private$send_navigation_update()
      }
      invisible()
    },

    rename = function(id, title) {
      # Python's rename joins title.split() -- every Unicode whitespace
      # character, not [[:space:]] -- and cuts flat at MAX_TITLE_LEN;
      # normalize_title() is that exact collapse, with the no-words-left
      # case mapped to NULL (Python's early `return`).
      title <- normalize_title(title)
      if (!is.null(title)) {
        private$write_title(id, title, "user")
      }
      invisible()
    },

    restore = function(id, raw = private$read_raw(id), node_id = NULL) {
      if (is.null(raw)) {
        rlang::abort("Conversation to restore was not found.")
      }
      record <- v2_record_from_list(raw)
      # An unresolved record is shown through an in-memory view at its
      # coherent leaf and is never written back (see `source_writable()`).
      interrupted <- v2_unresolved_record(record)
      if (interrupted) {
        record <- v2_isolated_view(record)
      }
      # The leaf as stored, remembered before a bookmark pointer
      # selects a sibling: a restore that only re-selects it persists
      # nothing, and an isolated view of a differing node never persists
      # at all.
      stored_leaf <- record@active_leaf
      if (!is.null(node_id)) {
        node <- record@nodes[[node_id]]
        if (is.null(node) || !v2_node_is_position(node)) {
          rlang::abort(
            paste0(
              "The saved conversation position '",
              node_id,
              "' does not exist or is not a restorable position."
            ),
            class = "shinychat_error_invalid_record"
          )
        }
        record <- v2_set_active_leaf(record, node_id)
      }
      leaf <- record@nodes[[record@active_leaf]]
      # An entry this client cannot apply refuses before anything is mutated.
      v2_check_known_state_entries(record, record@active_leaf, "restore")
      values <- v2_resolve_values(record)
      # Malformed state aborts here, before anything is mutated; only
      # well-formed context the live client cannot rebuild is unavailable.
      unavailable <- private$model_context_cause(record, record@active_leaf)
      prompt <- v2_resolve_system_prompt(record)

      self$is_replaying <- TRUE
      on.exit(self$is_replaying <- FALSE, add = TRUE)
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
      private$pending_node_id <- NULL
      private$restriction <- NULL
      if (interrupted) {
        private$mark_restriction("interrupted")
      }
      if (!is.null(unavailable)) {
        private$mark_restriction("model_unavailable")
        # Developer-facing only (after the restore is complete); the client
        # learns `model_unavailable` through the navigation update.
        on.exit(
          rlang::warn(paste0(
            "Chat history restored a conversation read-only: its saved model ",
            "context is unavailable (",
            unavailable,
            "). The conversation can be viewed but not continued."
          )),
          add = TRUE
        )
      }
      # A queued restore belongs to the record it replaced. A not-sent
      # selection installs none of its own, so drop it before describing
      # the new selection.
      private$restore_operation <- NULL

      private$replay_display(record)
      private$send_metadata()
      private$model_attached <- is.null(unavailable)
      private$send_navigation_update()
      # The restore succeeded: publish the bookmark pointer's selection
      # when it moved the stored leaf. An isolated view never gets
      # here — `source_writable()` is FALSE for it — so a viewer's source
      # record stays untouched.
      if (
        !is.null(node_id) &&
          !identical(node_id, stored_leaf) &&
          private$source_writable()
      ) {
        private$persist(record)
      }
      if (v2_node_not_sent(leaf)) {
        return(invisible())
      }
      operation <- new.env(parent = emptyenv())
      operation$record_id <- record@id
      private$restore_operation <- operation
      private$session$onFlushed(
        function() {
          private$dispatch_restore(values, operation)
        },
        once = TRUE
      )
      invisible()
    },

    # The boot-time bookmark restore: a parsed bookmark pointer
    # names the conversation to open and the node to select. A legacy v1
    # stamp carries no node, so restore() opens the stored active leaf (a
    # v1 record is imported on read, never a silent no-restore) -- which
    # for an interrupted record is its isolated view's coherent leaf;
    # passing the stored leaf through would name the dropped unresolved
    # node and fail instead of opening the read-only view. A missing
    # conversation aborts here; every other failure mode aborts inside
    # restore(), so the boot caller converts any error into one
    # notification and an empty chat -- never a fallback to the
    # browser/url inputs.
    restore_pointer = function(conversation_id, node_id = NULL) {
      raw <- private$read_raw(conversation_id)
      if (is.null(raw)) {
        rlang::abort("Bookmark conversation is unavailable.")
      }
      self$restore(conversation_id, raw, node_id)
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

    set_response_starter = function(start, busy, on_commit) {
      private$response_starter <- start
      private$response_busy <- busy
      private$response_commit <- on_commit
      # A failed row restored at startup was described before Retry could
      # start a response, so describe it again now that it can.
      private$describe_failed_rows()
      # Retry is offered only while no response is running, and a failure is
      # concluded inside the response that failed. Describe the failed rows
      # again when the producer goes idle. Settlement describes them itself,
      # and this observer must not depend on the metadata revision: a bump
      # while the response is concluding would request a flush early enough
      # to settle the checkpoint before a queued client swap has run.
      shiny::observe(
        {
          if (!isTRUE(busy())) {
            shiny::isolate(
              if (private$has_failed_row()) private$send_metadata()
            )
          }
        },
        label = "history_v2_failed_rows",
        domain = private$session
      )
      invisible(NULL)
    },

    navigate = function(index, direction, request_id) {
      record <- self$record
      if (
        is.null(record) ||
          self$is_replaying ||
          private$settlement_pending ||
          private$editing ||
          !is.null(private$restore_operation) ||
          !is.null(private$pending_node_id) ||
          !is.null(private$ui_stream) ||
          (!is.null(private$response_busy) && private$response_busy())
      ) {
        v2_reject_transition("unavailable")
      }
      if (!rlang::is_string(direction) || !direction %in% c("prev", "next")) {
        v2_reject_transition("target")
      }
      offset <- 0L
      destination <- NULL
      for (id in v2_path_node_ids(record)) {
        node <- record@nodes[[id]]
        if (!is.null(node@input) && isTRUE(index == offset)) {
          siblings <- v2_checkpoint_siblings(record, id)
          position <- match(id, names(siblings))
          next_position <- position + if (direction == "prev") -1L else 1L
          if (
            isTRUE(next_position >= 1L && next_position <= length(siblings))
          ) {
            destination <- siblings[[next_position]]
          }
          break
        }
        offset <- offset + length(node@messages)
      }
      if (is.null(destination)) {
        v2_reject_transition("target")
      }
      not_sent <- v2_node_not_sent(record@nodes[[destination]])
      unavailable <- NULL
      # Unknown state aborts first, like malformed state below: neither is a
      # refusal, so both reach the generic transition failure.
      v2_check_known_state_entries(record, destination, "rewind")
      # Malformed state and capture failures abort here, before any
      # mutation, and propagate to the generic transition failure rather
      # than a refusal.
      if (!not_sent) {
        # Classify before any mutation: malformed state aborts, and
        # well-formed context the live client cannot rebuild leaves the
        # target browsable but display-only for the model.
        unavailable <- private$model_context_cause(record, destination)
        values <- v2_resolve_values(record, destination)
        # The live model is untrusted after a restriction or a display-only
        # visit to a not-sent leaf, so recovery applies the target's whole
        # prompt instead of a delta against the selected leaf.
        prompt <- if (
          is.null(private$restriction) && !private$selected_not_sent()
        ) {
          private$rewind_prompt(record, destination)
        } else {
          v2_resolve_system_prompt(record, destination) %||% ""
        }
      }
      # The outgoing capture precedes any marking: a restriction
      # suppresses it.
      if (private$model_attached && private$can_capture_outgoing()) {
        record <- private$capture_live_model(record)
      }
      record <- v2_set_active_leaf(record, destination)
      # A restriction that browsing cannot resolve (`interrupted`) leaves the
      # model alone and writes nothing; the selection stays in memory.
      display_only <- not_sent ||
        !is.null(unavailable) ||
        !private$restriction_resolvable()
      self$is_replaying <- TRUE
      on.exit(self$is_replaying <- FALSE)
      # Whether the live model or app state has been touched, so that a
      # failure restricts the view.
      touched <- FALSE
      tryCatch(
        {
          if (display_only) {
            # Nothing is applied to the model, so persist first: a failed put
            # leaves the display and the record on the outgoing leaf.
            if (private$source_writable()) {
              private$persist(record)
            }
            self$record <- record
            private$replay_display(record)
            if (!is.null(unavailable)) {
              private$mark_restriction("model_unavailable")
              touched <- TRUE
            }
          } else {
            touched <- TRUE
            private$apply_model(record, destination, prompt)
            private$replay_display(record)
            private$persist(record)
            self$record <- record
          }
          if (!not_sent) {
            # Values apply to the app even when the model does not.
            if (!is.null(unavailable)) {
              private$model_attached <- FALSE
            } else if (!display_only) {
              private$model_attached <- TRUE
            }
            touched <- TRUE
            shiny::withReactiveDomain(
              private$session,
              shiny::isolate({
                for (fn in private$restore_callbacks) {
                  fn(v2_json_roundtrip(values))
                }
              })
            )
          }
          if (!display_only) {
            private$finish_recovery()
          }
        },
        error = function(e) {
          # A display-only visit that applied nothing cannot restrict.
          if (touched) {
            private$mark_restriction("app_restore_failed")
          }
          private$send_metadata()
          private$send_navigation_update()
          stop(e)
        }
      )
      private$send_metadata()
      private$send_navigation_update()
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
      located <- private$locate_input(record, index)
      target <- located$target
      # The shared edit transport sends an index, but no exchange ID.
      if (
        is.null(target) ||
          (!is.null(exchange_id) && !identical(target, exchange_id)) ||
          !rlang::is_string(content) ||
          (!nzchar(trimws(content)) && !length(attachments))
      ) {
        v2_reject_transition("target")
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

    # Retry the selected not-sent leaf or any failed row on the active path:
    # a new sibling built from its stored input. Only `kind = "retry"` is
    # accepted; regenerate (no client sends it) and cancelled rows (Stop
    # discards) stay refused.
    resubmit = function(index, kind, request_id) {
      record <- self$record
      private$check_resubmit_gate(record, index, kind)
      if (!identical(kind, "retry")) {
        v2_reject_transition("target")
      }
      target <- private$locate_input(record, index)$target
      if (
        is.null(target) ||
          !(private$retry_target(record, target))
      ) {
        v2_reject_transition("target")
      }
      input <- record@nodes[[target]]@input
      segments <- vapply(
        input@segments,
        function(segment) as.character(segment[["content"]] %||% ""),
        character(1)
      )
      content <- paste(segments, collapse = "\n")
      attachments <- input@attachments
      if (!nzchar(trimws(content)) && !length(attachments)) {
        v2_reject_transition("target")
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

    # Correlated handlers call this before publishing input to the app.
    on_user_input = function(
      user_input,
      on_commit = function() NULL,
      source = "input",
      attachments = NULL
    ) {
      if (self$is_replaying) {
        return(invisible(FALSE))
      }
      if (!private$source_writable()) {
        rlang::abort(
          "Cannot continue an interrupted conversation. Start a new chat instead."
        )
      }
      if (
        !is.null(private$restore_operation) || !is.null(private$restriction)
      ) {
        rlang::abort("Cannot continue before app values are restored.")
      }
      if (private$awaiting_initial_decision) {
        rlang::abort("Cannot send a message before history initialization.")
      }
      text <- v2_input_text(user_input)
      record <- self$record
      if (!private$continuation_allowed()) {
        rlang::abort(
          "Cannot continue from an exchange without a valid checkpoint."
        )
      }
      created <- is.null(record)
      if (is.null(record)) {
        record <- new_v2_record(
          title = v2_fallback_title(text),
          client_info = get_client_info(private$client)
        )
      }
      capture_error <- NULL
      # The first accepted input defines the starting frame, wherever it
      # attaches: standalone UI shown before it can already have moved the
      # selected leaf off the root, and an inputless position is not an
      # accepted exchange (Python `is_first_input`). The frame lands on the
      # position the input attaches to, so the new exchange inherits the
      # live model/app state instead of a stale root frame.
      start_id <- record@active_leaf
      capture_start <- !any(vapply(
        record@nodes,
        function(node) !is.null(node@input),
        logical(1)
      )) &&
        identical(record@nodes[[start_id]]@checkpoint, "valid")
      # A record that standalone UI created is still titled with the
      # placeholder; the first typed message names it like any other chat.
      if (
        capture_start &&
          !created &&
          is.null(record@title_source) &&
          identical(record@title, V2_PLACEHOLDER_TITLE)
      ) {
        record@title <- v2_fallback_title(text)
      }
      if (capture_start) {
        frame <- tryCatch(
          {
            captured <- private$capture_starting_state(record, start_id)
            v2_detach_record(captured)
            captured
          },
          error = identity
        )
        if (inherits(frame, "shinychat_history_preservation_failed")) {
          stop(frame)
        }
        if (inherits(frame, "error")) {
          if (is.null(record@nodes[[start_id]]@state[["shinychat:turns"]])) {
            record@nodes[[start_id]]@checkpoint <- "invalid"
          }
          capture_error <- frame
        } else {
          record <- frame
        }
      }

      input_message <- new_v2_stored_message(
        role = "user",
        segments = list(list(content = text, content_type = "markdown")),
        attachments = attachments
      )
      record <- v2_open_exchange(record, input = input_message)
      first <- capture_start
      if (!first) {
        record <- tryCatch(
          {
            captured <- private$capture_values(record, record@active_leaf)
            v2_detach_record(captured)
            captured
          },
          error = function(e) {
            capture_error <<- e
            record
          }
        )
      }
      snapshot <- v2_detach_record(record)

      admission_turns <- length(get_turns_recorded(private$client))
      self$record <- record
      private$invalidate_metadata()
      private$pending_node_id <- record@active_leaf
      private$pending_ui <- NULL
      private$revoke_stream()
      private$pending_input_source <- source
      private$admission_client <- private$client
      private$admission_turns <- admission_turns
      on_commit()
      private$store$put(self$partition, snapshot)
      private$published()
      # Python announces a newly created conversation as soon as it is
      # stored (`accepted_input`: `persist_record_locked()` then
      # `if created: send_history_update()`), so a reload during the first
      # response can already reopen it. A failed `put()` throws above, before
      # this line: the terminal capture's `send_navigation_update()` announces
      # the id once the store accepts a write again.
      if (created) {
        # Best-effort: the announcement reads the store's list(), and a
        # failure there must not misreport a save that succeeded (the
        # terminal capture announces the id anyway). In url restore mode
        # the announcement sends `history_navigate` before it reads
        # `list()`, so the address bar can already name the new
        # conversation when a failed `list()` leaves the client's history
        # store stale; the terminal capture re-announces and self-heals.
        # Reordering the two sends is url-mode navigation semantics, which
        # are out of scope here.
        tryCatch(
          private$send_navigation_update(),
          error = function(e) {
            rlang::warn("Could not announce the new conversation", parent = e)
          }
        )
      }
      if (!is.null(capture_error)) {
        notify_error(
          if (first) {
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
    on_response = function(ownership, slash_messages = NULL) {
      if (self$is_replaying) {
        return(invisible())
      }
      node_id <- private$pending_node_id
      if (is.null(node_id) || is.null(self$record)) {
        # Nothing admitted is awaiting this response: replayed or stale
        # completions must not manufacture exchanges or reopen a completed
        # one.
        return(invisible())
      }
      node <- self$record@nodes[[node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        private$pending_node_id <- NULL
        return(invisible())
      }
      private$conclude_exchange(
        node_id,
        "ok",
        NULL,
        ownership$client,
        ownership$display_parent_turns,
        slash_messages,
        ownership
      )
    },

    # A provider or handler failure is an accepted exchange: it records the
    # same terminal model-only capture as a success, with the user's input as
    # its only display and one projected error. `error` names the phase
    # (`V2_ERROR_*`; any other text projects to the generic message). Without
    # an `ownership` the failure came from the handler or the staged starter
    # and the live client is the one that ran.
    on_response_error = function(
      error = V2_ERROR_GENERIC,
      slash_messages = NULL,
      ownership = NULL
    ) {
      node_id <- private$pending_node_id
      if (is.null(node_id) || is.null(self$record)) {
        return(invisible())
      }
      node <- self$record@nodes[[node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        private$pending_node_id <- NULL
        return(invisible())
      }
      client <- if (is.null(ownership)) private$client else ownership$client
      private$conclude_exchange(
        node_id,
        "error",
        error,
        client,
        if (is.null(ownership)) {
          private$admitted_parent_turns(client)
        } else {
          ownership$display_parent_turns
        },
        slash_messages,
        ownership
      )
    },

    defer_slash_client_swap = function(swap) {
      identity <- private$stream_identity
      if (
        is.null(identity) ||
          is.null(private$pending_node_id) ||
          !identical(private$pending_input_source, "slash")
      ) {
        return(FALSE)
      }
      # The producer, not the app's ordinary append task, owns this request.
      identity$swap <- swap
      TRUE
    },

    bind_stream = function(client, source = "input") {
      node_id <- private$pending_node_id
      if (
        is.null(node_id) ||
          !identical(client, private$client) ||
          !identical(source, private$pending_input_source) ||
          !is.null(private$stream_identity)
      ) {
        return(NULL)
      }
      identity <- new.env(parent = emptyenv())
      private$stream_identity <- identity
      # A slash handler that displayed messages and then claims a stream for
      # its reply hands those messages (after the echoed command) to the
      # claimed exchange as out-of-band UI: the stream's terminal capture
      # derives its display from model turns and would otherwise drop them.
      display <- private$slash_display
      if (
        identical(source, "slash") &&
          !is.null(display) &&
          display$current() &&
          length(display$messages) > 1L
      ) {
        private$pending_ui <- list(
          record_id = self$record@id,
          node_id = node_id,
          messages = display$messages[-1L]
        )
      }
      current <- function() {
        identical(private$pending_node_id, node_id) &&
          identical(private$stream_identity, identity) &&
          identical(
            resolve_history_owner(private$session, private$chat_id),
            self
          ) &&
          !private$session$isClosed()
      }
      list(
        client = client,
        display_parent_turns = private$admitted_parent_turns(client),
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
        # outright (`V2_ERROR_STREAM_START`) from one that failed after
        # delivering content (`V2_ERROR_STREAM_TERMINAL`). `open` cannot:
        # the display stream is opened before the provider is first read.
        note_chunk = function() identity$chunked <- TRUE,
        streamed = function() isTRUE(identity$chunked),
        finish = function() {
          # Called by the terminal response path, after capture/publication
          # has run. Stop, teardown and later admissions revoke this receipt.
          swap <- identity$swap
          identity$swap <- NULL
          if (!current()) {
            return(invisible())
          }
          private$pending_node_id <- NULL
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
      node_id <- private$pending_node_id
      # A synchronous handler can replace the live client without replacing
      # the admitted dispatch. A claimed stream still binds its own client.
      current <- function() {
        !is.null(self$record) &&
          identical(self$record@id, record_id) &&
          identical(private$pending_node_id, node_id) &&
          identical(private$pending_input_source, "slash") &&
          identical(
            resolve_history_owner(private$session, private$chat_id),
            self
          ) &&
          !private$session$isClosed()
      }
      input <- self$record@nodes[[node_id]]@input
      display <- new.env(parent = emptyenv())
      display$identity <- new.env(parent = emptyenv())
      display$current <- current
      display$messages <- list(new_v2_captured_message("user", input@segments))
      # Capture display messages only within the synchronous handler call.
      previous <- private$slash_display
      private$slash_display <- display
      outcome <- tryCatch(invoke(), finally = private$slash_display <- previous)
      if (!current()) {
        return(outcome$error)
      }
      error <- outcome$error
      result <- outcome$value
      tryCatch(
        {
          if (!is.null(error)) {
            content <- sanitized_chat_error(error)
            private$end_open_stream(content)
            self$on_response_error(
              V2_ERROR_GENERIC,
              slash_messages = if (is.null(private$stream_identity)) {
                display$messages
              }
            )
          } else if (
            !isTRUE(display$deferred) &&
              !inherits(result, "coro_generator_instance") &&
              (!promises::is.promising(result) ||
                identical(
                  attr(result, "shinychat_slash_display"),
                  display$identity
                ))
          ) {
            ownership <- self$bind_stream(private$client, source = "slash")
            if (!is.null(ownership)) {
              self$on_response(ownership, slash_messages = display$messages)
            }
          }
        },
        error = function(e) notify_error("Could not save conversation", e)
      )
      error
    },

    append_slash_display = function(response, role, icon) {
      display <- private$slash_display
      if (
        is.null(display) ||
          !display$current() ||
          !is.null(private$stream_identity)
      ) {
        return(NULL)
      }
      if (
        inherits(response, "coro_generator_instance") ||
          promises::is.promising(response)
      ) {
        display$deferred <- TRUE
        return(NULL)
      }
      captured <- private$emit_complete_message(response, role, icon)
      display$messages <- c(display$messages, list(captured))
      result <- private$completed_append(response)
      # Preserve append()'s promise return without treating completed display as model work.
      attr(result, "shinychat_slash_display") <- display$identity
      result
    },

    # Capture-only entry point for a complete message the app appends to a
    # chat whose ordinary exchange is open but whose reply has not started
    # streaming (a side-channel notice). It displays the message and holds it
    # in memory as the exchange's out-of-band UI; `capture_terminal_model()`
    # places it between the accepted input and the reply. It is not an
    # ownership receipt: it never binds a stream, reserves the display, or
    # touches the exchange's status, checkpoint, or stored record, and
    # `NULL` hands any other append (a stream, a promise, or no open exchange)
    # to the ordinary `chat_append_stream()` path. The caller has already
    # checked that no stream holds the display.
    append_pending_ui = function(response, role, icon) {
      if (
        !private$accepts_pending_ui() ||
          inherits(response, "coro_generator_instance") ||
          promises::is.promising(response)
      ) {
        return(NULL)
      }
      # Content the live conversion rejects is left to the ordinary append,
      # which reports it the way every other failed append is reported.
      captured <- tryCatch(
        private$emit_complete_message(response, role, icon),
        error = function(e) NULL
      )
      if (is.null(captured)) {
        return(NULL)
      }
      node_id <- private$pending_node_id
      private$pending_ui <- list(
        record_id = self$record@id,
        node_id = node_id,
        messages = c(private$pending_ui_for(node_id), list(captured))
      )
      private$completed_append(response)
    },

    # Capture-only entry point for a complete message appended while no
    # exchange is open: standalone UI, or UI after a response concluded. It
    # displays the message and records it as a real inputless position (the
    # fresh record's root, else an inputless child of the selected leaf)
    # without ever becoming accepted input. An assistant message captures the
    # live model context and settles like a response; a programmatic user
    # message is generic UI that adds no model turn and inherits state. `NULL`
    # hands any other append (a stream, a promise, an open exchange, or a view
    # that must not record) to the ordinary display-only path.
    append_inputless_ui = function(response, role, icon) {
      if (
        !private$accepts_inputless_ui() ||
          inherits(response, "coro_generator_instance") ||
          promises::is.promising(response)
      ) {
        return(NULL)
      }
      captured <- tryCatch(
        private$emit_complete_message(response, role, icon),
        error = function(e) NULL
      )
      if (is.null(captured)) {
        return(NULL)
      }
      # The message is already displayed; a save failure is reported, never
      # raised into the app's append.
      tryCatch(
        private$record_inputless_ui(captured),
        error = function(e) notify_error("Could not save conversation", e)
      )
      private$completed_append(response)
    },

    # Association for a stream appended outside any exchange's own response
    # (an app's `chat_append()` of a generator or promise). The stream is
    # standalone UI, associated with the position it occupies, and nothing it
    # displays is stored until it ends: a chunk never writes the store, and
    # the node a non-root stream opens persists only as an unresolved marker
    # with no messages. Returns `NULL` when the append must stay display-only
    # (a view that must not record, or the window after an exchange's reply
    # has streamed); otherwise a handle with `update(delta)`, `note_chunk()`
    # and an idempotent `finish(status)`. `start` is the stream's start-chunk
    # payload. The association is not an ownership receipt and does not touch
    # the display reservation, which `chat_append_stream()` owns.
    #
    # - Into an open exchange before its reply streams, the finished message is
    #   out-of-band UI for that exchange (as `append_pending_ui()`) and never
    #   concludes it.
    # - With no exchange open, it occupies an inputless position: the fresh
    #   record's root (not published while it streams, as in Python) or a
    #   pending child of the selected leaf.
    begin_ui_stream = function(role, start = NULL) {
      kind <- private$ui_stream_kind()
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
        !is.null(private$pending_node_id)
    },

    # Divergence from Python: R models cancellation as record state -- the
    # open stream ends (`end_open_stream()`) and the stream identity is
    # revoked (`revoke_stream()`) -- instead of propagating a
    # `CancelledError`; there is no cancellation exception to pass through.
    cancel_stream = function() {
      private$end_open_stream()
      private$revoke_stream()
      private$pending_node_id <- NULL
      invisible()
    },

    cancel = function() {
      private$restore_operation <- NULL
      private$ui_stream <- NULL
      private$revoke_stream()
      if (
        identical(resolve_history_owner(private$session, private$chat_id), self)
      ) {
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
    client = NULL,
    # A synced swap carries lineage forward; only restore or capture starts it.
    model_attached = FALSE,
    store = NULL,
    session = NULL,
    max_store_bytes = NULL,
    evict_hook = NULL,
    metadata_revision = NULL,
    title_option = NULL,
    restore_mode = NULL,
    awaiting_initial_decision = FALSE,
    settled_hook = NULL,
    settled_initial = NULL,
    settled_delivered = FALSE,
    lossy_import_warned = character(0),

    # Out-of-band UI held for the open exchange, never part of a stored
    # snapshot: `list(record_id, node_id, messages)`, replaced by the next
    # admission and cleared when the exchange concludes.
    pending_ui = NULL,

    # The standalone UI stream being displayed, if any: the position it
    # occupies and its working message (never part of a stored snapshot).
    # Separate from `stream_identity`, which belongs to an exchange's reply.
    ui_stream = NULL,

    pending_ui_current = function() {
      pending <- private$pending_ui
      !is.null(pending) &&
        !is.null(self$record) &&
        identical(pending$record_id, self$record@id) &&
        identical(pending$node_id, private$pending_node_id)
    },

    pending_ui_for = function(node_id) {
      if (
        private$pending_ui_current() &&
          identical(private$pending_ui$node_id, node_id)
      ) {
        private$pending_ui$messages
      }
    },

    # The reply has not started streaming: the exchange is open and either no
    # stream is bound to it or the bound one has not opened the display. A
    # stream that has opened and then finished holds the exchange only until
    # its terminal capture, so it no longer admits UI either.
    accepts_pending_ui = function() {
      node_id <- private$pending_node_id
      if (
        self$is_replaying ||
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

    # No exchange is open and the view may record: standalone UI is retained
    # as an inputless position. Everything else is display-only (Python's
    # `continuation_allowed`, stricter here because R also needs the selected
    # leaf's model context to be a usable checkpoint). A finished `candidate`
    # leaf still awaits settlement and is invalidated by the move; an
    # unfinished, invalid or not-sent leaf is never a parent.
    accepts_inputless_ui = function() {
      if (
        self$is_replaying ||
          !self$ready() ||
          !is.null(private$pending_node_id) ||
          !private$source_writable() ||
          !is.null(private$restriction) ||
          !is.null(private$restore_operation) ||
          private$editing ||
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
        !v2_node_not_sent(leaf)
    },

    # Write one completed standalone message as a durable inputless position:
    # open it (a new record's root, else a child of the selected leaf), retain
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
    # root, else a pending child of the selected leaf. Returns the record and
    # the node without storing either, so a failure leaves nothing behind.
    open_inputless_position = function() {
      record <- self$record
      if (is.null(record)) {
        record <- new_v2_record(
          title = V2_PLACEHOLDER_TITLE,
          client_info = get_client_info(private$client)
        )
        node_id <- v2_root_id(record)
      } else {
        # A finished candidate predecessor never gets its settlement: the
        # selected leaf moves off it, and `settle_response()` only settles a
        # candidate.
        previous <- record@active_leaf
        if (identical(record@nodes[[previous]]@checkpoint, "candidate")) {
          record@nodes[[previous]]@checkpoint <- "invalid"
        }
        record <- v2_open_inputless_exchange(record)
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
      assistant <- identical(role, "assistant")
      node <- record@nodes[[node_id]]
      node@messages <- c(node@messages, messages)
      record@nodes[[node_id]] <- node
      record <- v2_finish_exchange(record, node_id, status, error)
      record@nodes[[node_id]]@checkpoint <- "valid"
      record@updated_at <- utcnow_iso()

      capture_error <- NULL
      settle <- FALSE
      if (assistant) {
        frame <- tryCatch(
          {
            captured <- private$capture_inputless_model(record, node_id)
            v2_detach_record(captured)
            captured
          },
          error = identity
        )
        if (inherits(frame, "error")) {
          # The display is retained, but nothing restorable was captured.
          capture_error <- frame
          record@nodes[[node_id]]@checkpoint <- "invalid"
        } else {
          record <- frame
          settle <- length(private$save_callbacks) > 0L
          if (settle) {
            record@nodes[[node_id]]@checkpoint <- "candidate"
          }
        }
        if (!settle) {
          record@response_count <- record@response_count + 1L
        }
      }
      self$record <- record
      if (assistant) {
        private$model_attached <- is.null(capture_error)
      }
      if (settle) {
        private$schedule_settlement(node_id, record@id, request_flush = TRUE)
      }
      tryCatch(
        private$send_metadata(),
        error = function(e) {
          rlang::warn("Could not describe the appended message", parent = e)
        }
      )
      private$persist()
      tryCatch(
        private$send_navigation_update(),
        error = function(e) {
          rlang::warn("Could not announce the appended message", parent = e)
        }
      )
      if (identical(record@nodes[[node_id]]@checkpoint, "valid")) {
        private$mint_bookmark()
      }
      if (!is.null(capture_error)) {
        notify_error(
          "Could not capture conversation state for the appended message",
          capture_error
        )
      }
      invisible()
    },

    # Where a stream that no exchange owns would be captured: into the open
    # exchange before its reply streams, or as an inputless position. `NULL`
    # keeps it display-only. A slash handler's own appends are shown, not
    # captured, here.
    ui_stream_kind = function() {
      if (!is.null(private$slash_display)) {
        return(NULL)
      }
      if (private$accepts_pending_ui()) {
        return("pending")
      }
      if (private$accepts_inputless_ui()) {
        return("inputless")
      }
      NULL
    },

    # Associate `state` with its position. An inputless stream opens its node
    # now: a non-root child is persisted as an unresolved marker (a pending
    # node never carries messages), a fresh root is only held in memory and
    # blocks input until it concludes. A failed marker write is reported and
    # the stream goes on; the terminal write retries it.
    open_ui_stream = function(state) {
      if (identical(state$kind, "pending")) {
        state$record_id <- self$record@id
        state$node_id <- private$pending_node_id
        private$ui_stream <- state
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
      private$ui_stream <- state
      if (persist_marker) {
        tryCatch(
          private$persist(),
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

    # The working message as stored, or `NULL` when the stream displayed
    # nothing that could be restored.
    ui_stream_message = function(state) {
      shown <- vapply(
        state$segments,
        function(seg) "type" %in% names(seg) || nzchar(seg$content),
        logical(1)
      )
      if (!any(shown)) {
        return(NULL)
      }
      new_v2_captured_message(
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
          self$is_replaying ||
          private$session$isClosed() ||
          !private$source_writable() ||
          !identical(
            resolve_history_owner(private$session, private$chat_id),
            self
          )
      ) {
        return(FALSE)
      }
      node <- record@nodes[[state$node_id]]
      if (is.null(node) || !identical(node@status, "pending")) {
        return(FALSE)
      }
      if (identical(state$kind, "pending")) {
        identical(private$pending_node_id, state$node_id)
      } else {
        identical(record@active_leaf, state$node_id) &&
          is.null(private$pending_node_id)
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
        if (identical(private$ui_stream, state)) {
          private$ui_stream <- NULL
        }
      )
      if (!private$ui_stream_current(state)) {
        return(invisible())
      }
      message <- private$ui_stream_message(state)
      error <- if (identical(status, "error")) {
        if (state$chunked) V2_ERROR_STREAM_TERMINAL else V2_ERROR_STREAM_START
      }
      tryCatch(
        if (identical(state$kind, "pending")) {
          if (!is.null(message)) {
            private$pending_ui <- list(
              record_id = state$record_id,
              node_id = state$node_id,
              messages = c(
                private$pending_ui_for(state$node_id),
                list(message)
              )
            )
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

    # Model-only capture for an inputless assistant position: the live
    # context against the parent's recorded one (an exact-prefix delta, empty
    # when the UI added no turns; a snapshot at the root or after an invalid
    # parent) and the live system prompt.
    capture_inputless_model = function(record, node_id) {
      parent_id <- record@nodes[[node_id]]@parent_id
      turns <- as.list(get_turns_recorded(private$client))
      baseline <- if (
        !is.null(parent_id) &&
          identical(record@nodes[[parent_id]]@checkpoint, "valid")
      ) {
        v2_recorded_turns_baseline(record, parent_id)
      }
      record <- v2_set_state_entry(
        record,
        node_id,
        v2_turns_entry_for(baseline, turns)
      )
      private$capture_prompt(
        record,
        node_id,
        parent_id %||% node_id,
        private$client
      )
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
      new_v2_captured_message(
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

    check_lifecycle = function() {
      if (
        self$is_replaying ||
          private$editing ||
          private$settlement_pending ||
          !is.null(private$restore_operation) ||
          !is.null(private$pending_node_id) ||
          !is.null(private$ui_stream) ||
          (!is.null(private$response_busy) && private$response_busy())
      ) {
        v2_reject_transition("unavailable")
      }
    },

    # Deliver the latched initial settled report exactly once: it
    # stays latched while no hook is registered -- the hook is usually set
    # after the boot, by `chat_server()` -- and the first registered hook
    # to find it pending receives it. Only a delivered report (to a real
    # hook) marks it done.
    deliver_settled_initial = function() {
      if (
        private$settled_delivered ||
          is.null(private$settled_initial) ||
          is.null(private$settled_hook)
      ) {
        return(invisible())
      }
      private$settled_delivered <- TRUE
      private$notify_settled(private$settled_initial)
      invisible()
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

    save_live_model = function(on_capture_error = stop) {
      record <- self$record
      if (
        !private$source_writable() ||
          !is.null(private$restriction) ||
          !private$model_attached ||
          is.null(record) ||
          !identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
      ) {
        return(invisible(FALSE))
      }
      captured <- tryCatch(
        {
          result <- private$capture_live_model(record)
          if (!identical(result, record)) {
            list(record = result, snapshot = v2_detach_record(result))
          }
        },
        error = on_capture_error
      )
      if (is.null(captured)) {
        return(invisible(FALSE))
      }
      private$store$put(self$partition, captured$snapshot)
      self$record <- captured$record
      private$published()
      invisible(TRUE)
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
      private$restriction <- NULL
      # A queued restore belongs to the conversation being left; without this
      # it would still look current and apply that record's values to the new
      # one.
      private$restore_operation <- NULL
      # Bookmark mode's address-bar table: an intentional New chat or
      # delete of the active record clears the query and reloads, so the
      # browser lets go of the old bookmark entirely; a failed-restore
      # recovery clears the stale `?_state_id_` query without a reload, so
      # the recovered empty chat and the failure notification survive.
      if (private$bookmark_mode()) {
        private$send_navigate(NULL, NULL, reload = !failed_restore)
      }
      private$send_navigation_update()
      # Every reset to the empty chat reports settled(FALSE). During
      # the initial decision `settled_initial` is still NULL, so a reset
      # there is part of that decision and does not report twice.
      if (!is.null(private$settled_initial)) {
        private$notify_settled(FALSE)
      }
      invisible()
    },

    write_title = function(id, title, source) {
      raw <- private$read_raw(id)
      if (is.null(raw) || (source != "user" && !is.null(raw$title_source))) {
        return(invisible())
      }
      if (private$source_isolated_record(id, raw)) {
        if (identical(source, "user")) {
          v2_reject_transition("read_only")
        }
        return(invisible())
      }
      raw$title <- title
      raw$title_source <- source
      private$store$put(self$partition, raw)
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
      valid_responses <- vapply(
        record@nodes,
        function(node) {
          !is.null(node@input) &&
            node@status == "ok" &&
            node@checkpoint == "valid"
        },
        logical(1)
      )
      if (sum(valid_responses) != 1L) {
        return(invisible())
      }
      turns <- v2_resolve_turns(record)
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
    staged_node_id = NULL,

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
        lapply(v2_resolve_turns(record, node_id), ellmer_record_from_json),
        ellmer::contents_replay,
        tools = private$client$get_tools()
      )
    },

    replay_display = function(record) {
      chat_clear(private$chat_id, session = private$session)
      chat_set_greeting(private$chat_id, NULL, session = private$session)
      for (node_id in v2_path_node_ids(record)) {
        node <- record@nodes[[node_id]]
        if (v2_node_not_sent(node)) {
          restore_history_message(
            private$chat_id,
            v2_stored_message_to_list(node@input),
            session = private$session
          )
        }
        for (message in node@messages) {
          restore_history_message(
            private$chat_id,
            v2_captured_message_to_list(message),
            session = private$session
          )
        }
      }
    },

    rewind_prompt = function(record, node_id) {
      prompt <- v2_resolve_system_prompt(record, node_id)
      if (!identical(prompt, v2_resolve_system_prompt(record))) {
        prompt
      }
    },

    apply_model = function(
      record,
      node_id,
      prompt = v2_resolve_system_prompt(record, node_id)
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
        !identical(private$staged_node_id, node_id) ||
          !identical(record@active_leaf, node_id)
      ) {
        rlang::abort("Staged exchange is not the active submission.")
      }
      private$staged_node_id <- NULL
      parent <- record@nodes[[node_id]]@parent_id
      staged_state <- record@nodes[[node_id]]@state
      record <- private$capture_live_model(record, parent)
      # The staged exchange has no historical context to preserve.
      record@nodes[[node_id]]@state <- staged_state
      for (id in v2_path_node_ids(record, parent)) {
        if (identical(record@nodes[[id]]@checkpoint, "candidate")) {
          record@nodes[[id]]@checkpoint <- "invalid"
        }
      }
      record <- tryCatch(
        {
          candidate <- private$capture_values(record, node_id)
          v2_detach_record(candidate)
          candidate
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
      private$persist(record)
      self$record <- record
      private$pending_node_id <- node_id
      private$pending_ui <- NULL
      private$revoke_stream()
      private$pending_input_source <- "input"
      private$admission_client <- private$client
      private$admission_turns <- length(turns)
      on_commit()
    },

    fail_staged = function(node_id, persist, restore_failed) {
      private$staged_node_id <- NULL
      private$pending_node_id <- NULL
      # The failed attempt is final, so the metadata below must not read it
      # as a live producer when it decides whether Retry is available.
      private$editing <- FALSE
      if (restore_failed) {
        private$mark_restriction("app_restore_failed")
      }
      record <- v2_finish_exchange(
        self$record,
        node_id,
        "error",
        V2_ERROR_NOT_SENT
      )
      record@nodes[[node_id]]@checkpoint <- "invalid"
      record@nodes[[node_id]]@not_sent <- TRUE
      self$record <- record
      save_error <- if (persist) tryCatch(private$persist(), error = identity)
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
      # `remove_loading` re-enables input (`js/src/chat/state.ts`), so it goes
      # last, after the read-only/`preparation_failed` state the two updates
      # below deliver. It is registered first and runs on exit so a throwing
      # update (the navigation update reads the store's `list()`, which is
      # often what already failed) can neither strand the locked composer
      # nor replace the primary error the caller is about to raise.
      # Python's replacement-failure path (`_history_controller.py`
      # `_fail_staged_input`) sends the metadata and `history_update` and
      # never unlocks first either.
      on.exit(
        send_chat_action(
          private$chat_id,
          list(type = "remove_loading"),
          session = private$session
        )
      )
      # Each send is independent and best-effort: a failed navigation update
      # must not keep the `preparation_failed` metadata from the client.
      tryCatch(
        private$send_navigation_update(),
        error = function(e) {
          rlang::warn("Could not announce the failed message", parent = e)
        }
      )
      tryCatch(
        private$send_metadata(),
        error = function(e) {
          rlang::warn("Could not describe the failed message", parent = e)
        }
      )
      saved
    },

    pending_node_id = NULL,
    admission_client = NULL,
    admission_turns = 0L,
    stream_identity = NULL,
    slash_display = NULL,
    pending_input_source = NULL,
    save_callbacks = list(),
    restore_callbacks = list(),
    restore_operation = NULL,
    restriction = NULL,

    selected_not_sent = function() {
      record <- self$record
      !is.null(record) && v2_node_not_sent(record@nodes[[record@active_leaf]])
    },

    has_failed_row = function() {
      record <- self$record
      !is.null(record) &&
        any(vapply(
          v2_path_node_ids(record),
          function(id) identical(record@nodes[[id]]@status, "error"),
          logical(1)
        ))
    },

    # A failed row's `retryable` depends on the producer's state and not only
    # on the record, so the row is described again once that state settles.
    describe_failed_rows = function() {
      if (private$has_failed_row()) {
        private$send_metadata()
        private$send_navigation_update()
      }
      invisible()
    },

    # First reason wins: a later failure never replaces the reason a
    # restriction was installed for.
    mark_restriction = function(reason) {
      stopifnot(reason %in% V2_RESTRICTION_REASONS)
      if (is.null(private$restriction)) {
        private$restriction <- reason
      }
      invisible()
    },

    # Capabilities (Python `continuation_allowed`): browsing is always allowed
    # for a restricted view, continuing needs no restriction and a valid
    # selected leaf, and the source record may be written unless it is
    # `interrupted`: restore() installs that for an unresolved record, it is
    # never resolvable, and it blocks every write to the source record (see
    # `source_writable()` and `assert_source_writable()`).
    continuation_allowed = function() {
      record <- self$record
      is.null(private$restriction) &&
        (is.null(record) ||
          identical(record@nodes[[record@active_leaf]]@checkpoint, "valid"))
    },

    source_writable = function() {
      !identical(private$restriction, "interrupted")
    },

    # Whether the current restriction may be resolved. Called without a
    # `target`, it answers for browsing, where a compatible destination
    # recovers any resolvable reason. Called with the Retry/Edit target's
    # node ID, `model_unavailable` resolves only for the selected not-sent
    # leaf (a `NULL` target never resolves it).
    restriction_resolvable = function(target) {
      reason <- private$restriction
      if (is.null(reason)) {
        return(TRUE)
      }
      if (!reason %in% V2_RESOLVABLE_RESTRICTIONS) {
        return(FALSE)
      }
      if (identical(reason, "model_unavailable") && !missing(target)) {
        return(
          rlang::is_string(target) &&
            private$selected_not_sent() &&
            identical(target, self$record@active_leaf)
        )
      }
      TRUE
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
            paste0(
              "Chat history could not validate the restored model; the ",
              "conversation remains read-only."
            ),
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
      v2_resolve_values(record, node_id)
      private$validate_prompt(v2_resolve_system_prompt(record, node_id))
      turns <- tryCatch(
        v2_resolve_turns(record, node_id),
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
          paste0("recorded turns could not be replayed: ", conditionMessage(e))
        }
      )
    },

    can_capture_outgoing = function() {
      record <- self$record
      is.null(private$restriction) &&
        identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
    },

    check_resubmit_gate = function(record, index, kind = "edit") {
      if (
        is.null(record) ||
          is.null(private$response_starter) ||
          self$is_replaying ||
          private$settlement_pending ||
          private$editing ||
          !is.null(private$restore_operation) ||
          !is.null(private$pending_node_id) ||
          !is.null(private$ui_stream) ||
          private$response_busy()
      ) {
        v2_reject_transition("unavailable")
      }
      # `app_restore_failed` is resolved by restoring the valid parent;
      # `model_unavailable` only for the selected not-sent leaf. Anything
      # else stays read-only.
      if (!is.null(private$restriction)) {
        target <- tryCatch(
          private$locate_input(record, index)$target,
          error = function(e) NULL
        )
        if (
          !private$restriction_resolvable(target) ||
            (identical(kind, "retry") &&
              rlang::is_string(target) &&
              identical(record@nodes[[target]]@status, "error") &&
              !v2_node_not_sent(record@nodes[[target]]))
        ) {
          v2_reject_transition("read_only")
        }
      }
    },

    # The active-path node whose input sits at the user-message `index`.
    locate_input = function(record, index) {
      if (!rlang::is_integerish(index, n = 1L, finite = TRUE)) {
        v2_reject_transition("target")
      }
      path <- v2_path_node_ids(record)
      offset <- 0L
      target <- NULL
      for (id in path) {
        node <- record@nodes[[id]]
        if (!is.null(node@input) && isTRUE(index == offset)) {
          target <- id
          break
        }
        offset <- offset + length(node@messages)
      }
      list(path = path, target = target)
    },

    # Side-effect-free validation of everything a resubmit would restore:
    # malformed state anywhere on the active path (the abandoned target
    # included) fails before any mutation. Returns the parent's values and
    # the prompt to apply to the live model.
    preflight_rewind = function(record, parent) {
      v2_check_known_state_entries(record, record@active_leaf, "rewind")
      # The whole active path is checked for malformed state; only the
      # parent's context is applied, so only it must be replayable.
      private$model_context_cause(record, record@active_leaf, replay = FALSE)
      unavailable <- private$model_context_cause(record, parent)
      if (!is.null(unavailable)) {
        rlang::abort(
          paste0("The parent's model context is unavailable: ", unavailable),
          class = "shinychat_error_model_context_unsupported"
        )
      }
      values <- v2_resolve_values(record, parent)
      # After a restriction or a display-only visit to a not-sent leaf the
      # live model is untrusted, so apply the parent's whole prompt instead
      # of a delta against the selected leaf.
      prompt <- if (
        is.null(private$restriction) && !private$selected_not_sent()
      ) {
        private$rewind_prompt(record, parent)
      } else {
        v2_resolve_system_prompt(record, parent) %||% ""
      }
      list(values = values, prompt = prompt)
    },

    # Whether an explicit Retry may recover `target`, mirroring the resubmit
    # gate and preflight without touching any state. With no target it asks
    # about the selected leaf and is true only for a not-sent position (the
    # wire's `active_can_resubmit`). An ordinary error row on the active path
    # also qualifies, but only in an unrestricted conversation.
    can_resubmit = function(target = NULL) {
      record <- self$record
      active_only <- is.null(target)
      if (active_only) {
        target <- if (!is.null(record)) record@active_leaf
      }
      if (
        is.null(record) ||
          !rlang::is_string(target) ||
          is.null(private$response_starter) ||
          private$settlement_pending ||
          private$editing ||
          !is.null(private$restore_operation) ||
          !is.null(private$pending_node_id) ||
          !is.null(private$ui_stream) ||
          (!is.null(private$response_busy) &&
            shiny::isolate(private$response_busy()))
      ) {
        return(FALSE)
      }
      node <- record@nodes[[target]]
      if (is.null(node) || is.null(node@input)) {
        return(FALSE)
      }
      if (v2_node_not_sent(node)) {
        if (
          !identical(target, record@active_leaf) ||
            !private$restriction_resolvable(target)
        ) {
          return(FALSE)
        }
      } else if (
        active_only ||
          !private$ordinary_error_retryable(node) ||
          !target %in% v2_path_node_ids(record)
      ) {
        return(FALSE)
      }
      parent <- node@parent_id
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
      if (v2_node_not_sent(node)) {
        return(identical(target, record@active_leaf))
      }
      identical(node@status, "error") && !is.null(node@input)
    },

    # An ordinary (sent) failed exchange is retried only when nothing
    # restricts the conversation: no restriction, resolvable or not.
    ordinary_error_retryable = function(node) {
      identical(node@status, "error") &&
        !v2_node_not_sent(node) &&
        is.null(private$restriction)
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
        v2_reject_transition("parent")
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
        error = function(e) v2_reject_transition("target", e)
      )
      outgoing <- record@active_leaf
      recovering <- !is.null(private$restriction) ||
        private$selected_not_sent()
      tryCatch(
        {
          prepared <- private$preflight_rewind(record, parent)
          values <- prepared$values
          prompt <- prepared$prompt
          # Never capture a not-sent leaf or a model that a restriction
          # marks untrusted into the record.
          if (private$model_attached && private$can_capture_outgoing()) {
            record <- private$capture_live_model(record, outgoing)
          }
        },
        # The narrowed catch is class-based, not site-based: a
        # well-formed but unsupported model context is a safe refusal
        # wherever it arises in this block -- preflight_rewind's
        # unreplayable-parent abort, or capture_live_model resolving an
        # unsupported turns version on the outgoing leaf (the accepted
        # residual overlap with Python, which makes the capture failure a
        # generic toast). Everything else is an unexpected failure and
        # falls through to the generic transition failure.
        shinychat_error_model_context_unsupported = function(e) {
          v2_reject_transition("unavailable", e)
        }
      )

      input <- new_v2_stored_message(
        "user",
        list(list(content = content, content_type = "markdown")),
        attachments = attachments
      )
      previous <- self$record
      record <- v2_open_exchange(record, input, parent)
      staged <- record@active_leaf
      self$record <- v2_set_active_leaf(record, staged)
      private$staged_node_id <- staged
      private$editing <- TRUE
      on.exit(private$editing <- FALSE, add = TRUE)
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
            self$record <- previous
            private$staged_node_id <- NULL
            stop(projected)
          }
          durable <- FALSE
          restore_failed <- FALSE
          tryCatch(
            {
              private$persist()
              durable <- TRUE
              private$apply_model(self$record, parent, prompt)
              shiny::withReactiveDomain(
                private$session,
                shiny::isolate({
                  for (fn in private$restore_callbacks) {
                    tryCatch(
                      fn(unserialize(serialize(values, NULL))),
                      error = function(e) {
                        restore_failed <<- TRUE
                        stop(e)
                      }
                    )
                  }
                })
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
          metadata_error <- tryCatch(
            {
              private$send_metadata()
              # A recovered selection is no longer read-only or retryable.
              if (recovering) {
                private$send_navigation_update()
              }
            },
            error = identity
          )
          tryCatch(
            private$response_starter(replacement),
            error = function(e) {
              # A failed terminal write must not replace the starter's error.
              tryCatch(
                self$on_response_error(V2_ERROR_GENERIC),
                error = function(save_error) {
                  notify_error("Could not save conversation", save_error)
                }
              )
              stop(e)
            }
          )
          if (inherits(metadata_error, "error")) {
            rlang::warn(
              "Could not update saved message metadata.",
              parent = metadata_error
            )
          }
        },
        shinychat_history_rejected = function(e) {
          rlang::abort("History edit failed after staging.", parent = e)
        }
      )
      invisible(TRUE)
    },

    dispatch_restore = function(values, operation) {
      current <- function() {
        identical(private$restore_operation, operation) &&
          !is.null(self$record) &&
          identical(self$record@id, operation$record_id) &&
          !private$session$isClosed() &&
          identical(
            resolve_history_owner(private$session, private$chat_id),
            self
          )
      }
      if (!current()) {
        return(invisible())
      }
      on.exit({
        if (current()) {
          private$restore_operation <- NULL
          # A failed row's Retry waited for this restore (and a failed
          # restore withdraws it), so describe the rows now it has settled.
          private$describe_failed_rows()
        }
      })
      tryCatch(
        shiny::withReactiveDomain(
          private$session,
          shiny::isolate({
            for (fn in private$restore_callbacks) {
              if (!current()) {
                break
              }
              fn(v2_json_roundtrip(values))
            }
          })
        ),
        error = function(e) {
          if (current()) {
            private$mark_restriction("app_restore_failed")
            private$send_navigation_update()
          }
          rlang::warn("Could not restore app values (on_restore)", parent = e)
        }
      )
    },

    editing = FALSE,
    settlement_pending = FALSE,

    # Queue the reactive app-values settlement of a finished candidate node.
    schedule_settlement = function(node_id, record_id, request_flush = FALSE) {
      private$settlement_pending <- TRUE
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
      on.exit(private$settlement_pending <- FALSE)
      record <- self$record
      if (
        private$session$isClosed() ||
          !identical(
            resolve_history_owner(private$session, private$chat_id),
            self
          ) ||
          is.null(record) ||
          !identical(record@id, record_id)
      ) {
        return(invisible())
      }
      node <- record@nodes[[node_id]]
      if (
        is.null(node) ||
          !(node@status %in% c("ok", "error")) ||
          !identical(node@checkpoint, "candidate")
      ) {
        return(invisible())
      }
      captured <- tryCatch(
        {
          captured <- private$capture_values(record, node_id)
          v2_detach_record(captured)
          captured
        },
        error = identity
      )
      failed <- inherits(captured, "error")
      if (!failed) {
        record <- captured
      }
      record@nodes[[node_id]]@checkpoint <- if (failed) "invalid" else "valid"
      record@response_count <- record@response_count + 1L
      private$persist(record)
      self$record <- record
      # The row is settled, so describe it as such: a failed row's Retry
      # waits on settlement.
      private$settlement_pending <- FALSE
      private$send_metadata()
      if (!failed && identical(node@status, "ok")) {
        private$retitle(record)
      }
      private$send_navigation_update()
      if (!failed && identical(node@status, "ok")) {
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

    # Bookmark mode's per-response mint: after a
    # response settles as a valid, successful checkpoint, take one server
    # bookmark and settle its state id for the pointer read at this moment.
    # `onBookmarked()` is registered on the root session (module proxies
    # forbid it) and cancelled once `doBookmark()` returns; `doBookmark()`
    # reads inputs, and this can run from a promise handler with no reactive
    # context, so it runs isolated. A failed settle or bookmark never
    # reaches the response stream: it warns, and a freshly minted state
    # directory the record did not adopt is deleted.
    mint_bookmark = function() {
      if (!private$bookmark_mode() || private$session$isClosed()) {
        return(invisible())
      }
      pointer <- self$bookmark_pointer()
      if (is.null(pointer)) {
        return(invisible())
      }
      owner <- self
      tryCatch(
        {
          cancel <- private$session$rootScope()$onBookmarked(function(url) {
            state_id <- extract_state_id(url)
            if (is.null(state_id)) {
              return()
            }
            result <- tryCatch(
              owner$settle_bookmark_state_id(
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
              owner$navigate_to_bookmark(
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
    # `send_navigate()`, and the mint trigger settles and navigates
    # through the public `settle_bookmark_state_id()`/
    # `navigate_to_bookmark()`.
    bookmark_mode = function() {
      identical(private$restore_mode, "bookmark")
    },

    # The address-bar action (v1 `send_navigate` shape): `url` is a query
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

    send_navigation_update = function() {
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
        conversations = private$store$list(self$partition),
        active_id = active_id,
        active_read_only = !is.null(private$restriction) ||
          private$selected_not_sent(),
        active_can_resubmit = private$can_resubmit(),
        transition_protocol = "completion-v2"
      )
      if (!is.null(private$restriction)) {
        update$active_read_only_reason <- private$restriction
      }
      send_chat_action(private$chat_id, update, session = private$session)
    },

    send_metadata = function() {
      data <- list()
      siblings <- list()
      index <- 0L
      for (id in v2_path_node_ids(self$record)) {
        node <- self$record@nodes[[id]]
        if (!is.null(node@input)) {
          parent <- self$record@nodes[[node@parent_id]]
          not_sent <- v2_node_not_sent(node)
          failed <- identical(node@status, "error")
          entry <- list(
            status = node@status,
            parent_editable = identical(parent@checkpoint, "valid"),
            retryable = failed && private$can_resubmit(id),
            # Stored text is untrusted: project it on the way out, never
            # rewriting the record.
            error_message = if (not_sent) {
              V2_ERROR_NOT_SENT
            } else if (failed) {
              v2_project_error_message(
                if (!is.null(node@error)) node@error@message
              )
            }
          )
          if (not_sent) {
            entry$preparation_failed <- TRUE
          }
          data[[as.character(index)]] <- entry
        }
        if (
          !is.null(node@parent_id) &&
            length(self$record@nodes[[node@parent_id]]@children) > 1L
        ) {
          children <- names(v2_checkpoint_siblings(self$record, id))
          if (id %in% children && length(children) > 1L) {
            siblings[[as.character(index)]] <- list(
              index = match(id, children) - 1L,
              total = length(children)
            )
          }
        }
        index <- index + length(node@messages)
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

    capture_live_model = function(record, node_id = record@active_leaf) {
      parent_id <- record@nodes[[node_id]]@parent_id
      turns <- as.list(get_turns_recorded(private$client))
      turns_unchanged <- identical(
        lapply(turns, v2_canonical_turn_json),
        lapply(v2_resolve_turns(record, node_id), v2_canonical_turn_json)
      )
      prompt_unchanged <- identical(
        private$client$get_system_prompt() %||% "",
        v2_resolve_system_prompt(record, node_id) %||% ""
      )
      if (turns_unchanged && prompt_unchanged) {
        return(record)
      }
      captured <- record
      # A prompt-only change keeps the node's existing turn state.
      if (!turns_unchanged) {
        # The baseline is the parent's effective context on this branch; a
        # root, or a parent path with no recorded entry, has none.
        baseline <- if (!is.null(parent_id)) {
          v2_recorded_turns_baseline(record, parent_id)
        }
        entry <- v2_turns_entry_for(baseline, turns)
        captured <- v2_pin_turn_dependents(captured, node_id, turns)
        captured <- v2_set_state_entry(captured, node_id, entry)
      }
      private$capture_prompt(captured, node_id, node_id, private$client)
    },

    capture_values = function(record, node_id) {
      if (!length(private$save_callbacks)) {
        return(record)
      }
      values <- shiny::isolate(Reduce(
        function(values, fn) call_on_save(fn, values),
        private$save_callbacks,
        init = list()
      ))
      v2_sparse_values_entry(record, node_id, v2_canonical_values(values))
    },

    end_open_stream = function(content = "") {
      identity <- private$stream_identity
      if (!is.null(private$pending_node_id) && isTRUE(identity$open)) {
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

    # The terminal write shared by a completed response and a failed one:
    # model-only capture, the checkpoint (`candidate` when app values still
    # have to be captured at settlement, else `valid`; `invalid` when capture
    # fails), the write and the receipts the producer owes.
    conclude_exchange = function(
      node_id,
      status,
      error,
      client,
      display_parent_turns,
      slash_messages,
      ownership
    ) {
      node <- self$record@nodes[[node_id]]
      record <- v2_finish_exchange(self$record, node_id, status, error)
      frame <- tryCatch(
        {
          record <- private$capture_terminal_model(
            record,
            node_id,
            client,
            display_parent_turns,
            slash_messages = slash_messages,
            derive_display = identical(status, "ok"),
            ui_messages = private$pending_ui_for(node_id)
          )
          captured <- private$capture_prompt(
            record,
            node_id,
            node@parent_id,
            client
          )
          v2_detach_record(captured)
          captured
        },
        error = identity
      )
      failed <- inherits(frame, "error")
      if (failed) {
        record@nodes[[node_id]]@state <- self$record@nodes[[node_id]]@state
        record@nodes[[node_id]]@checkpoint <- "invalid"
      } else {
        record <- frame
        record@nodes[[node_id]]@checkpoint <- if (
          length(private$save_callbacks)
        ) {
          "candidate"
        } else {
          "valid"
        }
      }
      if (!is.null(ownership) && !ownership$current()) {
        return(invisible())
      }
      settle <- identical(record@nodes[[node_id]]@checkpoint, "candidate")
      if (!settle) {
        record@response_count <- record@response_count + 1L
      }
      self$record <- record
      private$pending_ui <- NULL
      private$model_attached <- !failed && identical(client, private$client)
      if (is.null(ownership)) {
        private$pending_node_id <- NULL
      } else {
        on.exit(ownership$finish())
      }
      # Register after the terminal write attempt, including on failure.
      if (settle) {
        on.exit(
          # A slash stream can finish outside an ExtendedTask and leave no
          # reactive invalidation to request this session's next flush.
          private$schedule_settlement(
            node_id,
            record@id,
            request_flush = identical(private$pending_input_source, "slash")
          ),
          add = TRUE,
          after = FALSE
        )
      }
      # The client learns the exchange's terminal status/Retry metadata even
      # when the terminal write below fails (Python `on_response`:
      # `_send_exchange_metadata` -> persist -> `send_history_update`);
      # `self$record` is already the concluded record at this point. The
      # navigation update, retitle and bookmark mint stay after the persist,
      # so a failed first save never announces a conversation the store lacks.
      # Best-effort: a metadata failure must not skip the terminal write.
      tryCatch(
        private$send_metadata(),
        error = function(e) {
          rlang::warn("Could not describe the concluded exchange", parent = e)
        }
      )
      private$persist()
      # `retitle()` and `mint_bookmark()` need no guard here: both warn
      # and continue on their own failures. `generate_title()` catches its
      # synchronous setup, `retitle()`'s `promises::catch()` catches the
      # async `write_title()` chain (whose store read/write can fail), and
      # `mint_bookmark()` wraps its whole body in tryCatch.
      if (!settle && !failed && identical(status, "ok")) {
        private$retitle(record)
      }
      # Best-effort like the metadata send above: the terminal persist
      # already succeeded, so a failed store read here (`store$list()` builds
      # the drawer list) must not surface as a save failure. (shinychat#jz94)
      tryCatch(
        private$send_navigation_update(),
        error = function(e) {
          rlang::warn("Could not announce the concluded exchange", parent = e)
        }
      )
      if (!settle && !failed && identical(status, "ok")) {
        private$mint_bookmark()
      }
      if (failed) {
        stop(frame)
      }
      invisible()
    },

    capture_terminal_model = function(
      record,
      node_id,
      client,
      display_parent_turns,
      slash_messages,
      derive_display = TRUE,
      ui_messages = NULL
    ) {
      recorded_turns <- get_turns_recorded(client)
      parent_id <- record@nodes[[node_id]]@parent_id
      baseline <- v2_recorded_turns_baseline(record, parent_id)
      # An unsynced client replacement can start with less context than the
      # saved parent. Only a shrink relative to its own admitted context
      # contradicts the ordinary append contract.
      if (
        is.null(slash_messages) && length(recorded_turns) < display_parent_turns
      ) {
        rlang::abort(
          "Client turn history shrank below the admitted context.",
          class = "shinychat_error_invalid_record"
        )
      }
      # Display content for the exchange is derived from the turns beyond
      # the parent's effective context (the append-only case). Rewritten
      # contexts are message-derivation breadth for the branch slices.
      new_turns <- if (length(recorded_turns) > display_parent_turns) {
        recorded_turns[(display_parent_turns + 1L):length(recorded_turns)]
      } else {
        list()
      }

      # Terminal model capture: exact-prefix delta when possible, else a
      # complete snapshot.
      entry <- v2_turns_entry_for(
        if (identical(record@nodes[[parent_id]]@checkpoint, "valid")) baseline,
        recorded_turns
      )
      record <- v2_set_state_entry(record, node_id, entry)
      # Out-of-band UI sits between the accepted input, which every display
      # starts with, and the response. It is in-memory composition: the
      # stored node holds ordinary messages only.
      with_ui <- function(messages, after) {
        append(messages, ui_messages, after = after)
      }
      if (!is.null(slash_messages)) {
        record@nodes[[node_id]]@messages <- with_ui(slash_messages, 1L)
        return(record)
      }
      if (!derive_display) {
        # A failed exchange displays only what the user sent; the live
        # error rendering is not part of the record.
        node <- record@nodes[[node_id]]
        user <- list(
          role = "user",
          segments = node@input@segments,
          attachments = node@input@attachments
        )
        if (length(user$attachments)) {
          user <- strip_stored_attachment_content(user)
        }
        node@messages <- with_ui(
          list(new_v2_captured_message(
            "user",
            user$segments,
            attachments = user$attachments
          )),
          1L
        )
        record@nodes[[node_id]] <- node
        return(record)
      }

      live_groups <- group_ellmer_turns(lapply(
        new_turns,
        ellmer::contents_replay,
        tools = client$get_tools()
      ))
      stored_messages <- derive_stored_ui_messages(
        live_groups,
        tools = client$get_tools(),
        session = private$session
      )
      node <- record@nodes[[node_id]]
      user <- match("user", vapply(stored_messages, `[[`, "", "role"))
      if (!is.na(user) && length(node@input@attachments)) {
        stored_messages[[user]]$attachments <- node@input@attachments
        stored_messages[[user]] <- strip_stored_attachment_content(
          stored_messages[[user]]
        )
      }
      captured <- lapply(stored_messages, function(message) {
        new_v2_captured_message(
          role = message$role,
          segments = segments_with_html_deps(
            message$segments,
            message$htmlDeps
          ),
          attachments = message$attachments
        )
      })
      node@messages <- c(
        node@messages,
        with_ui(captured, if (is.na(user)) 0L else user)
      )
      record@nodes[[node_id]] <- node
      record
    },

    capture_starting_state = function(record, node_id = v2_root_id(record)) {
      turns <- as.list(get_turns_recorded(private$client))
      record <- v2_pin_turn_dependents(record, node_id, turns)
      record <- v2_set_state_entry(
        record,
        node_id,
        new_v2_state_entry(
          kind = "shinychat:turns",
          version = 1L,
          mode = "snapshot",
          data = turns
        )
      )
      record <- private$capture_prompt(record, node_id, node_id, private$client)
      private$capture_values(record, node_id)
    },

    capture_prompt = function(record, node_id, source_id, client) {
      prompt <- client$get_system_prompt()
      inherited <- v2_resolve_system_prompt(record, source_id)
      if (identical(prompt, inherited)) {
        return(record)
      }
      record <- v2_pin_prompt_dependents(record, node_id, prompt %||% "")
      v2_set_state_entry(
        record,
        node_id,
        new_v2_state_entry(
          kind = "shinychat:system_prompt",
          version = 1L,
          mode = "snapshot",
          data = prompt %||% ""
        )
      )
    },

    # Whether the record shown by this session may be written. It is not
    # when the view is an isolated copy of an unresolved record: the source
    # may belong to a producer elsewhere, so no path writes it back.
    assert_source_writable = function() {
      if (!private$source_writable()) {
        rlang::abort(
          "Cannot write an interrupted read-only conversation.",
          class = "shinychat_error_source_isolated"
        )
      }
      invisible()
    },

    # The one read gate (Python's _get_record): every stored record read
    # by the owner passes through here. A v1 record -- read from disk by a
    # built-in store or handed back by a custom store -- upgrades to v2 in
    # memory, and is written back as v2 on its next save; reads never
    # write. Genuinely lossy import steps surface once per conversation
    # per owner. Schema errors abort through the existing restore-failure
    # paths, never a silent fallback.
    read_raw = function(id) {
      raw <- private$store$get(self$partition, id)
      if (is.null(raw)) {
        return(NULL)
      }
      if (check_schema_version(raw$schema_version) == 1L) {
        imported <- v2_import_v1_record(raw)
        private$warn_lossy_import(id, imported$warnings)
        return(v2_detach_record(imported$record))
      }
      raw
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

    # Whether `id` names a record this session must not rename or delete: the
    # isolated active record, or a stored record whose leaf is unresolved. The
    # stored record is only read, never rewritten.
    source_isolated_record = function(id, raw = NULL) {
      record <- self$record
      if (!is.null(record) && identical(record@id, id)) {
        return(!private$source_writable())
      }
      private$stored_unresolved(id, raw)
    },

    # Whether the stored record for `id` has an unresolved leaf. A missing or
    # unparseable record is not.
    stored_unresolved = function(id, raw = NULL) {
      raw <- raw %||%
        tryCatch(
          private$read_raw(id),
          error = function(e) NULL
        )
      if (is.null(raw)) {
        return(FALSE)
      }
      tryCatch(
        v2_unresolved_record(v2_record_from_list(raw)),
        error = function(e) FALSE
      )
    },

    persist = function(record = self$record) {
      private$assert_source_writable()
      if (is.null(record) || is.null(self$partition)) {
        return(invisible())
      }
      # Stores receive detached whole-record snapshots: S7 record -> plain
      # list -> JSON round trip. Serialization failures abort loudly before
      # anything is stored.
      private$store$put(self$partition, v2_detach_record(record))
      private$published()
      invisible()
    },

    # The single post-publish point: every successful put of the active
    # record settles the partition's budget here. `write_title()` publishes
    # a stored record (not this session's active conversation), so it never
    # evicts; a restricted viewer never publishes, so it never evicts.
    # Best-effort by contract: the put already succeeded, so an
    # eviction that cannot even sweep the partition (a failing `list()` or
    # a meta without a usable size) warns and must never fail the save
    # path or leave the owner's in-memory state behind the store.
    published = function() {
      tryCatch(
        private$evict_if_needed(),
        error = function(e) {
          rlang::warn(
            paste0(
              "Could not evict conversations after saving: ",
              conditionMessage(e)
            ),
            parent = e
          )
        }
      )
      invisible()
    },

    # A port of the v1 controller's evict_if_needed (Python
    # _evict_if_needed): after a successful publish, delete other
    # conversations in the partition oldest-first until the total fits the
    # budget, never this session's active record. An eviction failure is a
    # warning, never a save failure: the save already succeeded.
    evict_if_needed = function() {
      max_bytes <- private$max_store_bytes
      if (is.null(max_bytes) || is.null(self$partition)) {
        return(invisible())
      }
      active_id <- if (!is.null(self$record)) self$record@id
      metas <- private$store$list(self$partition)
      total <- sum(vapply(metas, function(m) m$size_bytes, double(1L)))
      if (total <= max_bytes) {
        return(invisible())
      }
      for (meta in rev(metas)) {
        if (identical(meta$id, active_id)) {
          next
        }
        total <- total - meta$size_bytes
        tryCatch(
          {
            if (!is.null(private$evict_hook)) {
              private$evict_hook(meta$id)
            }
            private$store$delete(self$partition, meta$id)
          },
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
          paste0(
            "Chat history for this conversation exceeds {.arg max_store_mb} ",
            "on its own; all other conversations in this history partition were evicted ",
            "but the store remains over budget."
          ),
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
v2_input_text <- function(user_input) {
  if (is.character(user_input)) {
    parts <- user_input
  } else if (is.list(user_input)) {
    is_text <- vapply(user_input, is.character, logical(1))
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
V2_PLACEHOLDER_TITLE <- "New chat"

v2_fallback_title <- function(text) {
  text <- trimws(text)
  if (!nzchar(text)) {
    return(V2_PLACEHOLDER_TITLE)
  }
  if (nchar(text) <= MAX_FALLBACK_LEN) {
    return(text)
  }
  paste0(substr(text, 1L, MAX_FALLBACK_LEN - 3L), "...")
}

# Boot the v2 exchange-tree history owner for one chat (internal).
#
# Boots the native v2 owner, the one `chat_server()` and
# `chat_enable_history()` reach through `enable_history()`
# (R/chat_history_public.R). The owner admits input at wire ingress
# (completion-v2 admission). It is registered under `history_owner_key(id)`
# and read through `resolve_history_owner()`; the ownership objects the wire
# path builds from it reach `chat_history_on_response()`.
#
# At boot, a restoring server bookmark carrying this chat's stamp (a v2
# pointer or a legacy conversation id) decides the initial restore: the
# pointed conversation opens before any input can arrive, in every
# `restore_mode`, superseding the browser/url inputs; an invalid or
# unusable pointer fails loudly with no fallback.
#
# The initial decision runs exactly once, through `decide_initial()`: at
# boot when `scope` is a string, and from the one `history_v2_scope`
# observer otherwise. With a deferred scope the owner has no partition
# yet, is not `ready()`, refuses input ("before history initialization")
# and rejects every history transition with the `unavailable` reason (the
# delete transition only needs the partition). Once the scope resolves,
# the observer sets the partition, makes the initial decision and destroys
# itself. A settled hook registered through `set_settled_hook()` receives
# the decision: TRUE when a conversation was restored, FALSE after every
# later reset to an empty chat.
#
# @param id The chat element ID (same ID passed to `chat_server()`).
# @param client An [ellmer::Chat] object.
# @param store A [ConversationStore] instance (the v2 owner persists
#   detached schema-2 snapshots).
# @param scope Storage namespace for conversations: a single string used
#   immediately; a `function(session)` called with the Shiny session, or
#   `NULL` to defer to `session$user` (when non-NULL) and then the
#   `<id>_history_browser_token` input. A deferred scope keeps the chat
#   closed until it resolves.
# @param session The Shiny session.
# @param title Title policy as in `history_options()`.
# @param restore_mode Source of the initial conversation ID: "none",
#   "browser", "url", or "bookmark" (which requires
#   `bookmarkStore = "server"`; the bookmark pointer decides the restore at
#   boot, so no input-bound restore effect is created and the address bar is
#   kept current through the bookmark navigation table).
# @param max_store_mb Maximum total storage in megabytes for this chat's
#   history partition (v1 `history_options(max_store_mb = )` semantics);
#   `NULL` disables eviction. Oldest other conversations are evicted after a
#   publish once the partition exceeds it; the active record never is.
# @returns Invisibly, a function that cancels the owner registration.
boot_history_owner_v2 <- function(
  id,
  client,
  store,
  scope,
  session = shiny::getDefaultReactiveDomain(),
  title = NULL,
  restore_mode = c("none", "browser", "url", "bookmark"),
  max_store_mb = NULL
) {
  restore_mode <- match.arg(restore_mode)
  # Bookmark mode keeps the address bar in sync through server bookmarks;
  # that only works when the app saves them server-side (same check
  # and text as the v1 controller).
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
      "A session is required. Call boot_history_owner_v2() within a server function."
    )
  }

  # One owner per chat: a v2 owner already registered for this chat blocks
  # a second one.
  existing <- resolve_history_owner(session, id)
  if (!is.null(existing)) {
    rlang::abort(
      paste0("Chat '", id, "' already has an active history owner."),
      class = "shinychat_error_owner_exists"
    )
  }

  # The bookmark decision: a restoring server bookmark may carry
  # this chat's stamp -- a v2 pointer, or a legacy v1 conversation id -- and
  # it is decided here, before the owner exists, because it decides whether
  # the owner starts awaiting an initial decision at all. A pointer or an
  # invalid stamp means the decision is made at boot: it applies in every
  # restore_mode and supersedes the browser/url inputs.
  bookmark <- NULL
  rc <- session$restoreContext
  if (!is.null(rc) && isTRUE(rc$active)) {
    stamp_key <- paste0(id, "_history_exchange_pointer")
    legacy_key <- paste0(id, "_history_conversation_id")
    # Module onBookmark values are namespaced, but restoreContext is the
    # root context, so apply session$ns(); the bare-key fallback covers
    # sessions that do not namespace their values (MockShinySession).
    values <- list(
      rc$values[[session$ns(stamp_key)]] %||% rc$values[[stamp_key]],
      rc$values[[session$ns(legacy_key)]] %||% rc$values[[legacy_key]]
    )
    names(values) <- c(stamp_key, legacy_key)
    bookmark <- v2_parse_bookmark_pointer(values, stamp_key, legacy_key)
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
    # A deferred scope keeps the owner awaiting in every restore_mode: the
    # initial decision cannot run before the partition exists. A string
    # scope keeps today's synchronous behavior and awaiting rule.
    awaiting_initial_decision = if (scope_is_string) {
      restore_mode %in% c("browser", "url") && !bookmark_applies
    } else {
      TRUE
    },
    max_store_mb = max_store_mb
  )

  # Bookmark mode's state-directory cleanup (E1): every conversation that
  # leaves the partition through budget eviction drops the server bookmark
  # state it named, before the record is deleted. The hook reads the stored
  # raw list directly -- both schema shapes carry `bookmark_state_id`
  # top-level -- and read errors surface through the eviction warning (C1,
  # the same as Python's `_on_evict`).
  if (identical(restore_mode, "bookmark")) {
    owner$set_evict_hook(function(evicted_id) {
      raw <- store$get(owner$partition, evicted_id)
      state_id <- if (!is.null(raw)) raw$bookmark_state_id else NULL
      if (!is.null(state_id)) {
        delete_bookmark_state(state_id)
      }
    })
  }

  # The empty-history announcement for correlated input: the partition's
  # conversations with no active one, so the client can release admission.
  announce_empty <- function() {
    send_chat_action(
      id,
      list(
        type = "history_update",
        enabled = TRUE,
        conversations = store$list(owner$partition),
        active_id = NULL,
        transition_protocol = "completion-v2"
      ),
      session = session
    )
  }

  # Effects state, declared before decide_initial(): the initial decision
  # creates the input-bound restore effect for browser/url modes.
  edit_effect <- NULL
  resubmit_effect <- NULL
  navigate_effect <- NULL
  lifecycle_effects <- list()
  restore_effect <- NULL
  scope_observer <- NULL

  # The initial decision (Python `_init_history`): runs exactly once,
  # at boot for a string scope and from the scope observer for a deferred
  # one. Every path ends in `finish_initial_decision()`, except the
  # browser/url one, whose restore effect reports from its own on.exit
  # once the restore input has decided the first state. The bookmark parse
  # above stays at boot; everything that reads the partition runs here.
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
        announce_empty()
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
            announce_empty()
          }
        )
      }
      # The recovery inside a failed restore reported nothing itself: the
      # decision reports once, after the branches above finish.
      owner$finish_initial_decision()
    } else if (restore_mode %in% c("browser", "url")) {
      # Browser/url restore: R's restore effect is already bound to the
      # restore input itself, so unlike Python no extra token wait is
      # needed. The effect reports the decision from its on.exit.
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
            announce_empty()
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
      announce_empty()
      owner$finish_initial_decision()
    }
    invisible()
  }

  # A deferred scope resolves through this one observer (Python's
  # `scope()`; v1's `scope_val` without its browser/url token wait): the
  # function form first, then a signed-in user, then the browser token
  # input. A non-string or empty result fails loudly, as v1 did. On success
  # the observer sets the partition, makes the initial decision and
  # destroys itself so it never runs again.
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
  scope_observer <- if (scope_is_string) {
    decide_initial()
    NULL
  } else {
    shiny::observe(
      {
        scope_value <- resolve_scope()
        if (!rlang::is_string(scope_value) || !nzchar(scope_value)) {
          rlang::abort(
            paste0(
              "The history scope for chat '",
              id,
              "' resolved to an invalid value."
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

  # The public bootstrap's ownership objects (built from this owner through
  # resolve_history_owner()) reach chat_history_on_response(), which pipes
  # every stream's completion back into its capture path.
  set_session_chat_bookmark_info(session, history_owner_key(id), owner)
  lifecycle <- list(
    select = function(payload) {
      if (!owner$ready()) {
        v2_reject_transition("unavailable")
      }
      owner$switch_to(payload$id)
    },
    new = function(payload) {
      if (!owner$ready()) {
        v2_reject_transition("unavailable")
      }
      owner$new_chat()
    },
    rename = function(payload) {
      if (!owner$ready()) {
        v2_reject_transition("unavailable")
      }
      owner$rename(payload$id, payload$title)
    },
    # Python lets delete skip the admission gate but not the partition
    # (`require_admission=False`): an unresolved source may still belong
    # to a producer elsewhere, and the delete has no active record to
    # disturb.
    delete = function(payload) {
      if (is.null(owner$partition)) {
        v2_reject_transition("unavailable")
      }
      owner$delete(payload$id)
    }
  )
  lifecycle_effects <- lapply(names(lifecycle), function(operation) {
    input_name <- paste0(id, "_history_", operation)
    effect <- shiny::observe(
      {
        payload <- session$input[[input_name]]
        v2_run_history_transition(
          id,
          session,
          payload,
          function(request_id) lifecycle[[operation]](payload),
          operation = operation
        )
      },
      autoDestroy = FALSE
    )
    shiny::bindEvent(effect, session$input[[input_name]])
  })
  edit_requests <- new.env(parent = emptyenv())
  edit_effect <- shiny::observe(
    {
      payload <- session$input[[paste0(id, "_message_edit")]]
      v2_run_history_transition(id, session, payload, function(request_id) {
        if (!owner$ready()) {
          v2_reject_transition("unavailable")
        }
        if (exists(request_id, edit_requests, inherits = FALSE)) {
          return(invisible())
        }
        edit_requests[[request_id]] <- TRUE
        owner$edit(
          payload$index,
          payload$content,
          request_id,
          payload$exchange_id,
          payload$attachments
        )
      })
    },
    autoDestroy = FALSE
  )
  edit_effect <- shiny::bindEvent(
    edit_effect,
    session$input[[paste0(id, "_message_edit")]]
  )
  resubmit_requests <- new.env(parent = emptyenv())
  resubmit_effect <- shiny::observe(
    {
      payload <- session$input[[paste0(id, "_message_resubmit")]]
      v2_run_history_transition(
        id,
        session,
        payload,
        function(request_id) {
          if (!owner$ready()) {
            v2_reject_transition("unavailable")
          }
          if (exists(request_id, resubmit_requests, inherits = FALSE)) {
            return(invisible())
          }
          resubmit_requests[[request_id]] <- TRUE
          owner$resubmit(payload$index, payload$kind, request_id)
        },
        operation = "resubmit"
      )
    },
    autoDestroy = FALSE
  )
  resubmit_effect <- shiny::bindEvent(
    resubmit_effect,
    session$input[[paste0(id, "_message_resubmit")]]
  )
  navigate_effect <- shiny::observe(
    {
      payload <- session$input[[paste0(id, "_message_navigate")]]
      v2_run_history_transition(
        id,
        session,
        payload,
        function(request_id) {
          if (!owner$ready()) {
            v2_reject_transition("unavailable")
          }
          owner$navigate(payload$index, payload$direction, request_id)
        },
        operation = "navigate"
      )
    },
    autoDestroy = FALSE
  )
  navigate_effect <- shiny::bindEvent(
    navigate_effect,
    session$input[[paste0(id, "_message_navigate")]]
  )

  # Bookmark stamp: when the app saves server bookmarks, stamp this
  # chat's current pointer into each bookmark state's values. `NULL` from
  # `bookmark_pointer()` (no record, no leaf, or an isolated viewer)
  # writes nothing, so an older stamp in a re-used state is left as it was.
  # The boot decision reads this key back; the legacy `<id>_history_conversation_id`
  # stamp stays read-only.
  stamp_cancel <- NULL
  if (
    identical(
      shiny::getShinyOption("bookmarkStore", default = "disable"),
      "server"
    )
  ) {
    stamp_key <- paste0(id, "_history_exchange_pointer")
    stamp_cancel <- session$onBookmark(function(state) {
      v2_stamp_bookmark_pointer(owner, stamp_key, state)
    })
  }

  unregister_end <- session$onSessionEnded(function() {
    on.exit(cancel())
    if (!identical(resolve_history_owner(session, id), owner)) {
      return(invisible())
    }
    tryCatch(owner$save_on_disconnect(), error = function(e) {
      rlang::warn("Could not save conversation on disconnect", parent = e)
    })
  })
  cancel <- function() {
    unregister_end()
    if (!is.null(stamp_cancel)) {
      stamp_cancel()
    }
    if (!is.null(edit_effect)) {
      edit_effect$destroy()
    }
    if (!is.null(resubmit_effect)) {
      resubmit_effect$destroy()
    }
    if (!is.null(navigate_effect)) {
      navigate_effect$destroy()
    }
    for (effect in lifecycle_effects) {
      effect$destroy()
    }
    if (!is.null(restore_effect)) {
      restore_effect$destroy()
    }
    if (!is.null(scope_observer)) {
      scope_observer$destroy()
    }
    owner$cancel()
  }
  invisible(cancel)
}


v2_reject_transition <- function(reason, parent = NULL) {
  rlang::abort(reason, class = "shinychat_history_rejected", parent = parent)
}


v2_run_history_transition <- function(
  id,
  session,
  payload,
  action,
  operation = "edit"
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
    action(request_id),
    shinychat_history_rejected = function(e) {
      reason <- if (operation == "navigate") {
        "This saved version cannot be shown right now."
      } else if (!operation %in% c("edit", "resubmit")) {
        # An unresolved conversation may still belong to a producer elsewhere.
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
# `id` and `session` belong to the seam's signature; the ownership path
# uses neither.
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
    if (!owner$is_replaying) {
      tryCatch(
        owner$on_response(ownership),
        error = function(e) {
          notify_error("Could not save conversation", e)
        }
      )
    }
    value
  })
}
