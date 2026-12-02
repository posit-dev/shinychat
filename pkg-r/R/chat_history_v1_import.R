# Pure v1 -> v2 conversation-record import (schema 1 -> exchange tree).
# Mirrors pkg-py/src/shinychat/_history_v1.py for every shape a released
# v1 writer or an editor of v1 history can produce: linear records,
# branching and regenerated responses, multiple roots, interrupted
# inputs and the damaged records (stale or one-sided pointers, orphaned
# parents, dangling current_leaf) that import best-effort.
#
# One deliberate divergence from the Python record shape (router
# decision on shinychat#jvr6): an input-bearing exchange's messages lead
# with the input row as a captured identity copy, exactly like native
# v2 capture, because R's display replay and exchange-index bookkeeping
# count the input row inside `messages`. Python instead keeps the input
# out of `node.messages` and projects it separately on replay. Imported
# records are therefore structurally indistinguishable from native v2
# records.
#
# The transform is pure data: no session, no store, no IO, and the input
# v1 plain list is never mutated. Lossy steps (dropped display messages)
# are collected into the returned `warnings` character vector -- never
# emitted -- so the read gate that upgrades on read can surface each
# warning once instead of re-warning on every read.

# Classify a v1 node by its display messages: the first message's role
# decides, exactly as Python's `_message_class` does. A node whose display
# is empty (all messages dropped) is neutral.
v1_message_class <- function(messages) {
  if (length(messages) == 0) {
    return("neutral")
  }
  if (identical(messages[[1]]@role, "user")) {
    "input"
  } else {
    "response"
  }
}

# Per-node display messages, following the released replay fidelity rule:
# versioned stored UI is carried verbatim; unversioned or missing UI is
# discarded and re-derived from the node's turns (no session, so rich
# content degrades to its static form and never errors). User-attachment
# model content is stripped either way. Messages that cannot be
# represented in a v2 record (system role, or failing V2StoredMessage
# validation) are dropped with a warning naming the node.
#
# Returns list(display = <named list of V2StoredMessage lists>,
# warnings = <character>).
v1_display_messages <- function(record, warns = character()) {
  display <- list()
  for (nid in names(record$nodes)) {
    node <- record$nodes[[nid]]
    if (is_stored_ui_versioned(node$ui)) {
      raw <- node$ui
    } else {
      if (length(node$ui) > 0 && length(node$turns) == 0) {
        warns <- c(
          warns,
          paste0(
            "conversation ",
            record$id,
            ": node '",
            nid,
            "' carried ",
            length(node$ui),
            " stored UI message(s) but no turns to re-derive display from;",
            " the message(s) were dropped"
          )
        )
      } else if (length(node$ui) > 1) {
        warns <- c(
          warns,
          paste0(
            "conversation ",
            record$id,
            ": node '",
            nid,
            "' carried ",
            length(node$ui),
            " stored UI message(s) without a version marker, but only one",
            " display message can be re-derived from its turns; ",
            length(node$ui) - 1L,
            " message(s) were dropped"
          )
        )
      }
      raw <- derive_node_ui_from_turns(node, tools = list(), session = NULL)
    }

    messages <- list()
    for (raw_message in raw) {
      stripped <- strip_stored_attachment_content(raw_message)
      # The strip flag is a v1-only guard, not part of V2StoredMessage.
      stripped$attachment_content_stripped <- NULL
      outcome <- tryCatch(
        list(stored = v2_stored_message_from_list(stripped)),
        error = function(e) list(error = conditionMessage(e))
      )
      if (!is.null(outcome$error)) {
        warns <- c(
          warns,
          paste0(
            "conversation ",
            record$id,
            ": node '",
            nid,
            "' had a stored UI message that cannot be represented in the",
            " exchange-tree record (invalid message: ",
            outcome$error,
            "); it was dropped"
          )
        )
        next
      }
      if (identical(outcome$stored@role, "system")) {
        warns <- c(
          warns,
          paste0(
            "conversation ",
            record$id,
            ": node '",
            nid,
            "' had a stored UI message that cannot be represented in the",
            " exchange-tree record (system role); it was dropped"
          )
        )
        next
      }
      messages <- c(messages, list(outcome$stored))
    }
    display[[nid]] <- messages
  }
  list(display = display, warnings = warns)
}

# One display message as an exchange's input: a fresh stored message
# (regenerate siblings each keep their own copy, never a shared object),
# with empty attachments dropped to NULL.
v1_input_message <- function(stored) {
  V2StoredMessage(
    version = stored@version,
    role = stored@role,
    segments = stored@segments,
    attachments = if (length(stored@attachments) > 0) {
      stored@attachments
    } else {
      NULL
    },
    extra = v2_empty_extra()
  )
}

# The best-effort active leaf for a record whose stored current_leaf names
# no node: walk from the root following selected_child pointers, falling
# back to the last child as v1 itself does. Aborts on a cycle.
v1_best_effort_leaf <- function(exchanges, root_id) {
  cursor <- root_id
  visited <- character(0)
  while (length(exchanges[[cursor]]@children) > 0) {
    if (cursor %in% visited) {
      rlang::abort(
        paste0("Cycle detected in conversation nodes at ", cursor),
        class = "shinychat_error_invalid_record"
      )
    }
    visited <- c(visited, cursor)
    node <- exchanges[[cursor]]
    selected <- node@selected_child
    children <- node@children
    cursor <- if (!is.null(selected) && selected %in% children) {
      selected
    } else {
      children[[length(children)]]
    }
  }
  cursor
}


# One display message as captured exchange content: icon is always NULL
# on import (icons are a live-capture concern), empty attachments drop to
# NULL like Python's CapturedMessage.from_stored_message.
v1_captured_message <- function(stored) {
  new_v2_captured_message(
    role = stored@role,
    segments = stored@segments,
    icon = NULL,
    attachments = if (length(stored@attachments) > 0) {
      stored@attachments
    } else {
      NULL
    }
  )
}

# The container shapes the import indexes into. Python validates a v1
# record through pydantic (a missing `nodes` defaults to an empty tree; a
# wrongly typed container is a validation error), so a custom store's
# malformed plain list aborts here, before anything downstream indexes into
# it and silently imports an empty or half-read conversation. Content
# problems inside a well-typed container (undecodable turns, unversioned UI,
# dangling pointers) stay best-effort imports.
v1_check_record_shape <- function(record) {
  invalid <- function(what) {
    rlang::abort(
      paste0("Malformed v1 conversation record: ", what, "."),
      class = "shinychat_error_invalid_record"
    )
  }
  if (!is.list(record)) {
    invalid("the record must be an object")
  }
  is_string_or_null <- function(x) {
    is.null(x) || (is.character(x) && length(x) == 1L && !is.na(x))
  }
  if (!is_string_or_null(record$current_leaf)) {
    invalid("`current_leaf` must be a string")
  }
  nodes <- record$nodes
  if (is.null(nodes)) {
    return(invisible())
  }
  if (!is.list(nodes) || (length(nodes) > 0 && !rlang::is_named(nodes))) {
    invalid("`nodes` must be an object keyed by node id")
  }
  for (nid in names(nodes)) {
    node <- nodes[[nid]]
    label <- paste0("node '", nid, "'")
    if (!is.list(node)) {
      invalid(paste0(label, " must be an object"))
    }
    for (field in c("turns", "ui")) {
      if (!is.null(node[[field]]) && !is.list(node[[field]])) {
        invalid(paste0(label, " `", field, "` must be a list"))
      }
    }
    if (
      !is.null(node$children) &&
        !is.list(node$children) &&
        !is.character(node$children)
    ) {
      invalid(paste0(label, " `children` must be a list of node ids"))
    }
    for (field in c("parent", "selected_child")) {
      if (!is_string_or_null(node[[field]])) {
        invalid(paste0(label, " `", field, "` must be a string"))
      }
    }
  }
  invisible()
}

# Import a released-v1 record as a v2 exchange-tree record, following
# Python's import_v1_record_with_warnings for every shape a released writer
# or an editor of v1 history can produce: branching and regenerated
# responses (sibling pair exchanges sharing the input), multiple roots
# (re-parented under the synthesized root), interrupted inputs (cancelled
# bare exchanges), pointerless records, and the damaged shapes -- stale or
# one-sided pointers, orphaned parents, a dangling current_leaf -- that
# import best-effort. Returns list(record = <V2Record>,
# warnings = <character>), where `warnings` names genuinely lossy steps
# only. Every imported exchange is a restorable position (checkpoint
# "valid"), so an imported record is never unresolved.
v2_import_v1_record <- function(record) {
  v1_check_record_shape(record)
  derived <- v1_display_messages(record)
  display <- derived$display
  warns <- derived$warnings

  nodes <- record$nodes
  node_ids <- names(nodes)
  klass <- lapply(display, v1_message_class)

  # The children of each node that name an existing node, first occurrence
  # only: a duplicated or dangling children entry never reaches the v2
  # tree.
  existing_children <- stats::setNames(
    lapply(node_ids, function(nid) {
      children <- as.character(unlist(nodes[[nid]]$children))
      unique(children[children %in% node_ids])
    }),
    node_ids
  )

  # The v1 record's root level: parentless nodes, plus nodes whose stored
  # parent names no node in the record. Both re-parent under the
  # synthesized root.
  root_level <- node_ids[vapply(
    node_ids,
    function(nid) {
      parent <- nodes[[nid]]$parent
      is.null(parent) || !parent %in% node_ids
    },
    logical(1)
  )]

  # The synthesized root never collides with a v1 node id: membership
  # checks only, never id parsing (foreign/custom ids are tolerated).
  root_id <- "n_0000"
  k <- 1
  while (root_id %in% node_ids) {
    root_id <- paste0("n_0000_", k)
    k <- k + 1
  }

  # The pointer stored on `nid` when it names an existing child. v1's own
  # rule: a selected_child that does not name an existing child of the
  # node is ignored -- whether stale (it names no node in the record) or
  # one-sided (it names a real node missing from this node's children
  # list) -- and v1's fallback applies. Every pass below resolves pointers
  # through this one predicate, so an ignored pointer can never reach the
  # v2 record.
  stored_pointer <- function(nid) {
    selected <- nodes[[nid]]$selected_child
    if (is.null(selected) || !selected %in% existing_children[[nid]]) {
      return(NULL)
    }
    selected
  }

  # The child v1 itself would follow from this node. Mirrors v1's
  # subtree_leaf rule: the stored pointer when it names an existing child,
  # else the last child. Records written before the pointer existed (py
  # 0.6.x never stored selected_child at all) therefore keep their real
  # continuation -- the last response -- instead of sprouting phantom
  # bare exchanges for every user turn.
  effective_selected <- function(nid) {
    selected <- stored_pointer(nid)
    if (!is.null(selected)) {
      return(selected)
    }
    children <- existing_children[[nid]]
    if (length(children) > 0) {
      children[[length(children)]]
    } else {
      NULL
    }
  }

  # Whether input node `nid` also keeps a bare exchange of its own: true
  # when the child v1 would follow is not a response (it is a leaf, or
  # the active path continues through a non-response child), when any
  # child must re-parent under the bare exchange to preserve its turn
  # prefix, or when `nid` is the record's current leaf -- v1's displayed
  # path stopped at an input leaf even when the node had a response child
  # it could have followed (a leaf saved mid-regenerate or after a
  # cancelled regenerate), so the import keeps a bare exchange for the
  # path to stop there too.
  has_bare <- function(nid) {
    children <- existing_children[[nid]]
    response_ids <- children[vapply(
      children,
      function(child) identical(klass[[child]], "response"),
      logical(1)
    )]
    selected <- effective_selected(nid)
    if (is.null(selected) || !selected %in% response_ids) {
      return(TRUE)
    }
    if (identical(nid, record$current_leaf)) {
      return(TRUE)
    }
    any(vapply(
      children,
      function(child) !identical(klass[[child]], "response"),
      logical(1)
    ))
  }

  # The exchange covering v1 node `nid`'s continuation: an input-bearing
  # node continues through its selected response's pair exchange whenever
  # the child v1 would follow is a response -- whether or not the node
  # also keeps a bare exchange -- so pointer values never depend on
  # dictionary order. Otherwise the node's own exchange (bare for inputs)
  # carries it.
  mapped <- function(nid) {
    if (!identical(klass[[nid]], "input")) {
      return(nid)
    }
    selected <- effective_selected(nid)
    if (!is.null(selected) && identical(klass[[selected]], "response")) {
      selected
    } else {
      nid
    }
  }

  # The exchange id carrying `nid`'s own content (the root for NULL or a
  # missing parent). Placement and continuation follow different
  # exchanges for an input-bearing node with both a selected response and
  # a bare exchange: `mapped` follows the selected continuation, while
  # placement keeps the bare exchange so non-response children re-parent
  # under it. They agree everywhere else, so the two cannot drift apart.
  cover <- function(nid) {
    if (is.null(nid) || !nid %in% node_ids) {
      return(root_id)
    }
    if (identical(klass[[nid]], "input") && !has_bare(nid)) {
      return(mapped(nid))
    }
    nid
  }

  # Exchange ids covering `nid`'s alternatives, in v1 child order: an
  # input-bearing node contributes one pair exchange per response child
  # plus its bare exchange when one exists; response and neutral nodes
  # contribute themselves.
  covering_exchanges <- function(nid) {
    if (!identical(klass[[nid]], "input")) {
      return(nid)
    }
    ids <- character(0)
    bare_listed <- FALSE
    for (child in existing_children[[nid]]) {
      if (identical(klass[[child]], "response")) {
        ids <- c(ids, child)
      } else if (!bare_listed) {
        ids <- c(ids, nid)
        bare_listed <- TRUE
      }
    }
    if (has_bare(nid) && !bare_listed) {
      ids <- c(ids, nid)
    }
    ids
  }

  # Covering-exchange ids of the continuations after `nid` (NULL means
  # the record roots). Response children of an input-bearing node are
  # skipped: they pair with the node itself, so their exchanges hang
  # above the node's own content.
  continuations_after <- function(nid) {
    child_ids <- if (is.null(nid)) {
      root_level
    } else {
      existing_children[[nid]]
    }
    ids <- character(0)
    for (child in child_ids) {
      if (
        !is.null(nid) &&
          identical(klass[[child]], "response") &&
          identical(klass[[nid]], "input")
      ) {
        next
      }
      ids <- c(ids, covering_exchanges(child))
    }
    unique(ids)
  }

  # The root exchange carries no input, no messages and no turn state:
  # v1's turn context is folded per exchange below, and the record's
  # values land on the active leaf.
  exchanges <- list()
  exchanges[[root_id]] <- new_v2_exchange_node(
    parent_id = NULL,
    status = "ok",
    checkpoint = "valid",
    created_at = record$created_at
  )

  for (nid in node_ids) {
    node <- nodes[[nid]]
    node_class <- klass[[nid]]
    if (identical(node_class, "input") && !has_bare(nid)) {
      # An input node without a bare exchange exists only inside its
      # response children's pair exchanges.
      next
    }

    if (
      identical(node_class, "response") &&
        !is.null(node$parent) &&
        node$parent %in% node_ids &&
        identical(klass[[node$parent]], "input")
    ) {
      # A response node pairs with its input parent u into one exchange
      # (id = the response id): the input is u's first display message and
      # the pair's display content is the rest of u plus the response, the
      # pair re-parents under the exchange covering u's own content, and
      # the input row also leads the captured messages (R-native shape;
      # router decision on shinychat#jvr6). A pair exchange is
      # turns_missing-marked if either of its two nodes is.
      u <- node$parent
      u_node <- nodes[[u]]
      input_message <- v1_input_message(display[[u]][[1]])
      content <- c(
        lapply(display[[u]][-1], v1_captured_message),
        lapply(display[[nid]], v1_captured_message)
      )
      messages <- c(
        v1_captured_message(display[[u]][[1]]),
        content
      )
      turns <- as.list(c(u_node$turns, node$turns))
      turns_missing <- isTRUE(u_node$turns_missing) ||
        isTRUE(node$turns_missing)
      parent_id <- cover(u_node$parent)
    } else {
      # Any other kept node -- a bare input, a neutral node, or a
      # response whose parent is missing or not an input -- keeps its own
      # exchange under its id, with the display's first message as the
      # input when the node is input-bearing. As above (R-native shape),
      # an input-bearing exchange's messages lead with the input row as a
      # captured identity copy.
      input_message <- if (identical(node_class, "input")) {
        v1_input_message(display[[nid]][[1]])
      } else {
        NULL
      }
      content <- if (identical(node_class, "input")) {
        lapply(display[[nid]][-1], v1_captured_message)
      } else {
        lapply(display[[nid]], v1_captured_message)
      }
      messages <- if (identical(node_class, "input")) {
        c(v1_captured_message(display[[nid]][[1]]), content)
      } else {
        content
      }
      turns <- as.list(node$turns)
      turns_missing <- isTRUE(node$turns_missing)
      parent_id <- cover(node$parent)
    }

    # v1 R turns already have the v2 recorded-turn shape: copied verbatim
    # as a per-exchange delta. A node the store marked turns_missing
    # means part of the recorded context was undecodable; the entry
    # becomes the version-0 sentinel (the existing unsupported-version
    # path), so restore shows the display and sets model_unavailable
    # instead of silently continuing with an empty context.
    turns_entry <- if (turns_missing) {
      new_v2_state_entry(
        "shinychat:turns",
        version = 0L,
        mode = "snapshot",
        data = list()
      )
    } else {
      new_v2_state_entry(
        "shinychat:turns",
        version = 1L,
        mode = "delta",
        data = turns
      )
    }

    exchange <- new_v2_exchange_node(
      parent_id = parent_id,
      # The input row is not exchange content: an input-bearing exchange
      # whose display holds nothing past the input is a cancelled exchange.
      status = if (length(content) > 0) {
        "ok"
      } else if (!is.null(input_message)) {
        "cancelled"
      } else {
        "ok"
      },
      checkpoint = "valid",
      created_at = record$created_at
    )
    exchange@input <- input_message
    exchange@messages <- messages
    exchange@state[["shinychat:turns"]] <- turns_entry
    exchanges[[nid]] <- exchange
  }

  # Children follow the covering exchanges of each node's continuations,
  # so v1's child order becomes the v2 sibling order.
  for (eid in names(exchanges)) {
    exchanges[[eid]]@children <- continuations_after(
      if (identical(eid, root_id)) NULL else eid
    )
  }

  # A one-sided parent link still hangs the exchange under the exchange
  # covering its stored parent, so v1's parent-walking path -- and its
  # turn prefix -- survives the import.
  for (eid in names(exchanges)) {
    parent_id <- exchanges[[eid]]@parent_id
    if (
      !is.null(parent_id) &&
        !eid %in% exchanges[[parent_id]]@children
    ) {
      exchanges[[parent_id]]@children <- c(
        exchanges[[parent_id]]@children,
        eid
      )
    }
  }

  # Stored pointers carry over to the exchange covering the selected
  # node, except an input whose pointer names a response: the pair
  # exchange embodies that selection, so nothing is copied. An ignored
  # pointer (stored_pointer is NULL) never reaches this pass.
  for (nid in node_ids) {
    selected <- stored_pointer(nid)
    if (is.null(selected)) {
      next
    }
    if (
      identical(klass[[nid]], "input") &&
        identical(klass[[selected]], "response")
    ) {
      next
    }
    exchanges[[nid]]@selected_child <- mapped(selected)
  }

  # The active leaf: the current leaf's (bare) exchange when it is a node;
  # the root when no leaf was stored; a best-effort walk from the root,
  # with a warning, when the stored leaf names no node in the record.
  current_leaf <- record$current_leaf
  if (is.null(current_leaf)) {
    active_leaf <- root_id
  } else if (current_leaf %in% node_ids) {
    active_leaf <- if (identical(klass[[current_leaf]], "input")) {
      current_leaf
    } else {
      mapped(current_leaf)
    }
  } else {
    active_leaf <- v1_best_effort_leaf(exchanges, root_id)
    warns <- c(
      warns,
      paste0(
        "conversation ",
        record$id,
        ": current leaf '",
        current_leaf,
        "' is not a node in this record; the best-effort leaf '",
        active_leaf,
        "' was imported instead"
      )
    )
  }

  imported <- V2Record(
    schema_version = 2L,
    id = record$id,
    title = record$title,
    title_source = record$title_source,
    response_count = as.integer(record$response_count %||% 0L),
    created_at = record$created_at,
    updated_at = record$updated_at,
    client_info = record$client_info %||% list(),
    nodes = exchanges,
    next_node_seq = 1L,
    active_leaf = active_leaf,
    bookmark_state_id = record$bookmark_state_id,
    extra = v2_empty_extra()
  )

  # Walks the path root -> leaf, setting selected_child along it and
  # aborting on a cycle or a dangling parent, so the pointers on the
  # active path are consistent with the leaf (and the leaf's own pointer
  # is cleared, as v1 does).
  imported <- v2_set_active_leaf(imported, active_leaf)

  # Released v1 kept one application-values object for the whole
  # conversation; v2 records values per exchange. The imported object
  # lands on the active leaf -- the position v1 considered current --
  # even when it is empty: an empty object is an explicit value. Built
  # directly on the node (v2_set_state_entry would bump updated_at).
  leaf_id <- imported@active_leaf
  leaf <- imported@nodes[[leaf_id]]
  leaf@state[["shinychat:values"]] <- new_v2_state_entry(
    "shinychat:values",
    version = 1L,
    mode = "snapshot",
    data = v2_canonical_values(record$values %||% list())
  )
  imported@nodes[[leaf_id]] <- leaf

  list(record = imported, warnings = warns)
}
