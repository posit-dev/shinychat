# The shared displayed-history contract (vendored from
# tests/shared/history-display-contract-matrix.json by `make r-sync-fixtures`).
# Python consumes the same bytes in test_history_display_contract.py.
#
# A stored record's `input` is the sole owner of the user's row and `messages`
# hold only what followed, so the replayed display is each path node's input
# then its messages, and an input row takes one display index. The fixture's
# display deliberately differs from its model turns.
#
# Negative discrimination: `expect_failure()` requires exactly one failed
# expectation, so `run_display_contract_case()` holds no expectation of its
# own; each test makes ONE composite `expect_identical()`.

display_contract <- jsonlite::read_json(
  test_path("fixtures", "history-display-contract-matrix.json")
)

# What the owner would replay for the record, as `[role, text]` pairs, and the
# display index of each input-bearing node on the path.
run_display_contract_case <- function(case) {
  record <- hist_v2_record_from_list(case$record)
  display <- lapply(hist_v2_display_messages(record), function(message) {
    list(message$role, message$segments[[1]]$content)
  })
  path <- hist_v2_display_path(record)
  has_input <- map_lgl(path$nodes, function(node) !is.null(node@input))
  visible <- as.list(path$offsets[has_input])
  names(visible) <- names(path$nodes)[has_input]
  list(display = display, visible_inputs = visible)
}

contract_case <- function(name) {
  Filter(function(case) identical(case$name, name), display_contract$cases)[[1]]
}

test_that("shared display contract: replayed rows and visible input indices match", {
  expect_gte(length(display_contract$cases), 2L)
  for (case in display_contract$cases) {
    expect_identical(
      run_display_contract_case(case),
      case$expect,
      label = case$name
    )
  }
})

test_that("shared display contract: a mutated expected display fails (negative control)", {
  control <- display_contract$negative_control
  case <- contract_case(control$case)
  mutated <- case$expect
  mutated$display[[control$mutation$display_index + 1L]][[2]] <-
    control$mutation$text
  expect_failure(expect_identical(run_display_contract_case(case), mutated))
  # Restored, the same case passes.
  expect_identical(run_display_contract_case(case), case$expect)
})
