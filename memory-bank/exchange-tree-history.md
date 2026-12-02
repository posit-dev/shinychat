# Exchange-tree history

This is the design reference for exchange-tree conversation history: the domain model, lifecycle, and rules that should remain consistent across Python and R. It explains the shape of the solution rather than every implementation mechanism. Use the [implementation map](#implementation-map) for source-level detail, [R divergences](#r-divergences) for where R intentionally differs from Python, and the [port contract](#port-contract) when extending the foundation to another language or client.

**Implementation status:** Python, R, and the shared JavaScript frontend implement this foundation. R's public history registration (`chat_server()` / `chat_enable_history()`) attaches the schema-2 exchange-tree owner: correlated (completion-v2) admission, schema-2 capture and persistence, sibling Retry/Edit, restore and recovery, server bookmarks, the admission announcement for browser/url restore, and the v1 importer. Where R differs from Python by accepted decision, see [R divergences](#r-divergences); the rest of this document describes both. Record schema version is 2. Capture/restore callback roles are called `on_save`/`on_restore` here; language-specific API signatures belong in package documentation.

For rendering and HTML trust boundaries, see [Content Rendering](content-rendering.md). For Python upgrade procedures, see the [migration guide](../pkg-py/docs/migrating-to-0.8.0.qmd).

## Mental model

History preserves three independent facts about a conversation:

| Fact | Authority | Examples |
|---|---|---|
| Display content | Server-owned transcript and captured messages | Accepted input, UI-only appends, structured blocks, attachments |
| Model context | Attached model client, through an adapter | Turns, tool results, system prompt, compacted context |
| Application state | App capture/restore callbacks | Selected dataset, filter, tab, model selector |

These facts are correlated when recorded, not reconciled afterward. A tool loop can produce several turns; UI-only content can have no turn; context compaction need not change the displayed answer. Display/model disagreement is allowed by design. History must not reconstruct either representation by guessing from roles or message counts.

An **exchange** owns an optional submitted input and its captured content; staging the input does not accept it. A **position** is a node on a conversation path. A **checkpoint** is a position eligible as a coherent saved-state destination. Having content, having a checkpoint, and having successfully persisted it are different things.

```mermaid
flowchart TD
    root["Starting position: All"] --> west["West question and answer"]
    root --> east["Edited East question and answer"]
    west --> followup["Follow-up from West"]
```

Suppose a tool changes the region filter while answering West. The starting position records All and the pre-question model context; the completed West position records West and its answer's context. Editing the first question to East restores the starting position before replacement work. West and its follow-up remain stored. Browsing back restores the remembered West destination's values, not the live East filter. The selected position determines restoration; navigating must not capture stale outgoing UI state over another branch.

## Record shape and ownership

A partition `(chat_id, scope)` holds multiple conversations. Each conversation has metadata, a node map, and `active_leaf`; there is no global exchange tree.

Each node has parent/child links, remembered `selected_child`, optional input, captured messages, versioned state entries, response outcome, and checkpoint classification. The root is the unique parentless node, not a hard-coded identifier.

- **`active_leaf` selects a root-to-position path.** Other branches remain stored but are not displayed.
- **`selected_child` remembers a choice at each parent.** Switching branches preserves the other branch's remembered descendants.
- **Checkpoint selection stays inside a chosen subtree.** It follows eligible remembered children, falls back to the newest eligible child when needed, and returns a valid destination or none. Browsing also admits a known terminal incomplete preparation outcome; this is a display destination, not a model checkpoint. An invalid flag alone never grants that capability.
- **Inputless positions are real.** Pre-input programmatic content and independent responses can occupy them. They can be ancestors/destinations, but direct edit/retry/regenerate targets require accepted input.

Ownership is divided by responsibility, independent of language-specific class boundaries:

| Owner | Responsibility |
|---|---|
| Transcript | Committed server display content and accepted-input identity |
| Recorder | Working tree, capture boundaries, stream association, ordered snapshot writes |
| Controller | Preflight, selection, restore/rewind, conversation management, metadata publication |
| Model adapter | Capture/apply actual compatible client context |
| Store | Persist detached records within a partition |
| Browser | Presentation, optimistic input, readiness and correlated transitions—not checkpoint validity |

Admitted transcript content is captured even when no model turn explains it. Captured messages retain source specifications—roles, segments/content types, icons, attachments—and replay through the normal rendering pipeline. Restore does not rerun provider display methods to reinterpret old answers. This is source-content fidelity, not identical pixels after CSS/rendering changes. Greetings are ambient presentation outside the transcript; the separate MarkdownStream output component is also outside history capture.

Streams retain their opening exchange association for chunks and terminal events, never whichever node later becomes active. Independent responses must not reopen a completed exchange. Browser message indices resolve against the selected display path; they are not model-turn indices.

## Capture lifecycle

### Ordinary exchange

1. **Prepare input.** The browser can show an optimistic row; the server prepares detached input with exchange identity. Preparation is not acceptance.
2. **Capture and commit admission.** The first accepted input captures the starting model/app frame on the position it attaches to (the root when it attaches to the root, otherwise the inputless position), with one capture and one `on_save` call, before provider work; the root's own saved frame is not rewritten. Later input captures model-only changes at a coherent predecessor and app values on the new exchange. Required model capture/validation precedes the shared transcript/tree commit. The new exchange is a child of the previous active position.
3. **Capture live content.** Application/provider work produces server messages and stream updates. They update transcript and working tree; chunks do not persist partial-response snapshots.
4. **Complete the response.** Terminal capture records actual client context and outcome. Required app capture follows reactive settlement, when response results and their reactive consequences are available. These two stages form one conceptual response-completion event.
5. **Persist and publish.** Detached snapshots record state and checkpoint classification; settled outcome metadata informs the live browser before fallible post-save hooks, without reload. Eligible failed/cancelled responses expose Retry, and successful replacement clears stale retry/error metadata. Capture, persistence, and publication can fail at different boundaries.

If model capture fails before admission commits, neither owner accepted the input. Under completion-v2 the browser holds a composer submission out of its message list, with the text and attachments still in a locked composer, until the server sends `input_received` (admitted: the row and loading placeholder appear and the composer clears together) or `input_rejected` (the held submission is discarded and the composer unlocks with its content intact). No optimistic row exists to remove, so rejection needs no positional metadata refresh. Programmatic submits take the same hold but never clear or overwrite the composer, and programmatic input updates wait out the lock. Servers announce `completion-v2`; a missing or unrecognized protocol (including the retired v1 completion protocol) is treated as a legacy server, which sends no acknowledgement, so it appends the row and clears on submit as before. Persistence failure after commit must not be treated as unaccepted input. For later input, an unresolved predecessor is validated, not promoted; superseded candidate positions on its path are invalidated.

First input captures the starting condition once, not an earlier startup configuration. The model/app pair is staged together; failed automatic app capture retains prior state or its absence, not only a new model half. When the first-input capture fails on a root with no previously saved frame, the root is finished but marked invalid rather than claiming a valid empty start. Explicit programmatic content can create a record before input; an actively streamed or otherwise ineligible root is not recaptured as a settled starting checkpoint.

### Outcome, reliability, and durability

| Question | Representation |
|---|---|
| What happened to the response? | `pending`, `ok`, `error`, or `cancelled` |
| Is the position a coherent destination? | `candidate`, `valid`, or `invalid` checkpoint |
| Did it reach storage? | Successful detached snapshot write |

Handled provider errors and ordinary cancellation can yield valid checkpoints. Successful answers can fail required capture. History captures the client's actual context, including representable failed/partial outcomes; it does not silently remove turns to invent a cleaner continuation. A complete non-streamed assistant append also captures context, not display alone. Python's built-in client treats a cooperative Stop as cancellation even when the provider iterator returns normally, and clears the cancellation flag for the next submission. A Stop observed before terminal settlement counts as cancellation even if the last visible chunk has arrived.

Older schema-2 records without explicit checkpoint classification derive terminal positions as valid and pending ones as candidates, with an empty-root exception. This is a legacy assumption, not retrospective detection of capture failures. New writes classify explicitly.

| Boundary | Capture/restore contract |
|---|---|
| First accepted input, eligible root | Capture paired model/app state on root; first exchange inherits values |
| Later accepted input | Capture coherent predecessor's model-only changes or validate unresolved context; capture values on new exchange |
| Stream chunks | Working content only; no checkpoint capture or partial-response write |
| Response completion | Terminal model capture, then required settled app capture; valid only when required capture succeeds |
| Explicit save | Strict capture at a coherent position; does not settle an in-flight response |
| Leave/rewind/disconnect | Model-only changes at coherent positions; no new app values |
| Load/browse/replay | Apply saved state, never capture app values merely for selection |
| Rename/retitle/pointer update | Metadata-only, not state capture |

Automatic app-capture failure warns and retains prior state without certifying a new coherent response checkpoint. Explicit save raises capture errors. Disconnect flush precedes cleanup, publishes no client update, and cannot turn unfinished work into a completed checkpoint.

## State resolution

A state entry has `kind`, `version`, `mode`, and JSON `data`. Builtin entry version 1 is separate from record schema version 2.

The Python schema-2 reader preserves unknown fields on records, nodes, state entries, error entries, and captured messages, attachments, and structured blocks, so a read/modify/write by this version does not drop fields written by a newer writer. For optional fields, null and absent mean the same: records are written with `exclude_none`, so a top-level null is omitted, known or unknown. A state entry this version recaptures is replaced whole, because the old entry's unknown fields described the old data. A state-entry field can therefore be dropped whenever an older writer recaptures the entry; if it must survive, put it on the node or bump the entry's `version`. The persisted models declare `extra="allow"`, and client input is parsed with `model_validate(..., extra="ignore")`, which discards unknown keys recursively. That covers browser attachments at submission and edit, and bookmark-restored messages, which can come from a client-editable URL. Client-chosen keys therefore never enter saved records.

| Namespace | Capture and resolution |
|---|---|
| `shinychat:turns` | Exact-prefix deltas against the branch parent's effective saved context; full snapshots when no baseline is usable or the prefix comparison fails. Existing snapshot entries and compatible legacy deltas remain readable |
| `shinychat:system_prompt` | Sparse whole-value snapshots, resolved separately from turns |
| `shinychat:values` | Sparse whole-object snapshots, resolved for app restoration |

Sparse means inheritance, not object patching. Missing entries inherit the nearest effective ancestor. An empty values object clears an older object; no values entry resolves to `{}`. A null prompt inherits, an empty string records a clear, and no effective prompt leaves the live prompt unchanged. Adapters implement the clear using their client's semantics.

Before a shared parent's recapture changes inherited prompt/values, dependent children are pinned to the previous value. Otherwise one recapture would rewrite older branches. Canonical JSON comparison distinguishes booleans from numbers and ignores object-key order. Captured turn children without their own snapshot — including legacy and newly written deltas and inheritance-only children — are similarly protected before changing a shared turn prefix. Unresolved entry-less children remain without captured model state. Pinning reaches captured descendants through unpinned entry-less intermediate nodes, including pending nodes; pending nodes themselves are never given captured state. Capture with an incompatible inherited saved child raises instead of pinning, deliberately leaving the existing descendants unchanged rather than altering them.

Turn capture stores an exact-prefix delta when it can. The current provider-serialized, JSON-normalized turn list is compared against the effective saved context of the target node's parent on its branch — never an unrelated last-captured node or a mutable global cursor. An exact prefix stores only the added suffix; an unchanged context is not copied again. Without a usable baseline (the starting checkpoint) or when the comparison fails — compaction, truncation, or any rewritten earlier turn — capture stores a complete snapshot instead. "Changed drastically" means exact-prefix comparison failure, not a heuristic threshold; comparison is over serialized model state with the canonical JSON equality rules above, never roles, display positions, or turn counts. This keeps append-only histories linear in stored turn payloads instead of quadratic, and rewrites keep full snapshots so no rewritten-prefix reconciliation is ever inferred. The representation reuses the existing state-entry modes, so no schema revision is introduced and existing full-snapshot records stay readable. Remaining snapshot costs are accepted: starting checkpoints, rewritten contexts, and child pins needed to preserve older branches store full lists, and complete records keep repeating each exchange's UI message payloads, which this policy does not deduplicate.

Capture stages state on a detached working copy and commits state dictionaries only after required hooks succeed. JSON round-trip representation applies to memory/custom/file storage alike; unsupported objects and non-finite numbers reject capture. Native-value/key conversions belong to each serializer's documented contract, not a promise to restore original language objects.

**Preflight precedes destructive application.** Ordered capture, restore, and rewind registries have distinct roles. A plan gathers root-to-target entries for each namespace, validates them, and prepares compatible model context. Unknown namespaces are not silently ignored. Known turn kind/version or prompt-capability incompatibility can instead make context unavailable: full restore may show display read-only, while writable rewind rejects continuation.

Recorded prompt applies before turns. App values are validated/folded separately and passed detached to `on_restore`, not through model hooks. Rewind also considers the previous recorded path: an unchanged recorded prompt must not clobber a live app override. Full restore reapplies recorded prompt before the app can override it again. Replay suppresses capture so loading cannot manufacture exchanges or provider work.

## Selection and replacement

| Action | Destination/effect |
|---|---|
| Follow-up | New child of active position; other branches remain stored |
| Edit | Checkpointed parent of active-path input, then replacement input opens a sibling |
| Retry | Same parent; reuse input from pending/error/cancelled outcome |
| Regenerate | Same parent; reuse input from `ok` outcome |
| Sibling arrows | Remembered checkpoint destination within an eligible sibling subtree; no replacement submission |
| Load/switch | Saved conversation tree/path, not a rewind within the current tree |
| New chat | Explicit leave/reset with no saved restoration target |

Resubmission requires input on the active path and a checkpointed parent. The input is causal data; the parent is the rewind destination. A selected not-sent node offers Retry/Edit only when its saved parent model can be preflighted. Live Retry also respects read-only and in-flight guards.

A replacement follows this order:

1. Resolve the request to its active-path input; validate eligibility and preflight its valid parent before mutation.
2. Record the replacement as one ordinary sibling node before fallible preparation, including outgoing model-only capture. Send the matching server-owned projection so the browser displays that node pending under its staged identity without echoing its input back. Replacement projections use only this server-admission protocol; ordinary sends still come from the browser. R's owner sends the same projection, and its served assets carry the frontend that consumes it.
3. Capture outgoing model-only changes where appropriate, rewind the model, and expose the parent's accepted transcript prefix before `on_restore`. The pending replacement is not accepted input. Preserve rich committed prefix entries and the original stored branch.
4. Validate/capture the restored model after `on_restore`, then admit the same staged node exactly once through the guarded Chat input path. Normal accepted-input signals trigger application/provider work.
5. If preparation fails before the shared transcript/tree commit, attach a sanitized not-sent outcome and explicitly invalidate that same node's checkpoint. Keep it selected and visible; do not dispatch accepted-input/provider events. An already committed input whose later persistence or delivery fails is not a not-sent input.

A known terminal incomplete preparation node can be browsed, bookmarked, persisted and reloaded, but not used for ordinary continuation. Explicit save and response settlement do not recapture state or promote a selected not-sent node. Its `not_sent` field records that admission failed. A not-sent position is display-only for app state: it records no values of its own, and loading or browsing to it never invokes `on_restore`. The server transcript still includes its unsent input, so `chat.messages()` matches the display and a fresh load; the model never received that input. Successful nodes do not have this failure field.

Retry/Edit restores the valid parent and always creates a new sibling, including when preparation fails again. Recovery from this position does not close-capture its poisoned live model. A successful parent restore can resolve an earlier app/model restriction only after restoring available app values and validating the actual live model. Source-isolated, interrupted and active-producer protections are not cleared by that recovery.

Request matching and transition completion coordinate interaction, not checkpoint validity. Ordinary busy/admission gates still protect response work.

Full load/switch instead replays target display, applies recorded state, installs the record, then restores app values and publishes metadata. Sibling browsing restores values before replaying target display. All use the same restoration role; raw Shiny inputs require app updates. Mechanical selection never calls app capture just to leave a position. New chat has no saved target, so it does not call `on_restore`.

## Sessions and storage

Initialization resolves adapter, store, scope, and restore pointer before admitting transcript-producing work. Early appends are rejected/suppressed, not queued; browser submission also waits for readiness. Greetings resolve after the fresh/restore decision for a fresh chat. Delays are not a readiness API.

Scope is explicit configuration, otherwise authenticated identity or anonymous browser identity. Shared scope intentionally shares history visibility, not multi-writer coordination. Browser/URL restore points to a conversation's saved selection; server bookmarks can point to a specific `(conversation_id, node_id)` and take precedence when present. Malformed explicit pointers are reported rather than silently replaced. Conversation state and Shiny bookmark artifacts are separate; bookmark cleanup does not redefine tree ownership.

Stores receive detached whole-record snapshots. The v2 file policy is a single `record.json` published by temporary-file replacement; legacy v1 JSONL side files are not the new layout. The Python read gate imports v1 in memory; a successful later v2 save replaces the record before removing old side files. Write guards refuse v1-over-v2 downgrade. Upgrade backups and language-specific migrations belong in package guides.

**Terminal-only describes response durability, not all writes.** Accepted inputs and some inputless stream starts can persist unresolved markers, but writable snapshots exclude pending response fragments. An unfinished exchange can be lost in a hard crash; there is no partial-response resumption promise. Terminal error/cancellation can preserve partial content when required state is coherent.

The budget is per partition (Python default: 100 MB): evict oldest eligible conversations, protect the active record, and warn if it alone exceeds the budget. Whole-record file replacement and recorder ordering do not provide cross-session leases, compare-and-swap, or power-loss/fsync guarantees. Supported use serializes attached-client mutation and rejects competing foreground display streams rather than queuing them.

## Failures and capabilities

Viewing, continuing, and writing the source record are separate capabilities:

| Condition | Result |
|---|---|
| Compatible coherent checkpoint | Restore recorded path/state; writable under normal admission, but persistence can still fail |
| Malformed/unregistered state or state-hook execution failure | Reject during preflight where possible; restore cleanup attempts fresh-view recovery, with safe diagnostics |
| Known model context unavailable | View the incompatible position read-only without builtin model rewind or capture; a compatible checkpoint can recover after real model/app restoration and live validation; not automatically source-isolated |
| Ordinary app-restore failure | Stop callbacks and block continuation; load/browse retain the selected display, while failed resubmit preparation retains the new replacement as not sent |
| Known terminal incomplete preparation | Browse and persist display/app facts; no model-continuation checkpoint; explicit Retry/Edit restores a valid parent and creates a new version |
| Unresolved/invalid active source restored into another view | Project to coherent paths with needed structural ancestors; suppress untrusted pending fragments/invalid-only branches; isolate from source writes/deletion |

A model-unavailable or `app_restore_failed` restriction can clear after browsing to a compatible checkpoint: history reapplies the target model, restores its available app values, and validates the resulting live model context before allowing continuation. Display-only browsing, skipped unavailable app values and an invalid live model are not proof of recovery. Source-isolated, interrupted and active-producer protections remain absolute.

A selected not-sent node blocks ordinary continuation and state capture directly; it does not add a conversation-wide read-only reason. Failed resubmit preparation may leave the live model poisoned or at the parent while displaying the unaccepted replacement. Explicit Retry/Edit restores the valid parent, and browsing to a healthy checkpoint reapplies model and app state without close-capturing the poisoned outgoing position. A callback failure remains `app_restore_failed`, not a writable view. Cancellation/fatal errors take full cleanup rather than ordinary callback-failure handling.

Every sibling target is classified before selection, including after recovery makes the current view writable. An incompatible target remains viewable without builtin model rewind; trustworthy outgoing model-only changes are captured before the target makes the view read-only. If no compatible target can be restored, sending stays disabled but the conversation can still be browsed. A later compatible browse can recover under the model/app validation proof above; explicit Retry/Edit of a selected not-sent leaf can recover by restoring its valid compatible parent before admission. Saved message/model data is not migrated or repaired. Display replay and callback success alone never authorize continuation.

Source isolation prevents pointer, metadata, rename, save, shutdown, and delete paths from overwriting the producer's record. It belongs to the viewer, not a global fence. The original response task may survive reload and later save its checkpoint; the new view does not reconnect to it.

History/replayed-error explanations are safe regardless of general app error-sanitization settings; details go to developer diagnostics. Live input/response errors retain the app's live error policy.

Under completion-v2, submitting an edit keeps the same editor mounted and locked, including its attachment staging and Cancel control. Edit submission waits until any in-flight attachment or pasted-text conversion has committed to the draft. The browser does not replace the original message until a matching `history_edit_projection` accepts the edit. A matching `history_transition_rejected` carries a user-safe refusal reason and unlocks the editor with its draft intact; `history_transition_complete` also releases the lock when a request ends without a projection, including unexpected failures. Stale request IDs cannot release a newer hold. Refusals leave the conversation unchanged; unexpected exception details stay in developer diagnostics. Legacy servers without completion-v2 retain their existing optimistic edit behavior. R's owner implements this handshake and announces `completion-v2`.

If preparation fails, the edited input stays at its recorded position and sibling arrows provide explicit access to the preserved original branch. The browser shows an italic “This message was not sent.” below the user bubble and its version controls, not inside the bubble. The durable safe outcome remains “Message not sent.” Successful storage is required for reload durability; a disconnected browser or failed write cannot be promised a saved position.

New chat is a narrow explicit exit, not a rollback engine. Outgoing model-capture failure warns and preserves saved history while allowing normal reset; storage/reset failures and fatal errors still propagate. Authors own valid fresh app state; reset cannot repair a permanently broken getter.

## Decision rules

**Invariants** are contracts to preserve. **Policies** are accepted mechanisms requiring deliberate redesign to change. **Requirements with gaps** are intended behavior, not shipped guarantees.

| Rule | Status | Consequence for future decisions |
|---|---|---|
| Independent display/model facts, correlated at recording | Invariant | Never repair role/count mismatch by regrouping turns or create a second acceptance ledger |
| Shared input commit; stream-opening attribution | Invariant | Stage admission first; late chunks cannot follow the newest node; store failure cannot undo accepted input |
| Preserve branches; replacement starts at parent | Invariant | Do not seed retry from superseded context or delete old descendants |
| Selection restores recorded app values | Invariant | Do not save the live East filter over West while browsing; restoration is not optional branch-following |
| Detached JSON and staged state commit | Invariant | Backends cannot change semantics through aliasing or native objects; honor documented serializer conversions |
| Replay without capture; no fabricated continuation | Invariant | Do not create exchanges on load or reconstruct unavailable context from bubbles |
| Exact-prefix turn deltas with snapshot fallback, sparse prompt/values | Policy | Preserve exact context and child pinning; full snapshots remain for starting contexts, rewrites, and child preservation |
| Terminal durability, coherent destinations | Policy | Correctness constrains latency optimization; pending markers or successful outcome alone do not authorize continuation |
| Serial client/display work; no multi-writer CAS | Scope policy | Local locks/file replacement are not a provider journal or global recovery protocol |
| Preserve outcomes; recovery is user-directed | Requirement with gaps | Separate faithful viewing from safe continuation; do not silently choose an earlier successful branch |

Remove unnecessary premises before adding guards, timers, retry ledgers, or compatibility machinery. Checkpoint coherence does not fence arbitrary client mutations between terminal capture and settled app capture.

The public screen-clear/history-record guard remains unfinished. Provider-specific state also precludes assuming cross-client or cross-language record loading from the shared outer schema.

## Port contract

The R port preserves the contracts above without duplicating Python's class structure or async machinery; a later port should do the same. A port's native adapter, reactive scheduling, callback API, and store implementation can differ while preserving:

- Independent display/model/app facts, rich display replay, and explicit exchange/stream attribution.
- First-input starting capture and paired state; terminal model capture followed by app capture after reactive consequences are available.
- Remembered coherent destinations, parent rewind, branch preservation, callback timing, and no provider kickoff after failed preparation.
- Preflight/compatibility classifications, read-only versus source-isolated capabilities, detached JSON state, and terminal durability.
- Shared fixture outcomes and structurally parallel errors: the same conditions and information, not byte-identical text.

Use matrices in `tests/shared/` as executable behavioral declarations; `make r-sync-fixtures` maintains their copies in `pkg-r/tests/testthat/fixtures/`. Add language-specific integration tests for the real model adapter, reactive settlement, store, and browser. Passing fixtures is necessary evidence, not proof of every lifecycle guarantee. Refresh served assets at a port boundary under the repository's asset workflow (`make r-update-dist` for R) and verify behavior in the port's language; shared frontend source alone is not parity.

The implementation map lists R's entry points beside Python's, and [R divergences](#r-divergences) records only meaningful differences. Keep one shared lifecycle and decision ledger; do not add a parallel R walkthrough. Put package usage, migration procedures, and detailed scheduler/store mechanics in their own reference surfaces.

## Implementation map

Python paths are relative to `pkg-py/`; R paths (second table) are relative to `pkg-r/`.

| Concern | Current entry points and behavioral anchors |
|---|---|
| Public hooks, bootstrap, scope/pointers | `src/shinychat/_history.py`: `ChatHistory`, `HistoryOptions`; `tests/test_chat_history.py` |
| Transcript/admission/replay | `src/shinychat/_chat_transcript.py`: `ChatTranscript`; `src/shinychat/_chat.py`: shared admission, destructive mutation, session cleanup; `tests/test_history_resubmit_transcript.py` |
| Capture and selection | `src/shinychat/_history_recorder.py`: `_ExchangeRecorder`; `src/shinychat/_history_controller.py`: `HistoryController`; `tests/test_history_controller.py`, `tests/test_history_app_restore_lifecycle.py` |
| Records, state plans, model adapter | `src/shinychat/_history_types.py`, `src/shinychat/_history_plan.py`, `src/shinychat/_history_client.py`; `tests/test_history_types.py`, `tests/test_history_values.py`, `tests/test_history_system_prompt.py` |
| Checkpoints, compaction, interrupted views | `tests/test_history_checkpoint_models.py`, `tests/test_history_checkpoint_validity.py`, `tests/test_history_turn_rewrite_matrix.py`, `tests/test_history_interrupted.py`, `tests/test_history_stream_persistence.py` |
| UI-only content (generic UI) | `Chat.append_message()` and `append_message_stream()` in `src/shinychat/_chat.py` commit through `ChatTranscript`, which notifies `_ExchangeRecorder.message_committed()`, `stream_started()`, `stream_updated()` and `stream_finished()`; all capture through `_commit_content()`. `_content_exchange()` attaches the message to a pending exchange, or `open_inputless_exchange()` (`_history_types.py`) adds an inputless child of the active leaf. A concluded exchange is never reopened. Assistant UI captures model state (`candidate` or `valid`); user-role UI is generic (`ok`/`valid`, no capture). A second stream raises `RuntimeError` in `_chat.py` | `tests/test_history_controller.py` (`test_v2_recorder_*inputless*`, `*user_append*`, `*user_stream*`), `tests/playwright/chat/history_out_of_band/` |
| Stores and conversion | `src/shinychat/_history_store.py`, `src/shinychat/_history_v1.py`; `tests/test_history_store.py`, `tests/test_history_import_matrix.py` |
| Explicit exits / metadata-only capture | `tests/test_history_new_chat_recovery.py`, `tests/test_history_retitle_checkpoints.py` |
| Shared browser transitions | `js/src/chat/historyStore.ts`, `js/src/chat/ChatApp.tsx`; `js/tests/chat/historyStore.test.ts`, `js/tests/chat/historyNavigate.test.tsx`; history end-to-end tests in `pkg-py/tests/playwright/chat/` |

The shared matrices in `tests/shared/` cover tree behavior, values, checkpoint validity, rewritten turns, stores, and legacy import; the message-transcript matrix (`pkg-py/tests/fixtures/message-transcript-matrix.json`) is Python-only. Tests must distinguish captured state, persisted state, navigation eligibility, restored display, and live client context—a happy-path transcript is not proof of all five. Earlier design notes' delta-by-default capture against a global baseline, chunk-persistence writer, and separate public navigation hook have been superseded; they must not override this reference. The exact-prefix, branch-parent-baseline deltas described above are the current turn-storage policy, not a revival of the superseded global-baseline mechanism.

### R entry points

R paths are relative to `pkg-r/`. Every row's producer is a `HistoryOwnerV2` method in `R/chat_history_v2.R` unless another file is named; tests are in `tests/testthat/`.

| Concern | Producers and consumers | Behavioral anchors |
|---|---|---|
| Public registration, options, scope | `R/chat_history_public.R`: `history_options()`, `enable_history()`; `R/chat_app.R`: `chat_server()` history wiring; `hist_v2_attach_owner()` attaches the owner, `resolve_history_owner()` finds it | `test-chat_history_public.R`, `test-chat_history_v2_scope.R`, `test-chat_history_v2_lifecycle.R` |
| Correlated admission | `admit_wire_input()` and `on_user_input()` (stage, commit, `input_received`/`input_rejected`); ingress in `R/attachments.R` (typed input) and `R/chat_app.R` (slash dispatch, response starter, Stop) | `test-chat_history_v2_owner.R`, `test-chat_history_v2_held_browser.R`, `test-chat_history_v2_browser.R` |
| Stream attribution and completion | `bind_stream()` issues the ownership receipt; `chat_history_on_response()` (consumed by `chat_append_stream()` in `R/chat.R`) calls `on_response()`/`on_response_error()`; `conclude_exchange()`, `capture_terminal_model()`, `settle_response()` | `test-chat_history_v2_owner.R`, `test-chat_history_v2_errors.R`, `test-chat_history_v2_errors_browser.R` |
| Out-of-band UI in a pending exchange | `chat_append()` (`R/chat.R`) offers a complete, unstreamed append to `append_slash_display()` then `append_pending_ui()` once the display reservation is known free; `append_pending_ui()` displays it and holds the captured message in memory (`pending_ui`, keyed by record and pending node, never in a snapshot) while the exchange is pending and no bound stream has opened the display (`started` on the receipt). It is not a `bind_stream()` receipt and never widens the reservation. `capture_terminal_model(ui_messages =)` composes input, UI in commit order, derived reply; `bind_stream(source = "slash")` hands a slash handler's earlier display to a claimed stream | `test-chat_history_v2_owner.R`, `test-chat_history_v2_html_deps.R`, `test-chat_history_v2_out_of_band_browser.R` |
| Standalone UI as inputless positions | `chat_append()` then offers a complete append with no pending node to `append_inputless_ui()`, which displays it and `record_inputless_ui()` writes it: a fresh record's root hosts the first message, otherwise `hist_v2_open_inputless_exchange()` adds a child of the selected leaf and sets `selected_child` along the path. Assistant UI: `capture_inputless_model()` (turns delta against a valid parent, snapshot at the root; prompt), `valid`, or `candidate` plus `schedule_settlement()` when `on_save` is registered. User UI: `ok`/`valid`, no state entry, no capture, no `on_save`. A finished `candidate` predecessor becomes `invalid`, so `settle_response()` never revives it. `accepts_inputless_ui()` gates it (replay, readiness, restriction, restore, unusable selected leaf all display only). `on_user_input()` treats the first input-bearing node, not `active_leaf == root`, as the starting-frame capture | `test-chat_history_v2_inputless.R`, `test-chat_history_types.R`, `test-chat_history_v2_standalone_append_browser.R` |
| Standalone UI streams | `chat_append_stream_impl()` (`R/chat.R`) asks the owner for a UI-stream handle through `begin_ui_stream()` only when it holds no exchange ownership receipt (`ownership = NULL`); `emit_chat_message()` hands each displayed delta to a dynamically scoped sink, so `chat_append_message()` keeps its contract. The association (`ui_stream`: record, node, working message) is separate from `stream_identity`/`bind_stream()` and the display reservation, and chunks only update memory. `ui_stream_kind()`: a pending exchange whose reply has not started adds the finished message to `pending_ui` and never concludes it, provided the stream has ended before the response starts (a stream still running then makes the response fail, and its content is shown but not saved; behavior change tracked in shinychat#mwyp); no exchange opens an inputless position through `open_inputless_position()` (a non-root child persists only an unresolved marker with no messages; a fresh root stays in memory and unpublished). `finish_ui_stream()` settles through `settle_inputless_position()`, shared with complete appends: assistant ok/error captures model and app state; user ok is generic UI (`ok`/`valid`, no state, no `on_save`); user error or cancel is `error` with a `valid` checkpoint (R divergence: Python leaves it `candidate`, which `continuation_allowed` would turn into a permanent input block). Capture or save failure marks the checkpoint `invalid` and still releases. While the leaf is a captured pending stream it is not a valid checkpoint, so input is refused at admission. Stale associations (replaced record, closed session, replay, isolated source) write nothing | `test-chat_history_v2_ui_stream.R`, `test-chat_history_v2_ui_stream_browser.R` |
| Records, state entries, values | `R/chat_history_v2_types.R`: record classes, `hist_v2_parse_record()`, `hist_v2_turns_entry_for()`, `hist_v2_resolve_values()`, `hist_v2_sparse_values_entry()`, pinning, `hist_v2_check_known_state_entries()`; model adapter in `R/chat_history_client.R`; `capture_live_model()`, `capture_values()` | `test-chat_history_v2_persistence.R`, `test-chat_history_v2_turn_storage.R`, `test-chat_history_v2_values.R`, `test-chat_history_types.R` |
| Selection, Retry/Edit, not-sent positions | `navigate()`, `edit()`, `resubmit()`, `stage_resubmit()`, `admit_staged()`, `fail_staged()`; `hist_v2_run_history_transition()` runs each request; `send_metadata()` | `test-chat_history_v2_edit.R`, `test-chat_history_v2_failed.R`, `test-chat_history_v2_failed_browser.R`, `test-chat_history_v2_branches_browser.R` |
| Restore, recovery, capabilities | `restore()`, `mark_restriction()`, `finish_recovery()`, `source_writable()`, `source_isolated_record()`; `dispatch_restore()` runs `on_restore` | `test-chat_history_v2_recovery.R`, `test-chat_history_v2_recovery_browser.R`, `test-chat_history_v2_interrupted.R` |
| Stores, v1 import, eviction | `R/chat_history_store.R`: `FileConversationStore`, `InMemoryConversationStore`; `read_raw()` (read gate), `R/chat_history_v1_import.R`: `hist_v2_import_v1_record()`; `persist()`, `evict_if_needed()` | `test-chat_history_store.R`, `test-chat_history_v2_store_breadth.R`, `test-chat_history_v2_import.R`, `test-chat_history_v1_import.R`, `test-chat_history_v2_eviction.R` |
| Bookmarks | `R/chat_history_v2_bookmark.R`: `hist_v2_parse_bookmark_pointer()`, `hist_v2_stamp_bookmark_pointer()`; `bookmark_pointer()`, `mint_bookmark()`, `settle_bookmark_state_id()`, `navigate_to_bookmark()`, `restore_pointer()` | `test-chat_history_v2_bookmark.R`, `test-chat_history_v2_bookmark_mode.R`, `test-chat_history_v2_bookmark_browser.R` |
| Announcement, titles | `send_navigation_update()`, `send_navigate()`, `retitle()`, `rename()`; `R/chat_history_title.R`: `normalize_title()` | `test-chat_history_v2_owner.R`, `test-chat_history_v2_lifecycle.R`, `test-chat_history_title.R` |
| Shared fixtures | Vendored matrices in `tests/testthat/fixtures/` | `test-chat_history_behavior_matrix.R`, `test-chat_history_checkpoint_validity_matrix.R`, `test-chat_history_turn_rewrite_matrix.R`, `test-chat_history_v1_import.R`, `test-chat_history_store.R`, `test-chat_history_v2_values.R` |

The R owner captures detached JSON values at root close, later admission, response settlement, and explicit `save()`. `hist_v2_sparse_values_entry()` omits snapshots that match the effective ancestor and pins existing inheriting children before changing their parent's effective values. Restore reads the result via `hist_v2_resolve_values()`. Explicit save commits model and value captures together; disconnect remains model-only.

## R divergences

These differences were reviewed and accepted when R landed. They are intentional; everything not listed here is meant to match the shared contracts.

**Errors and cancellation.**

- R has no `on_error = "unhandled"` mode. Live errors follow `shiny.sanitize.errors`; history/replayed-error explanations stay safe regardless (see `test-history-error-policy.R`).
- Cancellation is not an exception in R; it is expressed in record state. Stop calls `cancel_stream()`, which ends the open stream and revokes the producer's receipt, so no terminal capture follows. The exchange stays `pending` and reloads as an interrupted view; the `cancelled` status is written only by the v1 importer.
- With shiny 1.14.0, `write()` on a closed session returns early, so R needs no delivery-failure preservation at `fail_staged()`.

**Streams and display capture.**

- R ends a stream with the stream-end chunk (`end_open_stream()`) instead of `remove_loading`. Both clear the client's pending state; `remove_loading` is still sent where no stream ran (`fail_staged()`, slash commands).
- R has no send-commit transcript fixture; the message-transcript matrix is Python-only. R's display capture is tested in `test-chat_history_v2_owner.R`.
- Complete and streamed generic UI (`chat_append()`/`chat_append_stream()`) is captured in both languages, in the same homes: inside a pending exchange before its reply starts, or at an inputless position; the producers are in the implementation maps. Both languages allow one active stream and reject a complete append during it and a second stream before any display or history mutation. Python raises `RuntimeError`; R rejects with a `shinychat_stream_active` promise rejection.
- A user-role UI stream that ends in error or cancel leaves the inputless node `error` with a `valid` checkpoint in R. Python leaves it `candidate`; R's `continuation_allowed` would turn that into a permanent input block.
- R refuses input at admission while a captured inputless stream holds the leaf, because that leaf is not yet a valid checkpoint.
- HTML dependencies ride in the record where Python keeps them: on the first string segment of a captured message as `html_deps` (server-serialized dependencies; never written when empty). R collects them while building the display (`build_stored_message_from_content()` into `message$htmlDeps`; `emit_chat_message()` for slash display, which returns them as the payload's `html_deps` attribute). `capture_terminal_model()` and `append_slash_display()` move them onto the segment through `segments_with_html_deps()` (an empty markdown segment carries them for a blocks-only message), and `restore_history_message()` aggregates the string segments' `html_deps` into the replay envelope (`segments_html_deps()`), so a reload or bookmark restore registers them in the fresh browser session. There is no message-level dependencies field. Caveat shared with Python: the stored dependencies are the serialized form, whose `src$href` is a resource path the server registered when it first processed the dependency, so a restore after a server restart does not serve a custom dependency until something re-registers it. Covered by `test-chat_history_v2_html_deps.R` and, in a browser, `test-chat_history_v2_browser.R`. Fixed by shinychat#86nd.

**Checkpoint derivation.** A node written without a checkpoint classification gets the same derived value in both languages. R materializes it in memory when the record is read and writes it on the next persist. Python keeps `None` in memory and derives lazily. The persisted result is the same, so the divergence is inert today.

**Title normalization.** `normalize_title()` splits on the explicit `TITLE_WHITESPACE` Unicode class, matching Python `str.split()`, including NBSP. The C0 separators U+001C–U+001F are excluded as unrealistic in titles (noted in a code comment). `rename()` routes through the same normalizer, so a blank or whitespace-only rename is a no-op.

**Announcement and terminal sends.** The admission announcement is best-effort. A failed `store$list()` inside `send_navigation_update()` warns and never misreports the save. In url restore mode the address bar can lead the client's history store by one failed `list()`, because `history_navigate` is sent before `list()` is read; the terminal capture re-announces and self-heals. `conclude_exchange()` sends terminal exchange metadata before the terminal persist, so the client learns the outcome even when the write fails. `fail_staged()` guarantees `remove_loading` through `on.exit()`, and both of its sends (navigation update, metadata) are guarded so a throwing store cannot strand the locked composer or replace the primary error. The sends that follow the terminal persist in `conclude_exchange()` are best-effort too: the navigation update is guarded the same way as `send_metadata()` (a failed `store$list()` there warns "Could not announce the concluded exchange" and never misreports the successful persist as a save failure), and `retitle()` and `mint_bookmark()` already warn and continue on their own failures.

**Unknown state entries.** R fails closed: `hist_v2_check_known_state_entries()` refuses to apply an entry outside `shinychat:turns`, `shinychat:system_prompt`, and `shinychat:values` on restore, rewind, and navigation, before anything is mutated, and Retry is not offered. Storage preserves unknown entries byte for byte. R and Python do not refuse at the same point or over the same scope; whether to align is an open question (kata shinychat#379y), to be decided together with the preflight-exception classification in shinychat#v1vy.
