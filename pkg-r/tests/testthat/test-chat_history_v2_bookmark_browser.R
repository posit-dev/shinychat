# Real-Chrome proofs for bookmarks and the v2 owner. Harness recipe
# (shinytest2 0.5.1): the app sets `enableBookmarking("server")` and a
# `bookmarkDir` up front; `AppDriver$new()` has no URL argument and
# `app$get_url()` does not reflect `updateQueryString()`, so the state id is
# read from `window.location.search` and a restoring session is reached by
# assigning `window.location.search` (a full page load, hence a new Shiny
# session).

bookmark_app <- function(restore_mode = "bookmark", env = parent.frame()) {
  skip_if_shinytest2_unavailable()
  dirs <- list(
    history = withr::local_tempdir(.local_envir = env),
    bookmarks = withr::local_tempdir(.local_envir = env)
  )
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = dirs$history,
    SHINYCHAT_BOOKMARK_DIR = dirs$bookmarks,
    SHINYCHAT_TEST_RESTORE_MODE = restore_mode,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    )),
    .local_envir = env
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-bookmark"))
  withr::defer(app$stop(), envir = env)
  list(app = app, dirs = dirs)
}

bookmark_submit <- function(app, text) {
  app$run_js(sprintf(
    "const box = document.querySelector('#chat [role=textbox]'); box.focus(); document.execCommand('insertText', false, '%s');",
    text
  ))
  browser <- app$get_chromote_session()
  for (type in c("keyDown", "keyUp")) {
    browser$Input$dispatchKeyEvent(
      type = type,
      key = "Enter",
      code = "Enter",
      windowsVirtualKeyCode = 13L
    )
  }
  app$wait_for_js(sprintf(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: %s')",
    text
  ))
  bookmark_wait_idle(app)
}

# `app$wait_for_idle()` relies on shinytest2's tracer, which is not
# re-injected after a page reload; the `shiny-busy` class works in both.
bookmark_wait_idle <- function(app) {
  app$wait_for_js("!document.documentElement.classList.contains('shiny-busy')")
}

bookmark_state_id <- function(app) {
  app$get_js("new URLSearchParams(location.search).get('_state_id_')")
}

bookmark_records <- function(history_dir) {
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  records <- lapply(files, jsonlite::fromJSON, simplifyVector = FALSE)
  stats::setNames(records, vapply(records, function(r) r$id, ""))
}

bookmark_wait_for_state_id <- function(app, different_from = NULL) {
  app$wait_for_js(
    sprintf(
      "(new URLSearchParams(location.search).get('_state_id_') || '') !== %s && !!new URLSearchParams(location.search).get('_state_id_')",
      jsonlite::toJSON(different_from %||% "", auto_unbox = TRUE)
    ),
    timeout = 15000
  )
  bookmark_state_id(app)
}

bookmark_log_count <- function(app, text) {
  app$get_js(sprintf(
    "document.querySelector('#chat [role=log]').textContent.split('%s').length - 1",
    text
  ))
}

test_that("bookmark mode keeps one bookmark per response and follows the URL", {
  h <- bookmark_app("bookmark")
  app <- h$app
  state_dirs <- function() list.files(h$dirs$bookmarks)
  app$wait_for_js(
    "document.querySelector('#chat')?.textContent.includes('Welcome')"
  )

  bookmark_submit(app, "A")
  s1 <- bookmark_wait_for_state_id(app)
  records <- bookmark_records(h$dirs$history)
  expect_length(records, 1L)
  conv_a <- names(records)
  expect_identical(records[[1]]$bookmark_state_id, s1)
  expect_identical(state_dirs(), s1)

  bookmark_submit(app, "B")
  s2 <- bookmark_wait_for_state_id(app, different_from = s1)
  expect_false(identical(s1, s2))
  expect_identical(bookmark_records(h$dirs$history)[[1]]$bookmark_state_id, s2)
  expect_identical(state_dirs(), s2)

  # A reload restores exactly this conversation and node, and a follow-up
  # answers once.
  app$run_js("location.reload()")
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.textContent.includes('echo: B')"
  )
  expect_identical(bookmark_state_id(app), s2)
  expect_identical(
    bookmark_records(h$dirs$history)[[1]]$bookmark_state_id,
    s2
  )
  bookmark_submit(app, "C")
  s3 <- bookmark_wait_for_state_id(app, different_from = s2)
  expect_identical(bookmark_log_count(app, "echo: C"), 1L)
  record <- bookmark_records(h$dirs$history)[[1]]
  expect_identical(record$bookmark_state_id, s3)
  expect_identical(state_dirs(), s3)
  expect_identical(record$id, conv_a)
})

bookmark_history_click <- function(app, selector) {
  app$wait_for_js(sprintf(
    "!!document.querySelector(%s)",
    jsonlite::toJSON(selector, auto_unbox = TRUE)
  ))
  app$click(selector = selector)
}

bookmark_select <- function(app, title) {
  app$run_js(sprintf(
    "Array.from(document.querySelectorAll('.shiny-chat-history-item-select')).find(el => el.querySelector('.shiny-chat-history-item-title').textContent === '%s').click()",
    title
  ))
  bookmark_wait_idle(app)
}

# The record a conversation's title names, from the parsed store.
bookmark_record_titled <- function(history_dir, title) {
  records <- bookmark_records(history_dir)
  Filter(function(record) identical(record$title, title), records)[[1]]
}

test_that("bookmark mode: switching follows the URL and New chat reloads clean", {
  h <- bookmark_app("bookmark")
  app <- h$app
  app$wait_for_js(
    "document.querySelector('#chat')?.textContent.includes('Welcome')"
  )
  bookmark_submit(app, "A")
  sa <- bookmark_wait_for_state_id(app)
  record_a <- bookmark_record_titled(h$dirs$history, "A")
  expect_identical(record_a$bookmark_state_id, sa)

  # New chat reloads to a clean URL and an empty chat.
  bookmark_history_click(app, '#chat button[aria-label="Conversation history"]')
  bookmark_history_click(app, 'button[aria-label="New conversation"]')
  app$wait_for_js("!location.search")
  app$wait_for_js(
    "document.querySelector('#chat')?.textContent.includes('Welcome') && !document.querySelector('#chat [role=log]').textContent.includes('echo: A')"
  )
  expect_identical(app$get_js("location.search"), "")
  expect_length(bookmark_records(h$dirs$history), 1L)

  bookmark_submit(app, "B")
  sb <- bookmark_wait_for_state_id(app, different_from = sa)
  record_b <- bookmark_record_titled(h$dirs$history, "B")
  expect_identical(record_b$bookmark_state_id, sb)
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa
  )

  # An in-session switch updates the address bar to the target's stored
  # state id, without a reload.
  app$run_js("window.__same_page = true")
  bookmark_history_click(app, '#chat button[aria-label="Conversation history"]')
  bookmark_select(app, "A")
  app$wait_for_js(sprintf("location.search === '?_state_id_=%s'", sa))
  expect_true(app$get_js("window.__same_page === true"))
  expect_true(app$get_js(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: A')"
  ))
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa
  )

  # A follow-up in A mints A's next state id and replaces its old directory.
  bookmark_submit(app, "A2")
  sa2 <- bookmark_wait_for_state_id(app, different_from = sa)
  expect_identical(bookmark_log_count(app, "echo: A2"), 1L)
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa2
  )
  expect_setequal(list.files(h$dirs$bookmarks), c(sa2, sb))

  # The restored states also load in a fresh page: B's bookmark opens B.
  app$run_js(sprintf("window.location.search = '?_state_id_=%s'", sb))
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.textContent.includes('echo: B')"
  )
  expect_false(app$get_js(
    "document.querySelector('#chat [role=log]').textContent.includes('echo: A')"
  ))
})

test_that("a bookmark pointer restores its branch node in any mode", {
  for (restore_mode in c("none", "browser")) {
    h <- bookmark_app(restore_mode)
    app <- h$app
    app$wait_for_js(
      "document.querySelector('#chat')?.textContent.includes('Welcome')"
    )
    bookmark_submit(app, "first")
    app$run_js(
      "Array.from(document.querySelectorAll('#chat button[aria-label=\"Edit message\"]')).at(-1).click()"
    )
    app$wait_for_js(
      "!!document.querySelector('#chat button[aria-label=\"Save and resend\"]')"
    )
    app$run_js(
      "const box = document.querySelector('#chat button[aria-label=\"Save and resend\"]').parentElement.querySelector('[role=textbox]'); box.focus(); const range = document.createRange(); range.selectNodeContents(box); window.getSelection().removeAllRanges(); window.getSelection().addRange(range); document.execCommand('insertText', false, 'second');"
    )
    app$click(selector = '#chat button[aria-label="Save and resend"]')
    app$wait_for_js(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: second')"
    )
    bookmark_wait_idle(app)
    app$run_js(
      "Shiny.setInputValue('chat_message_navigate', {index: 0, direction: 'prev', requestId: 'previous'})"
    )
    app$wait_for_js(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: first')"
    )
    bookmark_wait_idle(app)
    record <- bookmark_records(h$dirs$history)[[1]]
    # The edit made a root-level sibling (n_0002) of the first exchange.
    expect_identical(record$active_leaf, "n_0001")
    expect_identical(record$nodes$n_0002$input$segments[[1]]$content, "second")

    # Take a bookmark from the page itself, with the first branch selected.
    app$run_js("document.getElementById('._bookmark_').click()")
    app$wait_for_js(
      "!!document.querySelector('.modal textarea, .modal input')"
    )
    state_id <- sub(
      "^.*_state_id_=",
      "",
      app$get_js(
        "document.querySelector('.modal textarea, .modal input').value"
      )
    )
    expect_true(dir.exists(file.path(h$dirs$bookmarks, state_id)))

    # Load it in a new session: the same node is visible, and a follow-up
    # answers once, continuing from that node.
    app$run_js(sprintf("window.location.search = '?_state_id_=%s'", state_id))
    app$wait_for_js(
      "document.querySelector('#chat [role=log]')?.textContent.includes('echo: first')"
    )
    expect_false(app$get_js(
      "document.querySelector('#chat [role=log]').textContent.includes('echo: second')"
    ))
    bookmark_submit(app, "again")
    expect_identical(bookmark_log_count(app, "echo: again"), 1L)
    record <- bookmark_records(h$dirs$history)[[1]]
    expect_identical(record$nodes$n_0001$children, list("n_0003"))
    expect_identical(record$active_leaf, "n_0003")
  }
})

test_that("a legacy v1 bookmark stamp imports its conversation and upgrades it", {
  skip_if_shinytest2_unavailable()
  fixtures <- jsonlite::fromJSON(
    test_path("fixtures", "history-v1-import-matrix.json"),
    simplifyVector = FALSE
  )
  case <- Filter(function(case) identical(case$name, "r_0_5_0"), fixtures)[[1]]
  conv_id <- jsonlite::fromJSON(case$files$record.json)$id
  history_dir <- withr::local_tempdir()
  bookmark_dir <- withr::local_tempdir()
  # The released v1 writer's layout: <dir>/<chat>/<scope>/<id>/{files}.
  conv_dir <- file.path(
    history_dir,
    sanitize_scope("chat"),
    sanitize_scope("bookmark"),
    conv_id
  )
  dir.create(conv_dir, recursive = TRUE)
  for (name in names(case$files)) {
    writeLines(case$files[[name]], file.path(conv_dir, name))
  }
  # A v1 bookmark state: the values hold only the conversation id stamp.
  state_dir <- file.path(bookmark_dir, "legacy01")
  dir.create(state_dir)
  saveRDS(
    list(chat_history_conversation_id = conv_id),
    file.path(state_dir, "values.rds")
  )
  saveRDS(list(), file.path(state_dir, "input.rds"))
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_BOOKMARK_DIR = bookmark_dir,
    SHINYCHAT_TEST_RESTORE_MODE = "bookmark",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- shinytest2::AppDriver$new(test_path("apps/history-v2-bookmark"))
  withr::defer(app$stop())
  app$wait_for_js(
    "document.querySelector('#chat')?.textContent.includes('Welcome')"
  )

  app$run_js("window.location.search = '?_state_id_=legacy01'")
  app$wait_for_js(
    "document.querySelector('#chat [role=log]')?.textContent.includes('The capital of Spain is Madrid.')"
  )
  # Opening an imported record writes nothing back.
  record <- jsonlite::fromJSON(
    file.path(conv_dir, "record.json"),
    simplifyVector = FALSE
  )
  expect_identical(record$schema_version, 1L)

  bookmark_submit(app, "And Italy?")
  expect_identical(bookmark_log_count(app, "echo: And Italy?"), 1L)
  state_id <- bookmark_wait_for_state_id(app, different_from = "legacy01")
  record <- jsonlite::fromJSON(
    file.path(conv_dir, "record.json"),
    simplifyVector = FALSE
  )
  expect_identical(record$schema_version, 2L)
  expect_identical(record$id, conv_id)
  expect_identical(record$bookmark_state_id, state_id)
})
