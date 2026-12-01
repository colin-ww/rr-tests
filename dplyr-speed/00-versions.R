# Versions and machine the results came from -> results/versions.md
source("R/helpers.R")
pkgs <- c("dplyr", "vctrs", "collapse", "fastplyr", "data.table", "duckplyr", "duckdb", "purrr", "mirai", "bench")

c(
  "# Versions",
  "",
  paste0("- ", R.version.string, ", ", Sys.info()[["sysname"]], " ", Sys.info()[["release"]]),
  paste0("- cores available: ", parallelly::availableCores(), "; all speed tests pin every engine to 1 thread unless the row says otherwise"),
  paste0("- run on: ", Sys.Date()),
  "",
  "| package | version |",
  "|---|---|",
  map_chr(pkgs, \(p) paste0("| ", p, " | ", packageVersion(p), " |"))
) |>
  write_lines("results/versions.md")
