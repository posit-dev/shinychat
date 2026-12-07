# The shared checkpoint-validity matrix (vendored from
# tests/shared/history-checkpoint-validity-matrix.json by `make
# r-sync-fixtures`). Python consumes the same bytes in
# test_history_checkpoint_validity.py::test_portable_checkpoint_classification_fixture.
#
# Two things run here:
# - the matrix cases: `hist_v2_node_from_list()` must classify a node whose
#   stored data has no `checkpoint` field exactly like Python's
#   `ExchangeNode.checkpoint_state` (explicit value wins; a non-pending
#   status is `valid`; a pending, empty, parentless node is `valid`; else
#   `candidate`), and the derived value must survive the production
#   serializer and the store's JSON round trip like an explicit one. Each
#   case also declares whether the node is a known terminal incomplete
#   position (`hist_v2_node_not_sent()`, Python's
#   `node_is_terminal_incomplete()`): a not-sent error or an explicit
#   `cancelled` + `invalid` exchange, never a legacy cancelled checkpoint;
# - the record-level tail of Python's fixture test: a fresh record's root
#   is a `valid` checkpoint and the exchange opened under it is a
#   `candidate`.
#
# Negative discrimination: `expect_failure()` requires exactly one failed
# expectation and zero successes, so `check_validity_case()` folds both its
# checks (parsed and round-tripped checkpoint, terminal classification) into
# ONE `expect_identical`.
# Mutating a case's `expected` therefore yields exactly one failure, which
# the two `expect_failure()` tests below prove for a derived `valid` case
# and a derived `candidate` case.

validity_matrix <- jsonlite::read_json(
  test_path("fixtures", "history-checkpoint-validity-matrix.json")
)

test_that("checkpoint validity matrix shape", {
  expect_identical(validity_matrix$schema_version, 2L)
  expect_length(validity_matrix$cases, 20L)
})

check_validity_case <- function(case) {
  data <- c(list(created_at = "2026-10-22T00:00:00Z"), case$node)
  node <- hist_v2_node_from_list(data, node_id = case$name)
  # The production serializer plus the JSON round trip every store write
  # goes through: the derived checkpoint persists like an explicit one.
  again <- hist_v2_node_from_list(
    hist_v2_json_roundtrip(hist_v2_node_to_list(node)),
    node_id = case$name
  )
  expect_identical(
    list(
      parsed = node@checkpoint,
      round_trip = again@checkpoint,
      terminal = hist_v2_node_not_sent(again)
    ),
    list(
      parsed = case$expected,
      round_trip = case$expected,
      terminal = case$terminal_incomplete
    )
  )
}

for (case in validity_matrix$cases) {
  test_that(paste("checkpoint validity matrix:", case$name), {
    check_validity_case(case)
  })
}

test_that("checkpoint validity matrix: record-level root and open exchange", {
  record <- new_hist_v2_record("new writes")
  record <- hist_v2_open_exchange(record)
  detached <- hist_v2_detach_record(record)
  expect_identical(detached$schema_version, 2L)
  expect_identical(detached$nodes$n_0000$checkpoint, "valid")
  expect_identical(detached$nodes$n_0001$checkpoint, "candidate")
})

test_that("checkpoint validity matrix rejects a mutated valid expectation", {
  valid_case <- Filter(
    function(case) {
      identical(case$expected, "valid") && is.null(case$node$checkpoint)
    },
    validity_matrix$cases
  )[[1]]
  expect_failure(
    check_validity_case(modifyList(valid_case, list(expected = "invalid"))),
    "parsed"
  )
})

test_that("checkpoint validity matrix rejects a mutated candidate expectation", {
  candidate_case <- Filter(
    function(case) identical(case$expected, "candidate"),
    validity_matrix$cases
  )[[1]]
  expect_failure(
    check_validity_case(modifyList(candidate_case, list(expected = "invalid"))),
    "parsed"
  )
})

test_that("checkpoint validity matrix rejects a mutated terminal classification", {
  terminal_case <- Filter(
    function(case) isTRUE(case$terminal_incomplete),
    validity_matrix$cases
  )[[1]]
  expect_failure(
    check_validity_case(modifyList(
      terminal_case,
      list(terminal_incomplete = FALSE)
    )),
    "terminal"
  )
})
