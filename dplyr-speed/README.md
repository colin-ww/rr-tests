# dplyr speed: why it's slow, what's fast, and what speed costs

This came out of a chat on 2026-12-01 about whether dplyr and base R are slow, and why they don't borrow from collapse or data.table. Every number below comes from a script in this folder; re-run one with `Rscript 01-grouped-speed.R` from inside `dplyr-speed/`. The few claims that come from docs or NEWS files say so. Versions are in [results/versions.md](results/versions.md): R 4.6.2, a 4-core cloud container. All speed tests pin every engine to **1 thread**, so the comparison is between algorithms, not core counts.

| script | what it answers | results |
|---|---|---|
| [01-grouped-speed.R](01-grouped-speed.R) | grouped mean, median and count with 10, 1k and 1M groups, across dplyr, fastplyr, collapse, data.table and duckplyr | [csv](results/01-grouped-speed.csv) |
| [02-semantics.R](02-semantics.R) | where the fast paths give a **different answer** from dplyr | [csv](results/02-semantics.csv), [count](results/02-count-identical.csv) |
| [03-base-mean-median.R](03-base-mean-median.R) | why base `mean()`/`median()` are slower, the accuracy trade-off, base R's own fast paths | [csv](results/03-base-mean-median.csv) |
| [04-parallel-map.R](04-parallel-map.R) | `purrr::in_parallel()` examples and timings | [csv](results/04-parallel-map.csv) |
| [05-count-fast-path.R](05-count-fast-path.R) | a fast `count()`/`add_count()` prototype: does it break any `count()` usage? | [identical](results/05-count-identical.csv), [speed](results/05-count-speed.csv) |
| [06-tools-compare.R](06-tools-compare.R) | the same tasks in dplyr, collapse, the "manip" mask, fastplyr, dtplyr and duckplyr: syntax, tidyselect, answers | [csv](results/06-tools-compare.csv), [dtplyr speed](results/06-dtplyr-speed.csv) |
| [07-parallel-alternatives.R](07-parallel-alternatives.R) | furrr, futurize and duckplyr vs `purrr::in_parallel()` | [csv](results/07-parallel-alternatives.csv) |

## Short version

- **dplyr is only slow with many groups.** With 10 or 1,000 groups everything finishes in under 0.3 s. With 1M groups, dplyr is 47x slower than the fastest engine for `mean`, 86x for `median` and 70x for `count`.
- **The cause is not slow C code.** dplyr runs your R expression once per group, so 1M groups means 1M R calls. The fast engines recognise `mean(x)` and run one C loop over all groups instead. That trick was called "hybrid evaluation" in dplyr; data.table calls its version GForce.
- **Every fast path bends R's rules somewhere.** That is the real reason dplyr dropped hybrid evaluation, and the probes in 02 show exactly where each engine bends.
- **duckplyr (with `DUCKPLYR_OUTPUT_ORDER=TRUE`) matched dplyr on every probe**, and is 15 to 25 times faster at 1M groups on one thread. Don't call `library(duckplyr)` in shared code, though: it silently takes over dplyr verbs for every data frame (see [traps](#traps-found-along-the-way)).

## Answers, round 2

| you asked | short answer | details |
|---|---|---|
| So the strategy is: dplyr is bulletproof, with no type issues; if I want speed, I accept the downsides and use a backend? | **Mostly yes.** dplyr promises that your expression runs as ordinary R in each group, so R's rules always hold: NA handling, types, your own functions, later columns using earlier ones. Two nuances. (1) Backends differ a lot in how much they bend: duckplyr falls back to real dplyr whenever it can't translate something, so only row order differed, and an env var fixes that. collapse and fastplyr change the results themselves. (2) dplyr isn't frozen either: 1.1.0 switched `arrange()` to C-locale sorting, a deliberate behaviour change "inspired by data.table's `forder()`" for speed and reproducibility. | [02](#2-where-fast-paths-give-a-different-answer) |
| Why "manip"? | It's one of collapse's keyword groups for `set_collapse(mask = ...)`. `"manip"` makes the data-manipulation verbs (`fsummarise`, `fmutate`, `fgroup_by`, `fselect`, `fsubset` …) answer to their dplyr names. But **the verb is not where the speed comes from**: collapse's own verb with base `mean()` still takes 4.2 s at 1M groups, against 0.19 s with `fmean()` (table 01). You also need `"fast-stat-fun"` (so `mean` becomes `fmean`), and then NA handling changes for the whole session. Worse, `summarise(.by = g)` under the mask silently returns a wrong, ungrouped result (probe 5). **I'd skip masking** in shared code: call `fastplyr::f_*` or `collapse::f*` explicitly where it's hot. | [mask keywords](#collapse-mask-keywords) |
| How is fastplyr different from collapse? Does it mask automatically? | **No masking**: you call `f_summarise()`, `f_count()` and so on yourself. fastplyr is a *tidyverse-style front end* (tidyselect, `.by`, `across()`, tibbles in and out) built on collapse and cheapr. Inside `f_summarise()` it rewrites `mean()`, `median()`, `sum()`, `n()` and others to collapse's grouped C versions. That's hybrid evaluation again, and it brings the old trade-offs back (probes 1–4). collapse is the engine with its own API (`fmean(x, g)`, `fsummarise()`). | [fastplyr vs collapse](#fastplyr-vs-collapse) |
| Could base `median()`/`mean()` improve using collapse ideas? Can I open a PR or issue on base R's GitHub? | **`mean()`: no.** It is slower on purpose: it reads the data twice to correct rounding error. Its error was 0, against 7e-07 for `fmean()` on `1e8 + runif(1e7)`. **`median()`: one small, safe win.** Replacing `any(is.na(x))` with `anyNA(x)` makes it 15% faster and allocates 20 MB less on 5M values, with identical results. A quickselect in C (what `fmedian` does) would be around 1.7x faster. **Not GitHub:** R takes bugs and patches through its Bugzilla (account by email) and the r-devel mailing list. | [base R](#3-base-mean-and-median) |
| Show me parallel map code | Below, and in [04-parallel-map.R](04-parallel-map.R). It's **not on by default**, and the biggest trap is where your data goes. | [parallel map](#4-parallel-map-purrrin_parallel) |
| Expand on "the tidyverse team removed a fast path on purpose". Is that the hybrid evaluation below? | Yes, same thing. | [hybrid evaluation](#hybrid-evaluation-the-fast-path-dplyr-removed) |

## Answers, round 3

| you asked | short answer | details |
|---|---|---|
| Which of count and friends run no user code (`n()`, `sum`, `n_distinct`, `add_count`, `consecutive_id` …)? Are there dplyr issues or PRs? | **Only the counting verbs:** `count()`, `tally()`, `add_count()` and `add_tally()` without `wt`. dplyr writes the `dplyr::n()` expression itself, so nobody can mask it. Once **you** write `n()`, `n_distinct(x)`, `row_number()` or `cur_group_id()` inside `summarise()`/`mutate()`, they run once per group (6 to 11 s at 1M groups). Speeding those up means recognising the call: a mini hybrid evaluation, safer than for `mean()` because they're dplyr's own functions. `sum()` is base R, so it's full hybrid territory. `consecutive_id()` is already one vctrs call (12 ms) unless you use it per group. **Upstream:** a maintainer opened [dplyr#6806](https://github.com/tidyverse/dplyr/issues/6806) in 2023, "`count()` and `add_count()` could be much faster". It's still open, has no PR, and proposes building on `vctrs::vec_count()`. [#6860](https://github.com/tidyverse/dplyr/pull/6860) (a `count()` shortcut, up to 3x) was closed in Nov 2025 with "I think I'd eventually like something like #6806 instead". | [5](#5-a-fast-count-would-it-break-anything) |
| Would a vctrs path break `count(var1, var2)`, tidyselect, `any_of()` or `count(var1 == var2)`? | **No.** All of that happens in `group_by()`, which the fast path keeps. Only the per-group `n()` step is replaced. **17 of 17 cases came out `identical()` to dplyr:** computed columns, `pick(any_of())`, `across(starts_with())`, empty factor levels with `.drop = FALSE`, `sort`/`name`, grouped input, plain `data.frame`, 0 rows, and `add_count()`. The one exception is `wt`, which has to stay on the slow path because `wt = x / sum(x)` gives a different answer per group than on the whole column. The prototype is 16 to 24 times faster. | [5](#5-a-fast-count-would-it-break-anything) |
| What's the difference between collapse, fastplyr, dtplyr and the manip mask? tidyselect? Mask vs `base::mean()`? | See the table and examples. Short version: **dtplyr translates** your dplyr code into data.table code. **The manip mask replaces** dplyr's verbs with collapse's own ones under the same names. **fastplyr is its own `f_*` verbs**, built on collapse. tidyselect helpers (`starts_with()`, `any_of()`) **fail in collapse and under the mask**, and work in fastplyr, dtplyr and duckplyr. dtplyr doesn't accept `where()`. **Mask trap:** with `"fast-stat-fun"` on, even real `dplyr::summarise(m = mean(x))` picks up collapse's `mean` and silently drops NAs, while staying just as slow. `base::mean()` bypasses the mask. | [6](#6-collapse-vs-fastplyr-vs-dtplyr-vs-the-manip-mask) |
| Has anyone filed an issue about `median()`? | Not that I found; I searched the web, not Bugzilla itself. The idea is from 2006: [Henrik Bengtsson on r-devel](https://stat.ethz.ch/pipermail/r-devel/2006-April/037202.html) proposed a fast `has.na()` to replace `any(is.na(x))` in `median()`. That became `anyNA()` in **R 3.1.0** (NEWS: "a version of any(is.na(.)) which is fast"). R Core (Duncan Murdoch) wanted `anyNA(x)` to always equal `any(is.na(x))`, and it does. But `median.default()` in R 4.6.2 still calls `any(is.na(x))`, so the patch would just finish a 2006 job. | [3](#3-base-mean-and-median) |
| What does "manip" stand for? Like dtplyr? | **Data manipulation.** It's collapse's label for its group of verb functions (`fselect`, `fsummarise` …). It isn't related to dtplyr: dtplyr is a separate tidyverse package that translates dplyr code to data.table code. | [6](#6-collapse-vs-fastplyr-vs-dtplyr-vs-the-manip-mask) |
| Is `purrr::in_parallel()` only worth the complexity if the job is really slow? Are furrr, futurize, duckplyr or dtplyr easier? | **Yes**, only for steps that take seconds or more per element. **furrr and futurize are easier:** they find helpers and globals on their own (no `pkg::` rule, no passing things through `...`), and they send a big object **once per worker, not once per element**: 0.9 s vs 17.5 s with a 160 MB matrix. **For many files, duckplyr is fastest:** no map at all, DuckDB reads all 8 files in one multi-threaded query (0.18 s vs 1.0 s sequential, 0.64–0.77 s for any parallel map). dtplyr isn't a parallel map, but data.table uses threads inside its fast operations. | [7](#7-easier-parallel-furrr-futurize-duckplyr) |
| Explain `as_duckdb_tibble()` | It wraps a data frame so that dplyr verbs on it run in DuckDB. The data stays in R. See [below](#as_duckdb_tibble-in-plain-words). | – |

## Hybrid evaluation: the fast path dplyr removed

**What it was.** Up to dplyr 0.8 (2019), `summarise()` inspected your expressions before running them. If one was a "known" call on a column, such as `mean(x)`, `sum(x)`, `n()`, `first(x)`, `min_rank(x)` or `ntile(x)`, dplyr skipped R entirely and ran its own C++ (Rcpp) version for all groups. data.table's GForce and fastplyr's "optimisations" are the same idea.

**Why it was removed.** To be correct, the C++ copy has to reproduce R's behaviour for every function, argument, type, NA rule and edge case, and also notice when `mean` isn't base R's `mean`. The 0.8.0 redesign notes say hybrid evaluation "is sometimes too eager, and generally cannot faithfully mimic standard R evaluation" ([design doc](https://rdrr.io/github/olascodgreat/samife/f/vignettes/future/dplyr_0.8.0_new_hybrid.Rmd)). dplyr's own NEWS file shows years of the resulting bugs, quoted from the installed `NEWS.md`:

- 0.4.3: "Hybrid evaluation does not take place for objects with a class"
- 0.7.0: "Fixed segmentation faults in hybrid evaluation of `first()`, `last()` …"; "`min_rank("string")` no longer segfaults in hybrid evaluation"; "hybrid `min()` and `max()` now always return a `numeric`"
- 0.7.5: "Hybrid functions can now be masked by regular R functions to turn off hybrid evaluation". So before that, **your own `mean()` was ignored**.
- 0.8.0: "Hybrid evaluation has been completely redesigned for better performance and stability"
- 0.8.1: "Fixed integer overflow in hybrid `ntile()`"; "hybrid `min()` and `max()` cast to integer when possible"
- 0.8.2: "hybrid rank functions correctly handle NA"; "`first()`, `last()` and `nth()` hybrid version handles factors"

dplyr 1.0.0 (2020) rebuilt every verb on vctrs: "radically simplifies the implementation, and makes all dplyr verbs more consistent", and "dplyr dropped its two heaviest dependencies: Rcpp and BH". The pre-release post warned of "some performance decreases" ([blog](https://www.tidyverse.org/blog/2020/03/dplyr-1-0-0-is-coming-soon)). Today dplyr 1.2.1's compiled code has zero hybrid symbols (`nm -D dplyr.so | grep -ci hybrid` gives 0).

**What it costs today** (table 01, 1M groups): dplyr's mean takes 8.8 s. data.table with GForce turned off takes 4.6 s, and with GForce on 0.38 s. So about 12x of the gap is the hybrid trick, and dplyr's per-group overhead is roughly 2x data.table's.

**What hybrid evaluation still breaks today** (probes in 02, run on current versions):

- data.table GForce **ignores your own `mean()`** (probe "user's own mean"), which is exactly the dplyr 0.7.5 bug.
- fastplyr's optimised `mean()` **drops NAs** that dplyr keeps (probe 1), and **later expressions can't use earlier ones**: `m2 = m * 10` errors (probe 3). fastplyr's docs say the latter; the NA part isn't in `?f_summarise`.
- Integer sums past 2^31 come back three different ways: dplyr/base gives a double, collapse/fastplyr error, data.table warns and coerces (probe 4).

**My take.** Removing it was a defensible call for a package with thousands of reverse dependencies. The exception is `count()`, `add_count()` and `tally()`: they evaluate no user code (the "expression" is always `n()`), so none of the risks above apply, and a vctrs C path gives identical output. In table 01, `vctrs::vec_count` and `tabulate(vec_group_id)` take 0.17–0.27 s, against 7.6 s for `count()`. That's the upstream idea worth filing (see the [janitor fork](https://github.com/colin-ww/fork--janitor) `get_dupes()` work, which hit the same wall).

## 1. Grouped speed

5M rows, 1 thread each. Each cell gives the time and how many times slower it is than the fastest in that column.

| task | engine | 10 groups | 1,000 groups | 1,000,000 groups |
|:--|:--|:--|:--|:--|
| mean | dplyr | 166 ms (2.6x) | 160 ms (1.8x) | **8.77 s (46.9x)** |
| mean | fastplyr | 64 ms (1x) | 90 ms (1x) | 209 ms (1.1x) |
| mean | collapse (`fmean`) | 64 ms (1x) | 90 ms (1x) | 187 ms (1x) |
| mean | collapse verb + base `mean` | 106 ms (1.7x) | 126 ms (1.4x) | 4.16 s (22.3x) |
| mean | data.table (GForce) | 175 ms (2.7x) | 150 ms (1.7x) | 377 ms (2x) |
| mean | data.table (GForce off) | 90 ms (1.4x) | 107 ms (1.2x) | 4.57 s (24.5x) |
| mean | duckplyr | 91 ms (1.4x) | 97 ms (1.1x) | 417 ms (2.2x) |
| mean | duckplyr (`OUTPUT_ORDER`) | 121 ms (1.9x) | 126 ms (1.4x) | 609 ms (3.3x) |
| median | dplyr | 271 ms (2x) | 280 ms (1.6x) | **25.61 s (86.5x)** |
| median | fastplyr | 153 ms (1.1x) | 178 ms (1x) | 342 ms (1.2x) |
| median | collapse (`fmedian`) | 138 ms (1x) | 174 ms (1x) | 296 ms (1x) |
| median | collapse verb + base `median` | 226 ms (1.6x) | 266 ms (1.5x) | 21.49 s (72.6x) |
| median | data.table (GForce) | 214 ms (1.6x) | 269 ms (1.5x) | 532 ms (1.8x) |
| median | data.table (GForce off) | 205 ms (1.5x) | 209 ms (1.2x) | 20.02 s (67.6x) |
| median | duckplyr | 254 ms (1.8x) | 296 ms (1.7x) | 1.28 s (4.3x) |
| count | dplyr | 49 ms (1.8x) | 55 ms (3.1x) | **7.64 s (70.1x)** |
| count | fastplyr | 58 ms (2.1x) | 90 ms (5x) | 154 ms (1.4x) |
| count | collapse (`fcount`) | 28 ms (1x) | 18 ms (1x) | 109 ms (1x) |
| count | data.table (`.N`) | 123 ms (4.4x) | 127 ms (7.1x) | 341 ms (3.1x) |
| count | duckplyr | 54 ms (1.9x) | 58 ms (3.2x) | 312 ms (2.9x) |
| count | `vctrs::vec_count` | 72 ms (2.6x) | 76 ms (4.2x) | 268 ms (2.5x) |
| count | base `tabulate(vec_group_id)` | 76 ms (2.7x) | 62 ms (3.4x) | 167 ms (1.5x) |

How to read it:

- Up to about 1k groups, nothing here matters for a monthly production run.
- "collapse verb + base mean" and "GForce off" show that **the per-group R call is the cost**, not the verb or the grouping.
- duckplyr normally uses every core. These numbers are 1 thread, so on a multi-core pod it will do better.

## 2. Where fast paths give a different answer

Tiny data, so every difference is visible: `g = 3,1,3,2,1`, `x = 1,NA,3,4,5`. "Other order" means the same rows in a different order.

| probe | dplyr (reference) | different from dplyr | same as dplyr |
|:--|:--|:--|:--|
| 1. `mean(x)`, group 1 has an NA | g=3,1,2, m=2,**NA**,4 | **fastplyr, collapse, collapse masked: m=5 (NA silently dropped)**; duckplyr: other order | data.table, duckplyr (`OUTPUT_ORDER`) |
| 2. group order with `.by` | 3,1,2 (first appearance) | fastplyr 1,2,3 (sorted by default); duckplyr: order **changes from run to run** | data.table, duckplyr (`OUTPUT_ORDER`) |
| 3. `m2 = m * 10` uses `m` | works | **fastplyr: `object 'm' not found`** | data.table |
| 4. integer sum past 2^31 | double 2147483648 | fastplyr, collapse: error; data.table: warning, coerces to double | duckplyr (`OUTPUT_ORDER`) |
| 5. `summarise(.by = g)` under collapse mask | grouped means | **collapse masked: ungrouped mean 3.25 on all 5 rows, plus a column named `.by`. No error.** | – |
| 6. your own `mean <- function(x, ...) 42` | 42 | **data.table GForce ignores it** (real means); fastplyr: 42 but other order | duckplyr (`OUTPUT_ORDER`) |
| 7. plain data frame after `library(duckplyr)` | 3,1,2 every time | **group order changes between runs**: `library()` re-routed dplyr itself | – |

`count()` at 1e5 groups: fastplyr, collapse and duckplyr give the same values and types (integer `n`). collapse's `fcount()` defaults to `sort = FALSE` (first-appearance order), while `count()` sorts ([csv](results/02-count-identical.csv)).

## 3. Base mean and median

One vector, 5M doubles:

| what | time | memory |
|:--|--:|--:|
| `mean(x)` | 20 ms | 0 |
| `sum(x) / length(x)` | 9 ms | 0 |
| `collapse::fmean(x)` | 5 ms | 0 |
| `median(x)` | 109 ms | 80 MB |
| `collapse::fmedian(x)` | 66 ms | 0 |
| step inside `median()`: `any(is.na(x))` | 18 ms | 20 MB |
| same answer: `anyNA(x)` | 6 ms | 0 |
| step inside `median()`: `sort(x, partial = …)` | 88 ms | 60 MB |
| **`median()` with only `anyNA()` swapped in** | **93 ms** | **60 MB** |

Accuracy (error against the true mean):

| data | `mean()` | `sum() / length()` | `fmean()` |
|:--|--:|--:|--:|
| `rep(0.1, 1e7)` | 0 | 8.7e-15 | 4.0e-12 |
| `1e8 + runif(1e7)` | 0 | 0 | 6.9e-07 |

What this means for base R:

- **`mean()`** reads the data twice so the second pass can correct rounding error, and that's why it's 4x slower than `fmean()`. R Core won't trade that away, and they'd be right to for survey totals.
- **`median()`**: swapping in `anyNA()` (which falls back to `any(is.na(x))` for classed objects) is a small, safe patch. The bigger win would be a C quickselect replacing `sort(partial =)`, which is slower on its own than the whole of `fmedian()`.
- **How to propose a change to R:**
  - R doesn't take GitHub PRs or issues. The GitHub copies of the source are read-only mirrors.
  - Ask for a [Bugzilla](https://bugs.r-project.org) account by emailing `bug-report-request@r-project.org` from the address you want as your login. Then file a wishlist item with a patch made against R-devel.
  - Or float the idea on the r-devel mailing list first.
  - The R Contributors Slack has a `#patches-for-review` channel for getting feedback before you submit.
  - Steps are in the [R Development Guide](https://contributor.r-project.org/rdevguide/chapters/lifecycle_of_a_patch.html). Before filing, search Bugzilla and the r-devel archive in case someone already suggested `anyNA` there; I didn't check.

**Grouped, in base R:** split-apply is slow, but base R has C paths if you know them (1M groups):

| what | time |
|:--|--:|
| `tapply(x, g, mean)` | 6.12 s |
| `rowsum(x, g) / tabulate(g)` | 714 ms |
| `collapse::fmean(x, g)` | 192 ms |

## 4. Parallel map: `purrr::in_parallel()`

purrr ≥ 1.1.0, powered by mirai. You need the **mirai and carrier** packages; purrr only lists them as Suggests, and carrier was missing here at first.

```r
library(purrr)
library(mirai)

# Once, at the top of the script. availableCores() respects the pod's CPU limit;
# parallel::detectCores() sees the whole node.
daemons(parallelly::availableCores() - 1)
everywhere({ loadNamespace("dplyr"); loadNamespace("nanoparquet") }) # optional warm-up

# The function must be self-contained: pkg:: on every package function...
summarise_month <- function(path) {
  nanoparquet::read_parquet(path) |>
    dplyr::summarise(est = sum(y * w) / sum(w), n = dplyr::n(), .by = region)
}

# ...and anything it uses from your session is named in in_parallel(...)
res <- paths |>
  map(in_parallel(\(p) summarise_month(p), summarise_month = summarise_month)) |>
  list_rbind()

daemons(0) # stop the workers
```

Timings (3 workers):

| what | time |
|:--|--:|
| 6 × `Sys.sleep(0.5)`, **no daemons set: silently sequential** | 3.01 s |
| same, `daemons(3)` started inside (cold) | 1.44 s |
| starting 3 workers + loading dplyr/nanoparquet on them | 253 ms |
| 8 parquet files × 2M rows: sequential `map()` | 1.47 s |
| 8 parquet files × 2M rows: `in_parallel()` | 703 ms |
| 100 replicate weights: sequential | 792 ms |
| 100 replicate weights: **160 MB matrix passed through `...`** | **21.95 s** |
| 100 replicate weights: matrix **split into chunks as `.x`** | 575 ms |

Rules:

1. **Without `daemons()` it runs sequentially, with no warning.** Put `mirai::require_daemons()` before the map if you want an error instead.
2. **Anything passed through `in_parallel(...)` is sent with every element.** In the bad case above, 160 MB went to the workers 100 times. Put big data in `.x`, split into one chunk per worker, or have each worker read its own file.
3. **Start workers once per session.** Starting them takes about 0.25 to 0.4 s, which ruins short jobs.
4. Parallel only pays off when each element takes at least about 1 ms (purrr's docs say 100 µs to 1 ms). Reading and cleaning one file per element is the sweet spot.
5. Results were checked to be identical to the sequential versions.

## 5. A fast count(): would it break anything?

dplyr's own code: `count()` is `group_by(x, ...)` followed by `tally()`, and `tally()` is `summarise(x, n = dplyr::n())`. `add_count()` is the same with `mutate()`. Everything you pass to `count()` is handled by `group_by()`, which is already fast vctrs code. The prototype in [05](05-count-fast-path.R) keeps `group_by()` and only replaces the `n()` step with `vctrs::list_sizes(group_rows(...))`.

The edge cases are in [05-count-identical.csv](results/05-count-identical.csv): all 17 are `identical()` to dplyr.

5M rows, 1M groups:

| what | time |
|:--|--:|
| `count(big, g)` | 6.55 s |
| `count_fast(big, g)` | **273 ms** |
| `group_by(big, g)` alone | 157 ms |
| `count(big, g, h)` | 15.58 s |
| `count_fast(big, g, h)` | **991 ms** |
| `add_count(big, g)` | 7.39 s |
| `add_count_fast(big, g)` | **405 ms** |
| `summarise(n = n(), .by = g)` (you wrote `n()`) | 6.18 s |
| `summarise(nd = n_distinct(h), .by = g)` | 11.02 s |
| `mutate(r = row_number(), .by = g)` | 8.29 s |
| `mutate(id = cur_group_id(), .by = g)` | 6.81 s |
| `mutate(id = consecutive_id(h))`, ungrouped | 12 ms |
| one-call equivalents: `collapse::fndistinct(h, g)` / `data.table::rowid(g)` / `vctrs::vec_group_id(g)` | 284 / 118 / 136 ms |
| side find: `group_size(gb)` | 1.01 s |
| `vctrs::list_sizes(group_rows(gb))` (same answer) | 80 ms |

**Side find:** `dplyr::group_size()` is `lengths(group_rows(x))`. On vctrs' `list_of` class, `lengths()` dispatches once per element, which makes it 12x slower than `vctrs::list_sizes()`. That's a one-line fix.

## 6. collapse vs fastplyr vs dtplyr vs the manip mask

| | dplyr | collapse | collapse "manip" mask | fastplyr | dtplyr | duckplyr |
|---|---|---|---|---|---|---|
| what it is | the reference | own engine and own API | collapse's verbs under dplyr's names | own `f_*` verbs on collapse | **translates** dplyr code into data.table code | runs dplyr verbs in DuckDB |
| you write | `summarise(df, m = mean(x), .by = g)` | `fsummarise(fgroup_by(df, g), m = fmean(x))` | `df \|> group_by(g) \|> summarise(m = mean(x))` | `f_summarise(df, m = mean(x), .by = g)` | `lazy_dt(df) \|> summarise(m = mean(x), .by = g) \|> as_tibble()` | `as_duckdb_tibble(df) \|> summarise(m = mean(x), .by = g) \|> collect()` |
| A. NA in a group: `mean()` gives | NA | **dropped** | **dropped** | **dropped** | NA | NA |
| A. group order | first appearance | sorted | sorted | sorted | **sorted** (`.by` becomes `keyby`) | first appearance with `DUCKPLYR_OUTPUT_ORDER` |
| B/C. `starts_with()`, `any_of()` | yes | **error** | **error** | yes | yes | yes |
| D. `across(where(is.numeric), …)` | yes | own syntax: `across(is.numeric, fmean)` | yes | yes | **error: no predicates** | yes |
| 1M groups, mean (1 thread) | 6.9–8.8 s | 0.19 s | ≈ collapse (same functions, not timed) | 0.21 s | 0.28 s | 0.42 s |

**Mask vs `base::mean()`** (probe E in [06](results/06-tools-compare.csv)):

- With `set_collapse(mask = "fast-stat-fun")`, `mean` *found on the search path* becomes collapse's `fmean()`, so `mean(c(1, NA))` gives 1.
- `base::mean(c(1, NA))` still gives NA, because `pkg::` skips the search path.
- The nasty one: real `dplyr::summarise(df, m = mean(x1), .by = g)` also picks up the masked `mean` (dplyr evaluates your code in your environment). NAs are dropped, and it's still the slow per-group path. So a mask set anywhere in a session changes plain dplyr code too.

**What dtplyr writes** (from `show_query()`):

```r
lazy_dt(df, "df") |> summarise(m = mean(x1), .by = g)  # df[, .(m = mean(x1)), keyby = .(g)]
lazy_dt(df, "df") |> count(g)                          # df[, .(n = .N), keyby = .(g)]
```

data.table then applies GForce to plain `mean(x1)`: 0.28 s at 1M groups. A small change like `mean(x / 2)` turns GForce off, and that takes 1.33 s ([06-dtplyr-speed.csv](results/06-dtplyr-speed.csv)).

### as_duckdb_tibble() in plain words

- `as_duckdb_tibble(df)` returns the same data with an extra class, `duckplyr_df`. **The data is not copied into a database.** DuckDB reads your R columns where they are.
- dplyr verbs on that object (`filter`, `mutate`, `summarise`, joins) don't run in R. They are added to a DuckDB query plan.
- The query runs when you need the result: `collect()`, printing, `nrow()`, or `df$col`.
  - The default, `prudence = "lavish"`, runs it automatically whenever you touch the data.
  - `"stingy"` refuses to; you must call `collect()`. That's useful to stop a 20M-row result landing in R memory by accident.
  - `"thrifty"` allows up to 1M cells.
- If DuckDB can't do a step (a function it doesn't know, your own R function), duckplyr **falls back** to running that step with real dplyr in R. So results stay dplyr's, but that step is slow. `DUCKPLYR_FALLBACK_INFO=TRUE` tells you when it happens; `DUCKPLYR_FORCE=TRUE` makes it an error instead.
- `collect()` (or `as_tibble()`) gives you a normal tibble back.
- It's different from `library(duckplyr)`, which does this to **every** data frame in the session (see [traps](#traps-found-along-the-way)).
- `read_parquet_duckdb()` / `read_csv_duckdb()` give you the same kind of object straight from files, without loading them into R first ([7](#7-easier-parallel-furrr-futurize-duckplyr)).

## 7. Easier parallel: furrr, futurize, duckplyr

The same two jobs as [04](#4-parallel-map-purrrin_parallel), with workers started before timing and 3 workers each:

| what | time |
|:--|--:|
| 8 parquet files: sequential `map()` | 1.02 s |
| purrr `in_parallel()` | 644 ms |
| furrr `future_map(paths, summarise_month)` | 769 ms |
| `map(paths, summarise_month) \|> futurize()` | 760 ms |
| **duckplyr: `read_parquet_duckdb(paths)` + one `summarise(.by = c(filename, region))`** | **176 ms** |
| 100 replicate weights, 160 MB matrix: sequential | 711 ms |
| purrr `in_parallel()`, matrix passed through `...` | 17.46 s |
| furrr `future_map()`, matrix as a global | 914 ms |
| `map() \|> futurize()`, matrix as a global | 935 ms |

All results equal the sequential ones (checked in the script).

What this shows:

- **furrr and futurize** take your normal `map()` code unchanged: `future_map(paths, summarise_month)`, or add `|> futurize()` at the end. They find `summarise_month` and `W` themselves. They also cut `.x` into one chunk per worker and send globals once per chunk, which avoids `in_parallel()`'s per-element copying. Setup is one line: `future::plan(multisession, workers = 3)`.
- **For "same summary over many files", don't map at all.** DuckDB reads the files in parallel itself and does the summary in the same pass.
- **Cheap tasks don't get faster in parallel.** The replicate-weights job is fastest sequentially: 0.7 s of work doesn't pay for sending 160 MB to 3 workers.

## Practical rules for the Zone

- **Up to ~10k groups:** plain dplyr. Don't bother.
- **ID-like keys (duplicate checks, person-level counts):**
  - **duckplyr is the safest speed-up:** `duckplyr::as_duckdb_tibble(df)`, plus `Sys.setenv(DUCKPLYR_OUTPUT_ORDER = "TRUE")` whenever row order matters.
  - Set `DUCKPLYR_FALLBACK_INFO=TRUE` while developing so you see when it falls back to dplyr, or `DUCKPLYR_FORCE=TRUE` to make it fail instead of falling back.
  - Fallback logging writes local logs; `DUCKPLYR_FALLBACK_COLLECT=0` turns that off. Uploading is off unless configured (from `?duckplyr::fallback` and `?duckplyr::config`).
- **Need it faster still, or no DuckDB:** use `fastplyr::f_*` or `collapse::f*` explicitly in that one step.
  - Set `collapse::set_collapse(na.rm = FALSE)` first so NAs behave like base R.
  - Check the group order the step returns.
  - Don't reuse a column within the same `f_summarise()` call.
- **Counting only:** `vctrs::vec_count()`, or `tabulate(vctrs::vec_group_id(...))`. No new dependency, since vctrs comes with dplyr.
- **Many files, same summary:** `duckplyr::read_parquet_duckdb(paths)` and one query, before reaching for a parallel map.
- **Parallel map:** only for steps that take seconds per element. Prefer furrr or `|> futurize()` (auto globals, chunked sending) over `purrr::in_parallel()`. Set workers with `parallelly::availableCores() - 1`.

## Reference

### fastplyr vs collapse

| | collapse | fastplyr |
|---|---|---|
| what it is | fast C/C++ engine with its own API | tidyverse-style front end on collapse + cheapr |
| syntax | `fmean(x, g)`, `fsummarise(fgroup_by(df, g), m = fmean(x))` | `f_summarise(df, m = mean(x), .by = g)` |
| `mean()` inside a verb | runs per group (slow) unless you write `fmean` | rewritten to `fmean` for you (hybrid style) |
| masks dplyr/base | only if you call `set_collapse(mask = ...)` | never; you call `f_*` |
| NA default | `na.rm = TRUE` | inherits collapse's for optimised functions |
| group order | sorted (`sort = TRUE`) | sorted; `.order = FALSE` for first appearance |
| licence | GPL ≥ 2 | MIT |
| maintainers | 1 (Sebastian Krantz) | 1 (Nick Christofides) |

### collapse mask keywords

From `?set_collapse`:

- `"manip"`: data-manipulation verbs (`fsubset`, `fslice`, `ftransform`, `fselect`, `fgroup_by`, `fsummarise`, `fmutate`, `frename` …).
- `"fast-stat-fun"`: `mean`, `median`, `sum` and the rest become `fmean` and friends.
- Others include `"helper"`, `"special"` (`n`, `table`, `%in%`) and `"all"`.

Masking re-attaches collapse at the top of the search path. That means it changes what *your scripts* see, not what package code sees. It is reversible with `set_collapse(mask = NULL)`.

## Traps found along the way

- **`library(duckplyr)` silently re-routes dplyr for every data frame.** It prints "Overwriting dplyr methods with duckplyr methods" once, and after that plain `summarise()` on a plain `data.frame` runs through DuckDB, so `.by` order changes between runs (probe 7). `duckplyr::methods_restore()` undoes it. In shared or production code, use `duckplyr::as_duckdb_tibble()` on the one table instead.
  - My first benchmark draft attached duckplyr, so its "dplyr" rows were really duckplyr. The scripts here don't attach it. The chat's first-round dplyr numbers came from a script without duckplyr and agree with table 01.
- **duckplyr row order** isn't kept unless `DUCKPLYR_OUTPUT_ORDER=TRUE`. This is documented in `?duckplyr::config`. It costs about 1.5x at 1M groups (table 01).
- **`Sys.setenv(A = 0, B = TRUE)` sets B to `"1"`, not `"TRUE"`.** It unlists its arguments into one vector, so `TRUE` becomes 1. duckplyr doesn't read `"1"` as true, so row order was quietly lost in a first run of 06. Pass strings: `Sys.setenv(DUCKPLYR_OUTPUT_ORDER = "TRUE")`.
- **Licence nuance (correcting the chat):** collapse being GPL stops dplyr from *copying* collapse code into MIT dplyr. It does not stop dplyr from *depending* on collapse: fastplyr is MIT and depends on it. So the reasons dplyr doesn't depend on collapse are semantics and governance, not licence.

## Upstream ideas (nothing filed)

1. **dplyr:** a fast path for `count()`, `add_count()` and `tally()`. **Already wanted upstream:** [#6806](https://github.com/tidyverse/dplyr/issues/6806), opened by a maintainer in 2023, still open with no PR. [#6860](https://github.com/tidyverse/dplyr/pull/6860) was closed in favour of it. A comment there with the prototype, the 17 edge cases and the 16–24x numbers from [05](#5-a-fast-count-would-it-break-anything), offering a PR, has a real chance.
5. **dplyr:** `group_size()` uses `lengths()` on a `list_of`, which is 12x slower than `vctrs::list_sizes()` (1.0 s vs 80 ms at 1M groups). A one-line PR. I didn't check whether it's already reported.
2. **fastplyr:** optimised `mean()`, `median()`, `sum()` and `max()` drop NAs (collapse's `na.rm = TRUE` default), while dplyr returns NA. Explicit `na.rm = FALSE` works, but `?f_summarise` doesn't warn about the default. Either pass `na.rm = FALSE` by default, or document it. I didn't check whether it's already reported.
3. **collapse:** with `mask = "manip"`, `summarise(.by = g)` silently makes a `.by` column instead of grouping. An error or warning for a `.by` argument would catch dplyr habits. Low priority: masking is opt-in.
4. **R:** `median.default()`: `anyNA(x)` instead of `any(is.na(x))` (15% faster, 20 MB less). This finishes what the [2006 r-devel thread](https://stat.ethz.ch/pipermail/r-devel/2006-April/037202.html) started: `anyNA()` exists since R 3.1.0 but `median()` never switched. Small and safe; via Bugzilla or r-devel.

## Sources outside this folder

- [dplyr 0.8.0 hybrid evaluation design notes](https://rdrr.io/github/olascodgreat/samife/f/vignettes/future/dplyr_0.8.0_new_hybrid.Rmd)
- [dplyr 1.0.0 is coming soon (tidyverse blog)](https://www.tidyverse.org/blog/2020/03/dplyr-1-0-0-is-coming-soon)
- [fastplyr README (CRAN)](https://ftp.fau.de/cran/web/packages/fastplyr/readme/README.html)
- [R bug reporting](https://r-project.org/bugs.html), [R Development Guide: lifecycle of a patch](https://contributor.r-project.org/rdevguide/chapters/lifecycle_of_a_patch.html)
- [dplyr#6806](https://github.com/tidyverse/dplyr/issues/6806) (count/add_count could be much faster), [dplyr#6860](https://github.com/tidyverse/dplyr/pull/6860) (count shortcut, closed)
- [r-devel, April 2006: "Suggestions to speed up median() and has.na()"](https://stat.ethz.ch/pipermail/r-devel/2006-April/037202.html)
- R's own NEWS (`anyNA()` new in 3.1.0)
- Installed NEWS files and help pages of dplyr, purrr, collapse, fastplyr, dtplyr, duckplyr and futurize (versions in [results/versions.md](results/versions.md))
