# A deterministic ellmer client for native-path tests.
#
# paste() and paste0() cannot coerce S7 ellmer contents (slash commands,
# attachments) on R < 4.4: they die with "'S4SXP': should not happen". The
# deterministic echo and token estimate therefore read the text bits off the
# built user turn with ellmer::contents_text(), never pasting raw contents.
#
# This is a real `ellmer::Chat` (R6 subclass, so `check_ellmer_chat()`
# accepts it) whose transport is stubbed at the client boundary:
# `stream_async()` builds the user turn with ellmer's own input parsing and
# appends the deterministic assistant reply natively when the generator is
# first advanced. Turn storage, `get_turns()`/`set_turns()`,
# `contents_record()`/`contents_replay()`, and tools/system-prompt handling
# are all the real ellmer implementations. The turn append is deferred to
# the first generator advance, mirroring the real request-on-first-advance
# behavior, so observers that run before the promise loop still see
# pre-exchange client state.

DeterministicChat <- R6::R6Class(
  "DeterministicChat",
  inherit = ellmer::Chat,
  private = list(
    reply_for = NULL,
    reply_seq = 0L,
    tail_for = NULL,
    terminal_turns = FALSE,
    before_stream = NULL
  ),
  public = list(
    initialize = function(
      system_prompt = NULL,
      reply_for = NULL,
      tail_for = NULL,
      terminal_turns = FALSE,
      before_stream = NULL
    ) {
      provider <- ellmer::Provider(
        name = "deterministic",
        base_url = "https://deterministic.invalid",
        credentials = function() NULL
      )
      super$initialize(
        provider,
        model = ellmer::Model("deterministic-model"),
        system_prompt = system_prompt,
        echo = "none"
      )
      private$reply_for <- reply_for
      private$tail_for <- tail_for
      private$terminal_turns <- terminal_turns
      private$before_stream <- before_stream
    },
    stream_async = function(
      ...,
      type = NULL,
      tool_mode = c("concurrent", "sequential"),
      stream = c("text", "content"),
      controller = NULL
    ) {
      contents <- list2(...)
      # An app's side effect inside `stream_async()`, before the reply
      # stream is returned and so before it opens the display (Python's
      # `history_out_of_band` regression app appends its notice here).
      if (!is.null(private$before_stream)) {
        private$before_stream(contents)
      }
      # Native input parsing (strings -> ContentText, etc.). Internal but
      # the exact function every real `ellmer::Chat` call path uses.
      turn <- ellmer:::user_turn(!!!contents)
      private$reply_seq <- private$reply_seq + 1L
      seq <- private$reply_seq
      # The default reply echoes the turn's text bits; custom replies receive
      # the raw contents (callers index prompt[[1]] and content fields).
      reply <- if (is.null(private$reply_for)) {
        paste0("echo: ", ellmer::contents_text(turn))
      } else {
        private$reply_for(contents, seq)
      }

      coro::generator(function() {
        assistant <- ellmer::Turn(
          "assistant",
          list(ellmer::ContentText(reply)),
          tokens = c(nchar(ellmer::contents_text(turn)), nchar(reply), 0)
        )
        if (!private$terminal_turns) {
          self$add_turn(turn, assistant, log_tokens = FALSE)
        }
        yield(reply)
        if (!is.null(private$tail_for)) {
          yield(private$tail_for(seq))
        }
        if (private$terminal_turns) {
          self$add_turn(turn, assistant, log_tokens = FALSE)
        }
      })()
    }
  )
)

deterministic_chat <- function(
  system_prompt = NULL,
  reply_for = NULL,
  tail_for = NULL,
  terminal_turns = FALSE,
  before_stream = NULL
) {
  DeterministicChat$new(
    system_prompt = system_prompt,
    reply_for = reply_for,
    tail_for = tail_for,
    terminal_turns = terminal_turns,
    before_stream = before_stream
  )
}

# A deterministic client whose every exchange also records one tool call
# (user input, tool request, tool result, final assistant text). The turns are
# real ellmer turns, and the stream yields the same content objects ellmer's
# `stream = "content"` does, so the display the stream emits (and history
# captures) carries the registered tool's rendered icon and any HTML
# dependencies it brings.
DeterministicToolChat <- R6::R6Class(
  "DeterministicToolChat",
  inherit = DeterministicChat,
  public = list(
    stream_async = function(
      ...,
      type = NULL,
      tool_mode = c("concurrent", "sequential"),
      stream = c("text", "content"),
      controller = NULL
    ) {
      turn <- ellmer:::user_turn(...)
      tool <- self$get_tools()[["lookup"]]
      request <- ellmer::ContentToolRequest(
        "call_1",
        "lookup",
        list(),
        tool = tool
      )
      # Use ellmer's real tool invocation, including its handling of a
      # condition thrown by the registered tool.
      result <- ellmer:::invoke_tool(request)
      coro::generator(function() {
        self$add_turn(
          turn,
          ellmer::Turn("assistant", list(request)),
          log_tokens = FALSE
        )
        self$add_turn(
          ellmer::Turn("user", list(result)),
          ellmer::Turn("assistant", list(ellmer::ContentText("tool answer"))),
          log_tokens = FALSE
        )
        yield(request)
        yield(result)
        yield("tool answer")
      })()
    }
  )
)

# The registered tool's icon pulls in `icon_dependency`.
deterministic_tool_chat <- function(icon_dependency, tool = NULL) {
  client <- DeterministicToolChat$new(system_prompt = "Be terse.")
  tool <- tool %||%
    ellmer::tool(
      function() "found",
      name = "lookup",
      description = "Look something up",
      annotations = list(
        icon = htmltools::tags$i(class = "lookup-icon", icon_dependency)
      )
    )
  client$register_tool(tool)
  client
}
