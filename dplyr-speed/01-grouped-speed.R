# Part 1: grouped mean / median / count. 5M rows, 10 / 1k / 1M groups.
# Every engine is pinned to 1 thread so the comparison is about algorithms, not cores.
source("R/helpers.R")
Sys.setenv(DUCKPLYR_FALLBACK_COLLECT = 0) # no local fallback logs
# NOT library(duckplyr): attaching it silently re-routes dplyr verbs on EVERY data frame
# through DuckDB (see README). duckplyr:: keeps "dplyr" rows real dplyr.
suppressPackageStartupMessages({library(collapse); library(data.table); library(fastplyr)})
setDTthreads(1)
set_collapse(nthreads = 1)
options(fastplyr.inform = FALSE)
invisible(duckplyr::db_exec("SET threads TO 1"))

n <- 5e6
set.seed(1)
x <- rnorm(n)

# data.table with its fast path (GForce) switched off: same code, plain per-group evaluation
no_gforce <- function(f) \(d) withr::with_options(list(datatable.optimize = 0L), f(d))

# duckplyr keeping dplyr's row order (off by default, see 02-semantics.R)
keep_order <- function(f) \(d) withr::with_envvar(c(DUCKPLYR_OUTPUT_ORDER = "TRUE"), f(d))

# One row per (task, engine). d = list(df, dt, duck): the same data in three containers,
# built before timing so conversion cost is not counted.
grid <- tribble(
  ~task,    ~engine,                       ~f,
  "mean",   "dplyr",                       \(d) summarise(d$df, m = mean(x), .by = g),
  "mean",   "fastplyr",                    \(d) f_summarise(d$df, m = mean(x), .by = g),
  "mean",   "collapse (fmean)",            \(d) fsummarise(fgroup_by(d$df, g), m = fmean(x)),
  "mean",   "collapse verb + base mean",   \(d) fsummarise(fgroup_by(d$df, g), m = mean(x)),
  "mean",   "data.table (GForce)",         \(d) d$dt[, .(m = mean(x)), by = g],
  "mean",   "data.table (GForce off)",     no_gforce(\(d) d$dt[, .(m = mean(x)), by = g]),
  "mean",   "duckplyr",                    \(d) summarise(d$duck, m = mean(x), .by = g) |> collect(),
  "mean",   "duckplyr (OUTPUT_ORDER)",     keep_order(\(d) summarise(d$duck, m = mean(x), .by = g) |> collect()),
  "median", "dplyr",                       \(d) summarise(d$df, m = median(x), .by = g),
  "median", "fastplyr",                    \(d) f_summarise(d$df, m = median(x), .by = g),
  "median", "collapse (fmedian)",          \(d) fsummarise(fgroup_by(d$df, g), m = fmedian(x)),
  "median", "collapse verb + base median", \(d) fsummarise(fgroup_by(d$df, g), m = median(x)),
  "median", "data.table (GForce)",         \(d) d$dt[, .(m = median(x)), by = g],
  "median", "data.table (GForce off)",     no_gforce(\(d) d$dt[, .(m = median(x)), by = g]),
  "median", "duckplyr",                    \(d) summarise(d$duck, m = median(x), .by = g) |> collect(),
  "count",  "dplyr",                       \(d) count(d$df, g),
  "count",  "fastplyr",                    \(d) f_count(d$df, g),
  "count",  "collapse (fcount)",           \(d) fcount(d$df, g),
  "count",  "data.table (.N)",             \(d) d$dt[, .N, by = g],
  "count",  "duckplyr",                    \(d) count(d$duck, g) |> collect(),
  "count",  "vctrs::vec_count",            \(d) vctrs::vec_count(d$df["g"]),
  "count",  "base tabulate(vec_group_id)", \(d) { id <- vctrs::vec_group_id(d$df$g); tabulate(id, attr(id, "n")) }
)

res <- c(10, 1e3, 1e6) |>
  map(\(ng) {
    df <- data.frame(g = sample.int(ng, n, TRUE), x = x)
    d <- list(df = df, dt = as.data.table(df), duck = duckplyr::as_duckdb_tibble(df))
    message("groups: ", ng)
    grid |>
      mutate(groups = ng, t = map(f, \(f) time_fn(f, d))) |>
      select(-f) |>
      unnest(t)
  }) |>
  list_rbind() |>
  write_result("01-grouped-speed")

# Wide table for the README: one column per group count, plus "x slower than fastest"
res |>
  mutate(vs_fastest = round(sec / min(sec), 1), .by = c(task, groups)) |>
  mutate(cell = paste0(fmt_sec(sec), " (", vs_fastest, "x)"),
         groups = paste(format(groups, big.mark = ",", scientific = FALSE, trim = TRUE), "groups")) |>
  select(task, engine, groups, cell) |>
  pivot_wider(names_from = groups, values_from = cell) |>
  knitr::kable() |>
  print()
