test_that("history_options() accepts 'auto', a function, or NULL for title", {
  expect_no_error(history_options(title = "auto"))
  expect_no_error(history_options(title = function(recorded_turns) "Title"))
  expect_no_error(history_options(title = NULL))
})

test_that("history_options() errors on unrecognized title values", {
  expect_error(history_options(title = "fallback"), "auto")
  expect_error(history_options(title = TRUE), "auto")
})

test_that("normalize_title() collapses whitespace and cuts flat at 80", {
  at_limit <- strrep("a", 80L)
  expect_identical(normalize_title(at_limit), at_limit)
  # A flat cut at 80 characters, no ellipsis, as Python's generate_title()
  # (" ".join(str(title).split())[:MAX_TITLE_LEN] or None); only the
  # fallback title keeps the "..." suffix.
  expect_identical(normalize_title(strrep("b", 88L)), strrep("b", 80L))
  # A cut that lands on a space keeps it: the cut follows the collapse and
  # never trims.
  on_space <- paste0(strrep("c", 79L), " ", strrep("d", 10L))
  expect_identical(normalize_title(on_space), paste0(strrep("c", 79L), " "))
  # The limit counts characters, not bytes.
  expect_identical(
    normalize_title(strrep("\u00e9", 90L)),
    strrep("\u00e9", 80L)
  )
  expect_identical(
    normalize_title(strrep("\U0001F600", 90L)),
    strrep("\U0001F600", 80L)
  )
  # Whitespace collapses to single spaces before the cut.
  expect_identical(normalize_title("  a\t\nb  c "), "a b c")
  expect_identical(
    normalize_title(paste0(strrep("e ", 60L), "f")),
    substr(strrep("e ", 60L), 1L, 80L)
  )
  expect_null(normalize_title(""))
  expect_null(normalize_title("  "))
  expect_null(normalize_title(NULL))
  expect_identical(normalize_title("  padded  "), "padded")
})

test_that("normalize_title() splits Unicode whitespace like Python's str.split()", {
  # Python's str.split() splits every Unicode whitespace character; R's
  # \\s matches ASCII only. A model-returned title with NBSP (U+00A0) or
  # em space (U+2003) between words collapses to plain spaces in Python
  # but survives R's collapse verbatim.
  expect_identical(normalize_title("a\u00a0b"), "a b")
  expect_identical(normalize_title("a\u00a0\u00a0 b"), "a b")
  expect_identical(normalize_title("a\u2003b"), "a b")
  # A title made only of whitespace Python splits on has no words left;
  # Python's `... or None` maps that to NULL.
  expect_null(normalize_title("\u00a0"))
  expect_null(normalize_title(" \u00a0\u2003 "))
})
