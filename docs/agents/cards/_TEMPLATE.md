# unit/<ID>: <one line, imperative>

**Lane:** X · **Depends on:** none | unit/A2 · **Exclusive paths:** (list)
**Est. size:** small (<100 lines) | medium (<400) | large (>400, justify)

## You own
<exact files. If you need to edit a file not listed, STOP and say so in the PR.>

## The problem, as measured
<why this exists. A number, a file:line, an error string. No adjectives.>

## Acceptance command
```sh
<one command. Must exit 0 after, non-zero before.>
```

## Definition of done
- [ ] the command above fails on the base commit (paste that transcript in the PR)
- [ ] it passes with your change (paste that transcript)
- [ ] `make test-pfront` still >= 191/0 (paste tail)
- [ ] no baseline/TSV edit; if one is required, SAY SO, do not edit it
- [ ] no new `unsup()`, no TODO, no widened test

## Do not
- touch another lane's files
- regenerate any `*.tsv` under `tests/` or `conformance/`
- add a test that passes on input it did not examine (see HOLLOW in ../01-grid.md §5)

## If you conclude this unit should not be done
Close the PR with one sentence saying why. That is a good outcome.

---

## You are good to open a PR once your explicitly stated task is complete

Nothing else matters. Do not expand the scope to prove diligence.

If you think you could solve other things, know more than the task asked, or have
suggestions — put them **in the PR description** under this exact heading:

```
## agent X's words:
```

with `X` replaced by your task file's number (e.g. `## agent 005's words:`). The
reviewer uses that number to attribute the feedback to its unit, so the ideas are
kept and credited without being merged as unrequested code.

Two things always belong under that heading, because they are what reviewers cannot
see from the diff:

- **anything you had to work out that the task file got wrong or did not say** — a
  line number that had moved, a fixture that did not reproduce, a claim in the card
  that turned out to be false. Saying so is a finding, not a complaint.
- **the next step you would take if this unit were yours.** One or two sentences.
