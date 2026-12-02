# Minimal S7 record types for the v2 exchange-tree history record
# (schema_version 2). Mirrors the shipped Python schema in
# pkg-py/src/shinychat/_history_types.py: a conversation record owns a node
# map and an active_leaf; each exchange node carries parent/child links, an
# optional accepted input, captured messages, versioned state entries and a
# response outcome. This is the minimum shape the native v2 owner consumes;
# broader validation/import lives with its own consumers.

# Non-null unknown fields survive a read/modify/write of data this version
# does not rewrite (the `extra` property on each class below). Compact
# writes treat null as absent for optional fields, known or unknown, except
# `StateEntry$data`, where null is a real state value and must roundtrip.

v2_status_values <- c("pending", "ok", "error", "cancelled")
v2_checkpoint_values <- c("candidate", "valid", "invalid")
v2_state_modes <- c("delta", "snapshot")

v2_enum_validator <- function(values, label) {
  function(value) {
    if (is.null(value)) {
      return(NULL)
    }
    if (
      !is.character(value) ||
        length(value) != 1L ||
        is.na(value) ||
        !value %in% values
    ) {
      paste0(label, " must be one of: ", paste(values, collapse = ", "))
    }
  }
}

V2StateEntry <- S7::new_class(
  "V2StateEntry",
  properties = list(
    kind = S7::class_character,
    version = S7::class_integer,
    mode = S7::new_property(
      S7::class_character,
      validator = v2_enum_validator(v2_state_modes, "mode")
    ),
    data = S7::class_any,
    extra = S7::class_list
  )
)

V2StoredMessage <- S7::new_class(
  "V2StoredMessage",
  properties = list(
    version = S7::class_integer,
    role = S7::class_character,
    segments = S7::class_list,
    attachments = S7::class_list | NULL,
    extra = S7::class_list
  )
)

V2CapturedMessage <- S7::new_class(
  "V2CapturedMessage",
  properties = list(
    role = S7::class_character,
    segments = S7::class_list,
    icon = S7::class_character | NULL,
    attachments = S7::class_list | NULL,
    extra = S7::class_list
  )
)

V2ErrorEntry <- S7::new_class(
  "V2ErrorEntry",
  properties = list(
    message = S7::class_character,
    extra = S7::class_list
  )
)

V2ExchangeNode <- S7::new_class(
  "V2ExchangeNode",
  properties = list(
    parent_id = S7::class_character | NULL,
    children = S7::class_character,
    selected_child = S7::class_character | NULL,
    created_at = S7::class_character,
    status = S7::new_property(
      S7::class_character,
      validator = v2_enum_validator(v2_status_values, "status")
    ),
    input = V2StoredMessage | NULL,
    messages = S7::class_list,
    state = S7::class_list,
    error = V2ErrorEntry | NULL,
    checkpoint = S7::new_property(
      S7::class_character,
      validator = v2_enum_validator(v2_checkpoint_values, "checkpoint")
    ),
    not_sent = S7::class_logical | NULL,
    extra = S7::class_list
  )
)

V2Record <- S7::new_class(
  "V2Record",
  properties = list(
    schema_version = S7::class_integer,
    id = S7::class_character,
    title = S7::class_character,
    title_source = S7::class_character | NULL,
    response_count = S7::class_integer,
    created_at = S7::class_character,
    updated_at = S7::class_character,
    client_info = S7::class_list,
    nodes = S7::class_list,
    next_node_seq = S7::class_integer,
    active_leaf = S7::class_character | NULL,
    bookmark_state_id = S7::class_character | NULL,
    extra = S7::class_list
  )
)

v2_empty_extra <- function() {
  structure(list(), names = character())
}

new_v2_state_entry <- function(kind, version, mode, data) {
  V2StateEntry(
    kind = kind,
    version = as.integer(version),
    mode = mode,
    data = data,
    extra = v2_empty_extra()
  )
}

new_v2_stored_message <- function(role, segments, attachments = NULL) {
  V2StoredMessage(
    version = STORED_UI_VERSION,
    role = role,
    segments = segments,
    attachments = attachments,
    extra = v2_empty_extra()
  )
}

new_v2_captured_message <- function(
  role,
  segments,
  icon = NULL,
  attachments = NULL
) {
  V2CapturedMessage(
    role = role,
    segments = segments,
    icon = icon,
    attachments = attachments,
    extra = v2_empty_extra()
  )
}

new_v2_record <- function(title, client_info = list(), id = NULL) {
  now <- utcnow_iso()
  root_id <- "n_0000"
  V2Record(
    schema_version = 2L,
    id = id %||% new_conversation_id(),
    title = title,
    title_source = NULL,
    response_count = 0L,
    created_at = now,
    updated_at = now,
    client_info = client_info,
    nodes = rlang::set_names(
      list(new_v2_exchange_node(
        parent_id = NULL,
        status = "pending",
        checkpoint = "valid"
      )),
      root_id
    ),
    next_node_seq = 1L,
    active_leaf = root_id,
    bookmark_state_id = NULL,
    extra = v2_empty_extra()
  )
}

new_v2_exchange_node <- function(
  parent_id,
  status,
  checkpoint,
  created_at = utcnow_iso()
) {
  V2ExchangeNode(
    parent_id = parent_id,
    children = character(0),
    selected_child = NULL,
    created_at = created_at,
    status = status,
    input = NULL,
    messages = list(),
    state = structure(list(), names = character()),
    error = NULL,
    checkpoint = checkpoint,
    not_sent = NULL,
    extra = v2_empty_extra()
  )
}

# Open one ordinary input-bearing exchange under `parent_id` and select it.
# The pending node is recorded before any provider work so an admission is
# never silently lost; input is attached separately once prepared.
v2_open_exchange <- function(record, input = NULL, parent_id = NULL) {
  if (is.null(parent_id)) {
    parent_id <- record@active_leaf
  }
  if (is.null(parent_id) || is.null(record@nodes[[parent_id]])) {
    rlang::abort(
      "Cannot open an exchange without a parent node.",
      class = "shinychat_error_invalid_record"
    )
  }
  exchange_id <- sprintf("n_%04d", record@next_node_seq)
  while (!is.null(record@nodes[[exchange_id]])) {
    record@next_node_seq <- record@next_node_seq + 1L
    exchange_id <- sprintf("n_%04d", record@next_node_seq)
  }
  record@nodes[[exchange_id]] <- new_v2_exchange_node(
    parent_id = parent_id,
    status = "pending",
    checkpoint = "candidate"
  )
  node <- record@nodes[[exchange_id]]
  node@input <- input
  record@nodes[[exchange_id]] <- node
  parent <- record@nodes[[parent_id]]
  parent@children <- c(parent@children, exchange_id)
  record@nodes[[parent_id]] <- parent
  record@next_node_seq <- record@next_node_seq + 1L
  record@active_leaf <- exchange_id
  record@updated_at <- utcnow_iso()
  record
}

# Open one inputless position under the active leaf and select it. Standalone
# UI that no accepted input explains (a complete `chat_append()` with no open
# exchange) lives here: attribution is positional (`input = NULL`), so no
# schema field marks it. Unlike `v2_open_exchange()`, which an ordinary
# submission uses without recording a selection, this sets `selected_child`
# along the whole path (Python's `open_inputless_exchange()`), so navigation
# and bookmarks name the position the UI actually occupies.
v2_open_inputless_exchange <- function(record) {
  parent_id <- record@active_leaf
  opened <- v2_open_exchange(record, input = NULL, parent_id = parent_id)
  v2_set_active_leaf(opened, opened@active_leaf)
}

# A state entry this version recaptures is replaced whole: the old entry's
# unknown fields described the old data.
v2_set_state_entry <- function(record, node_id, entry) {
  node <- record@nodes[[node_id]]
  if (is.null(node)) {
    rlang::abort(
      paste0("Unknown exchange node: ", node_id),
      class = "shinychat_error_invalid_record"
    )
  }
  node@state[[entry@kind]] <- entry
  record@nodes[[node_id]] <- node
  record@updated_at <- utcnow_iso()
  record
}

# The only error text a history record keeps or sends. Provider and handler
# messages carry arbitrary text (URLs, request ids, credentials in a
# misbehaving client), so the write and read boundaries project every message
# onto this allowlist (Python `project_history_error_message`).
V2_ERROR_GENERIC <- "The response could not be completed."
V2_ERROR_STREAM_START <- "The response stream could not be started."
V2_ERROR_STREAM_TERMINAL <- "The response stream could not be completed."
V2_ERROR_NOT_SENT <- "Message not sent."
V2_ERROR_MESSAGES <- c(
  V2_ERROR_GENERIC,
  V2_ERROR_STREAM_START,
  V2_ERROR_STREAM_TERMINAL,
  V2_ERROR_NOT_SENT
)
V2_ERROR_MAX_CHARS <- 256L

v2_normalize_error_message <- function(message) {
  value <- if (is.character(message) && length(message) == 1L) message else ""
  if (is.na(value) || !validUTF8(value)) {
    value <- ""
  }
  # Control and format characters and line/paragraph separators become
  # spaces; whitespace runs collapse.
  value <- gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]", " ", value, perl = TRUE)
  value <- trimws(gsub("[\\s\\p{Z}]+", " ", value, perl = TRUE))
  if (!nzchar(value)) {
    value <- V2_ERROR_GENERIC
  }
  if (nchar(value) > V2_ERROR_MAX_CHARS) {
    value <- paste0(substr(value, 1L, V2_ERROR_MAX_CHARS - 3L), "...")
  }
  value
}

v2_project_error_message <- function(message) {
  value <- v2_normalize_error_message(message)
  if (value %in% V2_ERROR_MESSAGES) value else V2_ERROR_GENERIC
}

v2_finish_exchange <- function(record, node_id, status, error = NULL) {
  node <- record@nodes[[node_id]]
  if (is.null(node)) {
    rlang::abort(
      paste0("Unknown exchange node: ", node_id),
      class = "shinychat_error_invalid_record"
    )
  }
  node@status <- status
  node@error <- if (is.null(error)) {
    NULL
  } else {
    V2ErrorEntry(
      message = v2_project_error_message(error),
      extra = v2_empty_extra()
    )
  }
  record@nodes[[node_id]] <- node
  record@updated_at <- utcnow_iso()
  record
}

# Root-to-node ids following parent pointers; aborts on cycles or dangling
# references so a corrupt graph fails loudly.
v2_path_node_ids <- function(record, node_id = NULL) {
  if (is.null(node_id)) {
    node_id <- record@active_leaf
  }
  if (is.null(node_id)) {
    return(character(0))
  }
  path <- character(0)
  cursor <- node_id
  while (!is.null(cursor)) {
    if (cursor %in% path) {
      rlang::abort(
        paste0("Cycle detected in conversation nodes at ", cursor),
        class = "shinychat_error_invalid_record"
      )
    }
    node <- record@nodes[[cursor]]
    if (is.null(node)) {
      rlang::abort(
        paste0("Dangling parent reference at ", cursor),
        class = "shinychat_error_invalid_record"
      )
    }
    path <- c(cursor, path)
    cursor <- node@parent_id
  }
  path
}

v2_set_active_leaf <- function(record, node_id) {
  path <- v2_path_node_ids(record, node_id)
  for (i in seq_along(path)) {
    record@nodes[[path[[i]]]]@selected_child <- if (i < length(path)) {
      path[[i + 1L]]
    } else {
      NULL
    }
  }
  record@active_leaf <- node_id
  record
}

v2_root_id <- function(record) {
  roots <- names(record@nodes)[
    vapply(record@nodes, function(n) is.null(n@parent_id), logical(1))
  ]
  if (length(roots) != 1L) {
    rlang::abort(
      paste0(
        "Conversation record must have exactly one root node; found ",
        length(roots)
      ),
      class = "shinychat_error_invalid_record"
    )
  }
  roots
}

# Serialize one recorded (contents_record) turn to canonical JSON for
# prefix comparison. Unboxing scalars and sorting nothing: ellmer's recorded
# shape is stable, and canonical equality only needs identical wire bytes.
v2_canonical_turn_json <- function(recorded_turn) {
  jsonlite::toJSON(
    recorded_turn,
    auto_unbox = TRUE,
    digits = 17,
    null = "null",
    pretty = FALSE
  )
}

# The parent's effective recorded context, or NULL when no node on its path
# holds a turns entry. v2_resolve_turns() returns an empty list both for that
# and for a recorded empty context; only the latter is a usable baseline.
v2_path_has_turns_entry <- function(record, node_id) {
  any(vapply(
    v2_path_node_ids(record, node_id),
    function(id) !is.null(record@nodes[[id]]@state[["shinychat:turns"]]),
    logical(1)
  ))
}

v2_recorded_turns_baseline <- function(record, node_id) {
  if (v2_path_has_turns_entry(record, node_id)) {
    v2_resolve_turns(record, node_id)
  }
}

# Exact-prefix delta policy: an exact prefix stores only the added suffix;
# an unchanged context stores an empty delta; anything else (compaction,
# truncation, rewritten earlier turns, or no usable baseline, signalled by a
# NULL `parent_turns`) stores a complete snapshot.
v2_turns_entry_for <- function(parent_turns, child_turns) {
  if (is.null(parent_turns)) {
    return(new_v2_state_entry(
      kind = "shinychat:turns",
      version = 1L,
      mode = "snapshot",
      data = as.list(child_turns)
    ))
  }
  n_parent <- length(parent_turns)
  is_prefix <- length(child_turns) >= n_parent &&
    (n_parent == 0L ||
      identical(
        lapply(child_turns[seq_len(n_parent)], v2_canonical_turn_json),
        lapply(parent_turns, v2_canonical_turn_json)
      ))
  if (is_prefix) {
    suffix <- if (length(child_turns) > n_parent) {
      child_turns[(n_parent + 1L):length(child_turns)]
    } else {
      list()
    }
    new_v2_state_entry(
      kind = "shinychat:turns",
      version = 1L,
      mode = "delta",
      data = suffix
    )
  } else {
    new_v2_state_entry(
      kind = "shinychat:turns",
      version = 1L,
      mode = "snapshot",
      data = as.list(child_turns)
    )
  }
}

V2_TURNS_VERSION <- 1L

# The state entry names this client reads. R has no hook registry, so these
# three are the whole known set; any other name was written by a client that
# knows more, and applying the record without it would silently drop state.
V2_KNOWN_STATE_ENTRY_KINDS <- c(
  "shinychat:turns",
  "shinychat:system_prompt",
  "shinychat:values"
)

# Side-effect-free: fail closed on a state entry this client cannot apply
# anywhere on the path to `node_id`. Storage still preserves unknown entries
# byte for byte; only applying (restore, rewind, navigation) refuses them.
v2_check_known_state_entries <- function(
  record,
  node_id = record@active_leaf,
  phase = "restore"
) {
  for (id in v2_path_node_ids(record, node_id)) {
    for (name in names(record@nodes[[id]]@state)) {
      if (!name %in% V2_KNOWN_STATE_ENTRY_KINDS) {
        rlang::abort(
          paste0("Unsupported ", phase, " state entry '", name, "'."),
          class = "shinychat_error_unknown_state_entry"
        )
      }
    }
  }
  invisible(NULL)
}

# Record-level restrictions that keep a restored or browsed conversation
# from being continued. The first reason set wins; a resolvable reason is
# cleared only by a recovery that applied the model, ran `on_restore` and
# validated the live model.
V2_RESTRICTION_REASONS <- c(
  "model_unavailable",
  "app_restore_failed",
  "interrupted"
)
# `interrupted` is never resolvable: it isolates a source record that another
# producer may still own, so only New chat leaves it.
V2_RESOLVABLE_RESTRICTIONS <- c("model_unavailable", "app_restore_failed")

# Resolve the recorded turns for a node by walking root-to-node and applying
# snapshots and deltas. Delta inheritance is the sparse rule: a missing entry
# inherits the nearest effective ancestor.
v2_resolve_turns <- function(record, node_id = NULL) {
  path <- v2_path_node_ids(record, node_id)
  entries <- lapply(path, function(id) {
    record@nodes[[id]]@state[["shinychat:turns"]]
  })
  entries <- Filter(Negate(is.null), entries)
  # A malformed entry anywhere on the path fails before an unsupported
  # version is reported, so only well-formed unsupported context is
  # classified as unavailable.
  for (entry in entries) {
    if (
      !identical(entry@kind, "shinychat:turns") ||
        !entry@mode %in% c("snapshot", "delta") ||
        !is.list(entry@data)
    ) {
      rlang::abort("Invalid shinychat:turns entry.")
    }
  }
  for (entry in entries) {
    if (!identical(entry@version, V2_TURNS_VERSION)) {
      rlang::abort(
        paste0(
          "Recorded model turns use unsupported version ",
          entry@version,
          "."
        ),
        class = "shinychat_error_model_context_unsupported"
      )
    }
  }
  turns <- list()
  for (entry in entries) {
    if (identical(entry@mode, "snapshot")) {
      turns <- as.list(entry@data)
    } else {
      turns <- c(turns, as.list(entry@data))
    }
  }
  turns
}

# Resolve the effective system prompt for a node: nearest entry wins;
# a null prompt inherits, an empty string records a clear, and no effective
# prompt leaves the live prompt unchanged (returned as NULL here).
v2_resolve_system_prompt <- function(record, node_id = NULL) {
  path <- v2_path_node_ids(record, node_id)
  prompt <- NULL
  for (id in path) {
    entry <- record@nodes[[id]]@state[["shinychat:system_prompt"]]
    if (is.null(entry)) {
      next
    }
    if (
      !identical(entry@kind, "shinychat:system_prompt") ||
        !identical(entry@version, 1L) ||
        !identical(entry@mode, "snapshot") ||
        !(is.null(entry@data) || rlang::is_string(entry@data))
    ) {
      rlang::abort("Invalid model system prompt.")
    }
    if (is.null(entry@data)) {
      next
    }
    prompt <- entry@data
  }
  prompt
}

v2_check_pin_adjacency <- function(record) {
  nodes <- record@nodes
  parents <- lapply(nodes, function(node) node@parent_id)
  expected <- split(
    names(nodes),
    vapply(
      parents,
      function(parent) {
        parent %||% ""
      },
      character(1)
    )
  )
  for (id in names(nodes)) {
    if (
      !identical(
        sort(nodes[[id]]@children),
        sort(expected[[id]] %||% character())
      )
    ) {
      rlang::abort(
        "Cannot recapture a shared prefix with inconsistent child links.",
        class = "shinychat_history_preservation_failed"
      )
    }
  }
}

v2_pin_turn_dependents <- function(record, node_id, new_turns) {
  v2_check_pin_adjacency(record)
  key <- "shinychat:turns"
  previous <- v2_resolve_turns(record, node_id)
  canonical <- function(turns) lapply(turns, v2_canonical_turn_json)
  changed <- v2_path_has_turns_entry(record, node_id) &&
    !identical(canonical(previous), canonical(new_turns))

  pin_children <- function(record, parent_id) {
    for (child_id in record@nodes[[parent_id]]@children) {
      child <- record@nodes[[child_id]]
      # A not-sent node is display-only and always inherits its parent's
      # current context, so it keeps no pinned copy of an earlier one.
      if (v2_node_not_sent(child)) {
        next
      }
      entry <- child@state[[key]]
      if (!is.null(entry) && identical(entry@mode, "snapshot")) {
        next
      }
      if (is.null(entry) && (!changed || identical(child@status, "pending"))) {
        record <- pin_children(record, child_id)
        next
      }
      saved <- v2_resolve_turns(record, child_id)
      tryCatch(
        lapply(lapply(saved, ellmer_record_from_json), ellmer::contents_replay),
        error = function(e) {
          rlang::abort(
            "Cannot replace a shared prefix without its model context.",
            class = "shinychat_history_preservation_failed",
            parent = e
          )
        }
      )
      if (
        !is.null(entry) &&
          identical(canonical(saved), canonical(c(new_turns, entry@data)))
      ) {
        next
      }
      record <- v2_set_state_entry(
        record,
        child_id,
        new_v2_state_entry(key, 1L, "snapshot", saved)
      )
    }
    record
  }
  pin_children(record, node_id)
}

v2_pin_prompt_dependents <- function(record, node_id, new_prompt) {
  v2_check_pin_adjacency(record)
  previous <- v2_resolve_system_prompt(record, node_id)
  if (identical(previous, new_prompt)) {
    return(record)
  }
  key <- "shinychat:system_prompt"
  for (child_id in record@nodes[[node_id]]@children) {
    # A not-sent node keeps inheriting its parent's current prompt.
    if (v2_node_not_sent(record@nodes[[child_id]])) {
      next
    }
    entry <- record@nodes[[child_id]]@state[[key]]
    if (is.null(entry) || is.null(entry@data)) {
      if (is.null(previous)) {
        rlang::abort(
          "Cannot preserve an absent system prompt under a recorded prompt.",
          class = "shinychat_history_preservation_failed"
        )
      }
      record <- v2_set_state_entry(
        record,
        child_id,
        new_v2_state_entry(key, 1L, "snapshot", previous)
      )
    }
  }
  record
}

# --- Serialization ---------------------------------------------------------

v2_merge_extra <- function(out, extra) {
  if (length(extra) == 0) {
    return(out)
  }
  for (key in names(extra)) {
    # Compact writes treat null as absent for unknown optional fields.
    if (is.null(extra[[key]])) {
      next
    }
    out[[key]] <- extra[[key]]
  }
  out
}

v2_state_entry_to_list <- function(entry) {
  out <- list(
    kind = entry@kind,
    version = unbox_int(entry@version),
    mode = entry@mode
  )
  # Null is a state value, not an absent entry: `data` is always written.
  out["data"] <- list(entry@data)
  v2_merge_extra(out, entry@extra)
}

v2_stored_message_to_list <- function(message) {
  out <- list(
    version = unbox_int(message@version),
    role = message@role,
    segments = lapply(message@segments, v2_drop_null_fields)
  )
  if (!is.null(message@attachments)) {
    out$attachments <- message@attachments
  }
  v2_merge_extra(out, message@extra)
}

v2_captured_message_to_list <- function(message) {
  out <- list(
    role = message@role,
    segments = lapply(message@segments, v2_drop_null_fields)
  )
  if (!is.null(message@icon)) {
    out$icon <- message@icon
  }
  if (!is.null(message@attachments)) {
    out$attachments <- message@attachments
  }
  v2_merge_extra(out, message@extra)
}

v2_error_entry_to_list <- function(entry) {
  v2_merge_extra(list(message = entry@message), entry@extra)
}

v2_node_to_list <- function(node) {
  out <- list(
    parent_id = node@parent_id,
    children = as.list(node@children),
    selected_child = node@selected_child,
    created_at = node@created_at,
    status = node@status,
    input = if (is.null(node@input)) {
      NULL
    } else {
      v2_stored_message_to_list(node@input)
    },
    messages = lapply(node@messages, v2_captured_message_to_list),
    state = lapply(node@state, v2_state_entry_to_list),
    error = if (is.null(node@error)) {
      NULL
    } else {
      v2_error_entry_to_list(node@error)
    },
    checkpoint = node@checkpoint,
    not_sent = node@not_sent
  )
  out <- v2_drop_null_fields(out)
  v2_merge_extra(out, node@extra)
}

# Compact writes: null means absent for optional fields. `data` on a state
# entry is the deliberate exception handled by its own serializer.
v2_drop_null_fields <- function(x) {
  x[vapply(x, function(v) !is.null(v), logical(1))]
}

unbox_int <- function(x) {
  if (length(x) == 1L) as.integer(x) else x
}

v2_record_to_list <- function(record) {
  client_info <- record@client_info
  if (length(client_info) == 0 && is.null(names(client_info))) {
    # Empty objects must serialize as `{}`, not `[]`.
    client_info <- structure(list(), names = character())
  }
  out <- list(
    schema_version = 2L,
    id = record@id,
    title = record@title,
    title_source = record@title_source,
    response_count = unbox_int(record@response_count),
    created_at = record@created_at,
    updated_at = record@updated_at,
    client_info = client_info,
    nodes = lapply(record@nodes, v2_node_to_list),
    next_node_seq = unbox_int(record@next_node_seq),
    active_leaf = record@active_leaf,
    bookmark_state_id = record@bookmark_state_id
  )
  out <- v2_drop_null_fields(out)
  v2_merge_extra(out, record@extra)
}

# JSON round trip: stores receive detached, JSON-compatible plain lists.
# Unsupported objects and non-finite numbers reject here rather than leaking
# into a custom store.
v2_json_roundtrip <- function(x, ...) {
  wire <- jsonlite::toJSON(
    x,
    auto_unbox = TRUE,
    digits = 17,
    null = "null",
    pretty = FALSE,
    ...
  )
  jsonlite::fromJSON(wire, simplifyVector = FALSE)
}

v2_detach_record <- function(record) {
  v2_json_roundtrip(v2_record_to_list(record))
}

# --- Parsing back ----------------------------------------------------------

v2_extract_extra <- function(data, known) {
  extra_keys <- setdiff(names(data), known)
  if (length(extra_keys) == 0) {
    return(v2_empty_extra())
  }
  extra <- data[extra_keys]
  # Non-null unknown fields are preserved verbatim.
  extra[vapply(extra, function(v) !is.null(v), logical(1))]
}

v2_invalid_record <- function(message) {
  rlang::abort(message, class = "shinychat_error_invalid_record")
}

# The reader's type checks: a stored plain list is untrusted input, and
# `as.character()` / `as.integer()` coercion would otherwise turn a mistyped
# id or version into a different, plausible-looking value.
v2_check_object <- function(data, label) {
  if (!is.list(data)) {
    v2_invalid_record(paste0(label, " must be an object."))
  }
}

v2_check_string <- function(value, label, null_ok = FALSE) {
  if (is.null(value) && null_ok) {
    return(invisible())
  }
  if (!is.character(value) || length(value) != 1L || is.na(value)) {
    v2_invalid_record(paste0(label, " must be a string."))
  }
}

v2_check_list <- function(value, label) {
  if (!is.null(value) && !is.list(value)) {
    v2_invalid_record(paste0(label, " must be a list."))
  }
}

v2_state_entry_from_list <- function(data) {
  v2_check_object(data, "StateEntry")
  # `data` may legitimately be NULL: a null state value is the deliberate
  # exception that must survive compact serialization.
  v2_check_fields(data, c("kind", "version", "mode"), "StateEntry")
  v2_check_string(data$kind, "StateEntry kind")
  v2_check_string(data$mode, "StateEntry mode")
  if (
    !is.numeric(data$version) ||
      length(data$version) != 1L ||
      is.na(data$version) ||
      data$version != trunc(data$version)
  ) {
    v2_invalid_record("StateEntry version must be an integer.")
  }
  entry <- V2StateEntry(
    kind = as.character(data$kind),
    version = as.integer(data$version),
    mode = as.character(data$mode),
    data = data$data,
    extra = v2_extract_extra(
      data,
      c("kind", "version", "mode", "data")
    )
  )
  entry
}

v2_stored_message_from_list <- function(data) {
  v2_check_object(data, "StoredMessage")
  v2_check_fields(data, c("version", "role", "segments"), "StoredMessage")
  v2_check_string(data$role, "StoredMessage role")
  v2_check_list(data$segments, "StoredMessage segments")
  v2_check_list(data$attachments, "StoredMessage attachments")
  V2StoredMessage(
    version = as.integer(data$version),
    role = as.character(data$role),
    segments = as.list(data$segments),
    attachments = data$attachments,
    extra = v2_extract_extra(
      data,
      c("version", "role", "segments", "attachments")
    )
  )
}

v2_captured_message_from_list <- function(data) {
  v2_check_object(data, "CapturedMessage")
  v2_check_fields(data, c("role", "segments"), "CapturedMessage")
  v2_check_string(data$role, "CapturedMessage role")
  v2_check_list(data$segments, "CapturedMessage segments")
  v2_check_string(data$icon, "CapturedMessage icon", null_ok = TRUE)
  v2_check_list(data$attachments, "CapturedMessage attachments")
  V2CapturedMessage(
    role = as.character(data$role),
    segments = as.list(data$segments),
    icon = data$icon,
    attachments = data$attachments,
    extra = v2_extract_extra(data, c("role", "segments", "icon", "attachments"))
  )
}

v2_error_entry_from_list <- function(data) {
  v2_check_object(data, "ErrorEntry")
  v2_check_fields(data, "message", "ErrorEntry")
  v2_check_string(data$message, "ErrorEntry message")
  V2ErrorEntry(
    message = as.character(data$message),
    extra = v2_extract_extra(data, "message")
  )
}

v2_check_fields <- function(data, required, label) {
  missing <- required[vapply(
    required,
    function(k) is.null(data[[k]]),
    logical(1)
  )]
  if (length(missing) > 0) {
    rlang::abort(
      paste0(
        label,
        " is missing required fields: ",
        paste(missing, collapse = ", ")
      ),
      class = "shinychat_error_invalid_record"
    )
  }
}

v2_node_from_list <- function(data, node_id) {
  if (!is.list(data)) {
    rlang::abort(
      paste0("Node ", node_id, " must be an object."),
      class = "shinychat_error_invalid_record"
    )
  }
  v2_check_fields(
    data,
    c("created_at", "status"),
    paste0("Node ", node_id)
  )
  label <- paste0("Node ", node_id)
  v2_check_string(data$parent_id, paste0(label, " parent_id"), null_ok = TRUE)
  v2_check_string(
    data$selected_child,
    paste0(label, " selected_child"),
    null_ok = TRUE
  )
  v2_check_string(data$created_at, paste0(label, " created_at"))
  v2_check_string(data$status, paste0(label, " status"))
  if (
    !is.null(data$children) &&
      !(is.character(data$children) ||
        (is.list(data$children) &&
          all(vapply(data$children, rlang::is_string, logical(1)))))
  ) {
    v2_invalid_record(paste0(label, " children must be a list of node ids."))
  }
  v2_check_list(data$messages, paste0(label, " messages"))
  if (
    !is.null(data$state) &&
      (!is.list(data$state) ||
        (length(data$state) > 0 && !rlang::is_named(data$state)))
  ) {
    v2_invalid_record(paste0(label, " state must be an object."))
  }
  state <- if (is.null(data$state)) {
    structure(list(), names = character())
  } else {
    lapply(data$state, v2_state_entry_from_list)
  }
  status <- as.character(data$status)
  # A record whose nodes predate checkpoints (or whose writer omits null
  # fields) stores no value: derive it with Python's
  # ExchangeNode.checkpoint_state rule. An explicit value always wins --
  # an app-set `candidate`, or a failed `invalid` -- and the derived value
  # is materialized in the in-memory node and written on the next persist.
  # Python derives it lazily and keeps NULL in memory
  # (`ExchangeNode.checkpoint_state`), writing the derived value only in
  # persist_record_locked; the persisted result is the same.
  checkpoint <- if (is.null(data$checkpoint)) {
    if (!identical(status, "pending")) {
      # A settled exchange is a restorable position.
      "valid"
    } else if (
      is.null(data$parent_id) &&
        is.null(data$input) &&
        length(data$messages %||% list()) == 0L
    ) {
      # A pending, empty, parentless node is a fresh conversation root.
      "valid"
    } else {
      "candidate"
    }
  } else {
    data$checkpoint
  }
  node <- V2ExchangeNode(
    parent_id = data$parent_id,
    children = if (is.null(data$children)) {
      character(0)
    } else {
      as.character(unlist(data$children))
    },
    selected_child = data$selected_child,
    created_at = as.character(data$created_at),
    status = status,
    input = if (is.null(data$input)) {
      NULL
    } else {
      v2_stored_message_from_list(data$input)
    },
    messages = if (is.null(data$messages)) {
      list()
    } else {
      lapply(data$messages, v2_captured_message_from_list)
    },
    state = state,
    error = if (is.null(data$error)) {
      NULL
    } else {
      v2_error_entry_from_list(data$error)
    },
    checkpoint = checkpoint,
    not_sent = data$not_sent,
    extra = v2_extract_extra(
      data,
      c(
        "parent_id",
        "children",
        "selected_child",
        "created_at",
        "status",
        "input",
        "messages",
        "state",
        "error",
        "checkpoint",
        "not_sent"
      )
    )
  )
  node
}

# Validate every parent chain, including inactive branches. Cache the chains
# already checked so long shared prefixes are not traversed repeatedly.
v2_validate_parents <- function(nodes) {
  visited <- new.env(parent = emptyenv())
  for (id in names(nodes)) {
    cursor <- id
    while (!is.null(cursor)) {
      node <- nodes[[cursor]]
      if (is.null(node)) {
        rlang::abort(
          paste0("Dangling parent reference at ", cursor),
          class = "shinychat_error_invalid_record"
        )
      }
      previous <- visited[[cursor]]
      if (identical(previous, id)) {
        rlang::abort(
          paste0("Cycle detected in conversation nodes at ", cursor),
          class = "shinychat_error_invalid_record"
        )
      }
      if (!is.null(previous)) {
        break
      }
      visited[[cursor]] <- id
      cursor <- node@parent_id
    }
  }
}

# The typed reader. Every way a stored plain list can be malformed surfaces
# as `shinychat_error_invalid_record` (or, for a record from a newer writer,
# the unsupported-version error), never as a bare S7 validation or
# subscript error, so callers can treat "this record cannot be read" as one
# failure class.
v2_record_from_list <- function(data) {
  tryCatch(
    v2_parse_record(data),
    # One handler: with several, a handler's re-signal would be caught by
    # the sibling `error` handler.
    error = function(e) {
      if (
        inherits(
          e,
          c(
            "shinychat_error_invalid_record",
            "shinychat_error_unsupported_schema_version"
          )
        )
      ) {
        rlang::cnd_signal(e)
      }
      rlang::abort(
        "Malformed conversation record.",
        class = "shinychat_error_invalid_record",
        parent = e
      )
    }
  )
}

v2_parse_record <- function(data) {
  if (!is.list(data) || is.null(data$schema_version)) {
    rlang::abort(
      "Conversation record must be an object with a schema_version.",
      class = "shinychat_error_invalid_record"
    )
  }
  version <- check_schema_version(data$schema_version)
  if (!identical(version, 2L)) {
    rlang::abort(
      paste0("Expected a schema_version 2 record, got ", version),
      class = "shinychat_error_invalid_record"
    )
  }
  v2_check_fields(
    data,
    c("id", "title", "created_at", "updated_at", "nodes"),
    "ConversationRecord"
  )
  for (field in c("id", "title", "created_at", "updated_at")) {
    v2_check_string(data[[field]], paste0("ConversationRecord ", field))
  }
  v2_check_string(data$active_leaf, "ConversationRecord active_leaf", TRUE)
  if (
    !is.list(data$nodes) ||
      (length(data$nodes) > 0 && !rlang::is_named(data$nodes))
  ) {
    v2_invalid_record("ConversationRecord nodes must be an object.")
  }
  nodes <- lapply(names(data$nodes), function(id) {
    v2_node_from_list(data$nodes[[id]], id)
  })
  names(nodes) <- names(data$nodes)
  v2_validate_parents(nodes)
  if (!is.null(data$active_leaf) && !data$active_leaf %in% names(nodes)) {
    v2_invalid_record(
      paste0("Active leaf ", data$active_leaf, " is not a node of the record.")
    )
  }
  record <- V2Record(
    schema_version = 2L,
    id = as.character(data$id),
    title = as.character(data$title),
    title_source = data$title_source,
    response_count = as.integer(data$response_count %||% 0),
    created_at = as.character(data$created_at),
    updated_at = as.character(data$updated_at),
    client_info = data$client_info %||% list(),
    nodes = nodes,
    next_node_seq = as.integer(data$next_node_seq %||% 1),
    active_leaf = data$active_leaf,
    bookmark_state_id = data$bookmark_state_id,
    extra = v2_extract_extra(
      data,
      c(
        "schema_version",
        "id",
        "title",
        "title_source",
        "response_count",
        "created_at",
        "updated_at",
        "client_info",
        "nodes",
        "next_node_seq",
        "active_leaf",
        "bookmark_state_id"
      )
    )
  )
  # Exactly one root: a record with none or several is a corrupt tree.
  v2_root_id(record)
  record
}

v2_resolve_values <- function(record, node_id = record@active_leaf) {
  values <- stats::setNames(list(), character())
  for (id in v2_path_node_ids(record, node_id)) {
    entry <- record@nodes[[id]]@state[["shinychat:values"]]
    if (is.null(entry)) {
      next
    }
    data <- entry@data
    if (
      !identical(entry@kind, "shinychat:values") ||
        !identical(entry@version, 1L) ||
        !identical(entry@mode, "snapshot") ||
        !is.list(data) ||
        is.null(names(data))
    ) {
      rlang::abort("Invalid shinychat:values snapshot.")
    }
    values <- data
  }
  v2_json_roundtrip(values)
}

v2_canonical_values <- function(values) {
  if (!is.list(values) || (length(values) && !rlang::is_named(values))) {
    rlang::abort("History on_save must return a named list of values.")
  }
  validate <- function(x) {
    if (is.function(x) || is.environment(x)) {
      rlang::abort("History values cannot contain functions or environments.")
    }
    if ((is.double(x) || is.complex(x)) && any(is.nan(x) | is.infinite(x))) {
      rlang::abort("History values cannot contain NaN or infinite numbers.")
    }
    if (is.list(x)) {
      lapply(x, validate)
    }
  }
  validate(values)
  if (!length(values)) {
    values <- stats::setNames(list(), character())
  }
  data <- v2_json_roundtrip(values, na = "null")
  if (!is.list(data) || is.null(names(data))) {
    rlang::abort("History on_save values must serialize to a JSON object.")
  }
  data
}

v2_values_json <- function(data) {
  sort_keys <- function(x) {
    if (!is.list(x)) {
      return(x)
    }
    if (!is.null(names(x))) {
      x <- x[order(names(x), method = "radix")]
    }
    lapply(x, sort_keys)
  }
  jsonlite::toJSON(
    sort_keys(data),
    auto_unbox = TRUE,
    digits = 17,
    null = "null"
  )
}

v2_sparse_values_entry <- function(record, node_id, data) {
  key <- "shinychat:values"
  node <- record@nodes[[node_id]]
  entry <- function(data) new_v2_state_entry(key, 1L, "snapshot", data)
  previous <- v2_resolve_values(record, node_id)
  json <- v2_values_json(data)
  # Preserve the value that existing branches inherited before this capture.
  if (!identical(json, v2_values_json(previous))) {
    for (child_id in node@children) {
      # A not-sent node keeps inheriting its parent's current values.
      if (v2_node_not_sent(record@nodes[[child_id]])) {
        next
      }
      if (is.null(record@nodes[[child_id]]@state[[key]])) {
        record <- v2_set_state_entry(record, child_id, entry(previous))
      }
    }
  }
  if (
    !is.null(node@parent_id) &&
      identical(json, v2_values_json(v2_resolve_values(record, node@parent_id)))
  ) {
    if (!is.null(node@state[[key]])) {
      record@nodes[[node_id]]@state[[key]] <- NULL
      record@updated_at <- utcnow_iso()
    }
    return(record)
  }
  v2_set_state_entry(record, node_id, entry(data))
}

v2_node_not_sent <- function(node) {
  isTRUE(node@not_sent) &&
    identical(node@status, "error") &&
    identical(node@checkpoint, "invalid") &&
    !is.null(node@input)
}

v2_checkpoint_leaf <- function(record, id) {
  node <- record@nodes[[id]]
  children <- node@children
  timestamps <- vapply(
    children,
    function(child) record@nodes[[child]]@created_at,
    character(1)
  )
  candidates <- unique(c(
    node@selected_child,
    children[order(timestamps, seq_along(children), decreasing = TRUE)]
  ))
  for (child in candidates) {
    leaf <- v2_checkpoint_leaf(record, child)
    if (!is.null(leaf)) {
      return(leaf)
    }
  }
  if (identical(node@checkpoint, "valid") || v2_node_not_sent(node)) {
    id
  }
}

v2_checkpoint_siblings <- function(record, id) {
  parent <- record@nodes[[id]]@parent_id
  if (is.null(parent)) {
    return(list())
  }
  children <- record@nodes[[parent]]@children
  leaves <- lapply(stats::setNames(children, children), function(child) {
    v2_checkpoint_leaf(record, child)
  })
  Filter(Negate(is.null), leaves)
}

# A checkpoint position: a valid checkpoint or a known not-sent position.
v2_node_is_position <- function(node) {
  identical(node@checkpoint, "valid") || v2_node_not_sent(node)
}

# An unresolved record's active leaf is neither a valid checkpoint nor a
# known not-sent position: a Stop, a crash, a producer still running in
# another session, or an errored leaf whose capture failed.
v2_unresolved_record <- function(record) {
  leaf <- record@active_leaf
  !is.null(leaf) &&
    !is.null(record@nodes[[leaf]]) &&
    !v2_node_is_position(record@nodes[[leaf]])
}

# The nearest valid or not-sent ancestor of `leaf` (inclusive); the root when
# no position exists on the path.
v2_coherent_leaf <- function(record, leaf = record@active_leaf) {
  repeat {
    node <- record@nodes[[leaf]]
    if (v2_node_is_position(node) || is.null(node@parent_id)) {
      return(leaf)
    }
    leaf <- node@parent_id
  }
}

# The in-memory view an unresolved record is shown through: valid and
# not-sent nodes with their ancestors (structure only), `children` and
# `selected_child` repaired, pending messages cleared, and the active leaf
# moved to the coherent leaf. It is only ever displayed; never serialize it.
v2_isolated_view <- function(record) {
  leaf <- v2_coherent_leaf(record, record@active_leaf)
  root <- v2_root_id(record)
  keep <- root
  for (id in names(record@nodes)) {
    if (!v2_node_is_position(record@nodes[[id]])) {
      next
    }
    cursor <- id
    while (!is.null(cursor) && !cursor %in% keep) {
      keep <- c(keep, cursor)
      cursor <- record@nodes[[cursor]]@parent_id
    }
  }
  record@nodes <- record@nodes[names(record@nodes) %in% keep]
  for (id in names(record@nodes)) {
    node <- record@nodes[[id]]
    node@children <- node@children[node@children %in% keep]
    if (
      !is.null(node@selected_child) && !node@selected_child %in% node@children
    ) {
      stamps <- vapply(
        node@children,
        function(child) record@nodes[[child]]@created_at,
        character(1)
      )
      # Newest child; insertion order breaks timestamp ties.
      node@selected_child <- if (length(stamps)) {
        node@children[[max(which(stamps == max(stamps)))]]
      }
    }
    if (identical(node@status, "pending")) {
      node@messages <- list()
    }
    record@nodes[[id]] <- node
  }
  if (!v2_node_is_position(record@nodes[[root]]) && length(keep) == 1L) {
    record@nodes[[root]]@input <- NULL
    record@nodes[[root]]@messages <- list()
  }
  v2_set_active_leaf(record, leaf)
}
