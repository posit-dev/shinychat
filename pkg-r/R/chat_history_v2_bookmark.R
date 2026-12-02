# Bookmark pointer parsing and stamping (R10): a server bookmark carries
# this chat's position as `<id>_history_exchange_pointer =
# list(conversation_id, node_id)`; a bookmark written by a v1 server
# carries only the legacy `<id>_history_conversation_id` string and is read
# only. This file is the pure seam that parses one bookmark's values and
# stamps one out; deciding what to restore from the stamp at boot (D2) is
# `boot_history_owner_v2()` in `chat_history_v2.R`.

# Extract the conversation pointer from one bookmark's saved values.
#
# A v2 stamp is a `list(conversation_id, node_id)` under `stamp_key`; when
# it is absent, fall back to the legacy v1 conversation stamp under
# `legacy_key` (its pointer carries no node; the caller resolves it).
# A present-but-malformed value of either kind marks the outcome invalid
# instead of silently falling back. Ports Python's `_parse_bookmark_pointer`
# exactly: a present v2 value never reads the legacy key, and `NULL` under
# either key counts as absent.
#
# @param values The bookmark's saved values (a named list).
# @param stamp_key The v2 stamp key (`<id>_history_exchange_pointer`).
# @param legacy_key The v1 stamp key (`<id>_history_conversation_id`).
# @return A `list(pointer, invalid)`: `pointer` is a named
#   `list(conversation_id, node_id)` (a legacy pointer has a `NULL`
#   `node_id`) or `NULL`; `invalid` is TRUE only for a present-but-malformed
#   value, and it never co-occurs with a pointer.
v2_parse_bookmark_pointer <- function(values, stamp_key, legacy_key) {
  pointer <- values[[stamp_key]]
  if (!is.null(pointer)) {
    if (
      is.list(pointer) &&
        length(pointer) == 2L &&
        setequal(names(pointer), c("conversation_id", "node_id")) &&
        rlang::is_string(pointer$conversation_id) &&
        nzchar(pointer$conversation_id) &&
        rlang::is_string(pointer$node_id) &&
        nzchar(pointer$node_id)
    ) {
      return(list(
        pointer = list(
          conversation_id = pointer$conversation_id,
          node_id = pointer$node_id
        ),
        invalid = FALSE
      ))
    }
    return(list(pointer = NULL, invalid = TRUE))
  }
  # A bookmark written by a v1 server carries only the legacy conversation
  # stamp. The v2 pointer above keeps precedence when both keys exist; a
  # present-but-invalid v2 pointer still fails loudly rather than silently
  # falling back.
  legacy <- values[[legacy_key]]
  if (!is.null(legacy)) {
    if (rlang::is_string(legacy) && nzchar(legacy)) {
      return(list(
        pointer = list(conversation_id = legacy, node_id = NULL),
        invalid = FALSE
      ))
    }
    return(list(pointer = NULL, invalid = TRUE))
  }
  list(pointer = NULL, invalid = FALSE)
}

# Stamp this chat's current pointer into a bookmark state's values.
#
# A `NULL` pointer (no record yet, no selected leaf, or a viewer whose
# source is not writable: an interrupted viewer never stamps, R11) writes
# nothing, leaving any older stamp in the state untouched.
#
# @param owner A `HistoryOwnerV2`.
# @param stamp_key The v2 stamp key (`<id>_history_exchange_pointer`).
# @param state The bookmark state Shiny hands to an `onBookmark` callback;
#   its `values` is written in place.
v2_stamp_bookmark_pointer <- function(owner, stamp_key, state) {
  pointer <- owner$bookmark_pointer()
  if (is.null(pointer)) {
    return(invisible())
  }
  state$values[[stamp_key]] <- pointer
  invisible()
}
