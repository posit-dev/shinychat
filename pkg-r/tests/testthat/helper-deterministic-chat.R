# A deterministic ellmer client for native-path tests.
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
    terminal_turns = FALSE
  ),
  public = list(
    initialize = function(
      system_prompt = NULL,
      reply_for = function(prompt, seq) paste0("echo: ", prompt),
      tail_for = NULL,
      terminal_turns = FALSE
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
    },
    stream_async = function(
      ...,
      type = NULL,
      tool_mode = c("concurrent", "sequential"),
      stream = c("text", "content"),
      controller = NULL
    ) {
      contents <- list2(...)
      # Native input parsing (strings -> ContentText, etc.). Internal but
      # the exact function every real `ellmer::Chat` call path uses.
      turn <- ellmer:::user_turn(!!!contents)
      private$reply_seq <- private$reply_seq + 1L
      seq <- private$reply_seq
      reply <- private$reply_for(contents, seq)

      coro::generator(function() {
        assistant <- ellmer::Turn(
          "assistant",
          list(ellmer::ContentText(reply)),
          tokens = c(nchar(paste(contents, collapse = "")), nchar(reply), 0)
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
  reply_for = function(prompt, seq) paste0("echo: ", prompt),
  tail_for = NULL,
  terminal_turns = FALSE
) {
  DeterministicChat$new(
    system_prompt = system_prompt,
    reply_for = reply_for,
    tail_for = tail_for,
    terminal_turns = terminal_turns
  )
}
