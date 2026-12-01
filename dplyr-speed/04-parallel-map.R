# Part 4: parallel map with purrr::in_parallel() (purrr >= 1.1.0, powered by mirai).
# NOT on by default: without mirai::daemons() it silently runs sequentially.
# Needs packages mirai AND carrier (purrr only Suggests them; carrier was missing here at first).
source("R/helpers.R")
library(mirai)

# availableCores() respects k8s / cgroup CPU limits (the Zone); detectCores() sees the whole node
cores   <- parallelly::availableCores()
workers <- max(1L, cores - 1L) # leave one core for the main R process
message("cores: ", cores, ", workers: ", workers)

time_list <- \(fs) fs |>
  imap(\(f, what) time_fn(f, n = 1) |> mutate(what = what, .before = 1)) |>
  list_rbind()

# ---- Example 1: the syntax --------------------------------------------------------
slow_square <- \(i) { Sys.sleep(0.5); i^2 }

ex1 <- time_list(list(
  "1 no daemons set: silently sequential" = \() map_dbl(1:6, in_parallel(\(i) slow_square(i), slow_square = slow_square)),
  "1 daemons(3) inside, cold start"       = \() {
    daemons(workers)
    on.exit(daemons(0))
    map_dbl(1:6, in_parallel(\(i) slow_square(i), slow_square = slow_square))
  }
))

# require_daemons(): error instead of a silent sequential run
no_daemon_check <- try_fn(\() { require_daemons(); "ran" })

# ---- Start workers ONCE, like at the top of a real script ---------------------------
# Loading packages on the workers up front means map() timings below are pure work.
startup <- time_list(list(
  "start workers + load dplyr/nanoparquet on them" = \() {
    daemons(workers)
    everywhere({ loadNamespace("dplyr"); loadNamespace("nanoparquet") })
  }
))

# ---- Example 2: ETL over many files (the usual win) --------------------------------
# 8 monthly files -> summarise each -> bind. Each worker reads its own file,
# so no data travels between processes, only the small results.
dir <- file.path(tempdir(), "months")
dir.create(dir, showWarnings = FALSE)
paths <- sprintf("%s/m%02d.parquet", dir, 1:8)
set.seed(1)
walk(paths, \(p) nanoparquet::write_parquet(
  tibble(region = sample(sprintf("r%02d", 1:50), 2e6, TRUE), y = rnorm(2e6), w = runif(2e6)), p))

# Self-contained: every package function has pkg::, so it runs the same on a worker
summarise_month <- function(path) {
  nanoparquet::read_parquet(path) |>
    dplyr::summarise(est = sum(y * w) / sum(w), n = dplyr::n(), .by = region) |>
    dplyr::mutate(file = basename(path))
}

ex2_f <- list(
  "2 files: sequential map()" = \() map(paths, summarise_month) |> list_rbind(),
  "2 files: in_parallel()"    = \() paths |>
    map(in_parallel(\(p) summarise_month(p), summarise_month = summarise_month)) |>
    list_rbind()
)

# ---- Example 3: replicate weights, and WHERE the data goes --------------------------
# 100 bootstrap weight columns; each replicate = weighted mean by region.
# Data passed through in_parallel(...) travels with the function: once PER ELEMENT.
# Data put IN .x (here: chunks of weight columns) is split, each worker gets only its part.
n <- 2e5
set.seed(2)
pop <- tibble(region = sample.int(50, n, TRUE), y = rnorm(n))
W   <- matrix(runif(n * 100, 0.5, 2), n, 100) # 160 MB: big on purpose

rep_est <- function(w, y, region) rowsum(y * w, region)[, 1] / rowsum(w, region)[, 1]
chunks  <- split(seq_len(ncol(W)), cut(seq_len(ncol(W)), workers, labels = FALSE)) |>
  map(\(j) W[, j, drop = FALSE])

ex3_f <- list(
  "3 reps: sequential"                            = \() map(seq_len(ncol(W)), \(b) rep_est(W[, b], pop$y, pop$region)),
  "3 reps: in_parallel, W passed in ... (bad)"    = \() map(seq_len(ncol(W)), in_parallel(
    \(b) rep_est(W[, b], y, region), rep_est = rep_est, W = W, y = pop$y, region = pop$region)),
  "3 reps: in_parallel, W chunked into .x (good)" = \() chunks |>
    map(in_parallel(\(Wc) lapply(seq_len(ncol(Wc)), \(b) rep_est(Wc[, b], y, region)),
                    rep_est = rep_est, y = pop$y, region = pop$region)) |>
    list_flatten() |>
    unname()
)

res <- bind_rows(ex1, startup, time_list(ex2_f), time_list(ex3_f)) |>
  mutate(time = fmt_sec(sec), workers = workers) |>
  write_result("04-parallel-map")

print(knitr::kable(res))
message("require_daemons() with no daemons: ", no_daemon_check)

# Same answers? (parallel must not change results)
stopifnot(
  isTRUE(all.equal(ex2_f[[1]](), ex2_f[[2]]())),
  isTRUE(all.equal(ex3_f[[1]](), ex3_f[[3]]()))
)
message("parallel results identical to sequential: yes")

daemons(0)
unlink(dir, recursive = TRUE)
