# Part 3: base mean() / median() on one vector. Where does the time go, could base R borrow,
# and what fast grouped tools does base R already have?
source("R/helpers.R")
suppressPackageStartupMessages(library(collapse))
set_collapse(nthreads = 1)

set.seed(1)
x <- rnorm(5e6) # even length, so median() needs the 2 middle values
half <- (length(x) + 1L) %/% 2L

# 1. Speed. "step:" rows are the steps median.default() takes, see body(median.default)
speed <- tribble(
  ~what,                                    ~f,
  "mean(x)",                                \() mean(x),
  "sum(x) / length(x)",                     \() sum(x) / length(x),
  "collapse::fmean(x)",                     \() fmean(x),
  "median(x)",                              \() median(x),
  "collapse::fmedian(x)",                   \() fmedian(x),
  "step: any(is.na(x))",                    \() any(is.na(x)),
  "step: anyNA(x) (same answer, no alloc)", \() anyNA(x),
  "step: sort(x, partial = half + 0:1)",    \() sort(x, partial = half + 0L:1L),
  "median(x) with anyNA() instead",         \() median_anyNA(x)
)

# median.default() with ONE change: any(is.na(x)) -> anyNA(x).
# anyNA() is an internal generic: for classed objects it falls back to any(is.na(x)),
# so behaviour is unchanged.
median_anyNA <- local({
  f <- stats:::median.default
  body(f) <- body(f) |> deparse() |> str_replace(fixed("any(is.na(x))"), "anyNA(x)") |>
    paste(collapse = "\n") |> str2lang()
  f
})
stopifnot(identical(median_anyNA(x), median(x)), is.na(median_anyNA(c(1, NA))))

speed_res <- speed |>
  mutate(t = map(f, \(f) time_fn(f, n = 7)),
         mem_MB = map_dbl(f, \(f) as.numeric(bench::bench_memory(f())$mem_alloc) / 1e6) |> round(1)) |>
  select(-f) |>
  unnest(t) |>
  mutate(time = fmt_sec(sec))

# 2. Accuracy: why mean() reads the data twice (2nd pass corrects rounding error).
#    a) rep(0.1, 1e7): answer is 0.1.  b) 1e8 + runif(1e7): reference = 1e8 + mean of the
#    centred values (small numbers, so rounding is negligible there).
y <- rep(0.1, 1e7)
z <- 1e8 + runif(1e7)
accuracy <- tribble(
  ~data,              ~truth,                ~v,
  "rep(0.1, 1e7)",    0.1,                   y,
  "1e8 + runif(1e7)", 1e8 + mean(z - 1e8),   z
) |>
  mutate(`mean()` = map_dbl(v, mean), `sum() / length()` = map_dbl(v, \(v) sum(v) / length(v)),
         `collapse::fmean()` = map_dbl(v, fmean)) |>
  select(-v) |>
  pivot_longer(-c(data, truth), names_to = "what", values_to = "value") |>
  mutate(error = format(value - truth, digits = 3), .keep = "unused")

# 3. Grouped, 1M groups: base R's own fast paths vs split-apply
g <- sample.int(1e6, length(x), TRUE)
grouped <- tribble(
  ~what,                                  ~f,
  "tapply(x, g, mean) (split-apply)",     \() tapply(x, g, mean),
  "rowsum(x, g) / tabulate(g) (base, C)", \() rowsum(x, g, reorder = FALSE)[, 1] / tabulate(g)[unique(g)],
  "collapse::fmean(x, g)",                \() fmean(x, g)
) |>
  mutate(t = map(f, time_fn)) |>
  select(-f) |>
  unnest(t) |>
  mutate(time = fmt_sec(sec))

bind_rows(
  speed_res |> mutate(part = "1 speed, 5M doubles"),
  accuracy |> mutate(part = "2 accuracy (error vs truth)"),
  grouped |> mutate(part = "3 grouped mean, 1M groups")
) |>
  relocate(part) |>
  write_result("03-base-mean-median")

list(speed_res, accuracy, grouped) |> walk(\(t) print(knitr::kable(t)))
