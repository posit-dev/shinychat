# Real-Chrome admission and history-owner proofs using paparazzi.
# Raw JavaScript is reserved for Shiny wire interception and unbound inputs.

wait_for_valid_history <- function(read_record, node_id) {
  deadline <- Sys.time() + 10
  repeat {
    record <- read_record()
    if (identical(record$nodes[[node_id]]$checkpoint, "valid")) {
      return(record)
    }
    if (Sys.time() > deadline) {
      stop("Checkpoint did not settle: ", node_id)
    }
    Sys.sleep(0.05)
  }
}

# Request a greeting and wait until the app has processed it. The probe is a
# later input on the same websocket, so its exported count proves the greeting
# request was handled before the caller asserts anything.
request_greeting <- function(app) {
  pz_evaluate(
    app,
    "Shiny.setInputValue('chat_greeting_requested', Date.now(), {priority: 'event'})"
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('greeting_probe', Date.now(), {priority: 'event'})"
  )
  app |>
    pz_expect_shiny_value(
      1L,
      export = "greeting_probe_count",
      timeout = 15
    ) |>
    pz_wait_for_shiny_idle()
}

test_that("browser admission holds drafts and captures only admitted exchanges", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    # A fresh page reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-admission")
  app <- history_pz_open(app_dir)
  box <- "document.querySelector('#chat [role=\"textbox\"]')"
  log <- "document.querySelector('#chat [role=\"log\"]')"
  pz_wait_for_js(
    app,
    paste0(box, "?.getAttribute('aria-readonly') === null")
  )
  pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', (event) => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    const send = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (name, value, options) => {
      if (name === 'chat_user_input:shinychat.userInput' || name === 'chat_slash_command') {
        window.submission = value;
        window.submissionName = name;
        window.release = (patch = {}) => send(name, {...value, ...patch}, options);
      } else {
        send(name, value, options);
      }
    };
  "
  )

  submit <- function(text) {
    history_pz_enter(app, text)
    pz_wait_for_js(
      app,
      paste0(box, "?.getAttribute('aria-readonly') === 'true'")
    )
    expect_identical(
      pz_evaluate(app, paste0(box, ".innerText.trim()")),
      text
    )
    expect_true(pz_evaluate(
      app,
      "typeof submission.client_message_id === 'string'"
    ))
  }
  wait_for_action <- function(type) {
    pz_wait_for_js(
      app,
      sprintf(
        "actions.some(a => a.type === '%s' && a.id === submission.client_message_id)",
        type
      )
    )
  }
  messages <- function() {
    unlist(
      pz_evaluate(
        app,
        paste0("Array.from(", log, ".children, el => el.innerText)")
      ),
      use.names = FALSE
    )
  }

  submit("accepted")
  expect_length(messages(), 0)
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'held after accept'});"
  )
  pz_wait_for_js(
    app,
    "actions.some(a => a.type === 'update_input' && a.value === 'held after accept')"
  )
  expect_identical(
    pz_evaluate(app, paste0(box, ".innerText.trim()")),
    "accepted"
  )
  pz_evaluate(app, "release();")
  wait_for_action("input_received")
  pz_wait_for_js(
    app,
    paste0(
      log,
      ".lastElementChild?.innerText === 'echo: accepted'"
    )
  )
  pz_wait_for_js(
    app,
    paste0(box, ".innerText.trim() === 'held after accept'")
  )
  expect_identical(messages(), c("accepted", "echo: accepted"))
  pz_wait_for_shiny_idle(app)

  store <- FileConversationStore$new(history_dir)
  partition <- conversation_partition("chat", "browser-v2")
  metas <- store$list(partition)
  expect_length(metas, 1L)
  record <- store$get(partition, metas[[1]]$id)
  expect_identical(record$schema_version, 2L)
  expect_identical(record$nodes$n_0001$checkpoint, "valid")
  expect_length(hist_v2_resolve_turns(hist_v2_record_from_list(record)), 2L)

  submit("refused")
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'discard this held update', submit: true});"
  )
  pz_wait_for_js(
    app,
    "actions.some(a => a.type === 'update_input' && a.value === 'discard this held update')"
  )
  pz_evaluate(app, "actions.length = 0; release({text: 42});")
  wait_for_action("input_rejected")
  pz_wait_for_js(
    app,
    paste0(box, "?.getAttribute('aria-readonly') === null")
  )
  expect_identical(
    pz_evaluate(app, paste0(box, ".innerText.trim()")),
    "refused"
  )
  expect_identical(
    unlist(pz_evaluate(app, "actions.map(a => a.type)")),
    "input_rejected"
  )
  expect_identical(messages(), c("accepted", "echo: accepted"))
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 1)
  expect_identical(store$get(partition, metas[[1]]$id), record)

  submit("/echo denied")
  expect_identical(
    pz_evaluate(app, "submissionName"),
    "chat_slash_command"
  )
  pz_evaluate(app, "actions.length = 0; release({userText: 42});")
  wait_for_action("input_rejected")
  pz_wait_for_js(
    app,
    paste0(box, "?.getAttribute('aria-readonly') === null")
  )
  expect_identical(
    pz_evaluate(app, paste0(box, ".innerText.trim()")),
    "/echo denied"
  )
  expect_identical(
    unlist(pz_evaluate(app, "actions.map(a => a.type)")),
    "input_rejected"
  )
  expect_identical(messages(), c("accepted", "echo: accepted"))
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 1)
  expect_identical(store$get(partition, metas[[1]]$id), record)

  submit("/echo accepted")
  expect_identical(
    pz_evaluate(app, "submissionName"),
    "chat_slash_command"
  )
  pz_evaluate(app, "release();")
  wait_for_action("input_received")
  pz_wait_for_js(
    app,
    paste0(
      log,
      ".lastElementChild?.innerText === 'echo: /echo accepted'"
    )
  )
  expected <- c(
    "accepted",
    "echo: accepted",
    "/echo accepted",
    "echo: /echo accepted"
  )
  expect_identical(messages(), expected)
  pz_wait_for_shiny_idle(app)
  record <- wait_for_valid_history(
    function() store$get(partition, metas[[1]]$id),
    "n_0002"
  )
  expect_identical(record$nodes$n_0002$checkpoint, "valid")
  turns <- hist_v2_resolve_turns(hist_v2_record_from_list(record))
  expect_length(turns, 4L)

  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- history_pz_open_conversation(fresh, metas[[1]]$id)
  pz_wait_for_js(
    fresh,
    paste0(
      log,
      "?.lastElementChild?.innerText === 'echo: /echo accepted'"
    )
  )
  expect_identical(
    unlist(pz_evaluate(
      fresh,
      paste0(
        "Array.from(",
        log,
        ".children, el => el.innerText)"
      )
    )),
    expected
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    0
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "greeting_calls"),
    0
  )
  expect_identical(
    pz_get_shiny_value(fresh, export = "system_prompt"),
    "Be terse."
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "turns"),
    lapply(turns, ellmer_record_from_json)
  )
  expect_identical(store$get(partition, metas[[1]]$id), record)
})

test_that("a new browser continues the exact saved provider context", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_HISTORY_SEED = "yes",
    SHINYCHAT_TEST_GREETING = "Unexpected greeting",
    # A fresh page reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-admission")
  enter <- function(app, text) {
    history_pz_enter(app, text)
  }
  response <- function(app, text) {
    pz_wait_for_js(
      app,
      sprintf(
        "document.querySelector('#chat [role=log]')?.lastElementChild?.innerText === %s",
        jsonlite::toJSON(text, auto_unbox = TRUE)
      )
    )
  }
  app <- history_pz_open(app_dir)
  pz_evaluate(
    app,
    "
    window.accepted = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat' && envelope.action.type === 'input_received') {
        window.accepted.push(envelope.action.id);
      }
    });
  "
  )
  pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(app)
  response(app, "seed context")
  expect_false(pz_evaluate(
    app,
    "document.querySelector('#chat').innerText.includes('Unexpected greeting')"
  ))
  expect_equal(pz_get_shiny_value(app, export = "greeting_calls"), 0)
  enter(app, "first")
  response(app, "echo: first")
  expect_true(pz_evaluate(
    app,
    "accepted.length === 1 && typeof accepted[0] === 'string'"
  ))
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  read_record <- function() {
    jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
  }
  pending <- read_record()
  expect_identical(pending$nodes$n_0001$status, "pending")
  expect_identical(pending$nodes$n_0001$checkpoint, "candidate")
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 1)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Be terse.",
      context = list("seed context"),
      input = "first"
    )
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('release_terminal', {text: ''})"
  )
  pz_wait_for_shiny_idle(app)
  terminal <- read_record()
  expect_identical(terminal$nodes$n_0001$checkpoint, "valid")
  expect_equal(terminal$response_count, 1)
  terminal <- hist_v2_record_from_list(terminal)
  expect_identical(hist_v2_resolve_system_prompt(terminal), "Be terse.")
  expect_identical(
    vapply(
      hist_v2_resolve_turns(terminal),
      function(turn) {
        turn$props$contents[[1]]$props$text
      },
      character(1)
    ),
    c("seed context", "first", "echo: first")
  )
  expect_true(pz_evaluate(
    app,
    "Array.from(document.querySelector('#chat [role=log]').children).filter(e => e.innerText === 'echo: first').length === 1"
  ))

  withr::local_envvar(SHINYCHAT_DEFAULT_PROMPT = "Fresh client default")
  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- history_pz_open_conversation(fresh, pending$id)
  response(fresh, "echo: first")
  expect_false(pz_evaluate(
    fresh,
    "document.querySelector('#chat').innerText.includes('Unexpected greeting')"
  ))
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    0
  )
  request_greeting(fresh)
  expect_equal(
    pz_get_shiny_value(fresh, export = "greeting_calls"),
    0
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    0
  )
  expect_false(pz_evaluate(
    fresh,
    "document.querySelector('#chat').innerText.includes('Unexpected greeting')"
  ))
  enter(fresh, "second")
  response(fresh, "echo: second")
  pz_wait_for_shiny_idle(fresh)
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    1
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_input"),
    list(
      prompt = "Be terse.",
      context = list("seed context", "first", "echo: first"),
      input = "second"
    )
  )
  expect_identical(read_record()$nodes$n_0002$checkpoint, "valid")
  pz_evaluate(fresh, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(fresh)
  enter(fresh, "cancelled")
  response(fresh, "echo: cancelled")
  cancelled <- read_record()
  expect_identical(cancelled$nodes$n_0003$checkpoint, "candidate")
  pz_evaluate(
    fresh,
    "
    window.lateActions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') window.lateActions.push(envelope.action.type);
    });
  "
  )
  pz_act_click(
    fresh,
    '#chat button[aria-label="Stop generating"]'
  )
  pz_wait_for_js(
    fresh,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable && !document.querySelector('#chat button[aria-label=\"Loading\"]')"
  )
  expect_true(pz_evaluate(
    fresh,
    "lateActions.filter(type => type === 'chunk_end').length === 1"
  ))
  # Stop settles the exchange as cancelled with what it displayed, without
  # capturing the model.
  pz_wait_for_shiny_idle(fresh)
  stopped <- read_record()
  expect_identical(stopped$nodes$n_0003$status, "cancelled")
  expect_identical(stopped$nodes$n_0003$checkpoint, "invalid")
  expect_identical(
    stopped$nodes$n_0003$messages[[1]]$segments[[1]]$content,
    "echo: cancelled"
  )
  expect_identical(
    stopped$nodes$n_0003$state[["shinychat:turns"]],
    cancelled$nodes$n_0003$state[["shinychat:turns"]]
  )
  pz_wait_for_shiny_idle(fresh)
  pz_evaluate(
    fresh,
    "Shiny.setInputValue('clear_display', 1, {priority: 'event'})"
  )
  empty <- "document.querySelector('#chat [role=log]')?.children.length === 0"
  pz_wait_for_js(fresh, empty)
  pz_evaluate(fresh, "window.lateActions = []")
  pz_evaluate(
    fresh,
    "Shiny.setInputValue('release_terminal', {text: 'late chunk'})"
  )
  pz_wait_for_shiny_idle(fresh)
  expect_identical(
    pz_get_shiny_value(fresh, export = "stream_status"),
    "idle"
  )
  expect_true(pz_evaluate(fresh, empty))
  expect_true(pz_evaluate(
    fresh,
    "!lateActions.some(type => type.startsWith('chunk'))"
  ))
  # The held ordinary stream's final drain captured the stopped client: the
  # cancelled node is now a checkpoint with a model entry, and the late chunk
  # is nowhere in the record.
  drained <- read_record()
  expect_identical(drained$nodes$n_0003$status, "cancelled")
  expect_identical(drained$nodes$n_0003$checkpoint, "valid")
  expect_false(is.null(drained$nodes$n_0003$state[["shinychat:turns"]]))
  expect_identical(
    drained$nodes$n_0003$messages,
    stopped$nodes$n_0003$messages
  )
  # leaving the checkpointed cancelled exchange goes through New chat; New
  # chat leaves the stored record untouched (save_live_model skips a leaf
  # with no change) and the next exchange opens a fresh conversation.
  pz_evaluate(
    fresh,
    "Shiny.setInputValue('chat_history_new', {requestId: 'after-cancel'}, {priority: 'event'}); Shiny.setInputValue('hold_terminal', false)"
  )
  pz_wait_for_shiny_idle(fresh)
  pz_wait_for_js(fresh, empty)
  enter(fresh, "new exchange")
  response(fresh, "echo: new exchange")
  pz_wait_for_shiny_idle(fresh)
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    3
  )
  expect_identical(read_record(), drained)
  new_file <- setdiff(
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    ),
    files
  )
  expect_length(new_file, 1L)
  new_record <- jsonlite::fromJSON(new_file, simplifyVector = FALSE)
  expect_identical(new_record$nodes$n_0001$checkpoint, "valid")
})

test_that("synchronous echoed slash commands capture only real client state", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_HISTORY_SEED = "yes",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    const send = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (name, value, options) => {
      if (name === 'chat_slash_command' || name === 'chat_user_input:shinychat.userInput') {
        window.lastId = value.client_message_id;
      }
      return send(name, value, options);
    };
  "
  )
  submit <- function(text) {
    pz_evaluate(app, "window.actions = []")
    history_pz_enter(app, text)
    pz_wait_for_js(
      app,
      "actions.some(a => a.type === 'input_received' && a.id === lastId)"
    )
    pz_wait_for_shiny_idle(app)
    expect_identical(
      pz_evaluate(
        app,
        "actions.filter(a => a.type === 'input_received' || a.type === 'input_rejected')"
      ),
      list(list(
        type = "input_received",
        id = pz_evaluate(app, "lastId")
      ))
    )
  }
  read_record <- function() {
    files <- list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
    expect_length(files, 1L)
    jsonlite::fromJSON(files, simplifyVector = FALSE)
  }
  message_text <- function(record, id) {
    # The rows the node displays: its `input`, then its stored messages.
    vapply(
      c(list(record$nodes[[id]]$input), record$nodes[[id]]$messages),
      function(message) {
        message$segments[[1]]$content
      },
      character(1)
    )
  }
  metadata_keys <- function() {
    unlist(pz_evaluate(
      app,
      "Object.keys(actions.filter(a => a.type === 'update_exchange_metadata').at(-1).data)"
    ))
  }
  expect_frame <- function(record, id, prompt) {
    parsed <- hist_v2_record_from_list(record)
    expect_equal(
      lapply(hist_v2_resolve_turns(parsed, id), ellmer_record_from_json),
      pz_get_shiny_value(app, export = "turns")
    )
    expect_identical(hist_v2_resolve_system_prompt(parsed, id), prompt)
    expect_identical(record$nodes[[id]]$status, "ok")
    expect_identical(record$nodes[[id]]$checkpoint, "valid")
  }

  submit("/plain display")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.lastElementChild?.innerText === 'Display only'"
  )
  plain <- read_record()
  expect_frame(plain, "n_0001", "Prompt from plain command.")
  expect_identical(
    message_text(plain, "n_0001"),
    c("/plain display", "Display only")
  )
  expect_equal(plain$response_count, 1)
  expect_length(pz_get_shiny_value(app, export = "turns"), 1L)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 0)

  submit("after plain")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.lastElementChild?.innerText === 'echo: after plain'"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 1)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Prompt from plain command.",
      context = list("seed context"),
      input = "after plain"
    )
  )
  expect_frame(read_record(), "n_0002", "Prompt from plain command.")
  expect_identical(metadata_keys(), c("0", "2"))

  submit("/quiet context")
  quiet <- read_record()
  expect_frame(quiet, "n_0003", "Prompt from plain command.")
  expect_identical(message_text(quiet, "n_0003"), "/quiet context")
  expect_equal(quiet$response_count, 3)
  expect_length(pz_get_shiny_value(app, export = "turns"), 1L)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 1)
  expect_false(pz_evaluate(
    app,
    "actions.some(a => a.type.startsWith('chunk'))"
  ))

  submit("follow-up")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.lastElementChild?.innerText === 'echo: follow-up'"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 2)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Prompt from plain command.",
      context = list("quiet context"),
      input = "follow-up"
    )
  )
  normal <- read_record()
  expect_frame(normal, "n_0004", "Prompt from plain command.")
  expect_identical(metadata_keys(), c("0", "2", "4", "5"))

  submit("/broken now")
  broken <- read_record()
  # A failed handler is an accepted exchange: it keeps its slash display,
  # takes the terminal model capture (the live client as the handler left
  # it) and settles to a valid checkpoint with a projected error.
  expect_identical(broken$nodes$n_0005$status, "error")
  expect_identical(broken$nodes$n_0005$checkpoint, "valid")
  expect_setequal(
    names(broken$nodes$n_0005$state),
    c("shinychat:values", "shinychat:turns", "shinychat:system_prompt")
  )
  expect_identical(
    broken$nodes$n_0005$error$message,
    "The response could not be completed."
  )
  expect_identical(message_text(broken, "n_0005"), "/broken now")
  expect_identical(metadata_keys(), c("0", "2", "4", "5", "7"))
  expect_true(pz_evaluate(
    app,
    "actions.filter(a => a.type === 'update_exchange_metadata').at(-1).data[7].status === 'error'"
  ))
  expect_identical(
    pz_evaluate(
      app,
      "document.querySelector('#chat [role=log]').children.length"
    ),
    8L
  )
  expect_equal(broken$response_count, 5)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 2)
})

test_that("the native owner allows a greeting only with empty boot context", {
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = withr::local_tempdir(),
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_TEST_GREETING = "Welcome to the test chat",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-admission")
  app <- history_pz_open(app_dir)
  pz_wait_for_js(
    app,
    "document.querySelector('#chat').innerText.includes('Welcome to the test chat')"
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('chat_greeting_requested', Date.now(), {priority: 'event'})"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(
    pz_get_shiny_value(app, export = "greeting_calls"),
    1L
  )
  expect_equal(
    pz_get_shiny_value(app, export = "provider_calls"),
    0L
  )
  expect_equal(
    pz_evaluate(
      app,
      "document.querySelector('#chat').innerText.split('Welcome to the test chat').length"
    ),
    2
  )
})

test_that("a restored record without model turns does not greet over its transcript", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_HISTORY_SEED = "no",
    # A fresh page reopens the stored conversation through the public
    # url restore (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-admission")
  app <- history_pz_open(app_dir)
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  box <- "document.querySelector('#chat [role=\"textbox\"]')"
  log <- "document.querySelector('#chat [role=\"log\"]')"
  history_pz_enter(app, "/plain display")
  pz_wait_for_js(
    app,
    paste0(
      log,
      "?.lastElementChild?.innerText === 'Display only'"
    )
  )
  pz_wait_for_shiny_idle(app)
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  record <- hist_v2_record_from_list(jsonlite::fromJSON(
    files[[1]],
    simplifyVector = FALSE
  ))
  expect_identical(record@nodes[[record@active_leaf]]@checkpoint, "valid")
  expect_length(hist_v2_resolve_turns(record), 0L)
  expect_equal(pz_get_shiny_value(app, export = "provider_calls"), 0)

  withr::local_envvar(SHINYCHAT_TEST_GREETING = "Unexpected greeting")
  fresh <- history_pz_open(app_dir)
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  fresh <- history_pz_open_conversation(fresh, record@id)
  pz_wait_for_js(
    fresh,
    paste0(
      log,
      "?.lastElementChild?.innerText === 'Display only'"
    )
  )
  expect_identical(
    unlist(pz_evaluate(
      fresh,
      paste0(
        "Array.from(",
        log,
        ".children, el => el.innerText)"
      )
    )),
    c("/plain display", "Display only")
  )
  request_greeting(fresh)
  expect_equal(
    pz_get_shiny_value(fresh, export = "greeting_calls"),
    0
  )
  expect_equal(
    pz_get_shiny_value(fresh, export = "provider_calls"),
    0
  )
  expect_false(pz_evaluate(
    fresh,
    "document.querySelector('#chat').innerText.includes('Unexpected greeting')"
  ))
})

test_that("client replacement retains ownership through a held terminal", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  submit <- function(text) {
    pz_evaluate(
      app,
      sprintf(
        "Shiny.setInputValue('draft', {value: %s, submit: true}, {priority: 'event'})",
        jsonlite::toJSON(text, auto_unbox = TRUE)
      )
    )
  }
  record <- function() {
    files <- list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
    expect_length(files, 1L)
    jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
  }
  pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(app)
  submit("old input")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('echo: old input')"
  )
  expect_identical(record()$nodes$n_0001$checkpoint, "candidate")
  pz_evaluate(
    app,
    "Shiny.setInputValue('swap_client', {sync: true})"
  )
  pz_wait_for_shiny_idle(app)
  expect_false(pz_get_shiny_value(
    app,
    export = "replacement_active"
  ))
  pz_evaluate(
    app,
    "Shiny.setInputValue('release_terminal', {text: ''})"
  )
  pz_wait_for_shiny_idle(app)
  expect_true(pz_get_shiny_value(app, export = "replacement_active"))
  expect_true(pz_get_shiny_value(app, export = "same_owner"))
  expect_true(pz_get_shiny_value(app, export = "same_end_callbacks"))
  first <- wait_for_valid_history(record, "n_0001")$nodes$n_0001
  expect_identical(first$checkpoint, "valid")
  expect_identical(
    first$state[["shinychat:values"]]$data$capture_client,
    "replacement"
  )
  submit("new input")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('replacement: new input')"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Be terse.",
      context = list("old input", "echo: old input"),
      input = "new input"
    )
  )
  expect_equal(record()$response_count, 2)
  pz_evaluate(
    app,
    "Shiny.setInputValue('swap_client', {sync: false})"
  )
  pz_wait_for_shiny_idle(app)
  expect_true(pz_get_shiny_value(app, export = "same_owner"))
  expect_true(pz_get_shiny_value(app, export = "same_end_callbacks"))
  submit("idle swap input")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('replacement: idle swap input')"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input")$prompt,
    "Replacement prompt"
  )
  expect_length(
    pz_get_shiny_value(app, export = "provider_input")$context,
    0
  )
  saved <- record()
  expect_equal(saved$response_count, 3)
  expect_identical(
    saved$nodes$n_0002$state[["shinychat:values"]]$data$capture_client,
    "replacement"
  )
  expect_identical(saved$nodes$n_0003$checkpoint, "valid")
  restored <- hist_v2_record_from_list(saved)
  expect_identical(
    hist_v2_resolve_system_prompt(restored),
    "Replacement prompt"
  )
  expect_identical(
    vapply(
      hist_v2_resolve_turns(restored),
      function(turn) {
        turn$props$contents[[1]]$props$text
      },
      character(1)
    ),
    c("idle swap input", "replacement: idle swap input")
  )
  expect_match(
    jsonlite::toJSON(saved$nodes$n_0003, auto_unbox = TRUE),
    '"capture_count":6',
    fixed = TRUE
  )
  submit("after snapshot")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('replacement: after snapshot')"
  )
  pz_wait_for_shiny_idle(app)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input")$context,
    list(
      "idle swap input",
      "replacement: idle swap input"
    )
  )
  expect_identical(record()$nodes$n_0004$checkpoint, "valid")
})

for (prompt_edit in c("Disconnect prompt", "", "failed save")) {
  fail_save <- identical(prompt_edit, "failed save")
  test_that(
    paste(
      "disconnect cleans up after a save attempt; edit:",
      dQuote(prompt_edit)
    ),
    {
      history_dir <- withr::local_tempdir()
      events <- tempfile()
      withr::defer(unlink(events))
      withr::local_envvar(
        SHINYCHAT_HISTORY_TEST_DIR = history_dir,
        SHINYCHAT_TEST_LIFECYCLE = events,
        SHINYCHAT_TEST_FAIL_SAVE = if (fail_save) "yes" else "no",
        SHINYCHAT_HISTORY_SEED = "no",
        SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
          "helper-deterministic-chat.R"
        ))
      )
      app <- history_pz_open(test_path("apps/history-v2-admission"))
      pz_evaluate(
        app,
        "Shiny.setInputValue('draft', {value: 'save me', submit: true})"
      )
      pz_wait_for_js(
        app,
        "document.querySelector('#chat [role=log]').innerText.includes('echo: save me')"
      )
      pz_wait_for_shiny_idle(app)
      expect_identical(
        readLines(events),
        c("boot", "ready", "terminal-save", "provider", "terminal-save")
      )
      pz_evaluate(
        app,
        sprintf(
          "Shiny.setInputValue('change_prompt', %s)",
          jsonlite::toJSON(prompt_edit, auto_unbox = TRUE)
        )
      )
      pz_wait_for_shiny_idle(app)
      app <- pz_nav_reload(app, wait = "load")
      pz_wait_for_js(
        app,
        "document.querySelector('#chat [role=log]')?.innerText.includes('echo: save me')"
      )
      expect_identical(
        readLines(events),
        c(
          "boot",
          "ready",
          "terminal-save",
          "provider",
          "terminal-save",
          "prompt-changed",
          "disconnect-put",
          "cleaned",
          "boot",
          "ready"
        )
      )
      files <- list.files(
        history_dir,
        "^record\\.json$",
        recursive = TRUE,
        full.names = TRUE
      )
      expect_length(files, 1L)
      saved <- jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
      prompt <- if (fail_save) "Be terse." else prompt_edit
      expect_identical(
        hist_v2_resolve_system_prompt(hist_v2_record_from_list(saved)),
        prompt
      )
      expect_match(
        jsonlite::toJSON(saved, auto_unbox = TRUE),
        '"marker":"terminal"',
        fixed = TRUE
      )
      pz_wait_for_js(
        app,
        sprintf(
          "document.querySelector('#restored_marker')?.textContent.includes(%s)",
          jsonlite::toJSON(prompt, auto_unbox = TRUE)
        )
      )
      # Closing the fresh, unchanged session must not rewrite its record.
      saved_bytes <- readLines(files[[1]])
      app <- pz_nav_reload(app, wait = "load")
      pz_wait_for_js(
        app,
        "document.querySelector('#chat [role=log]')?.innerText.includes('echo: save me')"
      )
      expect_identical(
        tail(readLines(events), 3),
        c("cleaned", "boot", "ready")
      )
      expect_equal(sum(readLines(events) == "disconnect-put"), 1)
      expect_identical(readLines(files[[1]]), saved_bytes)
    }
  )
}

test_that("a raw early packet rides the first history_update and is accepted once", {
  history_dir <- withr::local_tempdir()
  events <- tempfile()
  withr::defer(unlink(events))
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_LIFECYCLE = events,
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_evaluate(app, "sessionStorage.setItem('sendEarly', 'yes')")
  app <- pz_nav_reload(app, wait = "load")
  pz_wait_for_js(
    app,
    "window.Shiny?.shinyapp?.isConnected() && window.earlySent === true && document.querySelector('#restored_marker')?.classList.contains('shiny-bound-output')"
  )
  expect_true(pz_evaluate(app, "window.earlySent"))
  # The release gate held the packet until the connect-time decision, so
  # Shiny can process it without special ordering. Wait for its terminal
  # flush before issuing the independent ordinary input.
  pz_wait_for_js(
    app,
    "document.querySelector('#stream_probe')?.textContent === '1 idle'"
  )
  expect_identical(
    head(readLines(events), 4),
    c("boot", "ready", "cleaned", "boot")
  )
  expect_equal(
    pz_evaluate(
      app,
      "earlyActions.filter(a => a.type === 'input_received' && a.id === 'early-once').length"
    ),
    1
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('chat_user_input:shinychat.userInput', {text: 'ordinary input', client_message_id: 'fresh-once'}, {priority: 'event'})"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#stream_probe')?.textContent === '2 idle'"
  )
  expect_equal(
    pz_evaluate(
      app,
      "earlyActions.filter(a => a.type === 'input_received' && a.id === 'fresh-once').length"
    ),
    1
  )
  new_session <- readLines(events)[-(1:4)]
  expect_identical(new_session[[1]], "ready")
  expect_equal(sum(new_session == "provider"), 2)
  expect_identical(tail(new_session, 2), c("provider", "terminal-save"))
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  saved <- jsonlite::fromJSON(files[[1]], simplifyVector = FALSE)
  expect_equal(saved$response_count, 2)
  expect_identical(
    saved$nodes$n_0002$input$segments[[1]]$content,
    "ordinary input"
  )
  expect_identical(saved$nodes$n_0002$checkpoint, "valid")
})

test_that("disconnect neither promotes a pending node nor makes it writable", {
  history_dir <- withr::local_tempdir()
  events <- tempfile()
  withr::defer(unlink(events))
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_LIFECYCLE = events,
    # The reload reopens the pending conversation through the public url
    # restore (?shinychat_conversation_id): this test pins that restore
    # path itself (browser-mode localStorage, which the admission-time
    # history_update now fills, is pinned by the browser-mode reload test
    # below).
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(app)
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'unfinished', submit: true})"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.innerText.includes('echo: unfinished')"
  )
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  pending <- readLines(files[[1]])
  pending_record <- jsonlite::fromJSON(pending)
  expect_identical(pending_record$nodes$n_0001$checkpoint, "candidate")
  pz_evaluate(app, "sessionStorage.setItem('sendEarly', 'yes')")
  # The reload reaches the pending record through the public url restore
  # rather than browser-mode localStorage. The query param is set without
  # a navigation (history.replaceState) and the reload both opens it as a
  # new session and closes the old one, whose cleanup this test asserts:
  # a JS-initiated navigation would keep the old websocket alive and its
  # session-end callbacks would never run (verified empirically).
  pz_evaluate(
    app,
    sprintf(
      "window.history.replaceState(null, '', '?shinychat_conversation_id=%s')",
      pending_record$id
    )
  )
  app <- pz_nav_reload(app, wait = "load")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
  )
  pz_wait_for_js(app, "window.earlySent === true")
  pz_wait_for_js(
    app,
    "earlyActions.some(a => a.type === 'input_rejected' && a.id === 'early-once')"
  )
  expect_null(pz_evaluate(
    app,
    "document.querySelector('#shiny-disconnected-overlay')"
  ))
  expect_equal(
    pz_evaluate(
      app,
      "earlyActions.filter(a => a.type === 'input_received').length"
    ),
    0
  )
  expect_true(pz_evaluate(
    app,
    "earlyActions.some(a => a.type === 'history_update' && a.active_read_only === true && a.active_read_only_reason === 'interrupted')"
  ))
  expect_identical(
    readLines(events),
    c(
      "boot",
      "ready",
      "terminal-save",
      "provider",
      "cleaned",
      "released",
      "boot",
      "ready"
    )
  )
  expect_identical(readLines(files[[1]]), pending)
  expect_false(any(grepl(
    "Cannot restore a conversation",
    history_pz_logs(app),
    fixed = TRUE
  )))
  # The unfinished exchange is not shown, and the late old tail never arrives.
  expect_false(pz_evaluate(
    app,
    "document.querySelector('#chat')?.innerText.includes('unfinished') ?? false"
  ))
  expect_false(pz_evaluate(
    app,
    "document.querySelector('#chat')?.innerText.includes('late old tail') ?? false"
  ))
  # The viewer's own disconnect does not write either.
  pz_close(app)
  expect_identical(readLines(files[[1]]), pending)
})

test_that("a browser-mode reload during the first response reopens the pending conversation", {
  history_dir <- withr::local_tempdir()
  events <- tempfile()
  withr::defer(unlink(events))
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_LIFECYCLE = events,
    # Browser-mode restore: the admission-time history_update announces the
    # new conversation, and the client writes the id to its
    # shinychat-current:chat localStorage key (ChatApp.tsx ->
    # setCurrentConversationId()), so the reload alone reopens it -- no url
    # param needed.
    SHINYCHAT_TEST_RESTORE_MODE = "browser",
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(app)
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'unfinished', submit: true})"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.innerText.includes('echo: unfinished')"
  )
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  pending <- readLines(files[[1]])
  pending_record <- jsonlite::fromJSON(pending)
  expect_identical(pending_record$nodes$n_0001$checkpoint, "candidate")
  # The admission-time announcement is what names the pending
  # conversation in localStorage, before the held response settles.
  expect_identical(
    pz_evaluate(
      app,
      "localStorage.getItem('shinychat-current:chat')"
    ),
    pending_record$id
  )
  pz_evaluate(app, "sessionStorage.setItem('sendEarly', 'yes')")
  app <- pz_nav_reload(app, wait = "load")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
  )
  pz_wait_for_js(app, "window.earlySent === true")
  pz_wait_for_js(
    app,
    "earlyActions.some(a => a.type === 'input_rejected' && a.id === 'early-once')"
  )
  expect_null(pz_evaluate(
    app,
    "document.querySelector('#shiny-disconnected-overlay')"
  ))
  expect_equal(
    pz_evaluate(
      app,
      "earlyActions.filter(a => a.type === 'input_received').length"
    ),
    0
  )
  expect_true(pz_evaluate(
    app,
    "earlyActions.some(a => a.type === 'history_update' && a.active_read_only === true && a.active_read_only_reason === 'interrupted')"
  ))
  expect_identical(
    readLines(events),
    c(
      "boot",
      "ready",
      "terminal-save",
      "provider",
      "cleaned",
      "released",
      "boot",
      "ready"
    )
  )
  expect_identical(readLines(files[[1]]), pending)
  expect_false(any(grepl(
    "Cannot restore a conversation",
    history_pz_logs(app),
    fixed = TRUE
  )))
  # The unfinished exchange is not shown, and the late old tail never arrives.
  expect_false(pz_evaluate(
    app,
    "document.querySelector('#chat')?.innerText.includes('unfinished') ?? false"
  ))
  expect_false(pz_evaluate(
    app,
    "document.querySelector('#chat')?.innerText.includes('late old tail') ?? false"
  ))
  # The viewer's own disconnect does not write either.
  pz_close(app)
  expect_identical(readLines(files[[1]]), pending)
})

test_that("disconnect after an unsynced swap preserves the restorable model", {
  history_dir <- withr::local_tempdir()
  events <- tempfile()
  withr::defer(unlink(events))
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_LIFECYCLE = events,
    SHINYCHAT_HISTORY_SEED = "no",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'original', submit: true})"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('echo: original')"
  )
  pz_wait_for_shiny_idle(app)
  files <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(files, 1L)
  saved <- readLines(files[[1]])
  pz_evaluate(
    app,
    "Shiny.setInputValue('swap_client', {sync: false, seed: true})"
  )
  pz_wait_for_shiny_idle(app)
  expect_true(pz_get_shiny_value(app, export = "replacement_active"))
  expect_true(pz_get_shiny_value(app, export = "same_owner"))
  app <- pz_nav_reload(app, wait = "load")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.innerText.includes('echo: original')"
  )
  expect_identical(tail(readLines(events), 3L), c("cleaned", "boot", "ready"))
  expect_equal(sum(readLines(events) == "disconnect-put"), 0L)
  expect_identical(readLines(files[[1]]), saved)
  record <- hist_v2_record_from_list(jsonlite::fromJSON(
    files[[1]],
    simplifyVector = FALSE
  ))
  expect_identical(hist_v2_resolve_system_prompt(record), "Be terse.")
  expect_identical(
    lapply(hist_v2_resolve_turns(record), function(turn) {
      turn$props$contents[[1]]$props$text
    }),
    list("original", "echo: original")
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('draft', {value: 'next', submit: true})"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('echo: next')"
  )
  pz_wait_for_js(
    app,
    "document.querySelector('#stream_probe')?.textContent === '1 idle'"
  )
  expect_equal(
    jsonlite::fromJSON(
      pz_evaluate(
        app,
        "document.querySelector('#provider_probe').textContent"
      ),
      simplifyVector = FALSE
    ),
    list(
      prompt = "Be terse.",
      context = list("original", "echo: original"),
      input = "next"
    )
  )
})

exercise_claimed_slash_swap <- function(mode) {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_TEST_LIFECYCLE = if (mode == "teardown") {
      file.path(history_dir, "events.log")
    } else {
      ""
    },
    SHINYCHAT_TEST_REJECTION_TRACE = if (mode == "reject") "yes" else "no",
    # Only the teardown branch reloads: its pending exchange has not told
    # the client the active conversation id, so browser-mode localStorage
    # cannot name it on reload and the page reaches it through the public
    # url restore (?shinychat_conversation_id) instead.
    SHINYCHAT_TEST_RESTORE_MODE = if (mode == "teardown") "url" else "browser",
    SHINYCHAT_TEST_TERMINAL_TURNS = "yes",
    SHINYCHAT_HISTORY_SEED = "yes",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  submit <- function(text) {
    pz_evaluate(
      app,
      sprintf(
        "Shiny.setInputValue('draft', {value: %s, submit: true}, {priority: 'event'})",
        jsonlite::toJSON(text, auto_unbox = TRUE)
      )
    )
  }
  pz_evaluate(
    app,
    "window.slashActions = []; $(document).on('shiny:message', ({message}) => {
    const action = message.custom?.shinyChatMessage?.action;
    if (action) slashActions.push(action.type);
  });"
  )
  pz_evaluate(app, "Shiny.setInputValue('hold_terminal', true)")
  pz_wait_for_shiny_idle(app)
  history_pz_enter(app, "/echo held")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('echo: /echo held')"
  )
  pz_evaluate(
    app,
    "Shiny.setInputValue('swap_client', {sync: false}, {priority: 'event'})"
  )
  pz_wait_for_shiny_idle(app)
  expect_false(pz_get_shiny_value(
    app,
    export = "replacement_active"
  ))
  if (mode != "unsynced") {
    pz_evaluate(
      app,
      "Shiny.setInputValue('swap_client', {sync: true, seed: true}, {priority: 'event'})"
    )
    pz_wait_for_shiny_idle(app)
  }
  expect_false(pz_get_shiny_value(
    app,
    export = "replacement_active"
  ))
  expect_identical(
    pz_get_shiny_value(app, export = "replacement_prompt"),
    "Replacement prompt"
  )
  expect_length(pz_get_shiny_value(app, export = "live_turns"), 1L)
  file <- list.files(
    history_dir,
    "^record\\.json$",
    recursive = TRUE,
    full.names = TRUE
  )
  expect_length(file, 1L)
  before <- jsonlite::fromJSON(file, simplifyVector = FALSE)
  expect_identical(before$nodes$n_0001$status, "pending")
  if (mode == "reject") {
    # The try_clear refusal segment asserted the can_clear() exception
    # deleted from client_clear(). clear() refuses again on every path
    # with a registered owner (this proof app included); the refusal's
    # unit coverage is the clear() test in test-chat_history_public.R, so the segment
    # stays removed and the rejection trace it shared the branch with
    # runs on.
    expect_identical(
      pz_get_shiny_value(app, export = "terminal_trace"),
      list("pending candidate original")
    )
  }
  if (mode == "teardown") {
    bytes <- readLines(file)
    pz_evaluate(app, "sessionStorage.setItem('sendEarly', 'yes')")
    # Mechanism change: the reload reaches the unfinished record through
    # the public url restore instead of browser-mode localStorage (the
    # pending slash exchange has not told the client the active id, so
    # localStorage cannot name it). The query param is set without a
    # navigation (history.replaceState) and the reload both opens the
    # record as an interrupted viewer and closes the old session, whose
    # cleanup this branch asserts: a JS-initiated navigation would keep
    # the old websocket alive and its session-end callbacks would never
    # run (verified empirically).
    pz_evaluate(
      app,
      sprintf(
        "window.history.replaceState(null, '', '?shinychat_conversation_id=%s')",
        before$id
      )
    )
    app <- pz_nav_reload(app, wait = "load")
    pz_wait_for_js(
      app,
      "document.querySelector('#chat .shiny-chat-readonly-message') !== null"
    )
    pz_wait_for_js(app, "window.earlySent === true")
    pz_wait_for_js(
      app,
      "earlyActions.some(a => a.type === 'input_rejected' && a.id === 'early-once')"
    )
    expect_identical(readLines(file), bytes)
    expect_identical(
      readLines(file.path(history_dir, "events.log")),
      c(
        "boot",
        "ready",
        "terminal-save",
        "provider",
        "cleaned",
        "released",
        "boot",
        "ready"
      )
    )
    expect_length(
      pz_evaluate(
        app,
        "earlyActions.filter(a => a.type === 'input_received')"
      ),
      0L
    )
    expect_false(pz_evaluate(
      app,
      "document.querySelector('#chat')?.innerText.includes('late old tail') ?? false"
    ))
    return(invisible())
  }
  if (mode == "stop") {
    pz_evaluate(
      app,
      "window.afterStop = []; window.afterStopMetadata = [];
       $(document).on('shiny:message', ({message}) => {
         const action = message.custom?.shinyChatMessage?.action;
         if (action) afterStop.push(action.type);
         if (action?.type === 'update_exchange_metadata') afterStopMetadata.push(action);
       });"
    )
    pz_act_click(
      app,
      '#chat button[aria-label="Stop generating"]'
    )
    pz_wait_for_js(app, "afterStop.includes('chunk_end')")
    pz_wait_for_shiny_idle(app)
    # Stop settles the exchange as cancelled without a model snapshot.
    stopped <- jsonlite::fromJSON(file, simplifyVector = FALSE)
    expect_identical(stopped$nodes$n_0001$status, "cancelled")
    expect_identical(stopped$nodes$n_0001$checkpoint, "invalid")
    expect_identical(stopped$nodes$n_0001$state, before$nodes$n_0001$state)
    pz_evaluate(
      app,
      "window.afterStop = []; window.afterStopMetadata = []; Shiny.setInputValue('release_terminal', {text: 'late slash chunk'})"
    )
    pz_wait_for_shiny_idle(app)
    expect_false(pz_get_shiny_value(
      app,
      export = "replacement_active"
    ))
    expect_identical(
      pz_get_shiny_value(app, export = "replacement_prompt"),
      "Replacement prompt"
    )
    # The late producer publishes nothing. Drain only republishes the
    # transition state of the cancelled exchange.
    expect_false(pz_evaluate(
      app,
      "afterStop.some(type => type.startsWith('chunk'))"
    ))
    expect_true(pz_evaluate(
      app,
      "afterStop.includes('update_exchange_metadata') && afterStop.includes('history_update')"
    ))
    expect_identical(
      pz_evaluate(
        app,
        "Object.values(afterStopMetadata.at(-1)?.data ?? {}).map(e => e.status)"
      ),
      list("cancelled")
    )
    expect_identical(jsonlite::fromJSON(file, simplifyVector = FALSE), stopped)
    return(invisible())
  }
  if (mode == "reject") {
    pz_evaluate(app, "Shiny.setInputValue('reject_terminal', true)")
    pz_wait_for_shiny_idle(app)
    pz_wait_for_js(app, "slashActions.includes('chunk_end')")
    expect_identical(
      pz_evaluate(
        app,
        "slashActions.filter(a => ['input_received', 'input_rejected', 'chunk_end'].includes(a))"
      ),
      list("input_received", "chunk_end")
    )
    display <- pz_evaluate(
      app,
      "document.querySelector('#chat [role=log]').innerText"
    )
    # The failure is the exchange's error footer plus a notification, not an
    # inline assistant message.
    expect_match(
      display,
      "The response stream could not be completed.",
      fixed = TRUE
    )
    expect_no_match(display, "An error occurred", fixed = TRUE)
    expect_no_match(display, "private provider failure", fixed = TRUE)
    pz_wait_for_js(
      app,
      "document.querySelector('#shiny-notification-panel .shiny-notification-error') !== null"
    )
    # A rejected stream is an accepted exchange: it takes the terminal
    # capture before the queued swap and settles its values afterwards, like
    # a completed one.
    terminal <- wait_for_valid_history(
      function() jsonlite::fromJSON(file, simplifyVector = FALSE),
      "n_0001"
    )
    expect_identical(
      pz_get_shiny_value(app, export = "terminal_trace"),
      list(
        "pending candidate original",
        "error candidate original",
        "swap",
        "error valid replacement"
      )
    )
    expect_identical(terminal$nodes$n_0001$status, "error")
    expect_identical(terminal$nodes$n_0001$checkpoint, "valid")
    # The provider had already streamed its first chunk.
    expect_identical(
      terminal$nodes$n_0001$error$message,
      "The response stream could not be completed."
    )
    expect_true(pz_get_shiny_value(app, export = "same_owner"))
    expect_true(pz_get_shiny_value(
      app,
      export = "replacement_active"
    ))
    return(invisible())
  }
  pz_evaluate(
    app,
    "Shiny.setInputValue('release_terminal', {text: ''})"
  )
  pz_wait_for_shiny_idle(app)
  expect_true(pz_get_shiny_value(app, export = "replacement_active"))
  expect_true(pz_get_shiny_value(app, export = "same_owner"))
  terminal <- wait_for_valid_history(
    function() jsonlite::fromJSON(file, simplifyVector = FALSE),
    "n_0001"
  )
  expect_identical(terminal$nodes$n_0001$checkpoint, "valid")
  expect_identical(
    terminal$nodes$n_0001$state[['shinychat:values']]$data$capture_client,
    "replacement"
  )
  expect_equal(terminal$response_count, 1)
  expect_length(
    hist_v2_resolve_turns(hist_v2_record_from_list(terminal), "n_0001"),
    3L
  )
  submit("after held slash")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]').innerText.includes('replacement: after held slash')"
  )
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = if (mode == "unsynced") "Replacement prompt" else "Be terse.",
      context = if (mode == "unsynced") {
        list()
      } else {
        list("seed context", "/echo held", "echo: /echo held")
      },
      input = "after held slash"
    )
  )
}


test_that("claimed slash defers only its latest swap until terminal capture", {
  exercise_claimed_slash_swap("synced")
})

test_that("an unsynced swap waits for the claimed slash without copying context", {
  exercise_claimed_slash_swap("unsynced")
})

test_that("provider rejection settles a claimed slash before its queued swap", {
  exercise_claimed_slash_swap("reject")
})

test_that("Stop discards a claimed slash's deferred swap", {
  exercise_claimed_slash_swap("stop")
})


test_that("teardown revokes a claimed slash and its pending client swap", {
  exercise_claimed_slash_swap("teardown")
})

test_that("idle slash can swap immediately and capture display with the live client", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_HISTORY_SEED = "yes",
    # The restored conversation is reached through the public url restore
    # (?shinychat_conversation_id), not a boot-time restore_id.
    SHINYCHAT_TEST_RESTORE_MODE = "url",
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app <- history_pz_open(test_path("apps/history-v2-admission"))
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  pz_evaluate(
    app,
    "
    window.actions = [];
    $(document).on('shiny:message', event => {
      const envelope = event.message.custom?.shinyChatMessage;
      if (envelope?.id === 'chat') actions.push(envelope.action);
    });
    const send = Shiny.setInputValue.bind(Shiny);
    Shiny.setInputValue = (name, value, options) => {
      if (name === 'chat_slash_command' || name === 'chat_user_input:shinychat.userInput') {
        window.lastId = value.client_message_id;
      }
      return send(name, value, options);
    };
  "
  )
  enter <- function(text) {
    pz_evaluate(app, "window.actions = []")
    history_pz_enter(app, text)
  }
  submit <- function(text) {
    enter(text)
    pz_wait_for_js(
      app,
      "actions.some(a => a.type === 'input_received' && a.id === lastId)"
    )
    pz_wait_for_shiny_idle(app)
    expect_identical(
      pz_evaluate(
        app,
        "actions.filter(a => a.type === 'input_received' || a.type === 'input_rejected')"
      ),
      list(list(
        type = "input_received",
        id = pz_evaluate(app, "lastId")
      ))
    )
  }
  read_record <- function() {
    files <- list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
    expect_length(files, 1L)
    jsonlite::fromJSON(files, simplifyVector = FALSE)
  }
  message_text <- function(record, id) {
    # The rows the node displays: its `input`, then its stored messages.
    vapply(
      c(list(record$nodes[[id]]$input), record$nodes[[id]]$messages),
      function(message) {
        message$segments[[1]]$content
      },
      character(1)
    )
  }
  metadata_keys <- function() {
    unlist(pz_evaluate(
      app,
      "Object.keys(actions.filter(a => a.type === 'update_exchange_metadata').at(-1).data)"
    ))
  }
  expect_frame <- function(record, id, prompt) {
    parsed <- hist_v2_record_from_list(record)
    expect_equal(
      lapply(hist_v2_resolve_turns(parsed, id), ellmer_record_from_json),
      pz_get_shiny_value(app, export = "turns")
    )
    expect_identical(hist_v2_resolve_system_prompt(parsed, id), prompt)
    expect_identical(record$nodes[[id]]$status, "ok")
    expect_identical(record$nodes[[id]]$checkpoint, "valid")
  }

  submit("/swap sync")
  synced <- read_record()
  expect_identical(
    message_text(synced, "n_0001"),
    c("/swap sync", "Display after swap")
  )
  expect_identical(synced$nodes$n_0001$checkpoint, "valid")
  expect_identical(tail(metadata_keys(), 1), "0")
  expect_identical(
    pz_evaluate(
      app,
      "document.querySelector('#chat [role=log]').lastElementChild.innerText"
    ),
    "Display after swap"
  )
  expect_equal(
    pz_evaluate(
      app,
      "Array.from(document.querySelector('#chat [role=log]').children).filter(el => el.innerText === 'Display after swap').length"
    ),
    1L
  )
  expect_frame(synced, "n_0001", "Be terse.")
  expect_equal(synced$response_count, 1)
  submit("after sync")
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Be terse.",
      context = list("seed context"),
      input = "after sync"
    )
  )

  # The try_clear refusal segment asserted the can_clear() exception
  # deleted from client_clear(). clear() refuses again on every path
  # with a registered owner (test-chat_history_public.R); the
  # segment stays removed and the chain continues from the live turn
  # state.

  submit("more original context")
  expect_length(pz_get_shiny_value(app, export = "live_turns"), 5L)
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input")$context,
    list("seed context", "after sync", "replacement: after sync")
  )
  expect_identical(tail(metadata_keys(), 1), "4")
  submit("/swap stream")
  streamed <- wait_for_valid_history(read_record, "n_0004")
  expect_identical(streamed$nodes$n_0004$checkpoint, "valid")
  expect_identical(
    message_text(streamed, "n_0004"),
    c("/swap stream", "replacement: /swap stream")
  )
  expect_identical(tail(metadata_keys(), 1), "6")
  expect_identical(
    hist_v2_resolve_system_prompt(hist_v2_record_from_list(streamed), "n_0004"),
    "Replacement prompt"
  )
  expect_length(
    hist_v2_resolve_turns(hist_v2_record_from_list(streamed), "n_0004"),
    3L
  )

  submit("after streamed swap")
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input")$context,
    list("unrelated context", "/swap stream", "replacement: /swap stream")
  )

  submit("/swap quiet")
  quiet_swap <- read_record()
  expect_identical(message_text(quiet_swap, "n_0006"), "/swap quiet")
  expect_identical(quiet_swap$nodes$n_0006$checkpoint, "valid")
  expect_identical(
    hist_v2_resolve_system_prompt(
      hist_v2_record_from_list(quiet_swap),
      "n_0006"
    ),
    "Replacement prompt"
  )
  submit("after quiet swap")
  expect_equal(
    pz_get_shiny_value(app, export = "provider_input"),
    list(
      prompt = "Replacement prompt",
      context = list("unrelated context"),
      input = "after quiet swap"
    )
  )
  # The tryclear/quietclear refusal segments asserted the can_clear()
  # exception deleted from client_clear(). clear() refuses again on
  # every path with a registered owner (test-chat_history_public.R);
  # the segments stay removed and the reload-restore tail keeps its
  # saved-record comparison.
  saved_record <- read_record()
  restored <- history_pz_open(test_path("apps/history-v2-admission"))
  # Mechanism change: the conversation is reached through the public url
  # restore instead of the boot-time restore_id.
  restored <- history_pz_open_conversation(restored, saved_record$id)
  pz_wait_for_js(
    restored,
    "document.querySelector('#chat [role=log]')?.innerText.includes('replacement: after quiet swap')"
  )
  expect_identical(read_record(), saved_record)
  expect_equal(
    pz_get_shiny_value(restored, export = "live_turns"),
    lapply(
      hist_v2_resolve_turns(hist_v2_record_from_list(saved_record)),
      ellmer_record_from_json
    )
  )
})

test_that("a fresh browser session registers the HTML dependencies of replayed display", {
  history_dir <- withr::local_tempdir()
  withr::local_envvar(
    SHINYCHAT_HISTORY_TEST_DIR = history_dir,
    SHINYCHAT_DETERMINISTIC_CHAT = normalizePath(test_path(
      "helper-deterministic-chat.R"
    ))
  )
  app_dir <- test_path("apps/history-v2-html-deps")
  app <- history_pz_open(app_dir)
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=textbox]')?.isContentEditable"
  )
  submit <- function(text) {
    history_pz_enter(app, text)
  }
  files <- function() {
    list.files(
      history_dir,
      "^record\\.json$",
      recursive = TRUE,
      full.names = TRUE
    )
  }
  read_record <- function() {
    jsonlite::fromJSON(files()[[1]], simplifyVector = FALSE)
  }
  settled <- function(node_id) {
    deadline <- Sys.time() + 15
    while (
      !length(files()) ||
        is.null(read_record()$nodes[[node_id]]) ||
        !identical(read_record()$nodes[[node_id]]$checkpoint, "valid")
    ) {
      if (Sys.time() > deadline) {
        stop("Checkpoint did not settle: ", node_id)
      }
      Sys.sleep(0.1)
    }
    read_record()
  }

  # Emitted model display: the stream's tool card arrives live with its icon's
  # dependency, and the stored message carries the same dependency.
  submit("go")
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.lastElementChild?.innerText.includes('tool answer')"
  )
  settled("n_0001")
  expect_true(pz_evaluate(app, "window.hdModelDep === true"))

  # Slash display: the live append registers its dependency on arrival.
  submit("/widget now")
  pz_wait_for_js(app, "window.hdSlashDep === true")
  record <- settled("n_0002")
  expect_length(files(), 1L)

  # Reload the page into the stored conversation: a new document and Shiny
  # session in the same server process (the dependencies' resource URLs are
  # registered once per process), which starts without either dependency.
  app <- history_pz_open_conversation(app, record$id)
  pz_wait_for_js(
    app,
    "document.querySelector('#chat [role=log]')?.innerText.includes('tool answer')"
  )
  pz_wait_for_js(
    app,
    "window.hdModelDep === true && window.hdSlashDep === true"
  )
  expect_true(pz_evaluate(
    app,
    "window.hdModelDep === true && window.hdSlashDep === true"
  ))
})
