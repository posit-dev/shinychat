# Enable conversation history for a chat (defunct)

**Defunct.** Calling `chat_enable_history()` always errors. History is
on by default in
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md),
which takes the same
[`history_options()`](https://posit-dev.github.io/shinychat/r/dev/reference/history_options.md):
`chat_server(id, client, history = history_options(...))`.

History must be configured when
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
runs. A chat that was announced to the browser as history-off by
`chat_server(history = FALSE)` can't have history attached afterwards,
and there is no replacement dynamic-attachment or withdrawal API. Code
that attached history conditionally in mid-session, or called the
returned `cancel()` function to withdraw it, must be restructured:
decide up front and call
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
with `history = history_options(...)` or `history = FALSE`. To keep
`on_save` and `on_restore` callbacks, register them with
`chat$history$on_save()` and `chat$history$on_restore()` on the object
returned by
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md).

Apps that run their own chat loop with
[`chat_ui()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_ui.md)
and
[`chat_append()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_append.md)
have no history to wire up: pass `chat_ui(history = FALSE)` there.

## Usage

``` r
chat_enable_history(...)
```

## Arguments

- ...:

  Ignored. Any call errors.

## Value

Never returns; always signals an error.
