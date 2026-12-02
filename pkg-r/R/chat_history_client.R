get_turns_recorded <- function(client) {
  lapply(client$get_turns(), ellmer::contents_record)
}

set_turns_recorded <- function(client, recorded_turns) {
  replayed <- lapply(
    recorded_turns,
    ellmer::contents_replay,
    tools = client$get_tools()
  )
  client$set_turns(replayed)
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

  texts <- vapply(
    contents,
    function(item) {
      if (grepl("ContentText$", item$class %||% "")) {
        item$props$text %||% ""
      } else {
        ""
      }
    },
    character(1)
  )

  paste0(texts, collapse = "")
}

# JSON arrays come back as lists, and jsonlite writes typed NA as "NA".
# Restore the R types required by ellmer without converting arbitrary text
# or the provider's JSON payload.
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
        all(vapply(
          value,
          is_recorded,
          logical(1)
        ))
    ) {
      lapply(value, ellmer_record_from_json)
    } else {
      value
    }
  })
  if (identical(x$class, "ellmer::AssistantTurn")) {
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
