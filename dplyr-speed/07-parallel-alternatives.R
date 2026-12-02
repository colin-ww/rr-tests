# Part 7: easier ways to parallelise than purrr::in_parallel()?
# Same two jobs as 04: (a) 8 parquet files -> summarise each, (b) 100 replicate weights
# with a big matrix sitting in the session. Same 3 workers everywhere.
source("R/helpers.R")
suppressPackageStartupMessages({library(future); library(furrr); library(futurize); library(mirai)})

workers <- max(1L, parallelly::availableCores() - 1L)

# ---- data, as in 04 ------------------------------------------------------------------
dir <- file.path(tempdir(), "months")
dir.create(dir, showWarnings = FALSE)
paths <- sprintf("%s/m%02d.parquet", dir, 1:8)
set.seed(1)
walk(paths, \(p) nanoparquet::write_parquet(
  tibble(region = sample(sprintf("r%02d", 1:50), 2e6, TRUE), y = rnorm(2e6), w = runif(2e6)), p))

summarise_month <- function(path) {
  nanoparquet::read_parquet(path) |>
    dplyr::summarise(est = sum(y * w) / sum(w), n = dplyr::n(), .by = region) |>
    dplyr::mutate(file = basename(path))
}

n <- 2e5
set.seed(2)
pop <- tibble(region = sample.int(50, n, TRUE), y = rnorm(n))
W   <- matrix(runif(n * 100, 0.5, 2), n, 100) # 160 MB
rep_est <- function(w, y, region) rowsum(y * w, region)[, 1] / rowsum(w, region)[, 1]
reps <- seq_len(ncol(W))

# ---- the contenders ------------------------------------------------------------------
# furrr / futurize find globals (summarise_month, W, pop, rep_est) by themselves:
# no pkg:: rule, no passing helpers through in_parallel(...).
files <- list(
  "a files: sequential map()"          = \() map(paths, summarise_month) |> list_rbind(),
  "a files: purrr in_parallel()"       = \() map(paths, in_parallel(\(p) summarise_month(p), summarise_month = summarise_month)) |> list_rbind(),
  "a files: furrr future_map()"        = \() future_map(paths, summarise_month) |> list_rbind(),
  "a files: map() |> futurize()"       = \() map(paths, summarise_month) |> futurize() |> list_rbind(),
  # No R-level parallel map at all: DuckDB reads all files in one multi-threaded query
  "a files: duckplyr, one query"       = \() duckplyr::read_parquet_duckdb(paths, options = list(filename = TRUE)) |>
    summarise(est = sum(y * w) / sum(w), n = n(), .by = c(filename, region)) |>
    collect()
)
replicates <- list(
  "b reps: sequential map()"           = \() map(reps, \(b) rep_est(W[, b], pop$y, pop$region)),
  "b reps: purrr in_parallel(), W in ..." = \() map(reps, in_parallel(\(b) rep_est(W[, b], y, region),
                                                    rep_est = rep_est, W = W, y = pop$y, region = pop$region)),
  "b reps: furrr future_map(), W global" = \() future_map(reps, \(b) rep_est(W[, b], pop$y, pop$region)),
  "b reps: map() |> futurize(), W global" = \() map(reps, \(b) rep_est(W[, b], pop$y, pop$region)) |> futurize()
)

# Workers start once, before timing (same treatment for every contender)
daemons(workers)
everywhere({ loadNamespace("dplyr"); loadNamespace("nanoparquet") })
plan(multisession, workers = workers)
invisible(future_map(seq_len(workers), \(i) { loadNamespace("dplyr"); loadNamespace("nanoparquet") }))
invisible(duckplyr::db_exec(paste("SET threads TO", workers)))

res <- c(files, replicates) |>
  imap(\(f, what) time_fn(f, n = 1) |> mutate(what = what, .before = 1)) |>
  list_rbind() |>
  mutate(time = fmt_sec(sec), workers = workers) |>
  write_result("07-parallel-alternatives")

print(knitr::kable(res))

# Same answers?
ref_files <- files[[1]]() |> arrange(file, region)
duck <- files[[5]]() |>
  mutate(file = basename(filename), n = as.integer(n)) |>
  select(region, est, n, file) |>
  arrange(file, region)
stopifnot(
  isTRUE(all.equal(ref_files, files[[3]]() |> arrange(file, region))),
  isTRUE(all.equal(ref_files, files[[4]]() |> arrange(file, region))),
  isTRUE(all.equal(as.data.frame(ref_files), as.data.frame(duck), check.attributes = FALSE)),
  isTRUE(all.equal(replicates[[1]](), replicates[[3]]())),
  isTRUE(all.equal(replicates[[1]](), replicates[[4]]()))
)
message("all parallel results equal the sequential ones")

plan(sequential)
daemons(0)
unlink(dir, recursive = TRUE)
