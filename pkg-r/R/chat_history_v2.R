# Native v2 exchange-tree history owner.
#
# Under the approved isolated-proof-first choice, this owner is explicitly
# booted by an isolated app (later, by public registration at cutover C).
# It owns one chat's transcript capture: admission opens a pending exchange
# node, response completion performs terminal model capture and persists a
# detached plain-list snapshot through the store boundary. One active owner
# per chat; public `chat_enable_history()` stays v1 until C.

history_owner_key <- function(id) {
  paste0(id, ".history-owner")
}

# Resolve the active history owner for a chat: the v2 owner when one is
# booted, otherwise the v1 controller (public registration).
resolve_history_owner <- function(session, id) {
  owner <- get_session_chat_bookmark_info(session, history_owner_key(id))
  if (!is.null(owner)) {
    return(owner)
  }
  get_session_chat_bookmark_info(
    session,
    paste0(id, ".history-controller")
  )
}

HistoryOwnerV2 <- R6::R6Class(
  "HistoryOwnerV2",
  public = list(
    partition = NULL,
    record = NULL,
    is_replaying = FALSE,
    correlated_input = FALSE,

    initialize = function(chat_id, client, store, scope, session) {
      private$chat_id <- chat_id
      private$client <- client
      private$store <- store
      private$session <- session
      self$partition <- conversation_partition(chat_id, scope)
      private$pending_node_id <- NULL
      private$save_callbacks <- list()
    },

    get_client = function() private$client,

    replace_client = function(client, sync) {
      if (!sync) {
        private$model_attached <- FALSE
      }
      private$client <- client
      invisible()
    },

    save_on_disconnect = function() {
      record <- self$record
      if (
        !is.null(private$restriction) ||
          !private$model_attached ||
          is.null(record) ||
          !identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
      ) {
        return(invisible(FALSE))
      }
      captured <- private$capture_live_model(record)
      if (identical(captured, record)) {
        return(invisible(FALSE))
      }
      private$persist(captured)
      self$record <- captured
      invisible(TRUE)
    },

    save = function() {
      record <- self$record
      if (
        is.null(record) ||
          !private$model_attached ||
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

    restore = function(id) {
      raw <- private$store$get(self$partition, id)
      if (is.null(raw)) {
        rlang::abort("Conversation to restore was not found.")
      }
      record <- v2_record_from_list(raw)
      path <- v2_path_node_ids(record)
      leaf <- record@nodes[[record@active_leaf]]
      if (!identical(leaf@checkpoint, "valid")) {
        rlang::abort(
          "Cannot restore a conversation without a valid checkpoint."
        )
      }
      values <- v2_resolve_values(record)
      turns <- v2_resolve_turns(record)
      prompt <- v2_resolve_system_prompt(record)

      self$is_replaying <- TRUE
      on.exit(self$is_replaying <- FALSE, add = TRUE)
      replayed <- lapply(
        lapply(turns, ellmer_record_from_json),
        ellmer::contents_replay,
        tools = private$client$get_tools()
      )
      private$model_attached <- FALSE
      if (!is.null(prompt)) {
        private$client$set_system_prompt(if (nzchar(prompt)) prompt else NULL)
      }
      private$client$set_turns(replayed)
      self$record <- record
      private$pending_node_id <- NULL

      chat_clear(private$chat_id, session = private$session)
      chat_set_greeting(private$chat_id, NULL, session = private$session)
      for (node_id in path) {
        for (message in record@nodes[[node_id]]@messages) {
          restore_history_message(
            private$chat_id,
            v2_captured_message_to_list(message),
            session = private$session
          )
        }
      }
      private$send_metadata()
      private$model_attached <- TRUE
      operation <- new.env(parent = emptyenv())
      private$restore_operation <- operation
      private$session$onFlushed(
        function() {
          private$dispatch_restore(values, operation)
        },
        once = TRUE
      )
      invisible()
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

    # Correlated handlers call this before publishing input to the app.
    on_user_input = function(
      user_input,
      on_commit = function() NULL,
      source = "input"
    ) {
      if (self$is_replaying) {
        return(invisible(FALSE))
      }
      if (
        !is.null(private$restore_operation) || !is.null(private$restriction)
      ) {
        rlang::abort("Cannot continue before app values are restored.")
      }
      text <- v2_input_text(user_input)
      record <- self$record
      if (
        !is.null(record) &&
          record@nodes[[record@active_leaf]]@checkpoint != "valid"
      ) {
        rlang::abort(
          "Cannot continue from an exchange without a valid checkpoint."
        )
      }
      if (is.null(record)) {
        record <- new_v2_record(
          title = v2_fallback_title(text),
          client_info = get_client_info(private$client)
        )
      }
      capture_error <- NULL
      root_id <- v2_root_id(record)
      if (identical(record@active_leaf, root_id)) {
        frame <- tryCatch(
          {
            captured <- private$capture_starting_state(record)
            v2_detach_record(captured)
            captured
          },
          error = identity
        )
        if (inherits(frame, "error")) {
          if (is.null(record@nodes[[root_id]]@state[["shinychat:turns"]])) {
            record@nodes[[root_id]]@checkpoint <- "invalid"
          }
          capture_error <- frame
        } else {
          record <- frame
        }
      }

      input_message <- new_v2_stored_message(
        role = "user",
        segments = list(list(content = text, content_type = "markdown"))
      )
      record <- v2_open_exchange(record, input = input_message)
      first <- identical(record@nodes[[record@active_leaf]]@parent_id, root_id)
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
      private$pending_node_id <- record@active_leaf
      private$revoke_stream()
      private$pending_input_source <- source
      private$admission_client <- private$client
      private$admission_turns <- admission_turns
      on_commit()
      private$store$put(self$partition, snapshot)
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
          value <- decode()
          self$on_user_input(
            value,
            on_commit = function() {
              committed <<- TRUE
            },
            source = source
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

      record <- v2_finish_exchange(self$record, node_id, "ok")
      frame <- tryCatch(
        {
          record <- private$capture_terminal_model(
            record,
            node_id,
            ownership$client,
            ownership$display_parent_turns,
            slash_messages = slash_messages
          )
          captured <- private$capture_prompt(
            record,
            node_id,
            node@parent_id,
            ownership$client
          )
          v2_detach_record(captured)
          captured
        },
        error = identity
      )
      if (inherits(frame, "error")) {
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
      if (!ownership$current()) {
        return(invisible())
      }
      settle <- identical(record@nodes[[node_id]]@checkpoint, "candidate")
      if (!settle) {
        record@response_count <- record@response_count + 1L
      }
      self$record <- record
      private$model_attached <- !inherits(frame, "error") &&
        identical(ownership$client, private$client)
      on.exit(ownership$finish())
      # Register after the terminal write attempt, including on failure.
      if (settle) {
        on.exit(
          {
            record_id <- record@id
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
            # A slash stream can finish outside an ExtendedTask and leave no
            # reactive invalidation to request this session's next flush.
            if (identical(private$pending_input_source, "slash")) {
              session <- private$session$rootScope()
              if (inherits(session, "ShinySession")) {
                session$requestFlush()
              }
            }
          },
          add = TRUE,
          after = FALSE
        )
      }
      private$persist()
      private$send_metadata()
      if (inherits(frame, "error")) {
        stop(frame)
      }
      invisible()
    },

    on_response_error = function(
      error,
      content,
      slash_messages = NULL,
      ownership = NULL
    ) {
      node_id <- private$pending_node_id
      if (is.null(node_id)) {
        return(invisible())
      }
      record <- v2_finish_exchange(self$record, node_id, "error", error)
      node <- record@nodes[[node_id]]
      node@checkpoint <- "invalid"
      node@messages <- slash_messages %||%
        list(
          new_v2_captured_message("user", node@input@segments),
          new_v2_captured_message(
            "assistant",
            list(list(
              content = content,
              content_type = "markdown"
            ))
          )
        )
      record@nodes[[node_id]] <- node
      self$record <- record
      if (is.null(ownership)) {
        private$pending_node_id <- NULL
      } else {
        on.exit(ownership$finish())
      }
      private$persist()
      private$send_metadata()
      invisible()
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
        display_parent_turns = if (
          identical(client, private$admission_client)
        ) {
          private$admission_turns
        } else {
          length(get_turns_recorded(client))
        },
        exchange_id = node_id,
        owner = self,
        set_open = function(open) identity$open <- open,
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
              sanitized_error_message(error),
              content,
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
      msg <- emit_chat_message(
        private$chat_id,
        list(role = role, content = contents_shinychat_wrapped(response)),
        chunk = FALSE,
        icon = icon,
        session = private$session
      )
      display$messages <- c(
        display$messages,
        list(new_v2_captured_message(
          msg$role,
          msg$segments,
          icon = msg$icon
        ))
      )
      value <- if (is.character(response)) {
        paste(response, collapse = "")
      } else {
        list(response)
      }
      result <- promises::promise_resolve(value)
      # Preserve append()'s promise return without treating completed display as model work.
      attr(result, "shinychat_slash_display") <- display$identity
      result
    },

    has_live_slash = function() {
      identical(private$pending_input_source, "slash") &&
        !is.null(private$pending_node_id)
    },

    reset_cancelled_stream = function() {
      if (
        identical(private$pending_input_source, "input") &&
          !is.null(self$record) &&
          is.null(private$pending_node_id) &&
          identical(
            self$record@nodes[[self$record@active_leaf]]@status,
            "pending"
          )
      ) {
        self$record <- NULL
      }
      invisible()
    },

    cancel_stream = function() {
      private$end_open_stream()
      private$revoke_stream()
      private$pending_node_id <- NULL
      invisible()
    },

    cancel = function() {
      private$restore_operation <- NULL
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

    dispatch_restore = function(values, operation) {
      current <- function() {
        identical(private$restore_operation, operation) &&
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
            private$restriction <- "app_restore_failed"
          }
          rlang::warn("Could not restore app values (on_restore)", parent = e)
        }
      )
    },

    settle_response = function(node_id, record_id) {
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
          !identical(node@status, "ok") ||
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
      private$send_metadata()
      if (failed) {
        notify_error(
          "Could not capture settled conversation values (on_save)",
          captured
        )
      }
      invisible()
    },

    send_metadata = function() {
      data <- list()
      index <- 0L
      for (id in v2_path_node_ids(self$record)) {
        node <- self$record@nodes[[id]]
        if (!is.null(node@input)) {
          parent <- self$record@nodes[[node@parent_id]]
          data[[as.character(index)]] <- list(
            status = node@status,
            parent_editable = identical(parent@checkpoint, "valid"),
            retryable = FALSE,
            error_message = if (!is.null(node@error)) node@error@message
          )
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
    },

    capture_live_model = function(record) {
      node_id <- record@active_leaf
      parent_id <- record@nodes[[node_id]]@parent_id
      turns <- as.list(get_turns_recorded(private$client))
      if (
        identical(
          lapply(turns, v2_canonical_turn_json),
          lapply(v2_resolve_turns(record, node_id), v2_canonical_turn_json)
        ) &&
          identical(
            private$client$get_system_prompt() %||% "",
            v2_resolve_system_prompt(record, node_id) %||% ""
          )
      ) {
        return(record)
      }
      entry <- if (is.null(parent_id)) {
        new_v2_state_entry("shinychat:turns", 1L, "snapshot", turns)
      } else {
        v2_turns_entry_for(v2_resolve_turns(record, parent_id), turns)
      }
      captured <- v2_set_state_entry(record, node_id, entry)
      captured <- private$capture_prompt(
        captured,
        node_id,
        node_id,
        private$client
      )
      captured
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

    capture_terminal_model = function(
      record,
      node_id,
      client,
      display_parent_turns,
      slash_messages
    ) {
      recorded_turns <- get_turns_recorded(client)
      parent_id <- record@nodes[[node_id]]@parent_id
      parent_turns <- v2_resolve_turns(record, parent_id)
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
      entry <- v2_turns_entry_for(parent_turns, recorded_turns)
      if (!identical(record@nodes[[parent_id]]@checkpoint, "valid")) {
        entry@mode <- "snapshot"
        entry@data <- as.list(recorded_turns)
      }
      record <- v2_set_state_entry(record, node_id, entry)
      if (!is.null(slash_messages)) {
        record@nodes[[node_id]]@messages <- slash_messages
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
      captured <- lapply(stored_messages, function(message) {
        new_v2_captured_message(
          role = message$role,
          segments = message$segments
        )
      })
      node <- record@nodes[[node_id]]
      node@messages <- c(node@messages, captured)
      record@nodes[[node_id]] <- node
      record
    },

    capture_starting_state = function(record) {
      root_id <- v2_root_id(record)
      record <- v2_set_state_entry(
        record,
        root_id,
        new_v2_state_entry(
          kind = "shinychat:turns",
          version = 1L,
          mode = "snapshot",
          data = as.list(get_turns_recorded(private$client))
        )
      )
      record <- private$capture_prompt(record, root_id, root_id, private$client)
      private$capture_values(record, root_id)
    },

    capture_prompt = function(record, node_id, source_id, client) {
      prompt <- client$get_system_prompt()
      inherited <- v2_resolve_system_prompt(record, source_id)
      if (identical(prompt, inherited)) {
        return(record)
      }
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

    persist = function(record = self$record) {
      if (is.null(record) || is.null(self$partition)) {
        return(invisible())
      }
      # Stores receive detached whole-record snapshots: S7 record -> plain
      # list -> JSON round trip. Serialization failures abort loudly before
      # anything is stored.
      private$store$put(self$partition, v2_detach_record(record))
      invisible()
    }
  )
)

# The admitted input is a bare string, or (when uploads are enabled) a
# splat-ready unnamed list: the text string first when non-empty, then one
# ellmer Content per attachment. Only the text is recorded in this slice.
v2_input_text <- function(user_input) {
  if (is.character(user_input)) {
    parts <- user_input
    n_other <- 0L
  } else if (is.list(user_input)) {
    is_text <- vapply(user_input, is.character, logical(1))
    parts <- unlist(user_input[is_text], use.names = FALSE)
    n_other <- sum(!is_text)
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
  if (n_other > 0L) {
    rlang::warn(
      "v2 history owner: attachments are not captured yet; only the input text is recorded."
    )
  }
  text
}

v2_fallback_title <- function(text) {
  text <- trimws(text)
  if (!nzchar(text)) {
    return("New chat")
  }
  if (nchar(text) <= MAX_FALLBACK_LEN) {
    return(text)
  }
  paste0(substr(text, 1L, MAX_FALLBACK_LEN - 3L), "...")
}

# Boot the v2 exchange-tree history owner for one chat (internal).
#
# Explicitly boots the native v2 owner in an isolated app. The owner
# admits correlated input at wire ingress; without this opt-in it registers
# an observer on the native chat input. The owner is discovered by
# `chat_history_on_response()`. Public `chat_enable_history()` is
# unchanged and stays v1 until the cutover unit.
#
# @param id The chat element ID (same ID passed to `chat_server()`).
# @param client An [ellmer::Chat] object.
# @param store A [ConversationStore] instance (the v2 owner persists
#   detached schema-2 snapshots).
# @param scope Storage namespace string for conversations.
# @param session The Shiny session.
# @param correlated_input Enable completion-v2 admission for the isolated app.
# @returns Invisibly, a function that cancels the owner registration.
boot_history_owner_v2 <- function(
  id,
  client,
  store,
  scope,
  session = shiny::getDefaultReactiveDomain(),
  restore_id = NULL,
  correlated_input = FALSE
) {
  check_ellmer_chat(client)
  if (!inherits(store, "ConversationStore")) {
    rlang::abort("`store` must be a ConversationStore instance.")
  }
  if (!is.character(scope) || length(scope) != 1L || is.na(scope)) {
    rlang::abort(
      "`scope` must be a single string; the v2 owner does not resolve scopes yet.",
      class = "shinychat_error_invalid_input"
    )
  }
  if (is.null(session)) {
    rlang::abort(
      "A session is required. Call boot_history_owner_v2() within a server function."
    )
  }

  # One owner per chat: a v2 owner or a v1 controller already registered
  # for this chat blocks a second one.
  existing <- resolve_history_owner(session, id)
  if (!is.null(existing)) {
    rlang::abort(
      paste0("Chat '", id, "' already has an active history owner."),
      class = "shinychat_error_owner_exists"
    )
  }

  owner <- HistoryOwnerV2$new(
    chat_id = id,
    client = client,
    store = store,
    scope = scope,
    session = session
  )

  if (!is.null(restore_id)) {
    owner$restore(restore_id)
  }

  # Read by chat_history_on_response(): this is the capture seam the public
  # bootstrap will use at cutover.
  set_session_chat_bookmark_info(session, history_owner_key(id), owner)

  owner$correlated_input <- correlated_input
  input_effect <- NULL
  if (correlated_input) {
    send_chat_action(
      id,
      list(
        type = "history_update",
        # The isolated owner handles admission, not history UI mutations.
        enabled = FALSE,
        conversations = list(),
        active_id = if (!is.null(owner$record)) owner$record@id,
        transition_protocol = "completion-v2"
      ),
      session = session
    )
  } else {
    input_effect <- shiny::observeEvent(
      session$input[[paste0(id, "_user_input")]],
      label = "history_v2_admission",
      priority = 1,
      {
        committed <- FALSE
        tryCatch(
          owner$on_user_input(
            session$input[[paste0(id, "_user_input")]],
            on_commit = function() committed <<- TRUE
          ),
          error = function(e) {
            notify_error(
              if (committed) {
                "Could not save conversation"
              } else {
                "Could not send message"
              },
              e
            )
          }
        )
      }
    )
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
    if (!is.null(input_effect)) {
      input_effect$destroy()
    }
    owner$cancel()
  }
  invisible(cancel)
}
