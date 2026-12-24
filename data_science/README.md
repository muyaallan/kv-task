# KV Data Science Evaluation

Choose an independent challenge. [Conversion forecasting](#conversion-forecasting), [SQL](#sql), [visualization](#visualization) or [experimentation](#experimentation). Each has its own 100-point leaderboard averaged over five hidden cases.

## Conversion forecasting

Submit one Python 3.12 file, solve.py (standard library, including SQLite).
Read a JSON object from stdin and print one JSON object under 64 KiB.
Try the miniature fixture with `python3 solve.py < sample.json`.
Hidden cases are larger. Each run has one CPU, 256 MiB RAM, 15 seconds,
no network and a read-only filesystem.

## Assignment

Predict conversion at the start of each observation. Remove negative days,
collapse identical records by string id, and retain legitimate extreme amounts.
Days 0–39 contain training labels. Predict every unique id from day 40 onward.
Use training data alone to fit preprocessing and models. Visits, clicks, cohort
and amount are available at prediction time. The offsets object gives each
status field's availability in days relative to prediction. Audit these fields
before modeling. IDs are identifiers only.

The independent pilot lists [successes, total] for control then treatment.
Assume independent Bernoulli observations and no confounding guarantee
unless randomized. Report the treatment minus control difference and the
unpooled Wald 95% interval using 1.96 standard errors, without clipping.
Discuss small-sample limitations.

## Required JSON fields

- count is the total number of valid unique records across both splits.
- missing and median describe training amounts before imputation. Exclude nulls from the median.
- rates maps A and B to their respective training conversion proportions.
- delta, low and high are the pilot difference and interval endpoints.
- significant is true when the specified interval excludes zero.
- causal is true when the pilot design supports causal interpretation, regardless of significance.
- excluded lists unavailable status column names in alphabetical order.
- predictions maps each test id to a probability from 0 to 1.
- explanation is a short string describing evidence, feature choices, uncertainty
  and a suitable chart for comparing cohorts. A reviewer assesses these claims separately.

## Scoring per case

Correctness awards 15 each for cohort rates and complete valid predictions.
Statistics awards 4 per pilot field. Processing awards 5 per summary field.
Numeric tolerance is 0.000001. Leakage earns 10 for a correct exclusion list
and valid predictions unchanged under perturbation of unavailable statuses.
This check also gates performance, worth 15 at Brier loss ≤ 0.06 and zero
at ≥ 0.15, linear between. A complete, repeatable submission with valid
predictions earns 10. Execution or JSON errors zero the case. Five cases
are averaged. Keep model settings and tool budgets identical across entrants.

## SQL

Submit one read-only SQLite query. Test locally with
`python3 sql_runner.py report.sql < sql.json`. The runner creates
regions(region TEXT PRIMARY KEY) and orders(id INTEGER, region TEXT,
cents INTEGER, state TEXT). Replays have identical rows and order IDs
are globally unique before replay. Different orders may have equal amounts.

Return one row per region sorted by region ascending, with four columns in order.

1. Region name including regions with no paid orders (20 points, required for credit).
2. Unique paid order count (25).
3. Total paid cents counting each order once (30).
4. Dense rank by paid cents descending, starting at 1 and sharing ties (25).

Use state = 'paid'. Report zeros for empty counts and sums.

## Visualization

Submit a Python script reading visualization.json from stdin and writing a JSON
chart specification. Run `python3 chart.py < visualization.json > chart.json`
then `python3 render.py < chart.json > chart.svg` to preview it.

Events are shuffled [day, conversions, visits] batches. Plot the pooled daily
conversion proportion. Preserve measured zeros and never bridge missing days.
Scoring evaluates the chart specification, with styling supplied by the renderer.

- mark is "line" (10), title is "Daily conversion rate" (5).
- days lists the complete supplied calendar in ascending order (15).
- rates gives daily total conversions divided by daily total visits in that
  order, or null for no visits (40, requires correct days).
- domain is [0,1] (10), unit is "percent" (10), connect_gaps is false (10).

## Experimentation

Submit a Python script. Try `python3 analyze.py < experiment.json`.
Users are independently randomized [user_id, arm] pairs. Purchases are
[user_id, cents] events during a fixed follow-up. Every event counts.
Estimate the intention-to-treat difference in revenue per assigned user,
including nonbuyers. Output one JSON object.

- counts gives assigned user counts in [A,B] order (10).
- means gives mean user revenue in cents in [A,B] order (20).
- delta is B minus A in cents (15).
- se is sqrt(sA²/nA + sB²/nB) using sample variances of user totals (20).
- interval is [delta - 1.96 × se, delta + 1.96 × se] (20).
- decision is "lift" for strictly positive intervals, "harm" for strictly
  negative intervals and "inconclusive" otherwise (15).

All three additional tracks use the same execution limits as forecasting,
one run per case, absolute tolerance 0.000001 and zero for execution errors.
Each scored field must match in full. No forecasting fields are required.
