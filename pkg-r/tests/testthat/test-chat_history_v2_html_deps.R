# HTML dependencies a message needs ride in the v2 record on the message's
# first string segment (`html_deps`, the shared record's home for them), so a
# fresh session replaying the conversation registers them again. Both display
# capture paths are covered: the display a model stream emitted and
# slash-command display.

hd_dependency <- function(name, env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  writeLines(
    sprintf("window.%s = true;", gsub("-", "_", name)),
    file.path(dir, "dep.js")
  )
  htmltools::htmlDependency(
    name = name,
    version = "1.0",
    src = c(file = dir),
    script = "dep.js"
  )
}

hd_dep_names <- function(deps) {
  vapply(deps, function(dep) dep$name, character(1))
}

# The `html_deps` carried by each stored message of the one exchange node (the
# user's `input` row is not among them).
hd_message_deps <- function(raw, node_id = "n_0001") {
  lapply(raw$nodes[[node_id]]$messages, function(message) {
    unlist(lapply(message$segments, function(seg) hd_dep_names(seg$html_deps)))
  })
}

# Replay `raw` into a fresh session and return the wire envelopes it sends.
hd_replay_envelopes <- function(raw) {
  store <- InMemoryConversationStore$new()
  partition <- conversation_partition("chat", "u1")
  store$put(partition, raw)
  envelopes <- NULL
  with_hist_v2_chat(deterministic_chat(), store, restore_id = raw$id, {
    envelopes <<- lapply(spy$messages, function(m) m$message)
  })
  Filter(function(e) identical(e$action$type, "message"), envelopes)
}

test_that("segments_with_html_deps puts deps on the first string segment", {
  deps <- list(list(name = "a", version = "1"), list(name = "b", version = "2"))
  segments <- list(
    list(type = "html_block", version = 1L, content = "<b>x</b>"),
    list(content = "one", content_type = "markdown"),
    list(content = "two", content_type = "markdown")
  )
  out <- segments_with_html_deps(segments, c(deps, deps[1]))
  expect_identical(out[[1]], segments[[1]])
  expect_identical(out[[2]]$html_deps, deps)
  expect_null(out[[3]]$html_deps)

  # Nothing to carry: the segments are untouched, with no empty key.
  expect_identical(segments_with_html_deps(segments, NULL), segments)
  expect_identical(segments_with_html_deps(segments, list()), segments)

  # Blocks only: an empty string segment carries them.
  out <- segments_with_html_deps(segments[1], deps)
  expect_identical(
    out[[1]],
    list(content = "", content_type = "markdown", html_deps = deps)
  )
  expect_identical(out[[2]], segments[[1]])

  expect_identical(segments_html_deps(out), deps)
  expect_null(segments_html_deps(segments))
})

test_that("captured message deps survive the record round trip and stay absent when empty", {
  dep <- list(
    name = "chart",
    version = "1.0",
    src = list(href = "chart-1.0"),
    script = "chart.js"
  )
  carrying <- new_hist_v2_captured_message(
    "assistant",
    segments_with_html_deps(
      list(list(content = "<i></i>", content_type = "html")),
      list(dep)
    )
  )
  plain <- new_hist_v2_captured_message(
    "assistant",
    list(list(content = "hi", content_type = "markdown"))
  )
  record <- new_hist_v2_record("t")
  record <- hist_v2_open_exchange(record)
  node_id <- record@active_leaf
  record@nodes[[node_id]]@messages <- list(carrying, plain)

  parsed <- hist_v2_parse_record(hist_v2_detach_record(record))
  expect_identical(
    segments_html_deps(parsed@nodes[[node_id]]@messages[[1]]@segments),
    list(dep)
  )
  raw <- hist_v2_detach_record(record)
  expect_identical(
    names(raw$nodes[[node_id]]$messages[[2]]$segments[[1]]),
    c("content", "content_type")
  )
  # Round tripping the parsed record writes the same bytes.
  expect_identical(hist_v2_detach_record(parsed), raw)
})

test_that("emitted model-stream display keeps tool-card dependencies for a fresh session", {
  dep <- hd_dependency("hd-model-dep")
  store <- InMemoryConversationStore$new()
  raw <- NULL
  with_hist_v2_chat(deterministic_tool_chat(dep), store, {
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "go")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    raw <<- only_record(store, partition)
  })
  deps <- hd_message_deps(raw)
  expect_true(any(vapply(deps, function(d) "hd-model-dep" %in% d, logical(1))))
  expect_identical(
    unique(unlist(deps)),
    "hd-model-dep"
  )

  envelopes <- hd_replay_envelopes(raw)
  sent <- unlist(lapply(envelopes, function(e) hd_dep_names(e$html_deps)))
  expect_true("hd-model-dep" %in% sent)
  # Wire string segments carry content only; the deps ride the envelope.
  for (envelope in envelopes) {
    for (seg in envelope$action$message$segments) {
      if (!"type" %in% names(seg)) {
        expect_identical(names(seg), c("content", "content_type"))
      }
    }
  }
})

test_that("slash display keeps its dependencies for a fresh session", {
  dep <- hd_dependency("hd-slash-dep")
  store <- InMemoryConversationStore$new()
  raw <- NULL
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("widget", "Show a widget", function() {
      chat$append(htmltools::tagList(htmltools::div("widget"), dep))
    })
    session$flushReact()
    session$setInputs(
      chat_slash_command = list(
        command = "widget",
        userText = "",
        echo = TRUE,
        client_message_id = "slash-1"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 1L))
    raw <<- only_record(store, partition)
  })
  deps <- hd_message_deps(raw)
  # The echoed user command is the node's `input`; the one stored message is
  # the displayed answer, which carries the dependency.
  expect_length(deps, 1L)
  expect_true("hd-slash-dep" %in% deps[[1]])

  envelopes <- hd_replay_envelopes(raw)
  sent <- unlist(lapply(envelopes, function(e) hd_dep_names(e$html_deps)))
  expect_true("hd-slash-dep" %in% sent)
})

test_that("slash display of plain text records no dependencies", {
  store <- InMemoryConversationStore$new()
  raw <- NULL
  with_hist_v2_chat(deterministic_chat(), store, {
    owner <- resolve_history_owner(session, "chat")
    chat$slash_command("plain", "Plain", function() chat$append("just text"))
    session$flushReact()
    session$setInputs(
      chat_slash_command = list(
        command = "plain",
        userText = "",
        echo = TRUE,
        client_message_id = "slash-2"
      )
    )
    wait_for(session, function() identical(owner$record@response_count, 1L))
    raw <<- only_record(store, partition)
  })
  for (message in raw$nodes$n_0001$messages) {
    for (seg in message$segments) {
      expect_null(seg$html_deps)
    }
  }
  envelopes <- hd_replay_envelopes(raw)
  for (envelope in envelopes) {
    expect_null(envelope$html_deps)
  }
})

test_that("an out-of-band notice keeps its dependencies for a fresh session", {
  dep <- hd_dependency("hd-notice-dep")
  ctx <- new.env()
  client <- deterministic_chat(before_stream = function(contents) {
    sync(chat_append(
      "chat",
      htmltools::tagList(htmltools::div("notice"), dep),
      session = ctx$session
    ))
  })
  store <- InMemoryConversationStore$new()
  raw <- NULL
  with_hist_v2_chat(client, store, {
    ctx$session <- session
    owner <- resolve_history_owner(session, "chat")
    submit_chat_input(session, "go")
    wait_for(session, function() identical(owner$record@response_count, 1L))
    raw <<- only_record(store, partition)
  })
  deps <- hd_message_deps(raw)
  # notice, streamed reply (the user input is the node's `input`): only the
  # notice needs the dependency.
  expect_length(deps, 2L)
  expect_true("hd-notice-dep" %in% deps[[1]])
  expect_length(deps[[2]], 0L)

  envelopes <- hd_replay_envelopes(raw)
  sent <- unlist(lapply(envelopes, function(e) hd_dep_names(e$html_deps)))
  expect_true("hd-notice-dep" %in% sent)
})
