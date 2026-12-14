get_turns_recorded <- function(client) {
  lapply(client$get_turns(), function(turn) {
    recorded <- ellmer::contents_record(turn)
    recorded$props$contents <- lapply(
      recorded$props$contents,
      function(content) {
        error <- content$props$error
        if (inherits(error, "condition")) {
          # A thrown tool's call can retain its ToolDef. serializeJSON() writes
          # that language object but cannot read it back; ellmer also accepts
          # the condition's message as the persisted tool error.
          content$props$error <- conditionMessage(error)
        }
        content
      }
    )
    recorded
  })
}

get_client_info <- function(client) {
  provider <- client$get_provider()
  list(provider = provider@name, model = client$get_model())
}

turn_fallback_markdown <- function(recorded_turn) {
  contents <- recorded_turn$props$contents
  if (!is.list(contents)) {
    return("")
  }

  texts <- map_chr(
    contents,
    function(item) {
      if (grepl("ContentText$", item$class %||% "")) {
        item$props$text %||% ""
      } else {
        ""
      }
    }
  )

  paste0(texts, collapse = "")
}

# Repair a v1 recorded turn that went through plain JSON: arrays come back as
# lists, and jsonlite writes typed NA as "NA". v2 stores recorded turns with
# `serializeJSON()` instead, so only the v1 importer needs this. It restores
# the R types required by ellmer without converting arbitrary text or the
# provider's JSON payload.
ellmer_record_from_json <- function(x) {
  is_recorded <- function(value) {
    is.list(value) && all(c("version", "class", "props") %in% names(value))
  }
  x$version <- as.double(x$version)
  x$props <- lapply(x$props, function(value) {
    if (is_recorded(value)) {
      ellmer_record_from_json(value)
    } else if (
      is.list(value) &&
        length(value) &&
        all(map_lgl(value, is_recorded))
    ) {
      lapply(value, ellmer_record_from_json)
    } else {
      value
    }
  })
  # `AssistantPartialTurn` (a stopped reply) extends `AssistantTurn` and has
  # the same typed-NA fields.
  assistant_classes <- c(
    "ellmer::AssistantTurn",
    "ellmer::AssistantPartialTurn"
  )
  if ((x$class %||% "") %in% assistant_classes) {
    for (name in intersect(names(x$props), c("tokens", "cost", "duration"))) {
      value <- unlist(x$props[[name]])
      value[value == "NA"] <- NA
      x$props[[name]] <- as.double(value)
    }
    if ("finish_reason" %in% names(x$props) && is.null(x$props$finish_reason)) {
      x$props$finish_reason <- NA_character_
    }
  }
  x
}
