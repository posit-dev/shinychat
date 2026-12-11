test_that("new_conversation_id() produces valid IDs", {
  id1 <- new_conversation_id()
  id2 <- new_conversation_id()
  expect_match(id1, "^c_[0-9a-f]{23}$")
  expect_match(id2, "^c_[0-9a-f]{23}$")
  expect_false(identical(id1, id2))
})

test_that("check_schema_version() rejects non-scalar integer values", {
  invalid_versions <- list(
    TRUE,
    1,
    "1",
    list(),
    list(1L),
    c(1L, 2L),
    NA,
    NaN
  )
  for (version in invalid_versions) {
    expect_error(
      check_schema_version(version),
      class = "shinychat_error_unsupported_schema_version"
    )
  }
})

test_that("is_stored_ui_versioned() requires an exact current-version match", {
  message_with_version <- function(version) {
    list(list(
      version = version,
      role = "assistant",
      segments = list(list(content = "hi", content_type = "markdown"))
    ))
  }

  expect_false(is_stored_ui_versioned(NULL))
  expect_false(is_stored_ui_versioned(list()))
  expect_false(is_stored_ui_versioned("not a list"))
  expect_false(is_stored_ui_versioned(list(list(
    role = "assistant",
    segments = list(list(content = "hi", content_type = "markdown"))
  ))))

  expect_false(is_stored_ui_versioned(message_with_version(0L)))
  expect_false(is_stored_ui_versioned(message_with_version(
    STORED_UI_VERSION + 1L
  )))

  expect_true(is_stored_ui_versioned(message_with_version(STORED_UI_VERSION)))
  expect_true(is_stored_ui_versioned(message_with_version(as.numeric(
    STORED_UI_VERSION
  ))))

  expect_false(is_stored_ui_versioned(message_with_version(NA_integer_)))
  expect_false(is_stored_ui_versioned(message_with_version("2")))
  expect_false(is_stored_ui_versioned(message_with_version(c(2L, 2L))))
})

test_that("strip_stored_attachment_content repairs existing stored UI", {
  attachment <- list(
    mime = "image/png",
    name = "plot.png",
    size = 3L,
    data_url = "data:image/png;base64,QUJD"
  )
  stored <- list(
    version = STORED_UI_VERSION,
    role = "user",
    segments = list(list(
      content = paste0(
        "See attached\n\n",
        "<img src=\"data:image/png;base64,QUJD\">"
      ),
      content_type = "html"
    )),
    attachments = list(attachment)
  )

  cleaned <- strip_stored_attachment_content(stored)

  expect_equal(
    cleaned$segments,
    list(list(
      content = "See attached",
      content_type = "html"
    ))
  )
  expect_true(cleaned$attachment_content_stripped)
})

test_that("strip_stored_attachment_content matches unnamed text attachments", {
  # Regression: unnamed attachments must render with a deterministic filename,
  # or the re-derived content here never matches the stored segment and the
  # auto-generated name leaks into the restored message.
  attachment <- list(
    mime = "text/plain",
    name = "",
    size = 5L,
    data_url = "data:text/plain;base64,aGVsbG8="
  )
  stored <- list(
    version = STORED_UI_VERSION,
    role = "user",
    segments = list(list(
      content = "See attached\n\nfile",
      content_type = "markdown"
    )),
    attachments = list(attachment)
  )

  cleaned <- strip_stored_attachment_content(stored)

  expect_equal(
    cleaned$segments,
    list(list(
      content = "See attached",
      content_type = "markdown"
    ))
  )
  expect_true(cleaned$attachment_content_stripped)
})

test_that("attachment-only stored UI retains an empty message segment", {
  attachment <- list(
    mime = "image/png",
    name = "plot.png",
    size = 3L,
    data_url = "data:image/png;base64,QUJD"
  )
  stored <- list(
    version = STORED_UI_VERSION,
    role = "user",
    segments = list(list(
      content = "<img src=\"data:image/png;base64,QUJD\">",
      content_type = "html"
    )),
    attachments = list(attachment)
  )

  cleaned <- strip_stored_attachment_content(stored)

  expect_equal(
    cleaned$segments,
    list(list(
      content = "",
      content_type = "markdown"
    ))
  )
  expect_true(cleaned$attachment_content_stripped)
})

test_that("build_stored_message_from_content stores thinking as its own segment between markdown (no blocks)", {
  thinking <- structure("my thoughts", class = "shinychat_thinking")
  content <- list("before text", thinking, "after text")

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  expect_equal(msg$role, "assistant")
  expect_equal(msg$version, STORED_UI_VERSION)
  expect_length(msg$segments, 3)
  expect_equal(msg$segments[[1]]$content, "before text")
  expect_equal(msg$segments[[1]]$content_type, "markdown")
  expect_equal(msg$segments[[2]]$content, "my thoughts")
  expect_equal(msg$segments[[2]]$content_type, "thinking")
  expect_equal(msg$segments[[3]]$content, "after text")
  expect_equal(msg$segments[[3]]$content_type, "markdown")
})

test_that("build_stored_message_from_content coalesces adjacent markdown around thinking (no blocks)", {
  thinking <- structure("hmm", class = "shinychat_thinking")
  content <- list("a", "b", thinking, "c", "d")

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  expect_length(msg$segments, 3)
  expect_equal(msg$segments[[1]]$content, "a\n\nb")
  expect_equal(msg$segments[[1]]$content_type, "markdown")
  expect_equal(msg$segments[[2]]$content, "hmm")
  expect_equal(msg$segments[[2]]$content_type, "thinking")
  expect_equal(msg$segments[[3]]$content, "c\n\nd")
  expect_equal(msg$segments[[3]]$content_type, "markdown")
})

test_that("build_stored_message_from_content stores thinking alongside blocks", {
  thinking <- structure("reasoning", class = "shinychat_thinking")
  block <- new_web_block("web_search", query = "test")
  content <- list("intro", thinking, block, "outro")

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  string_segs <- Filter(function(s) !"type" %in% names(s), msg$segments)
  seg_types <- vapply(string_segs, function(s) s$content_type, character(1))
  expect_true("thinking" %in% seg_types)
  thinking_idx <- which(seg_types == "thinking")
  expect_equal(string_segs[[thinking_idx]]$content, "reasoning")
  # Blocks are interleaved in segments; no parallel blocks field.
  expect_null(msg$blocks)
  block_segs <- Filter(function(s) "type" %in% names(s), msg$segments)
  expect_length(block_segs, 1)
  expect_equal(block_segs[[1]]$type, "web_search")
  # Interleaving order: "intro", thinking, web_search block, "outro".
  expect_equal(msg$segments[[1]]$content, "intro")
  expect_equal(msg$segments[[2]]$content, "reasoning")
  expect_equal(msg$segments[[3]]$type, "web_search")
  expect_equal(msg$segments[[4]]$content, "outro")
})

test_that("build_stored_message_from_content blocks-only message carries one leading empty string segment", {
  block <- new_web_block("web_search", query = "test")
  content <- list(block, block)

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  # The wire always carries at least one string segment.
  expect_length(msg$segments, 3)
  expect_equal(msg$segments[[1]]$content, "")
  expect_equal(msg$segments[[1]]$content_type, "markdown")
  expect_equal(msg$segments[[2]]$type, "web_search")
  expect_equal(msg$segments[[3]]$type, "web_search")
  expect_null(msg$blocks)
  expect_null(msg$block_positions)
})

test_that("build_stored_message_from_content stores only-thinking + markdown (no blocks) round-trips", {
  thinking <- structure("just thinking", class = "shinychat_thinking")
  content <- list(thinking, "the answer")

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  expect_length(msg$segments, 2)
  expect_equal(msg$segments[[1]]$content, "just thinking")
  expect_equal(msg$segments[[1]]$content_type, "thinking")
  expect_equal(msg$segments[[2]]$content, "the answer")
  expect_equal(msg$segments[[2]]$content_type, "markdown")
})

test_that("build_stored_message_from_content without thinking still produces a single segment (no blocks)", {
  content <- list("hello", "world")

  msg <- build_stored_message_from_content(
    role = "assistant",
    content = content
  )

  expect_length(msg$segments, 1)
  expect_equal(msg$segments[[1]]$content, "hello\n\nworld")
  expect_equal(msg$segments[[1]]$content_type, "markdown")
})
