# Versions and machine the results came from -> results/versions.md
source("R/helpers.R")
pkgs <- c("dplyr", "vctrs", "collapse", "fastplyr", "data.table", "dtplyr", "duckplyr", "duckdb", "purrr", "mirai", "carrier", "furrr", "future", "futurize", "bench")

c(
  "# Versions",
  "",
  paste0("- ", R.version.string, ", ", Sys.info()[["sysname"]], " ", Sys.info()[["release"]]),
  paste0("- cores available: ", parallelly::availableCores(), "; all speed tests pin every engine to 1 thread unless the row says otherwise"),
  paste0("- versions recorded on: ", Sys.Date(), " (scripts 01-04 ran 2026-12-01, 05-07 on 2026-12-02, same versions)"),
  "",
  "| package | version |",
  "|---|---|",
  map_chr(pkgs, \(p) paste0("| ", p, " | ", packageVersion(p), " |"))
) |>
  write_lines("results/versions.md")
