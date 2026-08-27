# Agentic Engineering — a review pipeline that ships production code

Notes on running LLM agents as an **engineering process** rather than a chat box, on a
multi-tenant loyalty platform serving 13 white-labelled B2B tenants from one codebase
(NestJS + React + React Native, self-managed VPS).

This is not a demo. Everything below is from real runs against a live system where a bad
merge misroutes money.

---

## The problem

A single agent given "build feature X" produces plausible code with unearned confidence.
It cannot audit itself — the same context that wrote the bug rationalises it. On a money
path across 13 tenants, "plausible" is the failure mode, not a success criterion.

So the useful question isn't *can an agent write this code* — it's **what process makes an
agent's output trustworthy enough to merge.**

---

## The pipeline

```
brainstorm ──► written spec ──► implementation plan (N bite-sized tasks)
                                          │
                        ┌─────────────────┴─────────────────┐
                        ▼                                   ▼
              implementer agent                    adversarial reviewer
              (fresh context per task)             (separate context, told to
                        │                           hunt a named defect class)
                        └─────────────► fix loop ◄──────────┘
                                          │
                                          ▼
                            whole-branch review (strongest model)
```

Design rules that turned out to matter:

**Fresh context per task.** Implementers never inherit session history. Each gets a
generated brief containing only its requirements, the interfaces its neighbours expose,
and the global constraints. Pasting accumulated history degrades output and costs a fortune.

**The reviewer is not the implementer.** Separate agent, separate context, and it is given
the *specific defect classes* to hunt rather than "review this." Generic review prompts
produce generic praise.

**Verify the test, not just the code.** When a reviewer claims an assertion proves
something, the fix round *injects the defect the assertion is supposed to catch* and
confirms the test goes red, then reverts. A test that passes for the wrong reason is worse
than no test — it's a false negative you'll trust later.

**Mechanical work gets a cheap model; judgment gets an expensive one.** Turn count matters
more than token price: the cheapest models take 2-3× the turns on multi-step work and cost
more overall. Transcription-plus-testing goes to the cheap tier. Money-path review goes to
the strongest.

**A ledger, not memory.** Every task's commits, findings and rulings are appended to a file.
Conversation context is lost to compaction; the ledger and `git log` survive it.

---

## What it actually caught

From one feature — shared coupon scanning, 22 commits, +4237/−129, 12 tasks:

**A defect at the seam between two task groups.** Task A read a per-tenant feature flag;
Task B shipped a second entry point and never checked it. Both passed their own reviews —
neither was wrong *in isolation*. Only the whole-branch review, comparing groups, found that
the feature wasn't actually gated: an admin could have widened 2,624 already-printed QR
batches with the flag still off, creating real points liability with no audit trail.

**A lost idempotency guard in a money-reversal path.** Relaxing a status check — to fix a
genuine bug — silently removed the only thing preventing a *second* reversal. Scan records
are never deleted, so a client retry on a slow POST would have deducted every earner's
points twice, and a `GREATEST(0, …)` clamp would have hidden the over-decrement.

**Tests that proved nothing.** An assertion meant to prove a lookup was keyed on *role*
would have passed identically if keyed on *user* — which is the one defect that destroys the
entire feature. A second "no lookup happens on this path" test asserted nothing about a
lookup at all. Both were green.

**A validator that had silently blocked a tenant for weeks.** A five-member TypeScript enum
was missing two role values that existed in the database. The API rejected them before any
service ran — which explained a "business gap" nobody had connected to code.

**An already-red baseline.** The test file for the most money-critical service was failing
before the work started: 4 failed / 6 passed, and *every failing test was one exercising a
successful operation*. The happy path had no working coverage. Repaired first, with no
production code changed, because building new tests on a broken harness proves nothing.

Backend tests 146 → 174. Frontend 34 → 48. Seven fix rounds. Zero of these were found by
CI — the type checker and the test runner were structurally blind to two of them.

---

## Skills: packaging operations so they're repeatable

Ad-hoc agent runs don't compound. Recurring operations get packaged as **skills** — a
written procedure the agent loads and follows, with its own acceptance tests.

Tenant onboarding is the clearest case: provisioning a new client end-to-end (config → DB
seed → deploy → portal live → signed mobile build) is an idempotent orchestrator plus an
**18-test acceptance suite**, with a defect register recording every place the orchestrator
lies. That register is the valuable half — it converts "the script ran green" into "these
four outputs must be hand-verified because the generator is known to corrupt them."

## Agentic operations tooling

Two of these are included here as standalone, runnable scripts — generic re-implementations
of techniques built for the platform, with nothing platform-specific in them. Both work on
any repo or fleet, and both exit non-zero so they drop into cron or CI.

### [`propagation-check.sh`](./propagation-check.sh) — did fix X actually reach every branch?

On a fleet of per-customer release branches where fixes propagate by **cherry-pick, not
merge**, `git branch --contains <sha>` is wrong for *every* branch — the cherry-picked copy
is a different commit object. The command looks authoritative and tells you the opposite of
the truth.

The fix is to compare by **patch-id** (a hash of the diff, stable across cherry-picks) via
`git cherry`, with subject matching as a *separate, weaker* signal — because a pick that was
hand-resolved through a conflict has a different diff and therefore a different patch-id,
while still being the same fix. Patch-id alone under-reports those; subject alone
over-reports. It prints both verdicts distinctly rather than collapsing them into a
confident-looking boolean.

```
fix     a1b2c3d  fix(scan): reject duplicate role scan
patch   9f2c41ab8d3e7c50

BRANCH                      VERDICT    EVIDENCE
customer-a/release-2026-08   PRESENT    patch-id match (cherry-picked)
customer-b/release-2026-08   LIKELY     subject match at 3e91f2a (diff differs — verify by hand)
customer-c/release-2026-07   MISSING    no matching patch-id or subject
```

### [`fleet-drift.sh`](./fleet-drift.sh) — is what's *running* what you think you shipped?

A pipeline that pushes an image is not a deploy. Where compose files are live-edited on the
host rather than held in git, three states drift apart silently: the branch tip you believe
is live, the tag pinned on the host, and the image the container is **actually** running.

Each of these has happened: a green build against the wrong branch (a bare `actions/checkout`
with no `ref:` builds whatever it is dispatched on); a pull that no-ops because the pin still
points at the old tag; a pin bumped to a tag that was never pushed, so the pull 404s and the
old container keeps serving.

They share one failure mode — **the deploy looks successful.** Nothing errors. You discover
it when a fix you shipped days ago turns out never to have been running. So the script
compares all three per stack and alerts on *divergence* rather than on failure.

`PIN != RUNNING` is the one to act on first: the container is serving something other than
what the host is configured to start, so the next reboot silently changes production.

---

## What this does not do

Stated plainly, because the failure modes are the interesting part:

- **It does not remove the need to read the code.** Every finding above was surfaced by an
  agent and then *verified by hand* against the source before being acted on. Agents
  reported confidently wrong conclusions several times in this run.
- **It does not fix untestable code.** One critical bug lived where neither the type checker
  nor the test runner could reach it — an untyped payload in a component the test
  environment cannot load. The structural fix was extracting the logic into a pure module so
  it *could* be tested, not adding more agents.
- **It is not cheap.** A thorough review pass on a money path costs real tokens and real
  wall-clock. The tiering exists because the naive version is unaffordable.
- **It does not replace manual QA.** Behaviours no test can reach are tracked on an explicit
  manual list. A behaviour verified by nothing is the actual risk, and pretending otherwise
  is how the one Critical slipped both automated gates.

---

## Takeaway

The leverage isn't in the model. It's in the **process around it**: fresh context per unit
of work, adversarial separation between writing and reviewing, verifying that tests can
fail, and a durable record that outlives the conversation.

Judgment is still the scarce input. The agents scale how much of it gets applied.
