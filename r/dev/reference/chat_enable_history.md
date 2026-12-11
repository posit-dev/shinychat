# Enable conversation history for a chat (defunct)

**Defunct.** Calling `chat_enable_history()` always errors. History is
on by default in
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md),
which takes the same
[`history_options()`](https://posit-dev.github.io/shinychat/r/dev/reference/history_options.md):
`chat_server(id, client, history = history_options(...))`.

History can't be attached after `chat_server(history = FALSE)`, and
there is no dynamic attach or withdraw API. Apps that attached history
mid-session, or withdrew it with the returned `cancel()`, must decide up
front: call
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
with `history = history_options(...)` or `history = FALSE`. Register
`on_save` and `on_restore` callbacks with `chat$history$on_save()` and
`chat$history$on_restore()` on the object
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
returns.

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

  Ignored.

## Value

Never returns; always signals an error.
