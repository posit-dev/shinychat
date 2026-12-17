# Real-Chrome proofs for bookmarks and the v2 owner, using paparazzi.
# This is a one-app driver spike: dependency wiring is deliberately out of
# scope. The app sets `enableBookmarking("server")` and routes bookmark state
# into the temporary directory supplied through `envvars`.

bookmark_open <- function(
  history_dir,
  bookmark_dir,
  restore_mode = "bookmark",
  env = parent.frame()
) {
  history_pz_open(
    test_path("apps/history-v2-bookmark"),
    envvars = c(
      SHINYCHAT_HISTORY_TEST_DIR = history_dir,
      SHINYCHAT_BOOKMARK_DIR = bookmark_dir,
      SHINYCHAT_TEST_RESTORE_MODE = restore_mode,
      SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
        "helper-deterministic-chat.R"
      ))
    ),
    env = env
  )
}

bookmark_app <- function(restore_mode = "bookmark", env = parent.frame()) {
  dirs <- list(
    history = withr::local_tempdir(.local_envir = env),
    bookmarks = withr::local_tempdir(.local_envir = env)
  )
  page <- bookmark_open(
    dirs$history,
    dirs$bookmarks,
    restore_mode = restore_mode,
    env = env
  )
  list(page = page, dirs = dirs)
}

bookmark_expect_welcome <- function(page) {
  page |>
    paparazzi::pz_expect_text(
      paparazzi::pz_regex("Welcome", fixed = TRUE),
      target = "#chat"
    )
}

bookmark_state_id <- function(page) {
  paparazzi::pz_evaluate(
    page,
    "new URLSearchParams(location.search).get('_state_id_')"
  )
}

bookmark_goto_state <- function(page, state_id) {
  history_pz_goto_query(
    page,
    paste0("_state_id_=", utils::URLencode(state_id, reserved = TRUE))
  )
}

bookmark_wait_for_state_id <- function(page, different_from = NULL) {
  page |>
    paparazzi::pz_wait_for_js(
      sprintf(
        "(new URLSearchParams(location.search).get('_state_id_') || '') !== %s && !!new URLSearchParams(location.search).get('_state_id_')",
        jsonlite::toJSON(different_from %||% "", auto_unbox = TRUE)
      )
    )
  bookmark_state_id(page)
}

bookmark_log_count <- function(page, text) {
  as.integer(paparazzi::pz_evaluate(
    page,
    sprintf(
      "document.querySelector('#chat [role=log]').textContent.split(%s).length - 1",
      jsonlite::toJSON(text, auto_unbox = TRUE)
    )
  ))
}

bookmark_select <- function(page, title) {
  page |>
    paparazzi::pz_act_click(paparazzi::pz_loc(
      ".shiny-chat-history-item-title",
      match = title
    ))
}

# The record a conversation's title names, from the parsed store.
bookmark_record_titled <- function(history_dir, title) {
  records <- history_pz_records(history_dir)
  Filter(function(record) identical(record$title, title), records)[[1]]
}

bookmark_edit_latest <- function(page, text) {
  user_message <- paparazzi::pz_loc(
    "#chat .shiny-chat-user-message",
    which = "last"
  )
  edit_button <- paparazzi::pz_loc(
    "button[aria-label='Edit message']",
    within = user_message
  )
  edit_box <- "#chat .shiny-chat-edit-box [role=textbox]"

  page |>
    paparazzi::pz_act_hover(user_message) |>
    paparazzi::pz_act_click(edit_button) |>
    paparazzi::pz_expect_visible(edit_box) |>
    paparazzi::pz_act_click(edit_box) |>
    paparazzi::pz_act_press("Mod+a") |>
    paparazzi::pz_act_type(text) |>
    paparazzi::pz_act_click('#chat button[aria-label="Save and resend"]') |>
    history_pz_expect_log(paste0("echo: ", text)) |>
    paparazzi::pz_wait_for_shiny_idle()
}

test_that("bookmark mode keeps one bookmark per response and follows the URL", {
  h <- bookmark_app("bookmark")
  page <- h$page
  state_dirs <- function() list.files(h$dirs$bookmarks)
  bookmark_expect_welcome(page)
  expect_null(paparazzi::pz_get_shiny_value(
    page,
    export = "history_conversation_id"
  ))
  expect_null(paparazzi::pz_get_shiny_value(
    page,
    export = "history_title"
  ))

  history_pz_submit(page, "A")
  s1 <- bookmark_wait_for_state_id(page)
  records <- history_pz_records(h$dirs$history)
  expect_length(records, 1L)
  conv_a <- names(records)
  page |>
    paparazzi::pz_expect_shiny_value(
      "A",
      export = "history_title",
      compare = identical
    ) |>
    paparazzi::pz_expect_shiny_value(
      paste0(conv_a, ":A"),
      output = "active",
      compare = identical
    )
  expect_identical(
    paparazzi::pz_get_shiny_value(page, export = "history_conversation_id"),
    conv_a
  )
  expect_identical(records[[1]]$bookmark_state_id, s1)
  expect_identical(state_dirs(), s1)

  history_pz_submit(page, "B")
  s2 <- bookmark_wait_for_state_id(page, different_from = s1)
  expect_false(identical(s1, s2))
  expect_identical(
    history_pz_records(h$dirs$history)[[1]]$bookmark_state_id,
    s2
  )
  expect_identical(state_dirs(), s2)

  # A reload restores exactly this conversation and node, and a follow-up
  # answers once.
  page <- page |> paparazzi::pz_nav_reload()
  page |>
    history_pz_expect_log("echo: B") |>
    paparazzi::pz_expect_shiny_value(
      conv_a,
      export = "history_conversation_id",
      compare = identical
    )
  expect_identical(bookmark_state_id(page), s2)
  expect_identical(
    history_pz_records(h$dirs$history)[[1]]$bookmark_state_id,
    s2
  )
  history_pz_submit(page, "C")
  s3 <- bookmark_wait_for_state_id(page, different_from = s2)
  expect_identical(bookmark_log_count(page, "echo: C"), 1L)
  record <- history_pz_records(h$dirs$history)[[1]]
  expect_identical(record$bookmark_state_id, s3)
  expect_identical(state_dirs(), s3)
  expect_identical(record$id, conv_a)
})

test_that("bookmark mode: switching follows the URL and New chat reloads clean", {
  h <- bookmark_app("bookmark")
  page <- h$page
  bookmark_expect_welcome(page)
  history_pz_submit(page, "A")
  sa <- bookmark_wait_for_state_id(page)
  record_a <- bookmark_record_titled(h$dirs$history, "A")
  expect_identical(record_a$bookmark_state_id, sa)

  # New chat reloads to a clean URL and an empty chat.
  page |>
    paparazzi::pz_act_click('#chat button[aria-label="Conversation history"]')
  page <- page |>
    paparazzi::pz_act_click('button[aria-label="New conversation"]') |>
    paparazzi::pz_wait_for_navigation()
  page |>
    paparazzi::pz_wait_for_js("!location.search") |>
    bookmark_expect_welcome() |>
    history_pz_expect_log("echo: A", not = TRUE)
  expect_identical(paparazzi::pz_evaluate(page, "location.search"), "")
  expect_length(history_pz_records(h$dirs$history), 1L)

  history_pz_submit(page, "B")
  sb <- bookmark_wait_for_state_id(page, different_from = sa)
  record_b <- bookmark_record_titled(h$dirs$history, "B")
  expect_identical(record_b$bookmark_state_id, sb)
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa
  )

  # An in-session switch updates the address bar to the target's stored
  # state id, without a reload.
  paparazzi::pz_evaluate(page, "window.__same_page = true")
  page |>
    paparazzi::pz_act_click('#chat button[aria-label="Conversation history"]')
  bookmark_select(page, "A")
  expected_url <- paste0(
    sub("[?#].*$", "", paparazzi::pz_get_url(page)),
    "?_state_id_=",
    sa
  )
  page |>
    paparazzi::pz_expect_url(expected_url) |>
    history_pz_expect_log("echo: A")
  expect_true(paparazzi::pz_evaluate(page, "window.__same_page === true"))
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa
  )

  # A follow-up in A mints A's next state id and replaces its old directory.
  history_pz_submit(page, "A2")
  sa2 <- bookmark_wait_for_state_id(page, different_from = sa)
  expect_identical(bookmark_log_count(page, "echo: A2"), 1L)
  expect_identical(
    bookmark_record_titled(h$dirs$history, "A")$bookmark_state_id,
    sa2
  )
  expect_setequal(list.files(h$dirs$bookmarks), c(sa2, sb))

  # The restored states also load in a fresh page: B's bookmark opens B.
  page <- bookmark_goto_state(page, sb)
  page |>
    history_pz_expect_log("echo: B") |>
    history_pz_expect_log("echo: A", not = TRUE)
})

test_that("a bookmark pointer restores its branch node in any mode", {
  for (restore_mode in c("none", "browser")) {
    h <- bookmark_app(restore_mode)
    page <- h$page
    bookmark_expect_welcome(page)
    history_pz_submit(page, "first")
    bookmark_edit_latest(page, "second")

    page |>
      paparazzi::pz_act_click('#chat button[aria-label="Previous version"]') |>
      history_pz_expect_log("echo: first") |>
      paparazzi::pz_wait_for_shiny_idle()
    record <- history_pz_wait_for_record(
      h$dirs$history,
      function(record) {
        identical(record$active_leaf, "n_0001") &&
          identical(
            record$nodes$n_0002$input$segments[[1]]$content,
            "second"
          )
      }
    )
    # The edit made a root-level sibling (n_0002) of the first exchange.
    expect_identical(record$active_leaf, "n_0001")
    expect_identical(record$nodes$n_0002$input$segments[[1]]$content, "second")

    # Take a bookmark from the page itself, with the first branch selected.
    page |>
      paparazzi::pz_act_click("[id='._bookmark_']") |>
      paparazzi::pz_expect_visible(".modal textarea, .modal input")
    state_id <- sub(
      "^.*_state_id_=",
      "",
      paparazzi::pz_get_value(page, target = ".modal textarea, .modal input")
    )
    expect_true(dir.exists(file.path(h$dirs$bookmarks, state_id)))

    # Load it in a new session: the same node is visible, and a follow-up
    # answers once, continuing from that node.
    page <- bookmark_goto_state(page, state_id)
    page |>
      history_pz_expect_log("echo: first") |>
      history_pz_expect_log("echo: second", not = TRUE)
    history_pz_submit(page, "again")
    expect_identical(bookmark_log_count(page, "echo: again"), 1L)
    record <- history_pz_wait_for_record(
      h$dirs$history,
      function(record) {
        identical(record$nodes$n_0001$children, list("n_0003")) &&
          identical(record$active_leaf, "n_0003")
      }
    )
    expect_identical(record$nodes$n_0001$children, list("n_0003"))
    expect_identical(record$active_leaf, "n_0003")
  }
})

test_that("bookmark mode: sibling navigation re-mints and a reload keeps the branch", {
  h <- bookmark_app("bookmark")
  page <- h$page
  bookmark_expect_welcome(page)
  history_pz_submit(page, "first")
  bookmark_edit_latest(page, "second")
  s_second <- bookmark_wait_for_state_id(page)

  page |>
    paparazzi::pz_act_click('#chat button[aria-label="Previous version"]') |>
    history_pz_expect_log("echo: first") |>
    paparazzi::pz_wait_for_shiny_idle()
  # Navigation moved the selection and re-minted the bookmark for it.
  s_first <- bookmark_wait_for_state_id(page, different_from = s_second)
  record <- history_pz_wait_for_record(
    h$dirs$history,
    function(record) {
      identical(record$active_leaf, "n_0001") &&
        identical(record$bookmark_state_id, s_first)
    }
  )
  expect_identical(record$bookmark_node_id, "n_0001")
  expect_identical(list.files(h$dirs$bookmarks), s_first)

  # A reload restores the chosen branch, not the one saved last.
  page <- page |> paparazzi::pz_nav_reload()
  page |>
    history_pz_expect_log("echo: first") |>
    history_pz_expect_log("echo: second", not = TRUE)
  expect_identical(bookmark_state_id(page), s_first)
})

test_that("a legacy v1 bookmark stamp imports its conversation and upgrades it", {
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
  page <- bookmark_open(history_dir, bookmark_dir)
  bookmark_expect_welcome(page)

  page <- bookmark_goto_state(page, "legacy01")
  page |>
    history_pz_expect_log("The capital of Spain is Madrid.") |>
    paparazzi::pz_expect_shiny_value(
      conv_id,
      export = "history_conversation_id",
      compare = identical
    )
  # Opening an imported record writes nothing back.
  record <- jsonlite::fromJSON(
    file.path(conv_dir, "record.json"),
    simplifyVector = FALSE
  )
  expect_identical(record$schema_version, 1L)

  history_pz_submit(page, "And Italy?")
  expect_identical(bookmark_log_count(page, "echo: And Italy?"), 1L)
  state_id <- bookmark_wait_for_state_id(page, different_from = "legacy01")
  record <- history_pz_wait_for_record(
    history_dir,
    function(record) {
      identical(record$schema_version, 2L) &&
        identical(record$bookmark_state_id, state_id)
    }
  )
  expect_identical(record$schema_version, 2L)
  expect_identical(record$id, conv_id)
  expect_identical(record$bookmark_state_id, state_id)
})
