# Part 2: where do the fast paths give a DIFFERENT answer than dplyr?
# Tiny data on purpose: every difference is visible by eye.
source("R/helpers.R")
Sys.setenv(DUCKPLYR_FALLBACK_COLLECT = 0) # no local fallback logs
# NOT library(duckplyr): attaching it re-routes dplyr verbs on every data frame (probe 6)
suppressPackageStartupMessages({library(collapse); library(data.table); library(fastplyr)})
options(fastplyr.inform = FALSE)

d  <- data.frame(g = c(3L, 1L, 3L, 2L, 1L), x = c(1, NA, 3, 4, 5),
                 i = c(.Machine$integer.max, 1L, 1L, 5L, 2L))
dt <- as.data.table(d)
dk <- duckplyr::as_duckdb_tibble(d)

# collapse masking: summarise() / group_by() / mean() become collapse's versions for the call
masked <- function(f) \() {
  set_collapse(mask = c("manip", "fast-stat-fun"))
  on.exit(set_collapse(mask = NULL))
  f()
}

# duckplyr keeping dplyr's row order (env var, off by default)
keep_order <- function(f) \() withr::with_envvar(c(DUCKPLYR_OUTPUT_ORDER = "TRUE"), f())

# library(duckplyr) in a fresh R process: does plain summarise() on a data.frame still run dplyr?
# Result: the group order of 5 runs, so you can see whether it is stable.
group_order_5x <- function(d) replicate(5, paste(summarise(d, n = n(), .by = g)$g, collapse = ","))
attached_duckplyr <- \() callr::r(\(d, group_order_5x) {
  Sys.setenv(DUCKPLYR_FALLBACK_COLLECT = 0)
  suppressMessages({library(dplyr); library(duckplyr)})
  group_order_5x(d)
}, args = list(d = d, group_order_5x = group_order_5x))

# A user-defined mean() visible where the expressions are written: R semantics say it wins.
own_mean <- local({
  mean <- function(x, ...) 42
  tribble(
    ~engine,               ~f,
    "dplyr",               \() summarise(d, m = mean(x), .by = g),
    "fastplyr",            \() f_summarise(d, m = mean(x), .by = g),
    "data.table (GForce)", \() dt[, .(m = mean(x)), by = g],
    "duckplyr (OUTPUT_ORDER)", keep_order(\() summarise(dk, m = mean(x), .by = g) |> collect())
  )
})

probes <- bind_rows(
  tribble(
    ~probe, ~engine, ~f,
    # 1. NA in a group: base R says mean(c(NA, 5)) is NA
    "mean, group 1 has an NA", "dplyr",                \() summarise(d, m = mean(x), .by = g),
    "mean, group 1 has an NA", "fastplyr",             \() f_summarise(d, m = mean(x), .by = g),
    "mean, group 1 has an NA", "collapse fmean",       \() fsummarise(fgroup_by(d, g), m = fmean(x)),
    "mean, group 1 has an NA", "collapse masked",      masked(\() d |> group_by(g) |> summarise(m = mean(x))),
    "mean, group 1 has an NA", "data.table (GForce)",  \() dt[, .(m = mean(x)), by = g],
    "mean, group 1 has an NA", "duckplyr",             \() summarise(dk, m = mean(x), .by = g) |> collect(),
    "mean, group 1 has an NA", "duckplyr (OUTPUT_ORDER)", keep_order(\() summarise(dk, m = mean(x), .by = g) |> collect()),
    # 2. .by keeps first-appearance order (3, 1, 2) in dplyr
    "group order with .by",    "dplyr",                \() summarise(d, n = n(), .by = g),
    "group order with .by",    "fastplyr",             \() f_summarise(d, n = n(), .by = g),
    "group order with .by",    "data.table",           \() dt[, .(n = .N), by = g],
    "group order with .by",    "duckplyr",             \() summarise(dk, n = n(), .by = g) |> collect(),
    "group order with .by",    "duckplyr (OUTPUT_ORDER)", keep_order(\() summarise(dk, n = n(), .by = g) |> collect()),
    # 3. dplyr: later expressions can use earlier results
    "m2 = m * 10 uses m",      "dplyr",                \() summarise(d, m = mean(x, na.rm = TRUE), m2 = m * 10, .by = g),
    "m2 = m * 10 uses m",      "fastplyr",             \() f_summarise(d, m = mean(x, na.rm = TRUE), m2 = m * 10, .by = g),
    "m2 = m * 10 uses m",      "data.table (GForce)",  \() dt[, .(m = mean(x, na.rm = TRUE)), by = g][, m2 := m * 10][],
    # 4. integer sum past .Machine$integer.max in group 3: type of the result?
    "int sum overflows",       "dplyr",                \() summarise(d, s = sum(i), .by = g),
    "int sum overflows",       "fastplyr",             \() f_summarise(d, s = sum(i), .by = g),
    "int sum overflows",       "collapse fsum",        \() fsummarise(fgroup_by(d, g), s = fsum(i)),
    "int sum overflows",       "data.table (GForce)",  \() dt[, .(s = sum(i)), by = g],
    "int sum overflows",       "duckplyr (OUTPUT_ORDER)", keep_order(\() summarise(dk, s = sum(i), .by = g) |> collect()),
    # 5. dplyr habit (.by) under collapse masking
    "summarise(.by = g)",      "dplyr",                \() summarise(d, m = mean(x, na.rm = TRUE), .by = g),
    "summarise(.by = g)",      "collapse masked",      masked(\() summarise(d, m = mean(x, na.rm = TRUE), .by = g))
  ),
  own_mean |> mutate(probe = "user's own mean() <- 42", .before = 1),
  # 6. plain data.frame, plain summarise(), after library(duckplyr). Result = group order of 5 runs
  tribble(
    ~probe, ~engine, ~f,
    "library(duckplyr), then plain df", "dplyr",              \() group_order_5x(d),
    "library(duckplyr), then plain df", "library(duckplyr)",  attached_duckplyr
  )
)

show <- function(r) {
  if (is.character(r)) return(paste(r, collapse = " | "))
  r <- as.data.frame(r)
  paste0("[", class(r[[ncol(r)]])[1], "] ",
         paste(names(r), map_chr(r, \(col) paste(col, collapse = ",")), sep = "=", collapse = "  "))
}

# Same as dplyr? Also checks "same rows, other order" so order-only differences stand out.
same <- function(o, ref, sorted = FALSE) {
  tidy <- \(z) as.data.frame(z) |> (\(z) if (sorted) arrange(z, across(everything())) else z)()
  isTRUE(all.equal(tidy(o), tidy(ref), check.attributes = FALSE))
}

res <- probes |>
  mutate(out = map(f, try_fn), result = map_chr(out, show)) |>
  mutate(same_as_dplyr = case_when(
    engine == "dplyr" ~ "(reference)",
    map_lgl(out, \(o) is.character(o) && any(grepl("^(ERROR|WARNING):", o))) ~ "no: error/warning",
    map_lgl(out, \(o) same(o, out[[1]])) ~ "yes",
    map_lgl(out, \(o) same(o, out[[1]], sorted = TRUE)) ~ "same rows, other order",
    .default = "NO: different values"
  ), .by = probe) |>
  select(probe, engine, same_as_dplyr, result) |>
  write_result("02-semantics")

res |> knitr::kable() |> print()

# Bonus: is count() output identical across engines at scale? (sorted by g, same types)
set.seed(1)
big <- data.frame(g = sample.int(1e5, 1e6, TRUE))
ref <- count(big, g)
tibble(
  engine = c("fastplyr f_count", "collapse fcount", "duckplyr count"),
  out = list(f_count(big, g), fcount(big, g), count(duckplyr::as_duckdb_tibble(big), g) |> collect())
) |>
  mutate(identical = map_lgl(out, \(o) same(o, ref)),
         same_after_sort = map_lgl(out, \(o) same(o, ref, sorted = TRUE)),
         n_type = map_chr(out, \(o) typeof(o[[ncol(o)]])),
         class = map_chr(out, \(o) class(o)[1])) |>
  select(-out) |>
  add_row(engine = "dplyr count (reference)", identical = TRUE, same_after_sort = TRUE, n_type = typeof(ref$n), class = class(ref)[1]) |>
  write_result("02-count-identical") |>
  knitr::kable() |>
  print()
