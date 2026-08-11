# elagent

A self-improving agent harness in Emacs Lisp. The agent runs inside your live
Emacs, performs tasks with tools (elisp eval, shell, files, buffers), and can
modify its own source through a git-versioned edit → test → hot-reload →
commit loop. The ERT suite is its fitness function.

Design: see [elagent-spec.md](elagent-spec.md).

## Requirements

- Emacs 29.1+
- [`llm`](https://elpa.gnu.org/packages/llm.html) ≥ 0.18 from GNU ELPA
- git
- An LLM provider API key (default provider), or any llm.el provider

## Setup

Clone this repo (it *is* the genome — keep it a git repo):

```sh
git clone <this-repo> ~/.emacs.d/elagent
```

Install llm.el (`M-x package-install RET llm RET`), then in your init:

```elisp
(add-to-list 'load-path "~/.emacs.d/elagent")
(require 'elagent)
```

For the default Claude provider, put your API key in an auth-source, e.g. in
`~/.authinfo.gpg`:

```
machine api.anthropic.com password sk-ant-...
```

Or configure any llm.el provider explicitly:

```elisp
(setq elagent-llm-provider
      (make-llm-claude :key "sk-ant-..." :chat-model "claude-opus-5"))
```

### Example: Gemini

Get an API key from [Google AI Studio](https://aistudio.google.com/apikey),
then:

```elisp
(require 'llm-gemini)
(setq elagent-llm-provider
      (make-llm-gemini :key "YOUR-GEMINI-API-KEY"
                       :chat-model "gemini-2.5-pro"))
```

To keep the key out of your init file, add to `~/.authinfo.gpg`:

```
machine generativelanguage.googleapis.com password YOUR-GEMINI-API-KEY
```

and fetch it with auth-source:

```elisp
(setq elagent-llm-provider
      (make-llm-gemini
       :key (auth-source-pick-first-password
             :host "generativelanguage.googleapis.com")
       :chat-model "gemini-2.5-pro"))
```

Note: `elagent-llm-model` only applies to the auto-configured Claude
provider; for other providers set `:chat-model` on the provider object.

### Example: Ollama (local, or over LAN)

Use a model with tool-calling support (e.g. `gemma4`, `llama3.1`,
`mistral-nemo`) — elagent's loop is driven entirely by tool calls, and a
model without them will end every session after one reply:

```elisp
(require 'llm-ollama)
(setq elagent-llm-provider
      (make-llm-ollama
       :host "192.168.x.y"   ; omit for localhost
       :chat-model "gemma4:14b"
       ;; elagent resends the system prompt, tool definitions, and the
       ;; growing transcript every iteration; Ollama's default context
       ;; window silently truncates it. Raise as VRAM allows:
       :default-chat-non-standard-params '(("num_ctx" . 32768))))
```

For LAN access, the Ollama server must listen beyond localhost: start it
with `OLLAMA_HOST=0.0.0.0 ollama serve` (or set that environment variable
in its systemd unit).

## Commands (`C-c a` prefix)

| Key | Command | Does |
|---|---|---|
| `r` | `elagent-run` | Prompt for a task, start the loop |
| `i` | `elagent-improve` | Self-improvement task, biased toward the genome tools |
| `s` | `elagent-status` | One-line session state |
| `k` | `elagent-stop` | Kill switch (checked between every step) |
| `b` | `elagent-rollback` | Interactively `git revert` a genome commit |
| `l` | `elagent-log` | Pop to `*elagent-log*` |

Everything the agent does — every prompt, tool call, result, and genome diff —
is echoed verbatim to `*elagent-log*` and to a per-session transcript in
`logs/`.

## Safety model (short version)

Tool calls auto-run; git revert is the recovery story for the genome, and the
audit log is the recovery story for everything else. What is enforced:

- Git-tracked genome files only change through `genome-edit` → `genome-commit`
  (tests in a subprocess, revert on failure, hot-reload, smoke check, commit).
  `shell`/`write-file`/`eval-elisp` side effects on tracked files are reverted.
- The test suite is append-only for the agent.
- `elagent-core.el` is the kernel: never hot-reloaded, changes apply on
  restart.
- The agent never runs `git push`.

Known limits, accepted for v1: a blocking `eval-elisp` freezes Emacs (use
`C-g`), and actions outside the genome (shell, file writes) are logged with a
`⚠ OUTSIDE WORKDIR` marker but not undoable.

## Development

Run the suite:

```sh
emacs -Q --batch -l test/elagent-test.el -f ert-run-tests-batch-and-exit
```

llm.el is not needed for the tests — the loop tests stub the LLM layer.
