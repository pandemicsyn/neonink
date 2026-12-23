---
name: neon-ink-audit
description: Audit the actual Neon Ink macOS app for visual design and workflow friction. Use for a focused or full UI/UX walkthrough, a follow-up audit, or an interactive evidence report like neonink.app/audit/. Skip routine PR screenshots, implementation and demo videos.
---

# Neon Ink interface audit

Read `PRODUCT.md`, `ROADMAP.md` and the current `AGENTS.md` from the Neon Ink checkout. Match the user's scope. For a broad audit, make two distinct passes over the same workflows, one for design and one for usability. A request to audit does not grant permission to change the app or publish the results.

## Run the app

Use Computer Use on the **running native app**. Read [the capture workflow](references/walkthrough.md) for a disposable session, original screenshot export and test cases. Do not require Cap. A mockup belongs only in the proposed design. Never substitute a website, source inspection, test harness or old screenshot for an observation from the requested build.

- Identify the exact build or source revision, date, OS, appearance, window size and starting state. Verify the target before calling a build signed or released. Track gaps between that build and main.
- Work with synthetic libraries and a separate state file. Leave personal libraries, real reviews, unsaved work and sharing settings alone. Reproduce an issue before recommending a change. If a screen is inaccessible, name the gap and continue with what can be verified.
- For a rerun, compare the same task, inputs and viewport on the new build. Record what changed, what remains and what could not be retested. Keep prior evidence tied to its original version.

## Make the findings useful

**Design.** Inspect hierarchy, legibility, typography, spacing, color and contrast, alignment, toolbar density, selection versus focus, resizing, empty states, sheets and light/dark themes. Look for controls that suggest the wrong action. Create a specific annotated finding for each issue and a clearly labeled proposed design per affected screen. Use the same document, content and constraints for a fair comparison.

**UX.** Start each task with an intent. Trace the actions, state changes, defaults, recovery and keyboard path. Identify the avoidable step, ambiguity or cost. Offer the smallest change that removes it. Give particular weight to wrong-file decisions, lost drafts and accidental sharing. Keep opening, marking reviewed, resolving a thread and approving a revision independent.

For each finding, write what happened, why it matters, one concrete change and a test with an observable result. Mark high-stakes ambiguity or a blocked common task **First**, recurring friction **Next** and refinements **Polish**. Include what should survive a redesign. Distinguish direct observations, measurements, hypotheses and proposals. Do not invent user studies, performance figures or issue quotas.

Check comparable Mac apps or platform guidance when it would help decide a pattern. Verify each reference and link the relevant page. Preserve context with source links pinned to the build under review when available.

## Deliver the report

Follow [the report format and checks](references/report.md). Use the bundled generator to reproduce the [reference format](https://neonink.app/audit/beta-1/) with the current audit's data. From the repository root, create a private workspace before capturing.

```sh
SKILL="$PWD/.agents/skills/neon-ink-audit"
[ -f "$SKILL/SKILL.md" ] || SKILL="${CODEX_HOME:-$HOME/.codex}/skills/neon-ink-audit"
RUN="$(mktemp -d /private/tmp/neonink-audit.XXXXXXXX)"
uv run "$SKILL/scripts/audit.py" init "$RUN/source"
```

Populate the workspace with real captures, a manifest and original SVG proposals. Validate the inputs before building.

```sh
uv run "$SKILL/scripts/audit.py" check "$RUN/source"
uv run "$SKILL/scripts/audit.py" build "$RUN/source" --out "$RUN/result"
```

Run the behavioral checks and inspect the actual output. Verify the original files, pins, comparisons, sources, keyboard navigation, small widths and print preparation. Check every screenshot for personal or secret data. Recapture questionable evidence with clean fixtures.

Keep the reviewed standalone `report.html` somewhere durable outside the checkout, such as a versioned directory in `~/NeonInk-Audits/`. Link it, summarize the highest-impact changes and state the test boundaries. Preserve editable inputs privately for revisions. If asked to share on the site, follow [the Astro publication notes](references/publishing.md).
