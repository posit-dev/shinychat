TITLE_SYSTEM_PROMPT <- paste(
  "You title chat conversations.",
  "Reply with ONLY a title for the conversation excerpt the user provides:",
  "at most 6 words, no quotes, no trailing punctuation."
)
MAX_TITLE_LEN <- 80L
MAX_FALLBACK_LEN <- 50L

# Python's str.split() (no args) splits every Unicode whitespace
# character: ASCII whitespace (\t, \n, \v, \f, \r, space) plus the Zs/Zl/Zp
# separators and U+0085 (NBSP U+00A0, Ogham space U+1680, the U+2000-U+200A
# spaces, line/paragraph separators U+2028/U+2029, narrow NBSP U+202F,
# U+205F, and ideographic space U+3000). R's \\s matches ASCII only and is
# locale-dependent (em space splits under en_US.UTF-8 but not under the C
# locale; NBSP never splits), so the class is spelled out instead of relying
# on \\s semantics. Residual: CPython also splits the C0 control separators
# U+001C-U+001F, which never appear in model output.
TITLE_WHITESPACE <- "[ \t\n\r\f\v\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+"

generate_title <- function(title_fn, client, recorded_turns) {
  if (!is.null(title_fn)) {
    return(
      promises::promise_resolve(
        tryCatch(
          {
            result <- title_fn(recorded_turns)
            normalize_title(result)
          },
          error = function(e) {
            rlang::warn("Title generation failed", parent = e)
            NULL
          }
        )
      )
    )
  }

  tryCatch(
    {
      titler <- client$clone()
      titler$set_turns(list())
      tryCatch(titler$set_tools(list()), error = function(e) NULL)
      titler$set_system_prompt(TITLE_SYSTEM_PROMPT)

      excerpt_turns <- utils::head(recorded_turns, 2)
      excerpt <- vapply(
        excerpt_turns,
        function(t) {
          role <- sub("^ellmer::", "", sub("Turn$", "", t$class %||% "unknown"))
          text <- substr(turn_fallback_markdown(t), 1, 500)
          paste0(tolower(role), ": ", text)
        },
        character(1)
      )
      excerpt_text <- paste(excerpt, collapse = "\n\n")

      title_promise <- promises::then(
        titler$chat_async(excerpt_text),
        normalize_title
      )
      promises::catch(title_promise, function(e) {
        rlang::warn("Title generation failed", parent = e)
        NULL
      })
    },
    error = function(e) {
      rlang::warn("Title generation failed", parent = e)
      promises::promise_resolve(NULL)
    }
  )
}

normalize_title <- function(title) {
  if (is.null(title) || !nzchar(trimws(as.character(title)))) {
    return(NULL)
  }
  title <- trimws(paste(
    strsplit(trimws(as.character(title)), TITLE_WHITESPACE)[[1]],
    collapse = " "
  ))
  # Whitespace Python splits but trimws() does not strip (NBSP, em space)
  # can leave a title with no words; Python's `... or None` maps that to
  # NULL. trimws() on the collapsed title removes the leading empty string
  # strsplit() keeps when the title starts with such whitespace.
  if (!nzchar(title)) {
    return(NULL)
  }
  # Python's generate_title() cuts flat at MAX_TITLE_LEN with no
  # ellipsis; only the fallback title (v2_fallback_title) keeps the
  # "..." suffix in either language.
  substr(title, 1L, MAX_TITLE_LEN)
}
