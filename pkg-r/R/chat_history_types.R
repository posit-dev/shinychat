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
# 32-bit integer range at ~2GB (see HistoryOwnerV2's max_store_mb handling
# in chat_history_v2.R).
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
# (chat_history_v2.R); the widened gate exists so stores can accept its
# snapshots. Version 1 records are only read, through the v1 importer
# (chat_history_v1_import.R).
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

# The shared record keeps a message's server-serialized HTML dependencies on
# its first string segment as `html_deps` (Python's `StoredSegment.html_deps`),
# so a fresh browser session can register them on replay. `deps` are the
# serialized dependencies a message collected while it was built or emitted.
# A message with no string segment gets an empty markdown one to carry them,
# as the wire always carries at least one string segment.
segments_with_html_deps <- function(segments, deps) {
  deps <- unique(deps)
  if (length(deps) == 0) {
    return(segments)
  }
  is_string <- vapply(
    segments,
    function(seg) !"type" %in% names(seg),
    logical(1)
  )
  if (!any(is_string)) {
    segments <- c(list(list(content = "", content_type = "markdown")), segments)
    is_string <- c(TRUE, is_string)
  }
  first <- which(is_string)[[1]]
  segments[[first]]$html_deps <- deps
  segments
}

# Every dependency the string segments of a stored message carry, in order.
# `NULL` when there are none, so the replay envelope omits `html_deps`.
segments_html_deps <- function(segments) {
  deps <- list()
  for (seg in segments) {
    if (!"type" %in% names(seg)) {
      deps <- c(deps, seg$html_deps)
    }
  }
  deps <- unique(deps)
  if (length(deps) > 0) deps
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
