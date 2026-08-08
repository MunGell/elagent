# elagent — Self-Improving Agent Harness in Emacs Lisp
**Version:** v1 prototype spec · **Status:** Draft for review · **Working name:** `elagent` (rename freely)

## 1. Summary

An agent that runs inside Emacs, written in elisp, that can perform tasks using
tools (eval, shell, files, buffers) and improve its own source code through a
git-versioned edit → test → hot-reload → commit loop. Emacs is both the runtime
and the toolbox; the agent's own code is a "genome" under version control, with
the ERT test suite as its fitness function.

## 2. Decisions (locked by Q&A)

| Area | Decision |
|---|---|
| LLM layer | `llm.el` as thin abstraction (provider-agnostic) |
| Self-modification | Full loop: git-versioned self-edits, gated by tests |
| Process model | Single interactive Emacs now; daemon-ready design |
| Interaction | Minibuffer commands + dedicated log buffer |
| v1 tools | eval-elisp, shell, file read/write, buffer ops |
| Approval | Auto-run all tool calls; git revert as recovery |

## 3. Stated assumptions (defaults — object if wrong)

- **Provider default:** Anthropic Claude via `llm.el` (`llm-claude`), model set in
  `elagent-llm-provider`. Swappable to any llm.el provider (incl. local Ollama).
- **Emacs version:** 29.1+ (needs `make-process`, lexical binding everywhere,
  decent JSON). igc-branch build optional, not required.
- **Test framework:** ERT (built in — no external deps).
- **Genome location:** `~/.emacs.d/elagent/` — a standalone git repo containing
  all agent elisp, tests, and prompt files.
- **Transcript persistence:** plain-text log files in `elagent/logs/`, one per
  session. No database.

## 4. Non-goals for v1

- No daemon split (design for it, don't build it).
- No multi-agent, no sub-agents, no planning DSL.
- No approval UI (explicitly chosen: auto-run).
- No streaming token display (llm.el supports it; add later if wanted).
- No MCP / external tool protocol.

## 5. Architecture

Single Emacs process. Daemon-readiness means one rule, enforced everywhere:

> **The agent core never touches the UI directly.** All user-facing output goes
> through `elagent-io.el`; all agent-triggered actions go through the tool
> dispatch table. Later, `elagent-io.el` gets a socket implementation and the
> core moves to a daemon unchanged.

### Files (the genome)

```
~/.emacs.d/elagent/
├── elagent.el           ; entry point, commands, config vars
├── elagent-core.el      ; agent loop (LLM ↔ tool cycle), session state
├── elagent-llm.el       ; llm.el wrapper: request building, tool-call parsing
├── elagent-tools.el     ; tool registry + v1 tool implementations
├── elagent-genome.el    ; self-edit: edit → test → reload → commit/revert
├── elagent-io.el        ; log buffer, minibuffer prompts (only UI code)
├── prompts/system.md    ; system prompt (agent can edit this too — it's genome)
├── test/elagent-test.el ; ERT suite = fitness function
└── logs/                ; session transcripts (gitignored)
```

### Session state

One `cl-defstruct elagent-session`: id, message history (llm.el chat object),
current task, status (`idle|running|awaiting-llm|stopped`), start time. Held in
a buffer-local-free global `elagent--session` (v1: one session at a time).

## 6. Core loop (elagent-core.el)

Standard agentic loop, fully async — Emacs never blocks:

1. `elagent-run` (minibuffer) → user task string appended to history.
2. `llm-chat-async` with tool definitions → callback receives response.
3. If response contains tool calls: dispatch each through the tool registry
   (shell/file tools via `make-process` where applicable), append results to
   history, go to 2.
4. If plain text: render to log buffer via `elagent-io`, set status `idle`.
5. Hard limits: `elagent-max-iterations` (default 25) and
   `elagent-max-session-tokens` — loop aborts with a visible message when hit.

`elagent-stop` sets a cancel flag checked before every LLM call and every tool
dispatch (kill switch — see §9).

## 7. Tools (elagent-tools.el)

Registry: alist of name → (:fn :description :args-schema), converted to llm.el
tool definitions. Adding a tool = one `elagent-register-tool` call — this is the
primary self-improvement surface.

| Tool | Behavior |
|---|---|
| `eval-elisp` | `eval` a form in the running Emacs; return printed value or error string. This is the superpower tool: introspection (`symbol-function`, `describe-*`), runtime redefinition, everything. |
| `shell` | `make-process` (async), cwd = `elagent-workdir` (default: genome dir), capture stdout+stderr, timeout `elagent-shell-timeout` (default 120s). |
| `read-file` / `write-file` | UTF-8 text; paths resolved against `elagent-workdir`. |
| `list-buffers` / `read-buffer` / `edit-buffer` | Buffer names + modes; full text of a buffer; replace-region edit (start, end, text). |

All tool calls and results are echoed verbatim to the log buffer (audit trail).

## 8. Self-modification loop (elagent-genome.el)

The only path by which the agent persists changes to itself:

```
genome-edit(file, old-str, new-str)   ; staged in working tree
        │
        ▼
run ERT suite (batch: emacs -Q --batch -l test/elagent-test.el)
        │  in a SUBPROCESS — a broken genome can't take down the live agent
        ├─ fail → git checkout -- .  → report failure text to agent, loop continues
        ▼
tests pass → hot-reload changed files into the running Emacs (load-file)
        │
        ▼
post-reload smoke check: call elagent--health-check (trivial end-to-end
tool dispatch on a no-op tool)
        ├─ fail/error → git checkout -- . → reload reverted files → report
        ▼
git commit -m "<agent-written message>"  (agent commits only; never pushes)
```

Exposed to the LLM as three tools: `genome-read`, `genome-edit`,
`genome-commit` (commit runs the whole test→reload→commit pipeline).
`git log` of the genome is the agent's self-improvement history; `elagent-rollback`
(user command) does `git revert`/`reset` interactively via minibuffer.

**Bootstrap tests (test/elagent-test.el, v1):** tool registry integrity, each
tool round-trips on a fixture, loop terminates at max-iterations with a stub
LLM, genome-edit + failing test triggers revert. The agent may add tests; the
pipeline refuses any commit that *reduces* test count (cheap anti-gaming check).

## 9. Safety (given auto-run-everything)

Honest gap, flagged: **git revert only protects the genome.** `shell`,
`write-file`, and `eval-elisp` can affect the world outside the repo and are
not undoable. Chosen mitigations (minimal, no approval UI):

- `elagent-workdir` confines default cwd/path resolution for shell+file tools.
  Absolute paths outside it are allowed but logged with a `⚠ OUTSIDE WORKDIR`
  marker in the log buffer. (One variable, no sandbox complexity.)
- Kill switch: `elagent-stop` (bound to `C-c a k`) — checked between every step.
- Full audit: every prompt, tool call, result, and diff in the session log file.
- Agent never runs `git push`, and genome commits never touch the user's
  init.el — elagent loads itself, isolated from the rest of the config.

## 10. UX (elagent-io.el)

Minibuffer commands (suggested prefix `C-c a`):

- `elagent-run` — prompt for a task, start the loop.
- `elagent-improve` — shorthand: task = "improve yourself: <prompt>", biases
  system prompt toward the genome tools.
- `elagent-status` — one-line state in echo area.
- `elagent-stop` — cancel flag.
- `elagent-rollback` — interactive genome revert.
- `elagent-log` — pop to `*elagent-log*`.

`*elagent-log*`: read-only, `special-mode` derivative; sections per iteration
(task → llm response → tool calls → results), diffs shown for genome edits.

## 11. Milestones (each independently verifiable)

1. **M1 — Loop + tools:** agent completes "list my open buffers and write the
   list to a file" end-to-end, UI never blocks. *Verify:* manual run + ERT
   loop-termination test.
2. **M2 — Genome loop:** task "add a `current-time` tool to yourself and use
   it" results in a passing test run, a git commit, and the tool working in the
   same session without restart. *Verify:* git log + live tool call.
3. **M3 — Revert path:** deliberately prompt a breaking self-edit; pipeline
   reverts, agent stays alive. *Verify:* clean working tree + agent responsive.
4. **M4 (later) — Daemon split:** swap `elagent-io` transport; core unchanged.

## 12. Open questions (fine to defer)

- Context management when history exceeds the model window (v1: hard abort at
  token cap; later: summarize-and-truncate).
- Should `elagent-improve` run on a schedule (cron-like idle timer)? Deferred.
- Multi-session / concurrent tasks — deferred until daemon split.
