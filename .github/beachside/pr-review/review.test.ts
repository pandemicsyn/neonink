// Adapted from Beachside with a static review tool check.
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, spyOn, test } from "bun:test";
import {
  createCredentialBroker,
  CredentialBrokerError,
  githubActionsOidc,
} from "@beachside/credential-client";
import {
  Beachside,
  BeachsideError,
  NonzeroExitError,
  SandboxCleanupError,
  type ExecOutput,
  type SandboxHandle,
} from "beachside";
import { describeFailure, PollFailureError, run } from "./main";
import {
  DraftValidationError,
  GitHubApiError,
  reviewer,
  targetFor,
  UnknownPublication,
} from "./review";
import {
  checkout,
  connect,
  draft,
  fxSettings,
  GuestCommandError,
  install,
  reviewPrompt,
  runFx,
} from "./sandbox";

const url = "https://broker.example.invalid";
const repo = { full_name: "acme/web", default_branch: "trunk" };
const head = "a".repeat(40);
const base = "b".repeat(40);
const newer = "c".repeat(40);

const env = {
  GITHUB_REPOSITORY: repo.full_name,
  GITHUB_EVENT_NAME: "pull_request_target",
  REVIEW_GITHUB: "github-42",
  REVIEW_OPENROUTER: "reviews-router",
  REVIEW_MODEL: "fixture/model",
  REVIEW_LOGIN: "review[bot]",
};

const pr = {
  number: 27,
  additions: 9000,
  deletions: 1001,
  draft: false,
  state: "open",
  author_association: "MEMBER",
  head: { sha: head, ref: "topic", repo },
  base: { sha: base, ref: "trunk", repo },
};

function payload(action: string, pull = pr) {
  return JSON.stringify({ action, repository: repo, pull_request: pull });
}

const target = targetFor(payload("opened"), env)!;
const body = "The change handles an empty input.";

const output = JSON.stringify({
  body,
  comments: [{ path: "a.ts", line: 5, body: "Check the return value." }],
});

const path = "/api/v3/repos/acme/web/pulls/27";

const entry = {
  id: 751,
  user: { login: env.REVIEW_LOGIN },
  state: "COMMENTED",
  submitted_at: "2026-01-01T00:00:00Z" as string | null,
  commit_id: head,
  body: `${body}\n\n<!-- beachside:pr-review:27:${head} -->`,
};

function github(options: { loseReply?: boolean; invisible?: boolean; wrongId?: boolean } = {}) {
  const reviews: (typeof entry)[] = [];
  const posts: string[] = [];
  let current = pr;

  async function request(route: string, init: RequestInit) {
    if (route === path) return Response.json(current);

    if (init.method === "POST") {
      expect(route).toBe(`${path}/reviews`);
      posts.push(String(init.body));

      if (!options.invisible) reviews.push(entry);

      if (options.loseReply) throw new Error("Lost the reply");

      return Response.json(options.wrongId ? { ...entry, id: 752 } : entry);
    }

    const { pathname, searchParams } = new URL(route, url);
    expect(pathname).toBe(`${path}/reviews`);
    expect(init.method ?? "GET").toBe("GET");
    const page = Number(searchParams.get("page"));
    const size = Number(searchParams.get("per_page"));

    return Response.json(reviews.slice((page - 1) * size, page * size));
  }

  return {
    request,
    reviews,
    posts,
    push(sha: string) {
      current = { ...pr, head: { ...pr.head, sha } };
    },
  };
}

const signal = new AbortController().signal;

test("only same-repository, ready PRs by trusted authors against the default branch qualify", () => {
  for (const action of ["opened", "ready_for_review", "synchronize"])
    expect(targetFor(payload(action), env)).toEqual({
      repository: "acme/web",
      number: 27,
      lines: 10_001,
      base,
      branch: "trunk",
      head,
      github: "github-42",
      openrouter: "reviews-router",
      login: "review[bot]",
      model: "fixture/model",
      recoverOutputLimit: false,
    });

  for (const change of [
    { draft: true },
    { state: "closed" },
    { author_association: "CONTRIBUTOR" },
    { base: { ...pr.base, ref: "other" } },
    { head: { ...pr.head, repo: { ...repo, full_name: "fork/web" } } },
  ])
    expect(targetFor(payload("opened", { ...pr, ...change }), env)).toBeNull();

  expect(() =>
    targetFor(payload("opened", { ...pr, head: { ...pr.head, sha: "topic" } }), env),
  ).toThrow();
  expect(() => targetFor(payload("edited"), env)).toThrow();
  expect(() =>
    targetFor(payload("opened"), { ...env, GITHUB_EVENT_NAME: "pull_request" }),
  ).toThrow();
});

test("publish a single comment on the event SHA and verify it, even after losing the response", async () => {
  for (const loseReply of [false, true]) {
    const api = github({ loseReply });
    const review = reviewer(target, api.request, signal);

    expect(await review.run(async () => output)).toEqual({
      status: "verified",
      id: entry.id,
      sha: head,
      url: "https://github.com/acme/web/pull/27#pullrequestreview-751",
    });
    expect(JSON.parse(api.posts[0]!)).toEqual({
      commit_id: head,
      body: entry.body,
      event: "COMMENT",
      comments: [{ path: "a.ts", line: 5, body: "Check the return value.", side: "RIGHT" }],
    });
    expect(
      (
        await review.run(async () => {
          throw new Error("No second sandbox");
        })
      ).status,
    ).toBe("existing");
    expect(api.posts).toHaveLength(1);
  }
});

test("superseded heads and redelivered events cannot displace a verified final review", async () => {
  const api = github();
  const older = reviewer(target, api.request, signal);

  expect(
    (
      await older.run(async () => {
        api.push(newer);

        return output;
      })
    ).status,
  ).toBe("superseded");
  expect(api.posts).toHaveLength(0);

  const final = reviewer(
    { ...target, head: newer },
    async (route, init) => {
      const response = await api.request(route, init);

      if (init.method === "POST") {
        api.reviews[0] = { ...entry, commit_id: newer, body: entry.body.replace(head, newer) };
      }

      return response;
    },
    signal,
  );

  expect((await final.run(async () => output)).status).toBe("verified");
  expect(
    (
      await older.run(async () => {
        throw new Error("No stale sandbox");
      })
    ).status,
  ).toBe("superseded");
  expect((await final.run(async () => output)).status).toBe("existing");
  expect(api.posts).toHaveLength(1);
  expect(JSON.parse(api.posts[0]!).commit_id).toBe(newer);
});

test("accept only an attributed, submitted review on this head, including later pages and racing publications", async () => {
  const api = github();

  api.reviews.push(
    ...Array.from({ length: 100 }, () => ({ ...entry, id: 1, user: { login: "other" } })),
  );
  api.reviews.push(
    { ...entry, id: 2, state: "PENDING" },
    { ...entry, id: 3, commit_id: newer },
    { ...entry, id: 4, body: "Someone else's review" },
    { ...entry, id: 5, submitted_at: null },
  );
  let produced = 0;

  const review = reviewer(target, api.request, signal);

  expect(
    await review.run(async () => {
      produced++;
      api.reviews.push(entry);

      return output;
    }),
  ).toMatchObject({ status: "existing", id: entry.id });
  expect(produced).toBe(1);

  expect(api.posts).toHaveLength(0);
});

test("an empty or unsafe draft and an unverified POST never succeed", async () => {
  const api = github();
  const review = reviewer(target, api.request, signal);

  for (const result of [
    "",
    "done",
    JSON.stringify({ body, comments: [], event: "APPROVE" }),
    JSON.stringify({ body: `bsg_${"a".repeat(64)}`, comments: [] }),
    JSON.stringify({ body, comments: [{ path: "../a", line: 1, body }] }),
  ])
    await expect(review.run(async () => result)).rejects.toThrow();

  expect(api.posts).toHaveLength(0);

  for (const options of [
    { invisible: true },
    { invisible: true, loseReply: true },
    { wrongId: true },
  ]) {
    const uncertain = github(options);

    await expect(
      reviewer(target, uncertain.request, signal).run(async () => output),
    ).rejects.toThrow(UnknownPublication);
    expect(uncertain.posts).toHaveLength(1);
  }
});

function brokerFixture(revokeFails = false) {
  const events: string[] = [];
  const tokens: string[] = [];
  const grants = new Map<string, string>();

  const broker = createCredentialBroker({
    url,
    auth: githubActionsOidc({
      audience: "fixture-audience",
      env: {
        ACTIONS_ID_TOKEN_REQUEST_TOKEN: "runner",
        ACTIONS_ID_TOKEN_REQUEST_URL: "https://oidc.invalid/token",
      },
      async fetch(request) {
        expect(new URL(request.url).searchParams.get("audience")).toBe("fixture-audience");

        return Response.json({ value: "fixture.jwt.signature" });
      },
    }),
    async fetch(request) {
      expect(request.headers.get("authorization")).toBe("Bearer fixture.jwt.signature");

      if (request.method === "DELETE") {
        const grant = new URL(request.url).pathname.split("/").at(-1)!;
        const name = grants.get(grant);
        // Each grant must be known and revoked at most once.
        expect(name).toBeDefined();
        grants.delete(grant);
        events.push(`revoke ${name}`);

        if (revokeFails) throw new Error("private failure");

        return new Response(null, { status: 204 });
      }

      const { integrations } = await request.json();
      const id = integrations[0];
      const token = `bsg_${String(tokens.length + 1).repeat(64)}`;
      const grant = crypto.randomUUID();
      tokens.push(token);
      grants.set(grant, `${id} #${tokens.length}`);
      events.push(`grant ${id} #${tokens.length}`);

      expect(integrations).toHaveLength(1);

      return Response.json(
        {
          id: grant,
          token,
          integrations,
          expiresAt: "2030-01-01T00:00:00Z",
          kinds: { [id]: id === target.github ? "github" : "openrouter" },
        },
        { status: 201 },
      );
    },
  });

  return { broker, events, tokens };
}

function result(stdout: string): ExecOutput {
  return {
    exitCode: 0,
    stdout: new TextEncoder().encode(stdout),
    stderr: new Uint8Array(),
    truncated: false,
    stdoutText: () => stdout,
    stderrText: () => "",
    stdoutPreview: () => ({ text: stdout, shortened: false }),
    stderrPreview: () => ({ text: "", shortened: false }),
  };
}

test("a retry keeps the normal effort unless the workflow selected this attempt", () => {
  const event = payload("opened");
  expect(targetFor(event, { ...env, GITHUB_RUN_ATTEMPT: "2" })?.recoverOutputLimit).toBe(false);
  expect(targetFor(event, { ...env, REVIEW_OUTPUT_LIMIT_RETRY: "true" })?.recoverOutputLimit).toBe(
    false,
  );
  expect(
    targetFor(event, { ...env, GITHUB_RUN_ATTEMPT: "2", REVIEW_OUTPUT_LIMIT_RETRY: "true" })
      ?.recoverOutputLimit,
  ).toBe(true);
});

test("fx uses the broker and preserves DeepSeek limits and recovery settings", () => {
  for (const [model, effort, recoverOutputLimit, maxTokens] of [
    ["deepseek/deepseek-v4.1-flash-1214", "low", false, 16_384],
    ["deepseek/deepseek-v4.1-flash-1214", "none", true, 16_384],
    ["other/model", undefined, true, 8_192],
  ] as const) {
    const { review } = fxSettings({ ...target, model, recoverOutputLimit }, url, 1).providers;
    expect(review.base_url).toBe(url);
    expect(review.auth).toEqual({ type: "bearer", env: "OPENROUTER_API_KEY" });
    expect(review.model_metadata[model].max_output_tokens).toBe(maxTokens);
    expect(review.model_metadata[model].request?.reasoning.effort).toBe(effort);
  }
});

test("separate checkout, model and runner grants and revoke all three in order", async () => {
  const { broker, events, tokens } = brokerFixture();
  const api = github();

  const box: Pick<SandboxHandle, "exec"> = {
    async exec(input) {
      if (!("command" in input) || input.command.kind !== "argv") throw new Error("Expected argv");
      const args = input.command.argv;
      expect(input.env?.HOME).toBe("/home/ubuntu");

      expect(JSON.stringify(input)).not.toContain(tokens[0]!);

      if (input.env?.GH_ENTERPRISE_TOKEN) {
        expect(input.env).toMatchObject({
          HEAD_SHA: head,
          BASE_SHA: base,
          GH_ENTERPRISE_TOKEN: tokens[1],
        });
        expect(args).toEqual(["/bin/sh", "-c", checkout]);
        events.push("checkout");

        return result(head);
      }

      if (input.env?.OPENROUTER_API_KEY) {
        expect(input.env.OPENROUTER_API_KEY).toBe(tokens[2]);
        expect(args).toEqual([
          "/bin/sh",
          "-c",
          runFx,
          "review",
          "fixture/model",
          reviewPrompt(10_001),
        ]);
        const settings = JSON.parse(input.env.FX_SETTINGS);
        expect(settings.providers.review.base_url).toBe(`${url}/gateway/reviews-router/v1`);
        expect(settings.permission.subagent).toBe("allow");
        events.push("fx");

        return result(output);
      }

      expect(args).toEqual(["/bin/sh", "-c", install]);
      events.push("prepare");

      return result("");
    },
  };

  const completed = await run(
    target,
    broker,
    url,
    signal,
    (signal) =>
      draft(
        box,
        broker,
        targetFor(payload("opened"), {
          ...env,
          GITHUB_RUN_ATTEMPT: "2",
          REVIEW_OUTPUT_LIMIT_RETRY: "true",
        })!,
        signal,
      ),
    async (endpoint, init) => {
      expect(endpoint.origin).toBe(url);
      expect(new Headers(init.headers).get("authorization")).toBe(`Bearer ${tokens[0]}`);

      if (init.method === "POST") events.push("publish");

      return api.request(endpoint.pathname + endpoint.search, init);
    },
  );

  expect(completed.status).toBe("verified");
  expect(events).toEqual([
    "grant github-42 #1",
    "prepare",
    "grant github-42 #2",
    "checkout",
    "revoke github-42 #2",
    "grant reviews-router #3",
    "fx",
    "revoke reviews-router #3",
    "publish",
    "revoke github-42 #1",
  ]);
});

test("cancellation before publication still revokes the runner's grant", async () => {
  const { broker, events } = brokerFixture();
  const api = github();
  const work = new AbortController();

  const pending = run(
    target,
    broker,
    url,
    work.signal,
    async () => {
      work.abort();

      return output;
    },
    (endpoint, init) => api.request(endpoint.pathname + endpoint.search, init),
  );

  await expect(pending).rejects.toThrow();
  expect(api.posts).toHaveLength(0);
  expect(events).toEqual(["grant github-42 #1", "revoke github-42 #1"]);
});

test("a failed grant cleanup preserves a verified or uncertain POST, even at the deadline", async () => {
  for (const invisible of [false, true]) {
    const { broker, events } = brokerFixture(true);
    const api = github({ loseReply: true, invisible });
    const deadline = new AbortController();

    const result = run(
      target,
      broker,
      url,
      deadline.signal,
      async () => output,
      async (endpoint, init) => {
        init.signal?.throwIfAborted();

        if (init.method === "POST") {
          deadline.abort();
          expect(init.signal?.aborted).toBe(true);
        }

        return api.request(endpoint.pathname + endpoint.search, init);
      },
    );

    if (invisible) await expect(result).rejects.toThrow(UnknownPublication);
    else expect((await result).status).toBe("verified");
    expect(api.posts).toHaveLength(1);
    expect(events).toEqual(["grant github-42 #1", "revoke github-42 #1"]);
  }
});

test("a failed checkout revocation preserves a primary error and stops before model access", async () => {
  for (const valid of [false, true]) {
    const { broker, events } = brokerFixture(true);

    const box: Pick<SandboxHandle, "exec"> = {
      async exec(input) {
        return result("command" in input && input.env?.GH_ENTERPRISE_TOKEN && valid ? head : "");
      },
    };

    await expect(draft(box, broker, target, signal)).rejects.toThrow(
      valid ? "Checkout grant is still unconfirmed" : "Checkout did not match",
    );
    expect(events).toEqual(["grant github-42 #1", "revoke github-42 #1"]);
  }
});

test("a transient poll failure recovers and finishing work cancels an in-flight poll", async () => {
  const { broker } = brokerFixture();
  const api = github();
  const pending = Promise.withResolvers<void>();
  let checks = 0;
  let cancelled = false;

  const result = await run(
    target,
    broker,
    url,
    signal,
    async () => {
      await pending.promise;

      return output;
    },
    async (endpoint, init) => {
      if (endpoint.pathname === path) {
        checks++;

        if (checks === 2) return new Response(null, { status: 503 });

        if (checks === 3) {
          pending.resolve();

          return new Promise<Response>((_, reject) => {
            init.signal?.addEventListener(
              "abort",
              () => {
                cancelled = true;
                reject(new Error("Stopped watching"));
              },
              { once: true },
            );
          });
        }
      }

      return api.request(endpoint.pathname + endpoint.search, init);
    },
    1,
  );

  expect(result.status).toBe("verified");
  expect(cancelled).toBe(true);
  expect(checks).toBe(4);
  expect(api.posts).toHaveLength(1);
});

test("a new head cancels work immediately, two consecutive poll failures stop it safely and report their cause", async () => {
  for (const stale of [false, true]) {
    const { broker } = brokerFixture();
    const api = github();
    let checks = 0;

    const result = run(
      target,
      broker,
      url,
      signal,
      async (work) => {
        if (!work.aborted)
          await new Promise<void>((resolve) =>
            work.addEventListener("abort", () => resolve(), { once: true }),
          );

        return output;
      },
      async (endpoint, init) => {
        if (endpoint.pathname === path && ++checks > 1) {
          if (!stale) return new Response(null, { status: 502 });
          api.push(newer);
        }

        return api.request(endpoint.pathname + endpoint.search, init);
      },
      1,
    );

    if (stale) expect((await result).status).toBe("superseded");
    else {
      const pollFailed = await result.catch((error: unknown) => error);
      expect(pollFailed).toBeInstanceOf(PollFailureError);
      expect(describeFailure(pollFailed)).toEqual({
        failure: "poll_failed",
        cause: { failure: "github_api_error", action: "get_pull", status: 502 },
      });
    }
    expect(checks).toBe(stale ? 2 : 3);
    expect(api.posts).toHaveLength(0);
  }
});

test("fx only offers delegation above 10,000 changed lines and keeps tools read-only", () => {
  for (const lines of [0, 10_000, 10_001]) {
    const settings = fxSettings(target, url, lines);
    expect(settings.permission).toEqual({
      "*": "deny",
      read_file: "allow",
      grep_files: "allow",
      glob_files: "allow",
      subagent: lines > 10_000 ? "allow" : "deny",
    });
    expect(reviewPrompt(lines)).toContain(
      lines > 10_000 ? "up to four subagents total" : "without delegation",
    );
  }
});

test("oversized PRs skip before provider access and explain why", async () => {
  const cwd = await mkdtemp(join(tmpdir(), "review-size-"));
  try {
    const file = join(cwd, "event.json");
    const summary = join(cwd, "summary");
    await writeFile(summary, "Existing summary\n");
    for (const deletions of [1000, 1001]) {
      await writeFile(file, payload("opened", { ...pr, additions: 49_000, deletions }));
      const child = Bun.spawnSync([process.execPath, "--no-env-file", "main.ts"], {
        cwd: import.meta.dir,
        env: { ...env, GITHUB_EVENT_PATH: file, GITHUB_STEP_SUMMARY: summary },
      });
      if (deletions === 1000) {
        expect(child.exitCode).toBe(1);
        expect(child.stderr.toString()).toContain("FREESTYLE_API_KEY is missing");
        expect(child.stderr.toString()).toContain('"failure":"missing_provider_access"');
      } else {
        expect(child.exitCode).toBe(0);
        expect(JSON.parse(child.stdout.toString()).status).toBe("skipped");
        const contents = await readFile(summary, "utf8");
        expect(contents).toStartWith("Existing summary\n");
        expect(contents).toContain("50,000");
      }
    }
  } finally {
    await rm(cwd, { recursive: true, force: true });
  }
});

test("prepare waits for dpkg locks and retries transient apt and fx downloads", () => {
  expect(install).toContain("apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=3 update");
  expect(install).toContain(
    "apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=3 install -y -qq --no-install-recommends",
  );
  expect(install).toContain("curl -fsSL --retry 3 --retry-delay 2 --retry-all-errors");
});

test("checkout retries transient git fetch, checkout and diff failures with distinct exit codes", () => {
  expect(checkout).toContain("retry 11 git fetch");
  expect(checkout).toContain("retry 12 git -c core.hooksPath=/dev/null checkout --quiet --force");
  expect(checkout).toContain("retry 13 sh -c 'git diff");
});

test("checkout recovers on the third attempt and keeps each failure's exit code", async () => {
  const root = await mkdtemp(join(tmpdir(), "review-checkout-"));
  try {
    const bin = join(root, "bin");
    await mkdir(bin);
    // Count attempts for the chosen command. Everything else succeeds offline.
    const git = `#!/bin/sh
[ "$1" = -c ] && shift 2
case "$1" in
  rev-parse) echo "$HEAD_SHA" ;;
  "$FAIL")
    echo x >> "$ATTEMPTS"
    [ "$(wc -l < "$ATTEMPTS")" -gt "$FAILURES" ] ;;
esac
`;
    for (const [name, script] of [
      ["git", git],
      ["sleep", "#!/bin/sh\n"],
    ] as const) {
      await writeFile(join(bin, name), script);
      await chmod(join(bin, name), 0o755);
    }
    for (const [command, code] of [
      ["fetch", 11],
      ["checkout", 12],
      ["diff", 13],
    ] as const) {
      for (const failures of [2, 9]) {
        const cwd = join(root, `${command}-${failures}`);
        // Git is stubbed, so provide the directory that git init would create.
        await mkdir(join(cwd, "work/repo"), { recursive: true });
        const child = Bun.spawnSync(["/bin/sh", "-c", checkout], {
          cwd,
          env: {
            PATH: `${bin}:/usr/bin:/bin`,
            REPOSITORY: repo.full_name,
            BASE_SHA: base,
            HEAD_SHA: head,
            FAIL: command,
            FAILURES: String(failures),
            ATTEMPTS: join(cwd, "attempts"),
          },
        });
        expect([command, child.exitCode]).toEqual([command, failures === 2 ? 0 : code]);
        expect(await readFile(join(cwd, "attempts"), "utf8")).toBe("x\n".repeat(3));
        if (failures === 2) expect(child.stdout.toString().trim()).toBe(head);
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("connect enables Beachside Cloud tracking via GitHub Actions OIDC", () => {
  const spy = spyOn(Beachside, "connect").mockReturnValue(undefined as never);
  try {
    connect("fixture-key", signal);
    expect(spy).toHaveBeenCalledTimes(1);
    expect(spy.mock.calls[0]![1]).toEqual({ signal, cloud: { githubActionsOidc: true } });
  } finally {
    spy.mockRestore();
  }
});

test("sandbox failures report the stage, exit code and truncation without leaking guest output", async () => {
  const { broker } = brokerFixture();
  const secret = `sk-${"x".repeat(32)}`;
  const fail = (exitCode: number | null, truncated = false): ExecOutput => ({
    exitCode,
    stdout: new TextEncoder().encode(secret),
    stderr: new TextEncoder().encode(secret),
    truncated,
    stdoutText: () => secret,
    stderrText: () => secret,
    stdoutPreview: () => ({ text: secret, shortened: false }),
    stderrPreview: () => ({ text: secret, shortened: false }),
  });

  const prepareBox: Pick<SandboxHandle, "exec"> = {
    async exec() {
      return fail(100, false);
    },
  };
  await expect(draft(prepareBox, broker, target, signal)).rejects.toMatchObject({
    name: "GuestCommandError",
    stage: "prepare",
    exitCode: 100,
    truncated: false,
  });

  const checkoutBox: Pick<SandboxHandle, "exec"> = {
    async exec(input) {
      if (!("command" in input) || input.command.kind !== "argv") throw new Error("Expected argv");
      if (input.env?.GH_ENTERPRISE_TOKEN) throw new NonzeroExitError(fail(11, false));
      return result("");
    },
  };
  const checkoutError = await draft(checkoutBox, broker, target, signal).catch(
    (error: unknown) => error,
  );
  expect(checkoutError).toBeInstanceOf(GuestCommandError);
  expect(describeFailure(checkoutError)).toEqual({
    failure: "guest_command_failed",
    stage: "checkout",
    exitCode: 11,
    truncated: false,
  });
  expect(JSON.stringify(describeFailure(checkoutError))).not.toContain(secret);

  const fxBox: Pick<SandboxHandle, "exec"> = {
    async exec(input) {
      if (!("command" in input) || input.command.kind !== "argv") throw new Error("Expected argv");
      if (input.env?.GH_ENTERPRISE_TOKEN) return result(head);
      if (input.env?.OPENROUTER_API_KEY) return fail(0, true);
      return result("");
    },
  };
  const caught = await draft(fxBox, broker, target, signal).catch((error: unknown) => error);
  expect(caught).toBeInstanceOf(GuestCommandError);
  const summary = describeFailure(caught);
  expect(summary).toEqual({
    failure: "guest_command_failed",
    stage: "fx",
    exitCode: 0,
    truncated: true,
  });
  expect(JSON.stringify(summary)).not.toContain(secret);
});

test("describeFailure classifies draft, GitHub, broker and sandbox errors without leaking secrets", async () => {
  const api = github();
  const review = reviewer(target, api.request, signal);
  const secretKey = `secret_key_${"z".repeat(16)}`;

  const badJson = await review.run(async () => "```json\n{}\n```").catch((error: unknown) => error);
  expect(badJson).toBeInstanceOf(DraftValidationError);
  expect(describeFailure(badJson)).toEqual({ failure: "invalid_draft_json" });

  const badSchema = await review
    .run(async () => JSON.stringify({ body, comments: [], [secretKey]: "leaked" }))
    .catch((error: unknown) => error);
  expect(badSchema).toBeInstanceOf(DraftValidationError);
  const schemaSummary = describeFailure(badSchema);
  expect(schemaSummary).toEqual({
    failure: "invalid_draft_schema",
    issues: [{ path: "", code: "unrecognized_keys" }],
  });
  expect(JSON.stringify(schemaSummary)).not.toContain(secretKey);
  expect(JSON.stringify(schemaSummary)).not.toContain("leaked");

  const rejected = await reviewer(
    target,
    async (route, init) => {
      if (init.method === "POST") return new Response("Line could not be resolved", { status: 422 });
      return api.request(route, init);
    },
    signal,
  )
    .run(async () => output)
    .catch((error: unknown) => error);
  expect(rejected).toBeInstanceOf(GitHubApiError);
  expect(describeFailure(rejected)).toEqual({
    failure: "github_api_error",
    action: "post_review",
    status: 422,
  });

  expect(
    describeFailure(
      new CredentialBrokerError("FORBIDDEN", "secret token bsg_123", "disabled", ["openrouter"]),
    ),
  ).toEqual({
    failure: "broker_error",
    code: "FORBIDDEN",
    reason: "disabled",
    integrations: ["openrouter"],
  });

  expect(
    describeFailure(new BeachsideError("TIMEOUT", "private detail", "none", "unknown")),
  ).toEqual({
    failure: "sandbox_error",
    code: "TIMEOUT",
    outcome: "unknown",
    retryable: true,
  });

  const cleanupSandbox = { id: "vm-1", reference: null } as unknown as SandboxHandle<true>;
  expect(
    describeFailure(
      new SandboxCleanupError(
        cleanupSandbox,
        { ok: false, error: new GuestCommandError("prepare", 100, false) },
        new BeachsideError("UNAVAILABLE", "destroy failed", "possible", "unknown"),
      ),
    ),
  ).toEqual({
    failure: "sandbox_cleanup_failed",
    code: "SANDBOX_CLEANUP_FAILED",
    retryable: false,
    cause: {
      failure: "guest_command_failed",
      stage: "prepare",
      exitCode: 100,
      truncated: false,
    },
  });

  expect(describeFailure(new UnknownPublication("private"))).toEqual({
    failure: "unknown_publication",
  });

  expect(describeFailure(new Error(`sensitive ${secretKey}`))).toEqual({
    failure: "unexpected_error",
    name: "Error",
  });
});
