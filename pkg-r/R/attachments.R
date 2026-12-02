# Helpers for user-uploaded chat attachments (images, PDFs, and text files).
# Public parameter name is `allow_attachments`; this module keeps attachment
# vocabulary throughout.

attachment_types <- local({
  cache <- NULL
  function() {
    if (is.null(cache)) {
      path <- system.file(
        "lib/shiny/attachment-types.json",
        package = "shinychat"
      )
      types <- jsonlite::fromJSON(path, simplifyVector = TRUE)
      text_exts <- types[["text_extensions"]]
      text <- unique(unname(text_exts))
      supported <- c(types[["image_types"]], types[["pdf_type"]], text)
      image_exts <- c(
        png = "image/png",
        jpg = "image/jpeg",
        jpeg = "image/jpeg",
        gif = "image/gif",
        webp = "image/webp"
      )
      ext_map <- c(
        image_exts,
        pdf = unname(types[["pdf_type"]]),
        text_exts
      )
      cache <<- list(text = text, supported = supported, ext_map = ext_map)
    }
    cache
  }
})

# Resolve the max combined attachment size (bytes) from the env var or default.
resolve_max_attachment_size <- function(default = 30L * 1024L * 1024L) {
  env <- Sys.getenv("SHINYCHAT_MAX_ATTACHMENT_SIZE", unset = "")
  size <- suppressWarnings(as.numeric(if (nzchar(env)) env else default))
  if (is.na(size)) {
    cli::cli_abort(
      "{.envvar SHINYCHAT_MAX_ATTACHMENT_SIZE} must be a number of bytes, got {.val {env}}."
    )
  }
  if (size < 0) {
    cli::cli_abort(
      "{.envvar SHINYCHAT_MAX_ATTACHMENT_SIZE} must be non-negative, got {.val {size}}."
    )
  }
  size
}

data_url_payload_size <- function(data_url) {
  comma <- regexpr(",", data_url, fixed = TRUE)
  if (comma == -1L) {
    cli::cli_abort("Malformed data URL")
  }
  payload <- substring(data_url, comma + 1L)
  payload_len <- nchar(payload, type = "bytes")
  if (payload_len == 0L) {
    return(0)
  }
  if (
    payload_len %% 4L != 0L ||
      !grepl("^[A-Za-z0-9+/]*={0,2}$", payload)
  ) {
    cli::cli_abort("Malformed base64 payload in data URL")
  }
  padding <- if (endsWith(payload, "==")) {
    2
  } else if (endsWith(payload, "=")) {
    1
  } else {
    0
  }
  (payload_len %/% 4L) * 3L - padding
}

attachment_payload_size <- function(att) {
  data_url <- att[["data_url"]] %||% ""
  if (startsWith(data_url, "data:")) {
    return(data_url_payload_size(data_url))
  }
  max(0, as.numeric(att[["size"]] %||% 0))
}

validate_attachment_payload_size <- function(
  attachments,
  max_bytes = resolve_max_attachment_size()
) {
  if (is.null(attachments) || length(attachments) == 0) {
    return(invisible(NULL))
  }
  total <- sum(vapply(attachments, attachment_payload_size, numeric(1)))
  if (total > max_bytes) {
    cli::cli_abort(
      "Total attachment payload size ({total} bytes) exceeds the maximum attachment size ({max_bytes} bytes)."
    )
  }
  invisible(total)
}

# Validate attachment MIME types against the supported server allowlist.
validate_attachment_types <- function(attachments) {
  if (is.null(attachments) || length(attachments) == 0) {
    return(invisible(NULL))
  }
  mimes <- vapply(attachments, function(a) a[["mime"]] %||% "", character(1))
  invalid <- sort(unique(setdiff(mimes, attachment_types()$supported)))
  if (length(invalid) > 0) {
    cli::cli_abort(
      c(
        "Attachments contain unsupported MIME type{?s}: {.val {invalid}}.",
        i = "Supported types: {.val {attachment_types()$supported}}"
      )
    )
  }
  invisible(NULL)
}

# Require data URLs to carry the same MIME type as the validated attachment.
validate_attachment_data_urls <- function(attachments) {
  if (is.null(attachments) || length(attachments) == 0) {
    return(invisible(NULL))
  }
  for (att in attachments) {
    data_url <- att[["data_url"]]
    if (
      !is.character(data_url) ||
        length(data_url) != 1L ||
        is.na(data_url)
    ) {
      cli::cli_abort("Attachment {.field data_url} must be a single string.")
    }
    if (tolower(substr(data_url, 1L, 5L)) != "data:") {
      next
    }
    expected <- paste0("data:", att[["mime"]], ";base64,")
    if (!startsWith(data_url, expected)) {
      cli::cli_abort(
        "Attachment data URL must start with {.val {expected}} to match its declared MIME type."
      )
    }
  }
  invisible(NULL)
}

# Validate incoming attachments accepted from a client payload.
validate_attachments <- function(attachments) {
  validate_attachment_types(attachments)
  validate_attachment_data_urls(attachments)
  validate_attachment_payload_size(attachments)
}

# Resolve `allow_attachments` into the allow/accept attribute pair.
# `allow` is NA (bare), "false" (explicit disable), or NULL (omit/defer); `accept` is a CSV or NULL.
resolve_attachment_attrs <- function(allow_attachments) {
  if (is.null(allow_attachments)) {
    return(list(allow = NULL, accept = NULL))
  }
  if (isTRUE(allow_attachments)) {
    return(list(allow = NA, accept = NULL))
  }
  if (isFALSE(allow_attachments)) {
    return(list(allow = "false", accept = NULL))
  }
  if (is.character(allow_attachments)) {
    invalid <- setdiff(allow_attachments, attachment_types()$supported)
    if (length(invalid) > 0) {
      cli::cli_abort(
        c(
          "{.arg allow_attachments} contains unsupported MIME type{?s}: {.val {invalid}}.",
          i = "Supported types: {.val {attachment_types()$supported}}"
        )
      )
    }
    # An empty vector means "no types accepted" -> explicitly disabled so the
    # server's update_upload doesn't re-enable it.
    if (length(allow_attachments) == 0) {
      return(list(allow = "false", accept = NULL))
    }
    return(list(allow = NA, accept = paste(allow_attachments, collapse = ",")))
  }
  cli::cli_abort(
    "{.arg allow_attachments} must be {.code TRUE}, {.code FALSE}, or a character vector of MIME types."
  )
}

# Convert the `attachments` array from the composite `input$<id>_user_input`
# value (a list of lists, each with `mime`, `data_url`, `name`) into a list of
# ellmer Content objects. Used by the `shinychat.userInput` input handler.
contents_from_attachments <- function(attachments) {
  if (is.null(attachments) || length(attachments) == 0) {
    return(list())
  }
  lapply(attachments, content_from_attachment)
}

content_from_attachment <- function(att) {
  mime <- att[["mime"]]
  data_url <- att[["data_url"]]
  name <- att[["name"]] %||% ""

  if (startsWith(mime, "image/")) {
    return(ellmer::content_image_url(data_url))
  }
  is_pdf <- identical(mime, "application/pdf")
  if (is_pdf || mime %in% attachment_types()$text) {
    content <- if (is_pdf) {
      ellmer::content_pdf_url(data_url)
    } else {
      # `mime_type` is intentionally not passed: ellmer ignores it for data:
      # URLs (the URL header's type wins), and validation already pins the
      # header to `mime`.
      ellmer::content_document_url(data_url)
    }
    # Unnamed attachments get a deterministic fallback: the constructors
    # auto-name from a process-global counter (document_001.txt,
    # file_001.pdf, ...), so a filename re-derived later (e.g. by history's
    # attachment-content strip) would never match the one rendered into the
    # stored message at input time.
    content@filename <- if (nzchar(name)) {
      name
    } else if (is_pdf) {
      "document.pdf"
    } else {
      "file"
    }
    return(content)
  }
  cli::cli_abort("Unsupported attachment type: {.val {mime}}")
}


filter_wire_attachments <- function(attachments) {
  if (is.null(attachments)) {
    return(NULL)
  }
  lapply(attachments, function(attachment) {
    attachment[intersect(
      c("mime", "data_url", "name", "size"),
      names(attachment)
    )]
  })
}

# Shape the value exposed on `input$<id>_user_input`. The wire shape encodes the
# upload mode, so the return type is predictable per mode:
#   * disabled -> a bare string (the historical string-valued input).
#   * enabled  -> a {text, attachments} list, always shaped into a splat-ready
#     list of ellmer Content (text first, then one content per attachment),
#     even when no files are attached.
# This is what the registered "shinychat.userInput" handler returns.
user_input_contents <- function(value, session = NULL, name = NULL) {
  input_id <- sub(":.*$", "", name %||% "")
  chat_id <- sub("_user_input$", "", input_id)
  owner <- resolve_history_owner(session, chat_id)
  attachments <- NULL
  decode <- function(attachments) {
    text <- value[["text"]] %||% ""
    contents <- contents_from_attachments(attachments)
    if (nzchar(text)) {
      contents <- c(list(text), contents)
    }
    contents
  }

  if (inherits(owner, "HistoryOwnerV2") && owner$correlated_input) {
    # Refusal reaches Shiny as NULL, so the native submit observer does not run.
    contents <- owner$admit_wire_input(value, function(files) {
      if (!rlang::is_string(value[["text"]] %||% "")) {
        rlang::abort("Invalid chat input text.")
      }
      attachments <<- files
      contents <- decode(files)
      if (!length(contents)) {
        rlang::abort("Empty chat input.")
      }
      contents
    })
    if (is.null(contents)) {
      return(NULL)
    }
  } else {
    if (is.null(value) || is.character(value)) {
      return(value)
    }
    attachments <- filter_wire_attachments(value[["attachments"]])
    validate_attachments(attachments)
    contents <- decode(attachments)
  }
  if (!is.null(session) && !is.null(name)) {
    set_session_chat_bookmark_info(
      session,
      paste0(chat_id, ".pending-attachments"),
      attachments
    )
  }
  contents
}

#' Create an attachment from a local file path
#'
#' Reads a file, base64-encodes its contents, and returns a list in the format
#' expected by the `attachments` argument of [update_chat_user_input()].
#'
#' @param path Path to the file. The file must exist.
#' @param mime MIME type of the file. When `NULL` (default), guessed from the
#'   file extension. Raises an error if the extension is unrecognised.
#' @param name Filename shown in the attachment chip. Defaults to
#'   `basename(path)`.
#'
#' @returns A list with elements `mime`, `name`, `size`, and `data_url`,
#'   ready to pass as an element of the `attachments` argument of
#'   [update_chat_user_input()].
#'
#' @export
chat_attachment <- function(path, mime = NULL, name = NULL) {
  rlang::check_string(path)
  path <- normalizePath(as.character(path), mustWork = TRUE)

  if (is.null(mime)) {
    ext <- tolower(tools::file_ext(path))
    mime <- attachment_types()$ext_map[[ext]]
    if (is.null(mime)) {
      cli::cli_abort(c(
        "Cannot determine MIME type for {.path {path}}.",
        "i" = "Specify the {.arg mime} argument explicitly."
      ))
    }
  } else if (!mime %in% attachment_types()$supported) {
    cli::cli_abort(c(
      "Unsupported MIME type: {.val {mime}}.",
      "i" = "Supported types: {.val {attachment_types()$supported}}"
    ))
  }

  raw <- readBin(path, "raw", n = file.size(path))
  b64 <- base64enc::base64encode(raw)

  list(
    mime = mime,
    name = name %||% basename(path),
    size = length(raw),
    data_url = paste0("data:", mime, ";base64,", b64)
  )
}
