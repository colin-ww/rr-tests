# Part 5: could count() / add_count() skip the per-group R call, and would that break anything?
#
# dplyr's own code (dplyr 1.2.1):
#   count()     = group_by(x, ...) |> tally()
#   tally()     = summarise(x, n = dplyr::n())      <- dplyr writes this expression, not you
#   add_count() = group_by(x, ...) |> add_tally()   = mutate(n = dplyr::n())
# All the user-facing parts (count(a, b), count(a == b), pick(any_of(...)), .drop) live in
# group_by(), which is already vctrs/C. Only the n() step loops over groups in R.
# The prototypes below keep group_by() as is and replace ONLY that step.
# Upstream: tidyverse/dplyr#6806 (open, by a maintainer, 2023: "count() and add_count() could be
# much faster", proposes vctrs::vec_count()); PR #6860 (a count() shortcut, closed 2025 in favour
# of #6806).
source("R/helpers.R")

# Same arguments as dplyr::count() minus wt (wt can be an expression like x / sum(x),
# which must stay per group: fall back to dplyr for it).
count_fast <- function(x, ..., wt = NULL, sort = FALSE, name = NULL, .drop = group_by_drop_default(x)) {
  if (!rlang::quo_is_null(rlang::enquo(wt))) return(count(x, ..., wt = {{ wt }}, sort = sort, name = name, .drop = .drop))
  out  <- if (...length()) group_by(x, ..., .add = TRUE, .drop = .drop) else x
  name <- dplyr:::check_n_name(name, group_vars(out))
  res  <- group_data(out)                 # one row per group: keys + .rows (row positions)
  res[[name]] <- vctrs::list_sizes(res$.rows) # the count, in C, no per-group R call
  # (not lengths(): on vctrs' list_of class it dispatches per element, ~15x slower; see bottom)
  res$.rows <- NULL
  if (sort) res <- arrange(res, desc(.data[[name]]))
  dplyr:::dplyr_reconstruct(res, x)       # same class / groups as count() returns
}

add_count_fast <- function(x, ..., wt = NULL, sort = FALSE, name = NULL) {
  if (!rlang::quo_is_null(rlang::enquo(wt))) return(add_count(x, ..., wt = {{ wt }}, sort = sort, name = name))
  out  <- if (...length()) group_by(x, ..., .add = TRUE) else x # adds computed cols, like add_count()
  name <- dplyr:::check_n_name(name, tbl_vars(out))
  n    <- vctrs::list_sizes(group_rows(out))[group_indices(out)] # each row gets its group's size
  res  <- dplyr:::dplyr_col_modify(out, set_names(list(n), name))
  if (sort) res <- arrange(res, desc(.data[[name]]))
  dplyr:::dplyr_reconstruct(res, x)       # back to x's groups, like add_count()
}

# ---- Does it break? Every case compared with identical() to dplyr ----------------------
set.seed(1)
df <- tibble(
  a = sample(c(letters[1:3], NA), 200, TRUE),
  b = sample(1:4, 200, TRUE),
  f = factor(sample(c("x", "y"), 200, TRUE), levels = c("x", "y", "z")), # "z" never occurs
  w = runif(200)
)
keep <- c("a", "b")

cases <- tribble(
  ~case,                                   ~ref,                                                  ~fast,
  "count(df)",                             \() count(df),                                         \() count_fast(df),
  "count(df, a)",                          \() count(df, a),                                      \() count_fast(df, a),
  "count(df, a, b)",                       \() count(df, a, b),                                   \() count_fast(df, a, b),
  "count(df, a == 'a')  computed column",  \() count(df, a == "a"),                               \() count_fast(df, a == "a"),
  "count(df, big = b > 2, a)",             \() count(df, big = b > 2, a),                         \() count_fast(df, big = b > 2, a),
  "count(df, pick(any_of(keep)))",         \() count(df, pick(any_of(keep))),                     \() count_fast(df, pick(any_of(keep))),
  "count(df, across(starts_with('a')))",   \() count(df, across(starts_with("a"))),               \() count_fast(df, across(starts_with("a"))),
  "count(df, f)  factor, empty level",     \() count(df, f),                                      \() count_fast(df, f),
  "count(df, f, .drop = FALSE)",           \() count(df, f, .drop = FALSE),                       \() count_fast(df, f, .drop = FALSE),
  "count(df, a, sort = TRUE, name = 'k')", \() count(df, a, sort = TRUE, name = "k"),             \() count_fast(df, a, sort = TRUE, name = "k"),
  "count(df, a, wt = w)  (falls back)",    \() count(df, a, wt = w),                              \() count_fast(df, a, wt = w),
  "grouped df: group_by(a) |> count(b)",   \() df |> group_by(a) |> count(b),                     \() df |> group_by(a) |> count_fast(b),
  "plain data.frame in",                   \() count(as.data.frame(df), a),                       \() count_fast(as.data.frame(df), a),
  "0-row input",                           \() count(df[0, ], a),                                 \() count_fast(df[0, ], a),
  "add_count(df, a, b)",                   \() add_count(df, a, b),                               \() add_count_fast(df, a, b),
  "add_count(df, a == 'a', name = 'k')",   \() add_count(df, a == "a", name = "k"),               \() add_count_fast(df, a == "a", name = "k"),
  "grouped: group_by(a) |> add_count(b)",  \() df |> group_by(a) |> add_count(b),                 \() df |> group_by(a) |> add_count_fast(b)
)

checks <- cases |>
  mutate(identical = map2_lgl(ref, fast, \(r, f) identical(r(), f()))) |>
  select(case, identical) |>
  write_result("05-count-identical")

print(knitr::kable(checks))

# ---- Speed: 5M rows, 1M groups ---------------------------------------------------------
n <- 5e6
big <- data.frame(g = sample.int(1e6, n, TRUE), h = sample.int(3, n, TRUE))
gb  <- group_by(big, g)

speed <- tribble(
  ~what,                                ~f,
  "count(big, g)",                      \() count(big, g),
  "count_fast(big, g)",                 \() count_fast(big, g),
  "group_by(big, g) alone",             \() group_by(big, g),
  "count(big, g, h)",                   \() count(big, g, h),
  "count_fast(big, g, h)",              \() count_fast(big, g, h),
  "add_count(big, g)",                  \() add_count(big, g),
  "add_count_fast(big, g)",             \() add_count_fast(big, g),
  # Other "dplyr-owned" helpers when YOU write them per group: still one R call per group
  "summarise(n = n(), .by = g)",        \() summarise(big, n = n(), .by = g),
  "summarise(nd = n_distinct(h), .by = g)", \() summarise(big, nd = n_distinct(h), .by = g),
  "mutate(r = row_number(), .by = g)",  \() mutate(big, r = row_number(), .by = g),
  "mutate(id = cur_group_id(), .by = g)", \() mutate(big, id = cur_group_id(), .by = g),
  "mutate(id = consecutive_id(h))  ungrouped", \() mutate(big, id = consecutive_id(h)),
  # ...and the one-call equivalents
  "collapse::fndistinct(h, g)",         \() collapse::fndistinct(big$h, big$g),
  "data.table::rowid(g)",               \() data.table::rowid(big$g),
  "vctrs::vec_group_id(g)",             \() vctrs::vec_group_id(big$g),
  # Side find: group_size() is lengths() on a vctrs list_of, which dispatches per element
  "group_size(gb)  (dplyr)",            \() group_size(gb),
  "vctrs::list_sizes(group_rows(gb))",  \() vctrs::list_sizes(group_rows(gb))
) |>
  mutate(t = map(f, time_fn)) |>
  select(-f) |>
  unnest(t) |>
  mutate(time = fmt_sec(sec)) |>
  write_result("05-count-speed")

print(knitr::kable(speed))
