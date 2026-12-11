library(paparazzi)

args <- commandArgs(trailingOnly = FALSE)
file_arg <- grep("^--file=", args, value = TRUE)
script_dir <- dirname(normalizePath(sub("^--file=", "", file_arg)))
app_dir <- script_dir
out_dir <- file.path(script_dir, "..", "..", "images", "tool-ui")
dir.create(out_dir, showWarnings = FALSE, recursive = TRUE)

states <- list(
  list(state = "basic-running", click = NULL),
  list(state = "basic-settled", click = ".shiny-chat-tool-group__row"),
  list(state = "basic-error", click = ".shiny-chat-tool-group__row"),
  list(state = "annotations-running", click = NULL),
  list(state = "annotations-settled", click = NULL),
  list(state = "result-fields", click = NULL),
  list(state = "intent", click = NULL),
  list(state = "rich-html", click = NULL),
  list(state = "rich-markdown", click = ".shiny-chat-tool-group__row")
)

only <- commandArgs(trailingOnly = TRUE)
if (length(only)) {
  states <- Filter(function(x) x$state %in% only, states)
}

page <- pz_open(app_dir, timeout = 20)
on.exit(pz_close(page), add = TRUE)
pz_device(page, width = 900, height = 700, scale = 2)

tool_row <- ".shiny-chat-tool-group, .shiny-chat-tool-call-row"
drilldown_open <- ".shiny-chat-tool-call-row__detail:not([hidden]) .shiny-tool-card"
base_url <- sub("[?#].*$", "", pz_get_url(page))

for (st in states) {
  message("State: ", st$state)
  pz_nav_goto(page, paste0(base_url, "?state=", st$state))
  pz_expect_exists(page, tool_row)

  if (!is.null(st$click)) {
    pz_act_click(page, st$click)
    pz_expect_exists(page, drilldown_open)
  }

  pz_wait_for_shiny_idle(page)
  pz_screenshot(
    page,
    file.path(out_dir, paste0(st$state, ".png")),
    frame = pz_frame(".shiny-chat-messages-content", target_box = "content")
  )
}

message("Screenshots written to ", normalizePath(out_dir))
