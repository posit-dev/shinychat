# Conversation records and exchange-tree operations
#
# Editing an earlier message opens a sibling branch instead of replacing the
# original. One conversation record holds all its branches in `nodes`, a map
# keyed by node ID. The stored `active_leaf` names the selected node, if any.
# Replay reads captured messages along the path from the root to that node.
# Each parent's `selected_child` remembers a branch choice there.
#
# A node links to its parent and children and can hold the input, captured
# messages, versioned model and app state, and the response outcome.
# The `checkpoint` field tracks continuation state separately: a node can
# carry a visible reply without being a checkpoint.
#
# The S7 types describe the fields R works with. This file also provides tree
# operations, state resolution along a path, and conversion to and from plain
# lists. The owner in `chat_history_v2.R` decides when to capture, restore,
# or save; the model client supplies context, and the store persists snapshots.

hist_v2_status_values <- c("pending", "ok", "error", "cancelled")
hist_v2_checkpoint_values <- c("candidate", "valid", "invalid")
hist_v2_state_modes <- c("delta", "snapshot")

hist_v2_enum_validator <- function(values, label) {
  function(value) {
    if (is.null(value)) {
      return(NULL)
    }
    if (!rlang::is_string(value) || !value %in% values) {
      paste0(label, " must be one of: ", paste(values, collapse = ", "))
    }
  }
}

HistV2StateEntry <- S7::new_class(
  "HistV2StateEntry",
  properties = list(
    kind = S7::class_character,
    version = S7::class_integer,
    mode = S7::new_property(
      S7::class_character,
      validator = hist_v2_enum_validator(hist_v2_state_modes, "mode")
    ),
    data = S7::class_any,
    extra = S7::class_list
  )
)

# The record envelope's `schema_version` is the effective version of the whole
# v2 message contract, so a stored message carries no version of its own.
# `version` is a legacy v1 cached-UI marker, kept when a record already has one
# (R builds before this change, v1 imports) and never invented or required.
HistV2StoredMessage <- S7::new_class(
  "HistV2StoredMessage",
  properties = list(
    version = NULL | S7::class_integer,
    role = S7::class_character,
    segments = S7::class_list,
    attachments = S7::class_list | NULL,
    extra = S7::class_list
  )
)

HistV2CapturedMessage <- S7::new_class(
  "HistV2CapturedMessage",
  properties = list(
    role = S7::class_character,
    segments = S7::class_list,
    icon = S7::class_character | NULL,
    attachments = S7::class_list | NULL,
    extra = S7::class_list
  )
)

HistV2ErrorEntry <- S7::new_class(
  "HistV2ErrorEntry",
  properties = list(
    message = S7::class_character,
    extra = S7::class_list
  )
)

hist_v2_empty_extra <- function() {
  structure(list(), names = character())
}

# S7 unions default to their first type, so nullable fields put NULL first.
HistV2ExchangeNode <- S7::new_class(
  "HistV2ExchangeNode",
  properties = list(
    parent_id = NULL | S7::class_character,
    children = S7::class_character,
    selected_child = NULL | S7::class_character,
    created_at = S7::new_property(
      S7::class_character,
      default = quote(utcnow_iso())
    ),
    status = S7::new_property(
      S7::class_character,
      validator = hist_v2_enum_validator(hist_v2_status_values, "status"),
      default = "pending"
    ),
    input = NULL | HistV2StoredMessage,
    messages = S7::class_list,
    state = S7::new_property(
      S7::class_list,
      default = quote(structure(list(), names = character()))
    ),
    error = NULL | HistV2ErrorEntry,
    checkpoint = S7::new_property(
      S7::class_character,
      validator = hist_v2_enum_validator(
        hist_v2_checkpoint_values,
        "checkpoint"
      ),
      default = "candidate"
    ),
    not_sent = NULL | S7::class_logical,
    extra = S7::new_property(
      S7::class_list,
      default = quote(hist_v2_empty_extra())
    )
  )
)

HistV2Record <- S7::new_class(
  "HistV2Record",
  properties = list(
    schema_version = S7::new_property(S7::class_integer, default = 2L),
    id = S7::class_character,
    title = S7::class_character,
    title_source = NULL | S7::class_character,
    response_count = S7::new_property(S7::class_integer, default = 0L),
    created_at = S7::new_property(
      S7::class_character,
      default = quote(utcnow_iso())
    ),
    updated_at = S7::new_property(
      S7::class_character,
      default = quote(created_at)
    ),
    client_info = S7::class_list,
    nodes = S7::new_property(
      S7::class_list,
      default = quote(list(n_0000 = HistV2ExchangeNode(checkpoint = "valid")))
    ),
    next_node_seq = S7::new_property(S7::class_integer, default = 1L),
    # Select the default root only when creating a tree, not rehydrating one.
    active_leaf = S7::new_property(
      NULL | S7::class_character,
      default = quote(if (missing(nodes)) names(nodes)[[1L]])
    ),
    bookmark_state_id = NULL | S7::class_character,
    bookmark_node_id = NULL | S7::class_character,
    extra = S7::new_property(
      S7::class_list,
      default = quote(hist_v2_empty_extra())
    )
  )
)

# Fresh capture starts without unknown fields. These factories normalize the
# state version; readers call the classes directly to preserve recorded
# versions and unknown fields. A fresh stored message has no version.
new_hist_v2_state_entry <- function(kind, version, mode, data) {
  HistV2StateEntry(
    kind = kind,
    version = as.integer(version),
    mode = mode,
    data = data,
    extra = hist_v2_empty_extra()
  )
}

new_hist_v2_stored_message <- function(role, segments, attachments = NULL) {
  HistV2StoredMessage(
    role = role,
    segments = segments,
    attachments = attachments,
    extra = hist_v2_empty_extra()
  )
}

new_hist_v2_captured_message <- function(
  role,
  segments,
  icon = NULL,
  attachments = NULL
) {
  HistV2CapturedMessage(
    role = role,
    segments = segments,
    icon = icon,
    attachments = attachments,
    extra = hist_v2_empty_extra()
  )
}

# Fresh records take only metadata here; the class supplies the initial tree.
new_hist_v2_record <- function(title, client_info = list(), id = NULL) {
  HistV2Record(
    id = id %||% new_conversation_id(),
    title = title,
    client_info = client_info
  )
}

# Add a pending child under `parent_id` (the selected node by default) and
# select the child. The caller supplies prepared input and handles admission
# and persistence; opening a node does not itself admit input.
hist_v2_open_exchange <- function(record, input = NULL, parent_id = NULL) {
  if (is.null(parent_id)) {
    parent_id <- record@active_leaf
  }
  if (is.null(parent_id) || is.null(record@nodes[[parent_id]])) {
    hist_v2_invalid_record("Cannot open an exchange without a parent node.")
  }
  exchange_id <- sprintf("n_%04d", record@next_node_seq)
  while (!is.null(record@nodes[[exchange_id]])) {
    record@next_node_seq <- record@next_node_seq + 1L
    exchange_id <- sprintf("n_%04d", record@next_node_seq)
  }
  record@nodes[[exchange_id]] <- HistV2ExchangeNode(
    parent_id = parent_id,
    input = input
  )
  parent <- record@nodes[[parent_id]]
  parent@children <- c(parent@children, exchange_id)
  record@nodes[[parent_id]] <- parent
  record@next_node_seq <- record@next_node_seq + 1L
  record@active_leaf <- exchange_id
  record@updated_at <- utcnow_iso()
  record
}

# Open an inputless position under the selected node and select it. Standalone
# UI that no accepted input explains (a complete `chat_append()` with no open
# exchange) lives here: attribution is positional (`input = NULL`), so no
# schema field marks it. Unlike `hist_v2_open_exchange()`, which an ordinary
# submission uses without recording a selection, this sets `selected_child`
# along the whole path (Python's `open_inputless_exchange()`), so navigation
# and bookmarks name the position the UI actually occupies.
hist_v2_open_inputless_exchange <- function(record) {
  parent_id <- record@active_leaf
  opened <- hist_v2_open_exchange(record, input = NULL, parent_id = parent_id)
  hist_v2_set_active_leaf(opened, opened@active_leaf)
}

# Reverse links are redundant with parent_id and may be omitted on read.
# Preserve stored order, then append omitted links in creation order. Reuse
# the index to avoid rescanning parent pointers during recursive traversal.
hist_v2_children_by_id <- function(record) {
  children <- lapply(record@nodes, function(node) node@children)
  omitted <- lapply(record@nodes, function(node) character(0))
  for (id in names(record@nodes)) {
    parent <- record@nodes[[id]]@parent_id
    if (
      !is.null(parent) &&
        parent %in% names(children) &&
        !id %in% children[[parent]]
    ) {
      omitted[[parent]] <- c(omitted[[parent]], id)
    }
  }
  for (parent in names(omitted)) {
    ids <- omitted[[parent]]
    if (length(ids) > 1L) {
      timestamps <- map_chr(ids, function(id) record@nodes[[id]]@created_at)
      ids <- ids[order(timestamps, seq_along(ids))]
    }
    children[[parent]] <- c(children[[parent]], ids)
  }
  children
}

# Stored paths follow parent_id; a readable record can omit the reverse link.
hist_v2_has_children <- function(record, node_id) {
  length(record@nodes[[node_id]]@children) > 0L ||
    any(map_lgl(record@nodes, function(node) {
      identical(node@parent_id, node_id)
    }))
}

hist_v2_check_capture_target <- function(record, node_id) {
  if (hist_v2_has_children(record, node_id)) {
    rlang::abort(paste0(
      "Cannot capture state on exchange '",
      node_id,
      "' with children."
    ))
  }
}

# A state entry this version recaptures is replaced whole: the old entry's
# unknown fields described the old data.
hist_v2_set_state_entry <- function(record, node_id, entry) {
  node <- record@nodes[[node_id]]
  if (is.null(node)) {
    hist_v2_invalid_record(paste0("Unknown exchange node: ", node_id))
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
HIST_V2_ERROR_GENERIC <- "The response could not be completed."
HIST_V2_ERROR_STREAM_START <- "The response stream could not be started."
HIST_V2_ERROR_STREAM_TERMINAL <- "The response stream could not be completed."
HIST_V2_ERROR_NOT_SENT <- "Message not sent."
HIST_V2_ERROR_MESSAGES <- c(
  HIST_V2_ERROR_GENERIC,
  HIST_V2_ERROR_STREAM_START,
  HIST_V2_ERROR_STREAM_TERMINAL,
  HIST_V2_ERROR_NOT_SENT
)
HIST_V2_ERROR_MAX_CHARS <- 256L

hist_v2_normalize_error_message <- function(message) {
  value <- if (is.character(message) && length(message) == 1L) message else ""
  if (is.na(value) || !validUTF8(value)) {
    value <- ""
  }
  # Control and format characters and line/paragraph separators become
  # spaces; whitespace runs collapse.
  value <- gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]", " ", value, perl = TRUE)
  value <- trimws(gsub("[\\s\\p{Z}]+", " ", value, perl = TRUE))
  if (!nzchar(value)) {
    value <- HIST_V2_ERROR_GENERIC
  }
  if (nchar(value) > HIST_V2_ERROR_MAX_CHARS) {
    value <- paste0(substr(value, 1L, HIST_V2_ERROR_MAX_CHARS - 3L), "...")
  }
  value
}

hist_v2_project_error_message <- function(message) {
  value <- hist_v2_normalize_error_message(message)
  if (value %in% HIST_V2_ERROR_MESSAGES) value else HIST_V2_ERROR_GENERIC
}

hist_v2_finish_exchange <- function(record, node_id, status, error = NULL) {
  node <- record@nodes[[node_id]]
  if (is.null(node)) {
    hist_v2_invalid_record(paste0("Unknown exchange node: ", node_id))
  }
  node@status <- status
  node@error <- if (is.null(error)) {
    NULL
  } else {
    HistV2ErrorEntry(
      message = hist_v2_project_error_message(error),
      extra = hist_v2_empty_extra()
    )
  }
  record@nodes[[node_id]] <- node
  record@updated_at <- utcnow_iso()
  record
}

# Root-to-node ids following parent pointers; aborts on cycles or dangling
# references so a corrupt graph fails loudly.
hist_v2_path_node_ids <- function(record, node_id = NULL) {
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
      hist_v2_invalid_record(paste0(
        "Cycle detected in conversation nodes at ",
        cursor
      ))
    }
    node <- record@nodes[[cursor]]
    if (is.null(node)) {
      hist_v2_invalid_record(paste0("Dangling parent reference at ", cursor))
    }
    path <- c(cursor, path)
    cursor <- node@parent_id
  }
  path
}

# Zero-based display offsets along the selected path, matching Python's
# `iter_visible_inputs()`: an input-bearing node's `input` occupies one row of
# the rendered transcript and each stored message occupies one more.
# Inputless positions contribute only their messages.
hist_v2_display_path <- function(record) {
  nodes <- record@nodes[hist_v2_path_node_ids(record)]
  offsets <- integer(length(nodes))
  offset <- 0L
  for (i in seq_along(nodes)) {
    offsets[[i]] <- offset
    offset <- offset +
      as.integer(!is.null(nodes[[i]]@input)) +
      length(nodes[[i]]@messages)
  }
  list(nodes = nodes, offsets = offsets)
}

# The messages the selected path displays, in replay order, as the wire-ready
# message lists `restore_history_message()` takes: each input-bearing node's
# `input` (the user's row), then its stored messages. Python's
# `_replay_exchange_display()` produces the same sequence.
hist_v2_display_messages <- function(record) {
  messages <- list()
  for (node_id in hist_v2_path_node_ids(record)) {
    node <- record@nodes[[node_id]]
    if (!is.null(node@input)) {
      messages[[length(messages) + 1L]] <- hist_v2_stored_message_to_list(
        node@input
      )
    }
    for (message in node@messages) {
      messages[[length(messages) + 1L]] <- hist_v2_captured_message_to_list(
        message
      )
    }
  }
  messages
}

hist_v2_set_active_leaf <- function(record, node_id) {
  path <- hist_v2_path_node_ids(record, node_id)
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

hist_v2_root_id <- function(record) {
  roots <- names(record@nodes)[
    map_lgl(record@nodes, function(n) is.null(n@parent_id))
  ]
  if (length(roots) != 1L) {
    hist_v2_invalid_record(paste0(
      "Conversation record must have exactly one root node; found ",
      length(roots)
    ))
  }
  roots
}

# External pointers do not survive R serialization: base serialize()
# replaces them with NULL, so a JSON roundtrip would silently drop them
# (older R versions even restore the empty stub without erroring). Refuse
# them up front so capture fails safely on every R version.
hist_v2_contains_externalptr <- function(x) {
  if (is.list(x)) {
    return(any(vapply(x, hist_v2_contains_externalptr, logical(1))))
  }
  inherits(x, "externalptr")
}

# Serialize one recorded (contents_record) turn to canonical JSON for prefix
# comparison. This preserves classed values such as tool-result displays.
# Decode it too: serializeJSON() writes some values that unserializeJSON()
# cannot restore, and capture must reject those before publishing a checkpoint.
hist_v2_canonical_turn_json <- function(recorded_turn) {
  if (hist_v2_contains_externalptr(recorded_turn)) {
    rlang::abort("Could not preserve a recorded turn for conversation history.")
  }
  tryCatch(
    {
      json <- jsonlite::serializeJSON(recorded_turn, digits = 17)
      jsonlite::unserializeJSON(json)
      json
    },
    error = function(e) {
      rlang::abort(
        "Could not preserve a recorded turn for conversation history.",
        parent = e
      )
    }
  )
}

# The parent's effective recorded context, or NULL when no node on its
# path holds a turns entry. hist_v2_resolve_turns() returns an empty list
# both for that and for a recorded empty context; only the latter is a
# usable baseline.
hist_v2_path_has_turns_entry <- function(record, node_id) {
  any(map_lgl(
    hist_v2_path_node_ids(record, node_id),
    function(id) !is.null(record@nodes[[id]]@state[["shinychat:turns"]])
  ))
}

hist_v2_recorded_turns_baseline <- function(record, node_id) {
  if (hist_v2_path_has_turns_entry(record, node_id)) {
    hist_v2_resolve_turns(record, node_id)
  }
}

# Exact-prefix delta policy: an exact prefix stores only the added suffix;
# an unchanged context stores an empty delta; anything else (compaction,
# truncation, rewritten earlier turns, or no usable baseline, signalled by a
# NULL `parent_turns`) stores a complete snapshot.
hist_v2_turns_entry_for <- function(parent_turns, child_turns) {
  # Validate every turn, including snapshots and suffixes that prefix
  # comparison does not inspect.
  child_json <- lapply(child_turns, hist_v2_canonical_turn_json)
  if (is.null(parent_turns)) {
    return(new_hist_v2_state_entry(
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
        child_json[seq_len(n_parent)],
        lapply(parent_turns, hist_v2_canonical_turn_json)
      ))
  if (is_prefix) {
    suffix <- if (length(child_turns) > n_parent) {
      child_turns[(n_parent + 1L):length(child_turns)]
    } else {
      list()
    }
    new_hist_v2_state_entry(
      kind = "shinychat:turns",
      version = 1L,
      mode = "delta",
      data = suffix
    )
  } else {
    new_hist_v2_state_entry(
      kind = "shinychat:turns",
      version = 1L,
      mode = "snapshot",
      data = as.list(child_turns)
    )
  }
}

HIST_V2_TURNS_VERSION <- 1L

# The state entry names this client reads. R has no hook registry, so these
# three are the whole known set; any other name was written by a client that
# knows more, and applying the record without it would silently drop state.
HIST_V2_KNOWN_STATE_ENTRY_KINDS <- c(
  "shinychat:turns",
  "shinychat:system_prompt",
  "shinychat:values"
)

# Side-effect-free: fail closed on a state entry this client cannot apply
# anywhere on the path to `node_id`. Storage still preserves unknown entries
# byte for byte; only applying (restore, rewind, navigation) refuses them.
hist_v2_check_known_state_entries <- function(
  record,
  node_id = record@active_leaf,
  phase = "restore"
) {
  for (id in hist_v2_path_node_ids(record, node_id)) {
    for (name in names(record@nodes[[id]]@state)) {
      if (!name %in% HIST_V2_KNOWN_STATE_ENTRY_KINDS) {
        rlang::abort(
          paste0("Unsupported ", phase, " state entry '", name, "'."),
          class = "shinychat_error_unknown_state_entry"
        )
      }
    }
  }
  invisible(NULL)
}

# The kinds Python's history writes under the same entry names (Python
# stores chatlas turns as JSON objects). Schema 2 promises display-only
# interchange: an entry of a known name whose kind is Python's is *foreign*.
# It is preserved untouched and never applied. Foreign turns or prompt make
# the model context unavailable (`model_unavailable`); foreign values skip
# `on_restore` (`app_restore_failed`). Any other unexpected kind stays
# malformed.
HIST_V2_FOREIGN_STATE_KINDS <- list(
  "shinychat:turns" = c("chatlas", "turns"),
  "shinychat:system_prompt" = "system_prompt",
  "shinychat:values" = "values"
)

hist_v2_is_foreign_entry <- function(name, entry) {
  rlang::is_string(entry@kind) &&
    entry@kind %in% HIST_V2_FOREIGN_STATE_KINDS[[name]]
}

# Recoverable restrictions on continuation, independent of source isolation.
HIST_V2_RESTRICTION_REASONS <- c("model_unavailable", "app_restore_failed")

# Resolve the recorded turns for a node by walking root-to-node and applying
# snapshots and deltas. Delta inheritance is the sparse rule: a missing entry
# inherits the nearest effective ancestor.
hist_v2_resolve_turns <- function(record, node_id = NULL) {
  path <- hist_v2_path_node_ids(record, node_id)
  entries <- lapply(path, function(id) {
    record@nodes[[id]]@state[["shinychat:turns"]]
  })
  entries <- Filter(Negate(is.null), entries)
  foreign <- map_lgl(entries, function(entry) {
    hist_v2_is_foreign_entry("shinychat:turns", entry)
  })
  # A malformed entry anywhere on the path fails before an unsupported
  # version is reported, so only well-formed unsupported context is
  # classified as unavailable. Foreign turns are never inspected.
  for (entry in entries[!foreign]) {
    if (
      !identical(entry@kind, "shinychat:turns") ||
        !entry@mode %in% c("snapshot", "delta") ||
        !is.list(entry@data)
    ) {
      rlang::abort("Invalid shinychat:turns entry.")
    }
  }
  if (any(foreign)) {
    rlang::abort(
      "Recorded model turns were written by another shinychat language.",
      class = "shinychat_error_model_context_unsupported"
    )
  }
  for (entry in entries) {
    if (!identical(entry@version, HIST_V2_TURNS_VERSION)) {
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
hist_v2_resolve_system_prompt <- function(record, node_id = NULL) {
  path <- hist_v2_path_node_ids(record, node_id)
  prompt <- NULL
  for (id in path) {
    entry <- record@nodes[[id]]@state[["shinychat:system_prompt"]]
    if (is.null(entry)) {
      next
    }
    if (hist_v2_is_foreign_entry("shinychat:system_prompt", entry)) {
      rlang::abort(
        "The recorded system prompt was written by another shinychat language.",
        class = "shinychat_error_model_context_unsupported"
      )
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

# Capture the live prompt on a childless node, like Python's capture hook:
# every model capture writes a fresh whole-value snapshot, so an entry from
# admission cannot survive a terminal capture just because the live prompt
# matches the parent's. A live `NULL` is absence: with no effective ancestor
# prompt the node records nothing (clearing any stale entry), and otherwise it
# records "" so the absence is not replaced by the ancestor's prompt.
hist_v2_capture_system_prompt <- function(record, node_id, prompt) {
  node <- record@nodes[[node_id]]
  inherited <- if (!is.null(node@parent_id)) {
    hist_v2_resolve_system_prompt(record, node@parent_id)
  }
  if (is.null(prompt) && is.null(inherited)) {
    node@state[["shinychat:system_prompt"]] <- NULL
    record@nodes[[node_id]] <- node
    record@updated_at <- utcnow_iso()
    return(record)
  }
  hist_v2_set_state_entry(
    record,
    node_id,
    new_hist_v2_state_entry(
      kind = "shinychat:system_prompt",
      version = 1L,
      mode = "snapshot",
      data = prompt %||% ""
    )
  )
}

# --- Serialization ---------------------------------------------------------

# The stored lists follow Python's schema version 2
# (`pkg-py/src/shinychat/_history_types.py`). The reader keeps non-null
# unknown fields in `extra` so a write can preserve them when it has not
# replaced the object they describe.
hist_v2_merge_extra <- function(out, extra) {
  extra <- hist_v2_drop_null_fields(extra)
  for (key in names(extra)) {
    out[[key]] <- extra[[key]]
  }
  out
}

# Recorded model turns hold R types plain JSON cannot represent (a double
# `version`, typed `NA` usage fields, numeric vectors). They are stored as
# type-preserving `serializeJSON()` strings, so reading one back needs no
# repair. A turn that is already a plain list (a fixture shared with Python,
# which has no R types) passes through unchanged.
hist_v2_encode_turn <- function(turn) {
  if (is.list(turn)) {
    # digits = 17 keeps every recorded double exactly representable on the
    # way back out; the default (8) silently rounds values like 1/3.
    as.character(jsonlite::serializeJSON(turn, digits = 17))
  } else {
    turn
  }
}

hist_v2_decode_turn <- function(turn) {
  if (!is.character(turn) || length(turn) != 1L) {
    return(turn)
  }
  tryCatch(
    jsonlite::unserializeJSON(turn),
    error = function(e) {
      hist_v2_invalid_record(
        "StateEntry turn is not a recorded turn.",
        parent = e
      )
    }
  )
}

hist_v2_state_entry_to_list <- function(entry) {
  out <- list(
    kind = entry@kind,
    version = unbox_int(entry@version),
    mode = entry@mode
  )
  # Null is a state value, not an absent entry: `data` is always written.
  data <- entry@data
  if (identical(entry@kind, "shinychat:turns") && is.list(data)) {
    data <- lapply(data, hist_v2_encode_turn)
  }
  out["data"] <- list(data)
  hist_v2_merge_extra(out, entry@extra)
}

hist_v2_stored_message_to_list <- function(message) {
  out <- list(
    role = message@role,
    segments = lapply(message@segments, hist_v2_drop_null_fields)
  )
  if (!is.null(message@version)) {
    out <- c(list(version = unbox_int(message@version)), out)
  }
  if (!is.null(message@attachments)) {
    out$attachments <- message@attachments
  }
  hist_v2_merge_extra(out, message@extra)
}

hist_v2_captured_message_to_list <- function(message) {
  out <- list(
    role = message@role,
    segments = lapply(message@segments, hist_v2_drop_null_fields)
  )
  if (!is.null(message@icon)) {
    out$icon <- message@icon
  }
  if (!is.null(message@attachments)) {
    out$attachments <- message@attachments
  }
  hist_v2_merge_extra(out, message@extra)
}

hist_v2_error_entry_to_list <- function(entry) {
  hist_v2_merge_extra(list(message = entry@message), entry@extra)
}

hist_v2_node_to_list <- function(node) {
  out <- list(
    parent_id = node@parent_id,
    children = as.list(node@children),
    selected_child = node@selected_child,
    created_at = node@created_at,
    status = node@status,
    input = if (is.null(node@input)) {
      NULL
    } else {
      hist_v2_stored_message_to_list(node@input)
    },
    messages = lapply(node@messages, hist_v2_captured_message_to_list),
    state = lapply(node@state, hist_v2_state_entry_to_list),
    error = if (is.null(node@error)) {
      NULL
    } else {
      hist_v2_error_entry_to_list(node@error)
    },
    checkpoint = node@checkpoint,
    not_sent = node@not_sent
  )
  out <- hist_v2_drop_null_fields(out)
  hist_v2_merge_extra(out, node@extra)
}

# Compact optional fields one level at a time, including those in `extra`.
# A state entry's `data` is always written: null can be its recorded value.
hist_v2_drop_null_fields <- function(x) {
  x[vapply(x, function(v) !is.null(v), logical(1))]
}

unbox_int <- function(x) {
  if (length(x) == 1L) as.integer(x) else x
}

hist_v2_record_to_list <- function(record) {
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
    nodes = lapply(record@nodes, hist_v2_node_to_list),
    next_node_seq = unbox_int(record@next_node_seq),
    active_leaf = record@active_leaf,
    bookmark_state_id = record@bookmark_state_id,
    bookmark_node_id = record@bookmark_node_id
  )
  out <- hist_v2_drop_null_fields(out)
  hist_v2_merge_extra(out, record@extra)
}

# JSON round trip: stores receive detached, JSON-compatible plain lists.
# Unsupported objects and non-finite numbers reject here rather than leaking
# into a custom store.
hist_v2_json_roundtrip <- function(x, ...) {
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

hist_v2_detach_record <- function(record) {
  hist_v2_json_roundtrip(hist_v2_record_to_list(record))
}

# Validate a candidate capture without replacing its typed values or publishing
# it. The caller can still fall back to the previous capture on failure.
hist_v2_check_serializable <- function(record) {
  hist_v2_detach_record(record)
  invisible(record)
}

# --- Parsing back ----------------------------------------------------------

hist_v2_extract_extra <- function(data, known) {
  extra_keys <- setdiff(names(data), known)
  if (length(extra_keys) == 0) {
    return(hist_v2_empty_extra())
  }
  extra <- data[extra_keys]
  # Non-null unknown fields are preserved verbatim.
  extra[vapply(extra, function(v) !is.null(v), logical(1))]
}

hist_v2_invalid_record <- function(message, parent = NULL) {
  rlang::abort(
    message,
    class = "shinychat_error_invalid_record",
    parent = parent,
    call = rlang::caller_env()
  )
}

# The reader's type checks: a stored plain list is untrusted input, and
# `as.character()` / `as.integer()` coercion would otherwise turn a mistyped
# id or version into a different, plausible-looking value.
hist_v2_check_object <- function(data, label) {
  if (!is.list(data)) {
    hist_v2_invalid_record(paste0(label, " must be an object."))
  }
}

hist_v2_check_string <- function(value, label, null_ok = FALSE) {
  if (is.null(value) && null_ok) {
    return(invisible())
  }
  if (!is.character(value) || length(value) != 1L || is.na(value)) {
    hist_v2_invalid_record(paste0(label, " must be a string."))
  }
}

hist_v2_check_list <- function(value, label) {
  if (!is.null(value) && !is.list(value)) {
    hist_v2_invalid_record(paste0(label, " must be a list."))
  }
}

hist_v2_state_entry_from_list <- function(data) {
  hist_v2_check_object(data, "StateEntry")
  # `data` may legitimately be NULL: a null state value is the deliberate
  # exception that must survive compact serialization.
  hist_v2_check_fields(data, c("kind", "version", "mode"), "StateEntry")
  hist_v2_check_string(data$kind, "StateEntry kind")
  hist_v2_check_string(data$mode, "StateEntry mode")
  if (
    !is.numeric(data$version) ||
      length(data$version) != 1L ||
      is.na(data$version) ||
      data$version != trunc(data$version)
  ) {
    hist_v2_invalid_record("StateEntry version must be an integer.")
  }
  entry_data <- data$data
  if (identical(data$kind, "shinychat:turns") && is.list(entry_data)) {
    entry_data <- lapply(entry_data, hist_v2_decode_turn)
  }
  entry <- HistV2StateEntry(
    kind = as.character(data$kind),
    version = as.integer(data$version),
    mode = as.character(data$mode),
    data = entry_data,
    extra = hist_v2_extract_extra(
      data,
      c("kind", "version", "mode", "data")
    )
  )
  entry
}

hist_v2_stored_message_from_list <- function(data) {
  hist_v2_check_object(data, "StoredMessage")
  hist_v2_check_fields(data, c("role", "segments"), "StoredMessage")
  # An absent or null `version` is the unversioned v2 shape. A present legacy
  # marker must be a whole number, so it round-trips as written.
  if (
    !is.null(data$version) &&
      (!is.numeric(data$version) ||
        length(data$version) != 1L ||
        is.na(data$version) ||
        abs(data$version) > .Machine$integer.max ||
        data$version != trunc(data$version))
  ) {
    hist_v2_invalid_record("StoredMessage version must be an integer.")
  }
  hist_v2_check_string(data$role, "StoredMessage role")
  hist_v2_check_list(data$segments, "StoredMessage segments")
  hist_v2_check_list(data$attachments, "StoredMessage attachments")
  HistV2StoredMessage(
    version = if (is.null(data$version)) NULL else as.integer(data$version),
    role = as.character(data$role),
    segments = as.list(data$segments),
    attachments = data$attachments,
    extra = hist_v2_extract_extra(
      data,
      c("version", "role", "segments", "attachments")
    )
  )
}

hist_v2_captured_message_from_list <- function(data) {
  hist_v2_check_object(data, "CapturedMessage")
  hist_v2_check_fields(data, c("role", "segments"), "CapturedMessage")
  hist_v2_check_string(data$role, "CapturedMessage role")
  hist_v2_check_list(data$segments, "CapturedMessage segments")
  hist_v2_check_string(data$icon, "CapturedMessage icon", null_ok = TRUE)
  hist_v2_check_list(data$attachments, "CapturedMessage attachments")
  HistV2CapturedMessage(
    role = as.character(data$role),
    segments = as.list(data$segments),
    icon = data$icon,
    attachments = data$attachments,
    extra = hist_v2_extract_extra(
      data,
      c("role", "segments", "icon", "attachments")
    )
  )
}

hist_v2_error_entry_from_list <- function(data) {
  hist_v2_check_object(data, "ErrorEntry")
  hist_v2_check_fields(data, "message", "ErrorEntry")
  hist_v2_check_string(data$message, "ErrorEntry message")
  HistV2ErrorEntry(
    message = as.character(data$message),
    extra = hist_v2_extract_extra(data, "message")
  )
}

hist_v2_check_fields <- function(data, required, label) {
  missing <- required[vapply(
    required,
    function(k) is.null(data[[k]]),
    logical(1)
  )]
  if (length(missing) > 0) {
    hist_v2_invalid_record(paste0(
      label,
      " is missing required fields: ",
      paste(missing, collapse = ", ")
    ))
  }
}

hist_v2_node_from_list <- function(data, node_id) {
  if (!is.list(data)) {
    hist_v2_invalid_record(paste0("Node ", node_id, " must be an object."))
  }
  hist_v2_check_fields(
    data,
    c("created_at", "status"),
    paste0("Node ", node_id)
  )
  label <- paste0("Node ", node_id)
  hist_v2_check_string(
    data$parent_id,
    paste0(label, " parent_id"),
    null_ok = TRUE
  )
  hist_v2_check_string(
    data$selected_child,
    paste0(label, " selected_child"),
    null_ok = TRUE
  )
  hist_v2_check_string(data$created_at, paste0(label, " created_at"))
  hist_v2_check_string(data$status, paste0(label, " status"))
  if (
    !is.null(data$children) &&
      !(is.character(data$children) ||
        (is.list(data$children) &&
          all(vapply(data$children, rlang::is_string, logical(1)))))
  ) {
    hist_v2_invalid_record(paste0(
      label,
      " children must be a list of node ids."
    ))
  }
  hist_v2_check_list(data$messages, paste0(label, " messages"))
  if (
    !is.null(data$state) &&
      (!is.list(data$state) ||
        (length(data$state) > 0 && !rlang::is_named(data$state)))
  ) {
    hist_v2_invalid_record(paste0(label, " state must be an object."))
  }
  state <- if (is.null(data$state)) {
    structure(list(), names = character())
  } else {
    lapply(data$state, hist_v2_state_entry_from_list)
  }
  status <- as.character(data$status)
  # Older records can omit the `checkpoint` field. Use the same fallback
  # as Python for a missing value, but keep any explicit classification.
  # R sets the fallback when reading the node; Python derives it on demand.
  # Both write the classification on the next save.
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
  node <- HistV2ExchangeNode(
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
      hist_v2_stored_message_from_list(data$input)
    },
    messages = if (is.null(data$messages)) {
      list()
    } else {
      lapply(data$messages, hist_v2_captured_message_from_list)
    },
    state = state,
    error = if (is.null(data$error)) {
      NULL
    } else {
      hist_v2_error_entry_from_list(data$error)
    },
    checkpoint = checkpoint,
    not_sent = data$not_sent,
    extra = hist_v2_extract_extra(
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
hist_v2_validate_parents <- function(nodes) {
  visited <- new.env(parent = emptyenv())
  for (id in names(nodes)) {
    cursor <- id
    while (!is.null(cursor)) {
      node <- nodes[[cursor]]
      if (is.null(node)) {
        hist_v2_invalid_record(paste0("Dangling parent reference at ", cursor))
      }
      previous <- visited[[cursor]]
      if (identical(previous, id)) {
        hist_v2_invalid_record(paste0(
          "Cycle detected in conversation nodes at ",
          cursor
        ))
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
hist_v2_record_from_list <- function(data) {
  tryCatch(
    hist_v2_parse_record(data),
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
      hist_v2_invalid_record("Malformed conversation record.", parent = e)
    }
  )
}

hist_v2_parse_record <- function(data) {
  if (!is.list(data) || is.null(data$schema_version)) {
    hist_v2_invalid_record(
      "Conversation record must be an object with a schema_version."
    )
  }
  version <- check_schema_version(data$schema_version)
  if (!identical(version, 2L)) {
    hist_v2_invalid_record(
      paste0("Expected a schema_version 2 record, got ", version)
    )
  }
  hist_v2_check_fields(
    data,
    c("id", "title", "created_at", "updated_at", "nodes"),
    "ConversationRecord"
  )
  for (field in c("id", "title", "created_at", "updated_at")) {
    hist_v2_check_string(data[[field]], paste0("ConversationRecord ", field))
  }
  hist_v2_check_string(data$active_leaf, "ConversationRecord active_leaf", TRUE)
  if (
    !is.list(data$nodes) ||
      (length(data$nodes) > 0 && !rlang::is_named(data$nodes))
  ) {
    hist_v2_invalid_record("ConversationRecord nodes must be an object.")
  }
  nodes <- lapply(names(data$nodes), function(id) {
    hist_v2_node_from_list(data$nodes[[id]], id)
  })
  names(nodes) <- names(data$nodes)
  hist_v2_validate_parents(nodes)
  if (!is.null(data$active_leaf) && !data$active_leaf %in% names(nodes)) {
    hist_v2_invalid_record(
      paste0("Active leaf ", data$active_leaf, " is not a node of the record.")
    )
  }
  record <- HistV2Record(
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
    bookmark_node_id = data$bookmark_node_id,
    extra = hist_v2_extract_extra(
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
        "bookmark_state_id",
        "bookmark_node_id"
      )
    )
  )
  # Exactly one root: a record with none or several is a corrupt tree.
  hist_v2_root_id(record)
  record
}

# The nearest recorded values entry wins. When it is another language's
# (foreign) entry, the values are not this app's to restore: abort with
# `shinychat_error_foreign_values` (see hist_v2_restorable_values()).
hist_v2_resolve_values <- function(record, node_id = record@active_leaf) {
  values <- stats::setNames(list(), character())
  foreign <- FALSE
  for (id in hist_v2_path_node_ids(record, node_id)) {
    entry <- record@nodes[[id]]@state[["shinychat:values"]]
    if (is.null(entry)) {
      next
    }
    foreign <- hist_v2_is_foreign_entry("shinychat:values", entry)
    if (foreign) {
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
  if (foreign) {
    rlang::abort(
      "The recorded app values were written by another shinychat language.",
      class = "shinychat_error_foreign_values"
    )
  }
  hist_v2_json_roundtrip(values)
}

hist_v2_warn_foreign_values <- function() {
  rlang::warn(
    "Chat history did not restore the app state: the saved values were written by another shinychat language. The conversation is shown read-only."
  )
}

# The values to hand `on_restore`, or NULL when they are foreign.
hist_v2_restorable_values <- function(record, node_id = record@active_leaf) {
  tryCatch(
    hist_v2_resolve_values(record, node_id),
    shinychat_error_foreign_values = function(e) NULL
  )
}

hist_v2_canonical_values <- function(values) {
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
  data <- hist_v2_json_roundtrip(values, na = "null")
  if (!is.list(data) || is.null(names(data))) {
    rlang::abort("History on_save values must serialize to a JSON object.")
  }
  data
}

hist_v2_values_json <- function(data) {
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

hist_v2_sparse_values_entry <- function(record, node_id, data) {
  key <- "shinychat:values"
  node <- record@nodes[[node_id]]
  entry <- function(data) new_hist_v2_state_entry(key, 1L, "snapshot", data)
  json <- hist_v2_values_json(data)
  if (
    !is.null(node@parent_id) &&
      identical(
        json,
        hist_v2_values_json(hist_v2_resolve_values(record, node@parent_id))
      )
  ) {
    if (!is.null(node@state[[key]])) {
      record@nodes[[node_id]]@state[[key]] <- NULL
      record@updated_at <- utcnow_iso()
    }
    return(record)
  }
  hist_v2_set_state_entry(record, node_id, entry(data))
}

# --- Restorable positions and isolated views -------------------------------

# A known terminal incomplete position (Python's `node_is_terminal_incomplete`):
# an input-bearing node that ended without a continuation checkpoint, either
# because admission failed (`error` with the `not_sent` marker) or because
# Stop settled it (`cancelled` with an explicit `invalid` checkpoint). Ordinary
# ellmer Stop nodes captured at the final drain become valid and continuable;
# only ineligible producers (no-pull, slash, arbitrary) stay display-only,
# browsable with Retry/Edit from their valid parent. A legacy `cancelled` node
# with no explicit checkpoint derives `valid` and stays an ordinary checkpoint.
hist_v2_node_not_sent <- function(node) {
  identical(node@checkpoint, "invalid") &&
    !is.null(node@input) &&
    (identical(node@status, "cancelled") ||
      (identical(node@status, "error") && isTRUE(node@not_sent)))
}

# Any accepted input whose checkpoint is `invalid` denies ordinary typed
# follow-up (Python's `node_denies_typed_followup`), whatever its status or
# `not_sent` marker. The live model is not known to hold the displayed
# exchange, so admitting a child could silently drop it from later model
# context. An inputless invalid position has no displayed input to lose and
# stays continuable. A superset of `hist_v2_node_not_sent()`, which keeps its
# own "never sent / cancelled" meaning.
hist_v2_node_denies_typed_followup <- function(node) {
  !is.null(node@input) && identical(node@checkpoint, "invalid")
}

# An input whose response finished (`ok`, or `error`) but whose checkpoint
# is explicitly `invalid`, e.g. a failed `on_save` or model capture
# (Python's `node_is_restorable_invalid_terminal`). Overlaps
# `hist_v2_node_not_sent()` for `error` + `not_sent`, which is harmless.
# Not a checkpoint or sibling-navigation destination; an isolated view
# keeps it only as an ancestor of a checkpoint.
hist_v2_node_restorable_invalid_terminal <- function(node) {
  !is.null(node@input) &&
    node@status %in% c("ok", "error") &&
    identical(node@checkpoint, "invalid")
}

# Positions `restore()` selects as-is, without isolation and never passed
# to `on_restore`; typed follow-up is denied
# (`hist_v2_node_denies_typed_followup()`).
hist_v2_node_restores_as_terminal <- function(node) {
  hist_v2_node_not_sent(node) || hist_v2_node_restorable_invalid_terminal(node)
}

hist_v2_checkpoint_leaf <- function(record, id, children_by_id = NULL) {
  if (is.null(children_by_id)) {
    children_by_id <- hist_v2_children_by_id(record)
  }
  node <- record@nodes[[id]]
  children <- children_by_id[[id]]
  timestamps <- map_chr(
    children,
    function(child) record@nodes[[child]]@created_at
  )
  candidates <- unique(c(
    node@selected_child,
    children[order(timestamps, seq_along(children), decreasing = TRUE)]
  ))
  for (child in candidates) {
    leaf <- hist_v2_checkpoint_leaf(record, child, children_by_id)
    if (!is.null(leaf)) {
      return(leaf)
    }
  }
  if (identical(node@checkpoint, "valid") || hist_v2_node_not_sent(node)) {
    id
  }
}

hist_v2_checkpoint_siblings <- function(record, id, children_by_id = NULL) {
  parent <- record@nodes[[id]]@parent_id
  if (is.null(parent)) {
    return(list())
  }
  if (is.null(children_by_id)) {
    children_by_id <- hist_v2_children_by_id(record)
  }
  children <- children_by_id[[parent]]
  leaves <- lapply(stats::setNames(children, children), function(child) {
    hist_v2_checkpoint_leaf(record, child, children_by_id)
  })
  Filter(Negate(is.null), leaves)
}

# Restore and branch navigation target a restorable position: a checkpoint
# (a node with valid continuation state) or a terminal not-sent node. The
# latter can be shown but not continued. A live owner can select a pending
# node while its response is still running.
hist_v2_node_is_restorable <- function(node) {
  identical(node@checkpoint, "valid") || hist_v2_node_not_sent(node)
}

# On restore, a record requires isolation if its selected node is not a
# restorable position. The response might still be running in another
# session, have been interrupted, or have ended without a valid capture.
# Show an isolated view instead of taking over that record. A finished `ok` or
# `error` exchange whose capture failed is the exception: nothing is still
# producing it, so it restores selected (see
# `hist_v2_node_restorable_invalid_terminal()`).
hist_v2_record_requires_isolation <- function(record) {
  leaf <- record@active_leaf
  !is.null(leaf) &&
    !is.null(record@nodes[[leaf]]) &&
    !hist_v2_node_is_restorable(record@nodes[[leaf]]) &&
    !hist_v2_node_restorable_invalid_terminal(record@nodes[[leaf]])
}

# Walk from `leaf` toward the root to find the first restorable position.
# If none exists, use the root as a fallback for display only.
hist_v2_nearest_restorable <- function(record, leaf = record@active_leaf) {
  repeat {
    node <- record@nodes[[leaf]]
    if (hist_v2_node_is_restorable(node) || is.null(node@parent_id)) {
      return(leaf)
    }
    leaf <- node@parent_id
  }
}

# The isolated view is an in-memory, display-only projection. Keep the
# root, restorable positions, and ancestors that connect them. Repair child
# links and clear messages on pending nodes. Select the nearest restorable
# position on the original path (or its root fallback). Never serialize or
# persist this projection, even after the user browses to another node.
hist_v2_isolated_view <- function(record) {
  leaf <- hist_v2_nearest_restorable(record, record@active_leaf)
  root <- hist_v2_root_id(record)
  keep <- root
  for (id in names(record@nodes)) {
    if (!hist_v2_node_is_restorable(record@nodes[[id]])) {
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
      stamps <- map_chr(
        node@children,
        function(child) record@nodes[[child]]@created_at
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
  if (!hist_v2_node_is_restorable(record@nodes[[root]]) && length(keep) == 1L) {
    record@nodes[[root]]@input <- NULL
    record@nodes[[root]]@messages <- list()
  }
  hist_v2_set_active_leaf(record, leaf)
}
