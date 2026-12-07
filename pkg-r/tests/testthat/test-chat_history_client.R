test_that("get_turns_recorded() serializes ellmer turns", {
  skip_if_not_installed("ellmer")
  turn <- ellmer::UserTurn(list(ellmer::ContentText("hello")))
  client <- list(
    get_turns = function() list(turn),
    get_tools = function() list()
  )
  class(client) <- c("Chat", "R6")

  recorded <- get_turns_recorded(client)
  expect_length(recorded, 1)
  expect_equal(recorded[[1]]$class, "ellmer::UserTurn")
  expect_true("contents" %in% names(recorded[[1]]$props))
})

test_that("get_client_info() reads provider name and model via public ellmer API", {
  skip_if_not_installed("ellmer")
  withr::local_envvar(OPENAI_API_KEY = NA)
  client <- ellmer::chat_openai(model = "gpt-4o-mini", echo = "none")

  info <- get_client_info(client)
  expect_equal(info, list(provider = "OpenAI", model = "gpt-4o-mini"))
})

test_that("turn_fallback_markdown() extracts text", {
  recorded <- list(
    class = "ellmer::UserTurn",
    version = 1L,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1L,
          props = list(text = "Hello world")
        )
      )
    )
  )
  expect_equal(turn_fallback_markdown(recorded), "Hello world")
})

test_that("turn_fallback_markdown() joins multiple text contents", {
  recorded <- list(
    class = "ellmer::AssistantTurn",
    version = 1L,
    props = list(
      contents = list(
        list(
          class = "ellmer::ContentText",
          version = 1L,
          props = list(text = "Part 1")
        ),
        list(
          class = "ellmer::ContentText",
          version = 1L,
          props = list(text = "Part 2")
        )
      )
    )
  )
  expect_equal(turn_fallback_markdown(recorded), "Part 1Part 2")
})

test_that("ellmer_record_from_json restores a JSON round-tripped partial turn", {
  partial <- ellmer::AssistantPartialTurn(
    contents = list(ellmer::ContentText("hi"))
  )
  round_tripped <- jsonlite::fromJSON(
    history_json(ellmer::contents_record(partial)),
    simplifyVector = FALSE
  )

  replayed <- ellmer::contents_replay(
    ellmer_record_from_json(round_tripped),
    tools = list()
  )

  expect_true(S7::S7_inherits(replayed, ellmer::AssistantPartialTurn))
  expect_equal(ellmer::contents_text(replayed), "hi")
})
