# Static PR review

Adapted from [Beachside's portable reviewer](https://github.com/beachside-compute/beachside/tree/1e708bd665490cf11939f457b203c2c9abe75dcc/examples/pr-review/portable) under the [Apache 2.0 license](LICENSE). Neon Ink adds a static review prompt, a tool restriction test and opt-in workflow configuration.

The workflow reviews same-repository PRs into the default branch from owners, members and collaborators when opened ready or marked ready. Later pushes do not trigger reviews. The runner uses trusted workflow code. A disposable Freestyle sandbox checks out the event commit and revokes checkout access before Pi starts. Pi can only read, grep, find and list files. The runner verifies the head and posts a comment-only review. Builds and tests stay in CI.

## Activation

1. In Beachside Cloud, link the GitHub App to pandemicsyn/neonink and confirm the OpenRouter connection named `openrouter`. The workflow expects `beachside-compute[bot]`.
2. Add `FREESTYLE_API_KEY` to Actions secrets. Set Actions variables `BEACHSIDE_BROKER_URL`, `BEACHSIDE_BROKER_AUDIENCE` and `PR_REVIEW_GITHUB_INTEGRATION` from the inspection below.
3. After merging the workflow into main, use a Beachside CLI with workflow support to plan trust. Replace GITHUB_ID with the inspected connection ID.

```sh
beachside workflow inspect pandemicsyn/neonink --json
beachside workflow trust pandemicsyn/neonink pr-review.yml --event pull_request_target \
  --integration GITHUB_ID --integration openrouter --github-access pr-review --json
```

Check the plan, including the hosted preset's issues write permission. If it reports create, repeat with `--apply PLAN_ID`. Set `PR_REVIEW_ENABLED` to `true` to start reviews and `false` to stop them. Check the next eligible PR for a single review on the expected commit. Reviews consume Actions, Freestyle and OpenRouter usage.

## Offline tests

From the repository root with Bun 1.4.4 installed, run

```sh
copy=$(mktemp -d)
cp -R .github/beachside/pr-review "$copy/"
(cd "$copy/pr-review" && bun install --frozen-lockfile --ignore-scripts && bun test review.test.ts)
```

## Large changes and diagnostics

For patches larger than 256 KiB, the prompt asks Pi to use a file index with patch line numbers, select up to three high-risk changes and describe the partial coverage in its summary. The full diff remains available. The threshold is a review policy, independent of the model's per-response token limit.

The review job logs stage names, patch and response sizes, guest exit and truncation status on failure, and the GitHub publication status. A guest output truncation means the sandbox capture limit was exceeded. It does not establish that the model hit its token limit. Raw responses and exception details stay out of the job log.
