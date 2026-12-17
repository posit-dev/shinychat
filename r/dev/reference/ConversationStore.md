# Abstract base class for conversation storage backends

Subclass this to plug a custom persistence backend into
[`chat_server()`](https://posit-dev.github.io/shinychat/r/dev/reference/chat_app.md)
via `history_options(store = )`. All methods are partitioned by a
`conversation_partition()` (chat id + owner scope); implementations
should not need to know about users, sessions, or Shiny beyond that.

A schema-2 conversation record is a list with fields `schema_version`
(`2`), `id`, `title`, `title_source` (`"llm"`, `"user"`, or `NULL`),
`response_count`, `created_at`, `updated_at` (ISO 8601 strings),
`client_info`, `nodes`, `next_node_seq`, `active_leaf` (id of the
selected leaf node), `bookmark_state_id`, and `bookmark_node_id` (the
node the bookmark state was minted for, or absent when unknown). `nodes`
is a named list of exchange nodes forming the conversation tree. Each
node has fields such as `parent_id`, `children`, `selected_child`,
`status`, `checkpoint`, `not_sent`, and `state`. App values captured by
`on_save` are stored in a node's `state` under the `"shinychat:values"`
entry, not in a record-level field. A conversation meta list is the
lightweight summary returned by
[`list()`](https://rdrr.io/r/base/list.html): `id`, `title`,
`created_at`, `updated_at`, and `size_bytes` (the backend's storage
footprint for that conversation, e.g. on-disk bytes).

`schema_version` compatibility is enforced by the framework's history
owner (`hist_v2_attach_owner()` in `chat_history_v2.R`), not by this
class – its read gate, which lazily imports a v1-shaped record through
the v1 importer (`chat_history_v1_import.R`), calls
`check_schema_version()` on every record it reads from a store and every
record it is about to write, so a custom store doesn't need to check it
itself. Records come in two shapes:
[`get()`](https://rdrr.io/r/base/get.html) may return either a v1-shaped
plain list (written by shinychat 0.5.0; the framework upgrades it on
read) or a detached schema-2 plain list, while `put()` only ever
receives detached schema-2 plain lists – a store never needs to convert
between the two schemas.

## Methods

### Public methods

- [`ConversationStore$list()`](#method-ConversationStore-list)

- [`ConversationStore$get()`](#method-ConversationStore-get)

- [`ConversationStore$put()`](#method-ConversationStore-put)

- [`ConversationStore$delete()`](#method-ConversationStore-delete)

- [`ConversationStore$search()`](#method-ConversationStore-search)

- [`ConversationStore$total_size()`](#method-ConversationStore-total_size)

- [`ConversationStore$clone()`](#method-ConversationStore-clone)

------------------------------------------------------------------------

### `ConversationStore$list()`

Must be implemented by subclasses. All conversations in `partition`,
newest-first by `created_at`.

#### Usage

    ConversationStore$list(partition)

#### Arguments

- `partition`:

  A `conversation_partition()`.

#### Returns

A list of conversation meta lists.

------------------------------------------------------------------------

### `ConversationStore$get()`

Must be implemented by subclasses. The full conversation record for `id`
in `partition`.

#### Usage

    ConversationStore$get(partition, id)

#### Arguments

- `partition`:

  A `conversation_partition()`.

- `id`:

  A conversation id, as found in the `id` field of a conversation meta
  list.

#### Returns

The conversation record, or `NULL` if missing.

------------------------------------------------------------------------

### `ConversationStore$put()`

Must be implemented by subclasses. Upsert `record` into `partition`. A
rename is just mutating `record$title` and calling `put()` again.

#### Usage

    ConversationStore$put(partition, record)

#### Arguments

- `partition`:

  A `conversation_partition()`.

- `record`:

  A detached schema-2 conversation record (a plain list). `put()` never
  receives v1-shaped records, although
  [`get()`](https://rdrr.io/r/base/get.html) may return them.

#### Returns

`NULL`, invisibly.

------------------------------------------------------------------------

### `ConversationStore$delete()`

Must be implemented by subclasses. Remove the conversation `id` from
`partition`. Missing ids are a no-op.

#### Usage

    ConversationStore$delete(partition, id)

#### Arguments

- `partition`:

  A `conversation_partition()`.

- `id`:

  A conversation id, as found in the `id` field of a conversation meta
  list.

#### Returns

`NULL`, invisibly.

------------------------------------------------------------------------

### `ConversationStore$search()`

Case-insensitive substring match of `query` against title, over
`list(partition)`. Backends don't need to override this unless they have
a more efficient search path.

#### Usage

    ConversationStore$search(partition, query)

#### Arguments

- `partition`:

  A `conversation_partition()`.

- `query`:

  A search string.

#### Returns

A list of conversation meta lists whose title matches `query`.

------------------------------------------------------------------------

### `ConversationStore$total_size()`

Total bytes used by all conversations in `partition`, derived from
[`list()`](https://rdrr.io/r/base/list.html)'s per-record `size_bytes`.
Backends don't need to override this unless they have a cheaper way to
compute it.

#### Usage

    ConversationStore$total_size(partition)

#### Arguments

- `partition`:

  A `conversation_partition()`.

#### Returns

The total size in bytes, as a double.

------------------------------------------------------------------------

### `ConversationStore$clone()`

The objects of this class are cloneable with this method.

#### Usage

    ConversationStore$clone(deep = FALSE)

#### Arguments

- `deep`:

  Whether to make a deep clone.
