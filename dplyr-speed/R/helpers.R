# Shared helpers. Scripts are run from the dplyr-speed/ folder: Rscript 01-grouped-speed.R
suppressPackageStartupMessages(library(tidyverse))

# Median elapsed seconds of f(...). Runs once; if that took under `slow` seconds,
# runs n times in total and takes the median. So 25 s dplyr cases run once and
# 50 ms cases get a stable number.
time_fn <- function(f, ..., n = 3, slow = 2) {
  run <- \() system.time(f(...), gcFirst = TRUE)[["elapsed"]]
  secs <- run()
  if (secs < slow && n > 1) secs <- c(secs, replicate(n - 1, run()))
  tibble(sec = round(median(secs), 3), runs = length(secs))
}

# Run f(), never fail: returns the value, or the error / warning text.
try_fn <- function(f) {
  tryCatch(f(),
    error   = \(e) paste("ERROR:", conditionMessage(e)),
    warning = \(w) paste("WARNING:", conditionMessage(w))
  )
}

# Seconds, printed the way humans read them
fmt_sec <- function(s) if_else(s < 1, paste(round(s * 1000), "ms"), paste(round(s, 2), "s"))

write_result <- function(df, name) {
  dir.create("results", showWarnings = FALSE)
  write_csv(df, file.path("results", paste0(name, ".csv")))
  invisible(df)
}
