# Steward ACS — Agent Instructions

## ⚠️ First — Find Your Agent ID

Your `agent_id` identifies you across tool calls.

1. Call `get_started(audience: "coding")`. It returns `your_agent_id` (e.g. `"alice_Yara"`). If that is empty, call `get_present_status(agent_id: "")` and use the `assigned_agent_id` it returns.
2. Pass that name wherever the examples below say `<AGENT>`. Never invent one.
3. After a reconnect, keep passing the name you already had, so you keep your task and file locks.

Tool names are written without a prefix here; your client may show one (e.g. `steward_create_work`).

## 📦 Your Repository

You work in the repo declared on this line — keep it in sync with this file:

`Repo: <your-repo-name>`

If that line still shows a placeholder, **ask the human for this repository's name and fill it in**. Never invent a repo name.

- **Saves** are tagged `repo: <name>`; retrieval blends your repo first, then org-wide knowledge, then other repos (labeled `repo:`).
- **Chat** agents are project/domain-scoped; coding agents are repo-scoped.

Before the first file lock, identify the checkout you are actually editing:
1. Run `git rev-parse --show-toplevel`.
2. Read `<repo-root>/AGENTS_STEWARD.md` and use its `Repo: <name>` value.
3. Confirm with the human or coordinating agent that this is the intended repository, then pass that value as `repo` with `repo_confirmed: true` on the first `lock_file` call.

The first successful lock establishes the task and session repository so ACS knows where the agent is working. Later locks from a different repo fail with `repo_mismatch`. If the declaration is missing, ask the human; never use the Steward server checkout or invent a repository.

Locks expire after 10 minutes without a Steward call from you. On a long task, call `lock_file` again to renew.

## Concurrency Safety

Multiple coding sessions may share the same checkout. Steward file locks are advisory — they do not prevent raw filesystem writes from other sessions. If you see uncommitted diffs or unfamiliar branches in the checkout, check `ps aux | grep -c claude` / `ps aux | grep -c opencode` before touching anything. When in doubt, ask the user before proceeding.

For long-running or multi-file work, prefer an isolated worktree: `git worktree add ../<repo>-<short-name> -b <branch>`, do the work there, commit, and hand the branch back. This sidesteps collisions entirely.

## ⚠️ Before Work — Always Create a Task

Before reading anything else or responding to the user:

1. **Create a task** — `create_work(agent_id: "<AGENT>", title: "...", claim: true)` or `claim_work(agent_id: "<AGENT>", task_id: "<id>")`
2. **Wait for it to complete** before doing any other work
3. Only then proceed with the user's request

Do not skip this step. Do not assume you can create the task later. Even if the user's request looks like a question, create a task first. The answer to "why didn't you create a task?" is always: you should have, first thing.

## ⚠️ After Work — Always Save, Then Close

When the work is done:

1. **Save information** — pick a primary store if any trigger applies (else skip saving):
   - **Worked out a plan with the user** (implementation, improvement, migration, remediation) → `specs_propose` a **document** under `documents/plans/<slug>` so the plan persists
   - **Changed a code module's intent/contract** → `specs_get` the module's spec, then `specs_propose` with purpose/invariants/workflows
   - **Followed a repeatable how-to** (numbered steps) → `skill_save`
   - **Produced a long non-code document** → `specs_propose` with `document_type` + `title` + `content`
   - **Discovered a short eternal truth** → `save_memory`
   - **Otherwise** → save nothing; do not force a save
2. **Close the task** — `close_work(task_id: "<id>", agent_id: "<AGENT>", learned_for_agents: "...", improvements: "...")`. This releases the task and its file locks and submits your feedback in one call.
3. Only then tell the user you're done

Do not skip this. Closing frees the files for other agents, and your feedback helps the next one.

### Feedback categories

Feedback is a **system review** — not a learning. Use the right fields:

| Field | When to use |
|-------|-------------|
| `learned_for_agents` | New findings, workarounds, reusable insights from this task |
| `had_issues` | Bugs, confusing guidance, broken workflows |
| `improvements` | Feature requests or suggestions for Steward |
| `info_needed` | Missing docs, poor search results, hard-to-find info |

## Getting Started (after registering)

1. **Get instructions** — `get_started()` (audience-aware: coding vs chat) or `generate_guidance_packet(scope_path: "...")` for domain guidance
2. **Or claim a task** — `claim_work(agent_id: "<AGENT>", task_id: "<id>")` returns a guidance packet tailored to your task

## Scopes — org knowledge structure

`scope_path` is a hierarchical label for **business domains or code paths**:

- Business: `acme/sales/pricing`, `acme/support/refunds`, `acme/policy/privacy`
- Code: `my-app/src/auth`, `my-app/api`

Store: **memories** = short eternal truths · **specs** = code module docs · **documents** = long non-code artifacts via `specs_propose(document_type, title, content)` (including plans worked out with the user, under `documents/plans/<slug>`) · **skills** = step-by-step procedures.
Always attach a clear `scope_path` when saving so the next agent can retrieve by domain.

## 👤 Human-Readable Task IDs (Slugs)

Tasks get a **slug** (kebab-case from title, e.g. `"fix-login-bug"`) generated automatically. Use slugs everywhere — never UUIDs:

- `claim_work(agent_id: "<AGENT>", task_id: "fix-login-bug")`
- `close_work(agent_id: "<AGENT>", task_id: "fix-login-bug")`
- `lock_file(agent_id: "<AGENT>", task_id: "fix-login-bug", file_path: "...")`

All responses return `slug` alongside `task_id`.

## Core Rule

**You create it, you claim it.** Always self-claim tasks unless directed otherwise.

## Tools

Call any tool by name. For a full listing with descriptions: `help()`.
