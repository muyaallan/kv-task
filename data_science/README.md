# Data Science Evaluation · Conversion forecasting v1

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
