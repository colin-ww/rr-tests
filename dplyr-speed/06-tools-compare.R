# Part 6: the same tasks in dplyr, collapse, collapse "manip" mask, fastplyr, dtplyr, duckplyr.
# What syntax works (tidyselect!), and what answer comes back.
source("R/helpers.R")
# Strings on purpose: Sys.setenv(A = 0, B = TRUE) unlists to c(0, 1), so B becomes "1",
# which duckplyr does NOT read as TRUE (row order was then lost).
Sys.setenv(DUCKPLYR_FALLBACK_COLLECT = "0", DUCKPLYR_OUTPUT_ORDER = "TRUE")
suppressPackageStartupMessages({library(collapse); library(fastplyr); library(dtplyr)})
options(fastplyr.inform = FALSE)

df <- data.frame(g = c(3L, 1L, 3L, 2L, 1L), x1 = c(1, NA, 3, 4, 5), x2 = c(10, 20, 30, 40, 50), s = letters[1:5])

masked <- function(f, mask = c("manip", "fast-stat-fun")) \() {
  set_collapse(mask = mask)
  on.exit(set_collapse(mask = NULL))
  f()
}

show <- function(r) {
  if (is.character(r) && length(r) == 1) return(str_trunc(r, 90))
  r <- as.data.frame(r)
  paste(names(r), map_chr(r, \(col) paste(col, collapse = ",")), sep = "=", collapse = "  ")
}

# Each row: the same task written in each tool's own idiom
tasks <- tribble(
  ~task,                          ~tool,               ~f,
  # A. grouped mean
  "A. mean of x1 by g",           "dplyr",             \() summarise(df, m = mean(x1), .by = g),
  "A. mean of x1 by g",           "collapse",          \() fsummarise(fgroup_by(df, g), m = fmean(x1)),
  "A. mean of x1 by g",           "collapse manip mask", masked(\() df |> group_by(g) |> summarise(m = mean(x1))),
  "A. mean of x1 by g",           "fastplyr",          \() f_summarise(df, m = mean(x1), .by = g),
  "A. mean of x1 by g",           "dtplyr",            \() lazy_dt(df) |> summarise(m = mean(x1), .by = g) |> as_tibble(),
  "A. mean of x1 by g",           "duckplyr",          \() duckplyr::as_duckdb_tibble(df) |> summarise(m = mean(x1), .by = g) |> collect(),
  # B. tidyselect helpers in select()
  "B. select(starts_with('x'))",  "dplyr",             \() select(df, starts_with("x")),
  "B. select(starts_with('x'))",  "collapse fselect",  \() fselect(df, starts_with("x")),
  "B. select(starts_with('x'))",  "collapse manip mask", masked(\() select(df, starts_with("x"))),
  "B. select(starts_with('x'))",  "fastplyr",          \() f_select(df, starts_with("x")),
  "B. select(starts_with('x'))",  "dtplyr",            \() lazy_dt(df) |> select(starts_with("x")) |> as_tibble(),
  "B. select(starts_with('x'))",  "duckplyr",          \() duckplyr::as_duckdb_tibble(df) |> select(starts_with("x")) |> collect(),
  "C. select(any_of(c('x1','zz')))", "dplyr",          \() select(df, any_of(c("x1", "zz"))),
  "C. select(any_of(c('x1','zz')))", "collapse fselect", \() fselect(df, any_of(c("x1", "zz"))),
  "C. select(any_of(c('x1','zz')))", "fastplyr",       \() f_select(df, any_of(c("x1", "zz"))),
  "C. select(any_of(c('x1','zz')))", "dtplyr",         \() lazy_dt(df) |> select(any_of(c("x1", "zz"))) |> as_tibble(),
  # D. across() + where() in a grouped summary
  "D. across(where(is.numeric), mean) by g", "dplyr",   \() summarise(df, across(where(is.numeric), \(v) mean(v, na.rm = TRUE)), .by = g),
  "D. across(where(is.numeric), mean) by g", "collapse", \() fsummarise(fgroup_by(df, g), across(is.numeric, fmean)),
  "D. across(where(is.numeric), mean) by g", "collapse manip mask", masked(\() df |> group_by(g) |> summarise(across(where(is.numeric), mean))),
  "D. across(where(is.numeric), mean) by g", "fastplyr", \() f_summarise(df, across(where(is.numeric), \(v) mean(v, na.rm = TRUE)), .by = g),
  "D. across(where(is.numeric), mean) by g", "dtplyr",   \() lazy_dt(df) |> summarise(across(where(is.numeric), \(v) mean(v, na.rm = TRUE)), .by = g) |> as_tibble(),
  "D. across(where(is.numeric), mean) by g", "duckplyr", \() duckplyr::as_duckdb_tibble(df) |> summarise(across(where(is.numeric), \(v) mean(v, na.rm = TRUE)), .by = g) |> collect(),
  # E. mask vs base::mean(): what does `mean` mean inside REAL dplyr while the stat mask is on?
  "E. mean(c(1, NA)) at top level", "no mask",         \() mean(c(1, NA)),
  "E. mean(c(1, NA)) at top level", "fast-stat-fun mask", masked(\() mean(c(1, NA)), "fast-stat-fun"),
  "E. mean(c(1, NA)) at top level", "mask + base::mean()", masked(\() base::mean(c(1, NA)), "fast-stat-fun"),
  "E. dplyr::summarise(m = mean(x1), .by = g)", "no mask", \() dplyr::summarise(df, m = mean(x1), .by = g),
  "E. dplyr::summarise(m = mean(x1), .by = g)", "fast-stat-fun mask", masked(\() dplyr::summarise(df, m = mean(x1), .by = g), "fast-stat-fun")
)

res <- tasks |>
  mutate(result = map_chr(f, \(f) show(try_fn(f)))) |>
  select(task, tool, result) |>
  write_result("06-tools-compare")

print(knitr::kable(res))

# What dtplyr actually runs: it writes data.table code
lazy_dt(df, "df") |> summarise(m = mean(x1), .by = g) |> show_query() |> print()
lazy_dt(df, "df") |> group_by(g) |> summarise(m = mean(x1)) |> show_query() |> print()
lazy_dt(df, "df") |> count(g) |> show_query() |> print()

# dtplyr speed at 1M groups (data.table underneath, so GForce applies), 1 thread
data.table::setDTthreads(1)
set.seed(1)
big <- data.frame(g = sample.int(1e6, 5e6, TRUE), x = rnorm(5e6))
dt_speed <- tribble(
  ~what,                          ~f,
  "dplyr mean .by",               \() summarise(big, m = mean(x), .by = g),
  "dtplyr mean .by",              \() lazy_dt(big) |> summarise(m = mean(x), .by = g) |> as_tibble(),
  "dtplyr mean group_by",         \() lazy_dt(big) |> group_by(g) |> summarise(m = mean(x)) |> as_tibble(),
  "dtplyr count",                 \() lazy_dt(big) |> count(g) |> as_tibble(),
  "dtplyr mean, x / 2 inside",    \() lazy_dt(big) |> summarise(m = mean(x / 2), .by = g) |> as_tibble()
) |>
  mutate(t = map(f, time_fn)) |>
  select(-f) |>
  unnest(t) |>
  mutate(time = fmt_sec(sec)) |>
  write_result("06-dtplyr-speed")

print(knitr::kable(dt_speed))
