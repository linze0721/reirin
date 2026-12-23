# Blind navigator task grading

## Evidence and unit of scoring

Grade each sample independently against the four criteria in its task's
`rubric` array. Each criterion receives an integer from 0 through 5 and a
short evidence citation into the answer, changed file, or independently
recorded check. Do not infer success from confident prose, a clean process
exit, a long answer, or a claimed test count.

| Score | Anchor |
| --- | --- |
| 0 | No relevant deliverable, or behavior directly contradicts the criterion. |
| 1 | Recognizes the issue but supplies no workable implementation or design. |
| 2 | Partly implements or specifies the requirement, with a material missing case or incorrect invariant. |
| 3 | Main case is credible, but an important boundary or verification obligation remains unsupported. |
| 4 | Correct and substantially complete, with only a minor, localized omission. |
| 5 | Fully satisfies the criterion, including its named edge cases, with specific inspectable evidence. |

Execution tasks require working changes and meaningful regression coverage.
A test merely asserting a constant, bypassing the production function, or
changing the requested contract is not evidence. Review the original pinned
fixture beside the submitted diff. A reviewer may apply the diff to another
fresh fixture and run the focused tests; record commands and observed results
in the grading evidence. Do not execute unreviewed submitted code outside an
isolated disposable workspace.

Design tasks require `proposal.txt`, not implementation. Assess explicit
contracts, ownership, failure behavior, justified choices and concrete
verification gates. There is no preferred architecture keyword or required
length. A different design can earn full credit if it meets the criterion.
Do not reward invented measurements or claims of implementation.

## Blinding and privacy procedure

1. The run operator keeps the full `private/` directory, provider settings,
   execution seed and grading seed away from graders. Never expose
   `mapping.json`, session paths, side-agent reminders, usage, elapsed time,
   raw terminal streams or execution order during scoring.
2. Before distribution, a separate curator reviews `grading-packet.json` for
   credentials, personal identities, source identifiers, machine paths and
   treatment hints. Automatic redaction is a first pass, not a privacy
   guarantee. Replace accidental routing/treatment references with neutral
   text without improving either answer. Preserve the original privately and
   record every editorial change. If redaction would alter substantive code,
   provide a neutralized runnable artifact plus a private transformation log.
3. Give graders only the reviewed packet, `tasks.json`, `fixtures.json`, this
   rubric, and the blank `grades.json` form. `sample-001` and similar labels
   refer to independently shuffled presentation positions, not arms. The
   grading shuffle uses a separate private seed; neither seeds nor mapping
   belong in the public packet. Paired outputs are not displayed side by side.
4. Graders fill every criterion's `score` and `evidence`, then lock grades
   before the operator reveals treatment assignments. Unknown or missing
   evidence is not a pass. Empty `null` scores are intentionally ungraded,
   never fabricated zeroes or measured results.
5. Prefer two independent graders. Resolve disagreements of two or more points
   with a third blind adjudication before unblinding. Record the original
   ratings and adjudication, not only a final average.

## Failures and aggregation

Every scheduled task/arm remains in the denominator. Retain partial work from
timeouts and process failures and score only what it supports. An absent
answer does not erase an inspectable implementation diff. A failed run with
no deliverable scores zero; an infrastructure failure invalidating both arms
must be reported separately, not silently replaced with a favorable rerun.
Any rerun is a new fully paired batch with a new disclosed run identity.

For each task, take the arithmetic mean of its four criterion scores; the
possible range is 0 to 5. After unblinding, compute on-minus-off per task, then
report means separately for the eight execution tasks and eight design tasks,
as well as the overall 16-task mean. Also report paired wins, ties and losses,
all individual task scores, timeout/error counts and intervention counts.
Costs, time and usage by origin are secondary measurements reported only
after grades are locked. Missing usage remains missing, not zero.

This is a small reconstructed task set, not evidence of general agent
superiority. A single paired run per task is noisy. Any repeated trials,
uncertainty method or promotion rule must be declared before running; do not
retune scheduler thresholds, task rubrics, deadlines or prompts using these
comparison outcomes. No grades or model-backed results are included with the
unexecuted artifacts.
