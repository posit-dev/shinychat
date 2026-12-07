library(shiny)
library(bslib)
library(rlang)

# Load development sources in the app process when the test supplies a root.
# During R CMD check the root is empty, so this tests the installed package.
dev_package <- Sys.getenv("SHINYCHAT_TEST_DEV_PACKAGE")
if (nzchar(dev_package)) {
  pkgload::load_all(
    dev_package,
    export_all = FALSE,
    attach_testthat = FALSE,
    quiet = TRUE
  )
}
library(shinychat)

source(Sys.getenv("SHINYCHAT_DETERMINISTIC_CHAT"), local = TRUE)

ui <- page_fillable(
  if (nzchar(Sys.getenv("SHINYCHAT_TEST_LIFECYCLE"))) {
    tagList(
      textOutput("restored_marker"),
      textOutput("stream_probe"),
      textOutput("provider_probe")
    )
  },
  tags$script(HTML(
    "
    document.addEventListener('DOMContentLoaded', () => {
      $(document).one('shiny:connected', ({socket}) => {
        if (sessionStorage.getItem('sendEarly') !== 'yes') return;
        sessionStorage.removeItem('sendEarly');
        window.earlyActions = [];
        let released = false;
        // The raw packet must not beat the connect-time history decision
        // (the server refuses inputs until it completes), so release it on
        // the session's first history_update action, of any kind: an
        // interrupted restore's read-only update still releases the
        // packet, which the server then rejects as 'early-once'.
        $(document).on('shiny:message', ({message}) => {
          const action = message.custom?.shinyChatMessage?.action;
          if (action) window.earlyActions.push(action);
          if (released || action?.type !== 'history_update') return;
          released = true;
          socket.send(JSON.stringify({method: 'update', data: {
            'chat_user_input:shinychat.userInput': {text: 'early input', client_message_id: 'early-once'}
          }}));
          window.earlySent = true;
        });
      });
    });
  "
  )),
  # chat_ui() adds data-shinychat-history itself.
  chat_ui("chat", fill = TRUE, placeholder = "Type a message")
)

server <- function(input, output, session) {
  lifecycle <- Sys.getenv("SHINYCHAT_TEST_LIFECYCLE")
  log_event <- function(event) {
    if (nzchar(lifecycle)) {
      cat(event, "\n", file = lifecycle, append = TRUE, sep = "")
    }
  }
  log_event("boot")
  provider_calls <- reactiveVal(0L)
  provider_input <- reactiveVal(NULL)
  reject_terminal <- NULL
  release <- NULL
  client <- deterministic_chat(
    system_prompt = Sys.getenv("SHINYCHAT_DEFAULT_PROMPT", "Be terse."),
    reply_for = function(prompt, seq) {
      log_event("provider")
      provider_calls(seq)
      provider_input(list(
        prompt = client$get_system_prompt(),
        context = lapply(client$get_turns(), function(turn) turn@text),
        input = if (is.character(prompt[[1]])) prompt[[1]] else NULL
      ))
      text <- prompt[[1]]
      if (S7::S7_inherits(text, ContentSlashCommand)) {
        text <- text@text
      }
      paste0("echo: ", text)
    },
    terminal_turns = identical(
      Sys.getenv("SHINYCHAT_TEST_TERMINAL_TURNS"),
      "yes"
    ),
    tail_for = function(seq) {
      if (isTRUE(isolate(input$hold_terminal))) {
        return(promises::promise(function(resolve, reject) {
          release <<- resolve
          reject_terminal <<- reject
        }))
      }
      ""
    }
  )
  trace <- new.env(parent = emptyenv())
  trace$events <- character()
  trace_rejection <- identical(
    Sys.getenv("SHINYCHAT_TEST_REJECTION_TRACE"),
    "yes"
  )
  store_class <- FileConversationStore
  if (nzchar(lifecycle)) {
    store_class <- R6::R6Class(
      inherit = FileConversationStore,
      public = list(put = function(partition, record) {
        if (session$isClosed()) {
          stopifnot(identical(
            original_owner,
            shinychat:::resolve_history_owner(session, "chat")
          ))
          log_event("disconnect-put")
          if (identical(Sys.getenv("SHINYCHAT_TEST_FAIL_SAVE"), "yes")) {
            stop("injected disconnect save failure")
          }
        }
        super$put(partition, record)
      })
    )
  }
  store <- store_class$new(Sys.getenv("SHINYCHAT_HISTORY_TEST_DIR"))
  if (trace_rejection) {
    put <- store$put
    unlockBinding("put", store)
    store$put <- function(partition, record) {
      put(partition, record)
      node <- record$nodes[[record$active_leaf]]
      trace$events <- c(
        trace$events,
        paste(
          node$status,
          node$checkpoint,
          if (identical(chat$client, client)) "original" else "replacement"
        )
      )
    }
    lockBinding("put", store)
  }
  scope <- "browser-v2"
  partition <- shinychat:::conversation_partition("chat", scope)
  metas <- store$list(partition)
  end_callbacks <- session$.__enclos_env__$private$closedCallbacks
  before_boot <- end_callbacks$count()
  greeting <- Sys.getenv("SHINYCHAT_TEST_GREETING")
  greeting_calls <- reactiveVal(0L)
  greeting_probe_count <- reactiveVal(0L)
  observeEvent(input$greeting_probe, {
    greeting_probe_count(isolate(greeting_probe_count()) + 1L)
  })
  if (
    !length(metas) && identical(Sys.getenv("SHINYCHAT_HISTORY_SEED"), "yes")
  ) {
    client$set_turns(list(ellmer::Turn("user", "seed context")))
    if (nzchar(greeting)) {
      chat_append_message(
        "chat",
        list(role = "user", content = "seed context"),
        chunk = FALSE,
        session = session
      )
    }
  }
  # One public registration: chat_server() boots the history owner itself
  # (the restore mode's public inputs carry the active conversation id).
  chat <- chat_server(
    "chat",
    client,
    history = history_options(
      store = store,
      scope = scope,
      restore_mode = Sys.getenv("SHINYCHAT_TEST_RESTORE_MODE", "browser"),
      title = NULL
    ),
    greeting = if (nzchar(greeting)) {
      function() {
        # Greeting only with an empty boot context: the public settled
        # hook resolves the greeting whenever nothing was restored, so a
        # seeded client must decline it here (the seed's display message
        # was appended above instead).
        if (length(client$get_turns())) {
          return(NULL)
        }
        greeting_calls(isolate(greeting_calls()) + 1L)
        greeting
      }
    }
  )
  # Public registration adds chat_server()'s own session-end callbacks on
  # top of the history boot's one (7 at registration today), so the boot's
  # old exact-one stopifnot becomes the weaker invariant: the registration
  # added its end-callback cleanup at all. The exact-one count was a
  # property of the deleted manual-boot proof path.
  stopifnot(end_callbacks$count() >= before_boot + 1L)
  log_event("ready")
  chat$slash_command("echo", "Echo the command", function(content) {
    content@text <- paste0("/echo ", content@user_text)
    chat$append(client$stream_async(content))
  })
  chat$slash_command("plain", "Append a display message", function() {
    client$set_system_prompt("Prompt from plain command.")
    chat$append("Display only")
  })
  chat$slash_command("quiet", "Replace context without an append", function() {
    client$set_turns(list(ellmer::Turn("user", "quiet context")))
    invisible(NULL)
  })
  chat$slash_command("broken", "Fail during dispatch", function() {
    client$set_system_prompt("Must not be saved")
    stop("broken command")
  })
  original_owner <- shinychat:::resolve_history_owner(session, "chat")
  if (trace_rejection) {
    replace_client <- original_owner$replace_client
    unlockBinding("replace_client", original_owner)
    original_owner$replace_client <- function(new_client, sync) {
      stopifnot(identical(chat$client, new_client))
      replace_client(new_client, sync)
      trace$events <- c(trace$events, "swap")
    }
    lockBinding("replace_client", original_owner)
  }
  capture_count <- 0L
  chat$history$on_save(function(values) {
    capture_count <<- capture_count + 1L
    values$capture_count <- capture_count
    values$capture_client <- if (identical(chat$client, client)) {
      "original"
    } else {
      "replacement"
    }
    values
  })
  if (nzchar(lifecycle)) {
    output$stream_probe <- renderText(paste(provider_calls(), chat$status()))
    output$provider_probe <- renderText({
      jsonlite::toJSON(provider_input(), auto_unbox = TRUE)
    })
    output$restored_marker <- renderText({
      # The public restore lands at connect, after the outputs' first
      # render, so the marker must watch a reactive (the conversation id)
      # to re-render once the record arrives.
      chat$history$conversation_id()
      if (!is.null(original_owner$record)) {
        jsonlite::toJSON(
          shinychat:::hist_v2_detach_record(original_owner$record),
          auto_unbox = TRUE
        )
      }
    })
    chat$history$on_save(function(values) {
      stopifnot(identical(
        original_owner,
        shinychat:::resolve_history_owner(session, "chat")
      ))
      log_event("terminal-save")
      values$marker <- "terminal"
      values
    })
    session$onSessionEnded(function() {
      stopifnot(is.null(shinychat:::resolve_history_owner(session, "chat")))
      log_event("cleaned")
      if (!is.null(release)) {
        release("late old tail")
        log_event("released")
      }
    })
  }
  before_swap <- reactiveVal(NULL)
  replacement <- reactiveVal(NULL)
  make_replacement <- function(seed) {
    next_client <- deterministic_chat(
      system_prompt = "Replacement prompt",
      reply_for = function(prompt, seq) {
        provider_input(list(
          prompt = next_client$get_system_prompt(),
          context = lapply(next_client$get_turns(), function(turn) turn@text),
          input = prompt[[1]]
        ))
        paste0("replacement: ", prompt[[1]])
      }
    )
    if (isTRUE(seed)) {
      next_client$set_turns(list(ellmer::Turn("user", "unrelated context")))
    }
    next_client
  }
  observeEvent(input$swap_client, {
    next_client <- make_replacement(input$swap_client$seed)
    before_swap(end_callbacks$count())
    replacement(next_client)
    chat$set_client(next_client, sync = isTRUE(input$swap_client$sync))
  })
  chat$slash_command("swap", "Replace the client", function(content) {
    next_client <- make_replacement(TRUE)
    replacement(next_client)
    chat$set_client(next_client, sync = content@user_text == "sync")
    stopifnot(identical(chat$client, next_client))
    if (content@user_text == "stream") {
      chat$append(next_client$stream_async("/swap stream"))
    } else if (content@user_text != "quiet") {
      chat$append("Display after swap")
    }
  })
  observeEvent(input$change_prompt, {
    chat$client$set_system_prompt(input$change_prompt)
    log_event("prompt-changed")
  })
  observeEvent(input$release_terminal, {
    if (!is.null(release)) release(input$release_terminal$text %||% "")
  })
  observeEvent(input$reject_terminal, {
    options(shiny.sanitize.errors = TRUE)
    reject_terminal(simpleError("private provider failure"))
  })
  clear_result <- reactiveVal(NULL)
  clear_attempts <- reactiveVal(0L)
  attempt_clear <- function() {
    clear_attempts(isolate(clear_attempts()) + 1L)
    clear_result(tryCatch(
      {
        chat$clear()
        "cleared"
      },
      error = conditionMessage
    ))
  }
  chat$slash_command(
    "tryclear",
    "Try Clear",
    function() attempt_clear(),
    echo = TRUE
  )
  chat$slash_command(
    "quietclear",
    "Try quiet Clear",
    function() attempt_clear(),
    echo = FALSE
  )
  observeEvent(input$try_clear, attempt_clear())
  observeEvent(input$clear_display, {
    chat_clear("chat", session = session)
  })
  observeEvent(input$clear_client, {
    chat$clear()
  })
  observeEvent(input$draft, {
    chat$update_user_input(
      value = input$draft$value,
      submit = isTRUE(input$draft$submit)
    )
  })
  exportTestValues(
    terminal_trace = as.list(trace$events),
    clear_attempts = clear_attempts(),
    clear_result = clear_result(),
    same_end_callbacks = identical(end_callbacks$count(), before_swap()) &&
      chat$status() == "idle",
    same_owner = identical(
      original_owner,
      shinychat:::resolve_history_owner(session, "chat")
    ),
    replacement_active = !is.null(replacement()) &&
      identical(chat$client, replacement()) &&
      chat$status() == "idle",
    replacement_prompt = if (!is.null(replacement())) {
      replacement()$get_system_prompt()
    },
    live_turns = as.list(shinychat:::get_turns_recorded(chat$client)),
    provider_calls = provider_calls(),
    stream_status = chat$status(),
    greeting_calls = greeting_calls(),
    greeting_probe_count = greeting_probe_count(),
    provider_input = provider_input(),
    turns = as.list(shinychat:::get_turns_recorded(client)),
    system_prompt = client$get_system_prompt()
  )
}

shinyApp(ui, server)
