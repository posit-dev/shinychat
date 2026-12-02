int_to_hex <- function(n, width = 13L) {
  hex_chars <- c(0:9, letters[1:6])
  digits <- character(0)
  while (n > 0) {
    digits <- c(hex_chars[(n %% 16) + 1], digits)
    n <- floor(n / 16)
  }
  hex <- paste0(digits, collapse = "")
  if (nchar(hex) < width) {
    hex <- paste0(strrep("0", width - nchar(hex)), hex)
  }
  hex
}

new_conversation_id <- function() {
  ms <- floor(as.numeric(Sys.time()) * 1000)
  timestamp_hex <- int_to_hex(ms, width = 13L)
  random_hex <- paste0(
    sprintf("%02x", sample.int(256L, 5L, replace = TRUE) - 1L),
    collapse = ""
  )
  paste0("c_", timestamp_hex, random_hex)
}

utcnow_iso <- function() {
  format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
}

# size_bytes must stay double, never integer -- narrowing overflows R's
# 32-bit integer range at ~2GB (see chat_history.R max_store_mb handling).
new_conversation_meta <- function(
  id,
  title,
  created_at,
  updated_at,
  size_bytes
) {
  list(
    id = id,
    title = title,
    created_at = created_at,
    updated_at = updated_at,
    size_bytes = size_bytes
  )
}

# `size_bytes` is the caller's storage footprint for this record (e.g.
# on-disk bytes, in-memory JSON size) -- required because it depends on the
# backend's storage format, not derivable from the record itself.
record_meta <- function(record, size_bytes) {
  new_conversation_meta(
    id = record$id,
    title = record$title,
    created_at = record$created_at,
    updated_at = record$updated_at,
    size_bytes = size_bytes
  )
}

MIN_SCHEMA_VERSION <- 1L
# Version 2 is the exchange-tree record written by the native v2 owner
# (chat_history_v2.R). The v1 controller never writes v2, so public v1
# behavior is unchanged; the widened gate exists so stores can accept v2
# snapshots from the v2 owner path.
MAX_SCHEMA_VERSION <- 2L

# Current version marker for stored UI messages. Older or unversioned UI is
# discarded at replay time and re-derived from the node's stored turns.
STORED_UI_VERSION <- 1L

# Build a stored UI message from merge_ellmer_turn_group() output.
# Mirrors Python's StoredMessage.from_chat_message.
build_stored_message_from_content <- function(
  role,
  content,
  session = NULL,
  attachments = NULL
) {
  parts <- content_to_parts(content)
  all_deps <- list()
  has_blocks <- any(vapply(parts, inherits, logical(1), "shinychat_block"))
  has_thinking <- any(vapply(
    parts,
    function(p) {
      is.character(p) && inherits(p, "shinychat_thinking")
    },
    logical(1)
  ))

  if (!has_blocks) {
    if (!has_thinking) {
      # Fast path: no thinking parts, so all character parts can be pasted
      # into a single segment (existing behavior).
      text <- paste(unlist(parts), collapse = "\n\n")
      is_html <- any(vapply(
        parts,
        function(p) {
          is.character(p) && inherits(p, "html")
        },
        logical(1)
      ))
      content_type <- if (is_html) "html" else "markdown"

      message <- list(
        version = STORED_UI_VERSION,
        role = role,
        segments = list(list(content = text, content_type = content_type))
      )

      if (is_html && !is.null(session)) {
        for (p in parts) {
          if (is.character(p) && inherits(p, "html")) {
            ui <- process_ui(p, session)
            all_deps <- c(all_deps, ui[["deps"]])
          }
        }
      }
    } else {
      # Thinking parts are present (no blocks): emit multiple segments
      # preserving order. Plain character parts are coalesced with each
      # other into markdown (or html) segments; thinking parts get their
      # own "thinking" segment.
      segments <- list()
      str_buf <- character(0)
      str_is_html <- FALSE

      flush_str_buf <- function() {
        if (length(str_buf) > 0) {
          ct <- if (str_is_html) "html" else "markdown"
          segments[[length(segments) + 1]] <<- list(
            content = paste(str_buf, collapse = "\n\n"),
            content_type = ct
          )
          str_buf <<- character(0)
          str_is_html <<- FALSE
        }
      }

      for (part in parts) {
        if (is.character(part) && inherits(part, "shinychat_thinking")) {
          flush_str_buf()
          segments[[length(segments) + 1]] <- list(
            content = as.character(part),
            content_type = "thinking"
          )
        } else if (is.character(part)) {
          is_html_part <- inherits(part, "html")
          if (is_html_part && !is.null(session)) {
            ui <- process_ui(part, session)
            all_deps <- c(all_deps, ui[["deps"]])
          }
          # If the html-ness changes, flush the buffer first so html and
          # plain markdown parts don't get coalesced into one segment.
          if (length(str_buf) > 0 && str_is_html != is_html_part) {
            flush_str_buf()
          }
          str_is_html <- str_is_html || is_html_part
          str_buf <- c(str_buf, as.character(part))
        } else {
          # Non-character, non-block part (e.g. shiny.tag): coerce to
          # character and treat as markdown.
          flush_str_buf()
          segments[[length(segments) + 1]] <- list(
            content = as.character(part),
            content_type = "markdown"
          )
        }
      }
      flush_str_buf()

      message <- list(
        version = STORED_UI_VERSION,
        role = role,
        segments = segments
      )
    }
  } else {
    # `segments` is interleaved: each entry is either a string segment
    # (content/content_type) or a structured block (distinguished by a
    # `type` field). Mirrors Python's interleaved StoredMessage.segments.
    segments <- list()

    for (part in parts) {
      if (inherits(part, "shinychat_block")) {
        block <- as.list(part)
        result <- process_block_deps(block, session)
        all_deps <- c(all_deps, result$deps)
        segments <- c(segments, list(result$block))
      } else if (is.character(part) && inherits(part, "shinychat_thinking")) {
        segments <- c(
          segments,
          list(list(
            content = as.character(part),
            content_type = "thinking"
          ))
        )
      } else if (is.character(part)) {
        is_html_part <- inherits(part, "html")
        if (is_html_part && !is.null(session)) {
          ui <- process_ui(part, session)
          all_deps <- c(all_deps, ui[["deps"]])
          segments <- c(
            segments,
            list(list(
              content = as.character(part),
              content_type = "html"
            ))
          )
        } else {
          segments <- c(
            segments,
            list(list(
              content = as.character(part),
              content_type = "markdown"
            ))
          )
        }
      } else if (
        inherits(part, c("shiny.tag", "shiny.tag.list", "htmlwidget"))
      ) {
        island_result <- if (!is.null(session)) {
          build_html_island_segments(part, session)
        } else {
          build_html_island_segments_static(part)
        }
        all_deps <- c(all_deps, island_result$deps)
        for (seg in island_result$segments) {
          segments <- c(segments, list(seg))
        }
      } else {
        segments <- c(
          segments,
          list(list(
            content = as.character(part),
            content_type = "markdown"
          ))
        )
      }
    }

    # Blocks-only (no string segments): add an empty string segment so
    # htmlDeps can ride on it and the wire always carries at least one
    # string segment.
    has_string_segment <- any(vapply(
      segments,
      function(seg) !"type" %in% names(seg),
      logical(1)
    ))
    if (!has_string_segment) {
      segments <- c(
        list(list(content = "", content_type = "markdown")),
        segments
      )
    }

    message <- list(
      version = STORED_UI_VERSION,
      role = role,
      segments = segments
    )
  }

  if (length(all_deps) > 0) {
    message$htmlDeps <- all_deps
  }

  if (!is.null(attachments) && length(attachments) > 0) {
    message$attachments <- attachments
  }

  message
}

# Normalize content into a list of parts (strings and shinychat_block objects).
content_to_parts <- function(content) {
  if (is.character(content) && !inherits(content, "shinychat_block")) {
    list(content)
  } else if (inherits(content, "shinychat_block")) {
    list(content)
  } else if (is.list(content)) {
    as.list(content)
  } else {
    list(as.character(content))
  }
}

# Derive stored UI messages from turn groups via contents_shinychat.
derive_stored_ui_messages <- function(live_groups, tools, session = NULL) {
  messages <- list()
  for (i in seq_along(live_groups)) {
    group <- live_groups[[i]]
    merged <- merge_ellmer_turn_group(group, tools = tools)
    if (is.null(merged)) {
      next
    }
    stored <- build_stored_message_from_content(
      role = merged$role,
      content = merged$content,
      session = session
    )
    messages <- c(messages, list(stored))
  }
  messages
}

# Stopgap: turn-derived UI mixes model-facing attachment content into user
# message bodies, so we re-serialize each attachment and subtract it here.
# The feat/history-exchange-tree rewrite captures user messages as displayed
# instead. Delete this and attachment_content_stripped when that lands.
strip_stored_attachment_content <- function(message) {
  attachments <- message$attachments
  if (
    !identical(message$role, "user") ||
      length(attachments) == 0 ||
      isTRUE(message$attachment_content_stripped)
  ) {
    return(message)
  }

  attachment_content <- lapply(attachments, function(attachment) {
    tryCatch(
      {
        rendered <- contents_shinychat(content_from_attachment(attachment))
        if (is.null(rendered)) NULL else as.character(rendered)
      },
      error = function(e) NULL
    )
  })
  attachment_content <- Filter(
    function(content) !is.null(content) && nzchar(content),
    attachment_content
  )

  segments <- message$segments
  for (suffix in rev(attachment_content)) {
    for (i in rev(seq_along(segments))) {
      segment <- segments[[i]]
      if ("type" %in% names(segment)) {
        next
      }
      content <- segment$content %||% ""
      if (identical(content, suffix)) {
        segments[[i]]$content <- ""
        break
      }
      separator_suffix <- paste0("\n\n", suffix)
      if (endsWith(content, separator_suffix)) {
        segments[[i]]$content <- substr(
          content,
          1L,
          nchar(content) - nchar(separator_suffix)
        )
        break
      }
    }
  }

  keep <- vapply(
    segments,
    function(segment) {
      "type" %in% names(segment) || nzchar(segment$content %||% "")
    },
    logical(1)
  )
  segments <- segments[keep]
  has_string_segment <- any(vapply(
    segments,
    function(segment) !"type" %in% names(segment),
    logical(1)
  ))
  if (!has_string_segment) {
    segments <- c(
      list(list(content = "", content_type = "markdown")),
      segments
    )
  }

  message$segments <- segments
  message$attachment_content_stripped <- TRUE
  message
}

# Check whether a stored UI list carries the current version. Older or
# unversioned UI returns FALSE and is discarded at replay time.
is_stored_ui_versioned <- function(stored) {
  if (!is.list(stored) || length(stored) == 0) {
    return(FALSE)
  }
  # Numeric-tolerant: JSON round-trips deserialize the marker as double.
  version <- stored[[1]]$version
  is.numeric(version) &&
    length(version) == 1L &&
    !is.na(version) &&
    version == STORED_UI_VERSION
}

# Re-derive stored UI from a node's turns at replay time (when stored UI is
# NULL or fails the version check). Falls back to text-only when turns are
# also missing.
derive_node_ui_from_turns <- function(node, tools, session = NULL) {
  turns <- node$turns
  if (is.null(turns) || length(turns) == 0) {
    return(list(list(
      version = STORED_UI_VERSION,
      role = "assistant",
      segments = list(list(content = "", content_type = "markdown"))
    )))
  }

  live_turns <- lapply(turns, ellmer::contents_replay, tools = tools)
  live_groups <- group_ellmer_turns(live_turns)

  messages <- derive_stored_ui_messages(
    live_groups,
    tools = tools,
    session = session
  )

  if (length(messages) == 0) {
    last_turn <- turns[[length(turns)]]
    last_turn_live <- ellmer::contents_replay(last_turn, tools = tools)
    return(list(list(
      version = STORED_UI_VERSION,
      role = ellmer_turn_effective_role(last_turn_live),
      segments = list(list(
        content = turn_fallback_markdown(last_turn),
        content_type = "markdown"
      ))
    )))
  }

  messages
}

# NULL means the record predates schema_version and is treated as version 1L.
check_schema_version <- function(version) {
  version <- if (is.null(version)) 1L else version
  is_scalar_integer <- is.integer(version) &&
    length(version) == 1L &&
    !is.na(version)
  if (
    !is_scalar_integer ||
      version < MIN_SCHEMA_VERSION ||
      version > MAX_SCHEMA_VERSION
  ) {
    version_label <- paste(utils::capture.output(dput(version)), collapse = " ")
    rlang::abort(
      paste0(
        "Unsupported conversation record schema version: ",
        version_label,
        " (supported: ",
        MIN_SCHEMA_VERSION,
        "-",
        MAX_SCHEMA_VERSION,
        ")"
      ),
      class = "shinychat_error_unsupported_schema_version"
    )
  }
  as.integer(version)
}

new_conversation_record <- function(title, client_info = list(), id = NULL) {
  now <- utcnow_iso()
  list(
    schema_version = 1L,
    id = id %||% new_conversation_id(),
    title = title,
    # NULL = timestamp-based title, no explicit source yet -- either LLM
    # titling hasn't finished (or was never enabled) or nothing has renamed
    # it. Distinct from "llm"/"user", which are always explicit and final.
    title_source = NULL,
    # Completed-response count for this conversation, incremented once per
    # genuinely-new on_response() call. Drives the "title after the second
    # response" trigger in HistoryController$on_response -- not derived from
    # turn/node counts, since those vary by client and tool-call structure.
    response_count = 0L,
    created_at = now,
    updated_at = now,
    client_info = client_info,
    nodes = list(),
    current_leaf = NULL,
    values = list(),
    bookmark_state_id = NULL
  )
}

record_path_node_ids <- function(record) {
  if (is.null(record$current_leaf)) {
    return(character(0))
  }

  ids <- character(0)
  current <- record$current_leaf
  seen <- character(0)
  while (!is.null(current)) {
    if (current %in% seen) {
      rlang::abort("Cycle detected in conversation node graph")
    }
    seen <- c(seen, current)
    ids <- c(current, ids)
    current <- record$nodes[[current]]$parent
  }
  ids
}

record_path_turns <- function(record) {
  ids <- record_path_node_ids(record)
  unlist(
    lapply(ids, function(id) record$nodes[[id]]$turns),
    recursive = FALSE
  )
}

record_turn_count <- function(record) {
  ids <- record_path_node_ids(record)
  sum(vapply(ids, function(id) length(record$nodes[[id]]$turns), integer(1)))
}

record_children_of <- function(record, node_id) {
  if (is.null(node_id)) {
    roots <- names(record$nodes)[
      vapply(record$nodes, function(n) is.null(n$parent), logical(1))
    ]
    if (length(roots) == 0) {
      return(character(0))
    }
    return(roots[order(as.integer(sub("^n_", "", roots)))])
  }
  children <- record$nodes[[node_id]]$children
  if (length(children) == 0) {
    return(character(0))
  }
  unlist(children, use.names = FALSE)
}

record_siblings_of <- function(record, node_id) {
  record_children_of(record, record$nodes[[node_id]]$parent)
}

record_subtree_leaf <- function(record, node_id) {
  children <- record_children_of(record, node_id)
  if (length(children) == 0) {
    return(node_id)
  }
  selected <- record$nodes[[node_id]]$selected_child
  next_id <- if (!is.null(selected) && selected %in% children) {
    selected
  } else {
    children[[length(children)]]
  }
  record_subtree_leaf(record, next_id)
}

# Move the active leaf and record, at every node on the new path, which child
# leads toward it. record_subtree_leaf() replays those pointers so navigating
# back into a sibling subtree returns to the last-viewed descendant. Off-path
# nodes are untouched, so each subtree keeps its own remembered position.
record_set_current_leaf <- function(record, node_id) {
  record$current_leaf <- node_id
  path <- record_path_node_ids(record)
  n <- length(path)
  for (i in seq_along(path)) {
    record$nodes[[path[[i]]]]$selected_child <- if (i < n) {
      path[[i + 1L]]
    } else {
      NULL
    }
  }
  record
}

record_path_sibling_metadata <- function(record) {
  result <- list()
  for (nid in record_path_node_ids(record)) {
    siblings <- record_siblings_of(record, nid)
    if (length(siblings) > 1) {
      result[[nid]] <- list(
        index = match(nid, siblings) - 1L,
        total = length(siblings)
      )
    }
  }
  result
}

# Rendered message count for a node. Mirrors replay_ui()'s NULL-ui fallback: a
# missing/empty `ui` still renders one fabricated message, so index math
# (record_node_id_for_message_index, send_sibling_metadata) stays aligned with
# the restored UI.
record_ui_message_count <- function(node) {
  if (length(node$ui) > 0) length(node$ui) else 1L
}

record_node_id_for_message_index <- function(record, index) {
  if (index < 0) {
    rlang::abort(paste0("Message index ", index, " out of range"))
  }
  cumulative <- 0L
  for (nid in record_path_node_ids(record)) {
    n_ui <- record_ui_message_count(record$nodes[[nid]])
    if (index < cumulative + n_ui) {
      return(nid)
    }
    cumulative <- cumulative + n_ui
  }
  rlang::abort(paste0("Message index ", index, " out of range"))
}

extend_record_linear <- function(
  record,
  recorded_turns,
  tools,
  session = NULL,
  attachments = NULL
) {
  existing_turn_count <- record_turn_count(record)
  new_turns_recorded <- recorded_turns[
    seq_along(recorded_turns) > existing_turn_count
  ]

  new_turns_live <- lapply(
    new_turns_recorded,
    ellmer::contents_replay,
    tools = tools
  )
  live_groups <- group_ellmer_turns(new_turns_live)

  new_groups <- list()
  cursor <- 0L
  for (i in seq_along(live_groups)) {
    size <- length(live_groups[[i]])
    new_groups[[i]] <- new_turns_recorded[(cursor + 1L):(cursor + size)]
    cursor <- cursor + size
  }

  existing_nums <- as.integer(
    sub("^n_", "", grep("^n_\\d+$", names(record$nodes), value = TRUE))
  )
  seq_start <- if (length(existing_nums) == 0) 1L else max(existing_nums) + 1L

  new_node_ids <- character(0)
  for (i in seq_along(new_groups)) {
    node_id <- sprintf("n_%04d", seq_start + i - 1L)
    record$nodes[[node_id]] <- list(
      parent = record$current_leaf,
      children = list(),
      turns = new_groups[[i]],
      ui = NULL
    )
    if (!is.null(record$current_leaf)) {
      record$nodes[[record$current_leaf]]$children <- c(
        record$nodes[[record$current_leaf]]$children,
        node_id
      )
    }
    record <- record_set_current_leaf(record, node_id)
    new_node_ids <- c(new_node_ids, node_id)
  }

  # Derive stored UI messages server-side from the turn groups.
  derived_messages <- derive_stored_ui_messages(
    live_groups,
    tools = tools,
    session = session
  )

  if (!is.null(attachments) && length(attachments) > 0) {
    user_index <- which(vapply(
      derived_messages,
      function(message) identical(message$role, "user"),
      logical(1)
    ))
    if (length(user_index) > 0) {
      derived_messages[[user_index[[1]]]]$attachments <- attachments
      derived_messages[[user_index[[1]]]] <-
        strip_stored_attachment_content(
          derived_messages[[user_index[[1]]]]
        )
    }
  }

  # Attach each derived message to its corresponding new node.
  for (i in seq_along(derived_messages)) {
    if (i <= length(new_node_ids)) {
      target <- new_node_ids[[i]]
      record$nodes[[target]]$ui <- c(
        record$nodes[[target]]$ui,
        list(derived_messages[[i]])
      )
    }
  }

  record$updated_at <- utcnow_iso()
  record
}
