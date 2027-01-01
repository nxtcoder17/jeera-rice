# nxtcoder17 assistant plugins

Small Neovim plugins built on [AgentSDK.nvim](https://agentsdk.olimorris.dev) that
share one core (`nxtcoder17.ai.assistant`).

- **`explain`** — `lua/nxtcoder17/ai/explain/init.lua`: explain the file or selected lines
- **`review`** — `lua/nxtcoder17/ai/review/init.lua`: bug + security review of the file or selected lines
- **`trace`** — `lua/nxtcoder17/ai/trace/init.lua`: trace how data and requests flow through the file or selected lines
- **`chat`** — `lua/nxtcoder17/ai/chat/init.lua`: plain chat — ask the model to work on something (with the tools), no file context
- **`assistant`** — `lua/nxtcoder17/ai/assistant/`: shared conversations, views, prompt buffer, model choice, history, tools
- **`providers`** — `lua/nxtcoder17/ai/providers/`: AgentSDK adapter configs (e.g. `commandcode.lua`) and active-provider selection

Requires Neovim 0.13+, `curl`, and AgentSDK 0.2.x (`olimorris/agentsdk.nvim`). Adapters
are configured once in `require("agentsdk").setup({ adapters = { ... } })`; the plugins
only name the adapter you give them.

## Setup

```lua
require("nxtcoder17.ai.explain").setup({ adapter = "commandcode" })
require("nxtcoder17.ai.review").setup({ adapter = "commandcode" })
require("nxtcoder17.ai.trace").setup({ adapter = "commandcode" })
require("nxtcoder17.ai.chat").setup({ adapter = "commandcode", tools = { "list_buffers", "bash" } })
```

`adapter` is an adapter name, or `{ name = "commandcode", model = "deepseek/deepseek-v4.1-flash" }`.
The same options apply to all plugins (`chat` additionally sets its own `build_prompt`
that sends only the question):

| Option                 | Default        | Meaning                                                                            |
| ---                    | ---            | ---                                                                                |
| `adapter`              | none           | Adapter name, or `{ name, model }`                                                 |
| `system_prompt`        | plugin default | Instructions sent with every request                                               |
| `default_question`     | plugin default | Question used when no inline question is given                                     |
| `prompt.filetype`      | `"markdown"`   | Filetype of the scratch prompt buffer                                              |
| `prompt.height`        | `8`            | Height of the prompt split                                                         |
| `prompt.submit_normal` | `"<CR>"`       | Normal-mode key that submits the prompt                                            |
| `prompt.submit_insert` | `"<C-s>"`      | Insert-mode key that submits the prompt                                            |
| `tools`                | `{}`           | Tools the model can call: registry names and/or inline tool specs (see Tools)      |
| `tools_config`         | `{}`           | Built-in tool options, e.g. `{ bash = { allow = { "git", "rg" }, timeout = 30 } }` |
| `instructions`         | `AGENTS.md`, `CLAUDE.md` | Project instruction files loaded from the project root into the system prompt (`false` disables; a list overrides) |
| `compact`              | `{ threshold = 0.8, max_messages = 120, keep_turns = 2 }` | Context compaction thresholds (see Context compaction) |

The `prompt` table is merged into the defaults, so a partial table is fine.

## Providers

Provider-specific AgentSDK adapter configs live in `lua/nxtcoder17/ai/providers/`:

- `providers/init.lua` — `adapters()` returns every provider's adapter config keyed by
  adapter name (pass it to `require("agentsdk").setup({ adapters = providers.adapters() })`),
  `active()` picks the adapter for this machine from `$AI_PROVIDER` (default
  `commandcode`, warns and falls back when unknown), `names()` lists them.
- `providers/commandcode.lua` — the Command Code adapter: `base = "openai"`, the
  `https://api.commandcode.ai/provider/v1/chat/completions` endpoint, API key from the
  GNOME keyring (`service commandcode`), the `CommandCode-Session-Id: ${session_id}`
  header, `reasoning_content` → reasoning events (`parse_meta`), drops `reasoning` from
  message history (`build_messages`), and `fetch_models` listing the chat-completions
  models. The model list, display names and context windows come from `GET /models`, not
  from the config; only what that endpoint doesn't report (`can_reason`, `has_vision`) is
  listed in `MODEL_CAPABILITIES`, and `model_info(id)` serves both to the model picker.

To add another provider (e.g. Claude), create `providers/claude.lua` returning its
AgentSDK adapter config — `base = "anthropic"` (HTTP, `ANTHROPIC_API_KEY`) or
`base = "acp"` with `commands = { default = { "claude-agent-acp" } }` — add `"claude"` to
the names list in `providers/init.lua`, then pick it with `AI_PROVIDER=claude` (the
default stays `commandcode`). The nvim config `lua/plugins/init.lua` wires this once:
`agentsdk.setup({ adapters = providers.adapters() })` and all four plugins get
`adapter = providers.active()` plus the shared tools / bash allow-list.

## Commands

Each plugin has just two commands: its `AI*` entry point and its history. Everything else
is a buffer key (`q`, `gm`, `gF`, `<C-c>`) or a shared global command (`:AIModel`, `:AIRename`).

| Command | Action |
| --- | --- |
| `:AIExplain [question]` / `:'<,'>AIExplain [question]` | Ask about the file, or the selected lines |
| `:AIExplainHistory [select]` | Pick a saved conversation (this adapter, this directory) and resume it |
| `:AIReview [question]` / `:'<,'>AIReview [question]` | Review the file or selected lines |
| `:AIReviewHistory [select]` | Same, for review |
| `:AITrace [question]` / `:'<,'>AITrace [question]` | Trace the file or selected lines |
| `:AITraceHistory [select]` | Same, for trace |
| `:AIChat [question]` | Plain chat about anything (see Chat) |
| `:AIChatHistory [select]` | Same, for chat |
| `:AIModel` | Shared model picker: multi-select plugins, then pick a model for each (see Model choice) |
| `:Rename <name>` | Buffer-local command on conversation buffers: rename the buffer to `<PLUGIN>: <slug>` (see Naming conversations) |

**No window opens.** `:AIExplain` / `:AIReview` / `:AITrace` / `:AIChat` (and `:XHistory`
resuming) create the conversation, stream into the hidden answer buffer (listed in
`:buffers` as `EXPLAIN: N`, `REVIEW: N`, `TRACE: N`, `CHAT: N` until named — see
Naming conversations) and show progress in notifications + the waiting line. Open that buffer in any window like any other buffer (it
gets a key-hints winbar, markdown folds and its keys work there). Resumed conversations
likewise stay hidden until you open the buffer.

`:AITrace` traces the flow through the code under `## Trace`; `:AIChat` is the plain chat
(see Chat).

## Answer buffer keys

| Key         | Mode   | Action                                                                           |
| ---         | ---    | ---                                                                              |
| `<CR>`      | normal | Open the prompt buffer (ask a follow-up)                                         |
| `<C-c>`     | normal | Stop the reply                                                                   |
| `q`         | normal | Hide the answer — it stays in `:buffers`, the session stays alive                |
| `gm`        | normal | Render the answer in place (md-render toggle; again to swap back)                |
| `gF`        | normal | Fork the conversation: a new hidden conversation with a copy of the same history |
| `]]` / `[[` | normal | Next / previous question (`## …`), wrapping around                               |
| `]a` / `[a` | normal | Next / previous answer (`### Answer`), wrapping around                           |

Every window showing the answer buffer carries a winbar with these keys and what they do:
`explain │ ]] [[ question │ ]a [a answer │ <C-c> stop │ <CR> ask │ gm render │ gF fork │ q hide` (the `AssistantKey` /
`AssistantWinBar` / `AssistantWinBarSep` highlight groups are linked to `SpecialKey` /
`WinBar` / `Comment` unless you define them).

Closing the answer window hides the buffer (listed in `:buffers` as `EXPLAIN: N` /
`REVIEW: N`), it does not end the conversation. Reopen it with `:buffer N`, or run
`:AIExplain` / `:AIReview` on the file again, and keep asking. Wiping the answer buffer
(`:bwipeout`, or `:bd`) ends it — there are no `*Close` commands.

## Prompt buffer

Follow-ups are written in a scratch buffer, not a one-line input bar:

- Created per conversation (`nofile`, `bufhidden = "hide"`, unlisted, `undolevels = 1000`),
  reused across turns; after submit its contents are cleared (not destroyed).
- Shown in a normal split below the window showing the answer (bottom of the tab when that
  window is a float), opened with `<CR>` in the answer buffer, focused in insert mode.
- **Submit**: normal-mode `<CR>`, insert-mode `<C-s>` (configurable above). Insert-mode
  `<CR>` inserts a newline as usual. After a submit the prompt *window* closes and the
  answer window gets focus; the prompt buffer is parked (cleared) and the next `<CR>`
  reopens it.
- Empty or whitespace-only submit is a no-op: nothing is sent and the text is kept.
- Submitting while a reply is still streaming is blocked with a warning; the text is kept.
- Closing the prompt window parks the buffer and keeps the draft for the next `<CR>`.

### Progress while waiting

When a prompt is sent, the answer buffer shows an italic status line right under the
question heading until the first reply event arrives:

```
_waiting for commandcode  1.4s_
```

The adapter name is included and the elapsed time ticks while waiting (so a slow
connection/credentials lookup is visible rather than silent). The line is removed as
soon as reasoning or answer text starts streaming, or when the prompt ends in
`done`/`error`/`_Stopped_`. `:AIModel` also notifies `<plugin>: connecting to
<adapter>…` while it connects to fetch the model list.

If [mini.notify](https://github.com/nvim-mini/mini.notify) is installed (`mini.nvim`),
the same progress is also shown as a notification that updates in place:

- `<plugin>: working… 1.4s` while the reply is in progress (reused for follow-ups if the
  previous notification is still showing)
- `<plugin> ready — reasoned for 12.4s · answered in 4.1s · 1.2k IN · 380 OUT · total 16.6s`
  when it finishes (removed after 8 seconds)
- `<plugin> failed — <message>` (`ERROR`) on an error, or `<plugin>: stopped` (`WARN`) when
  stopped; removed after 8 seconds

Without mini.notify, only the in-buffer status line is shown. Closing the conversation
removes its active notification.

### Metrics after a reply

When a reply finishes, the timings and token counts appear as **virtual text** after the
relevant headings (extmarks, so the markdown lines are untouched):

- after the `## question` heading: `1.2k IN · 380 OUT · total 16.6s` (tokens from the
  provider's usage, plus the total time from sending to done)
- after the `### Answer` heading: `reasoned for 12.4s · answered in 4.1s` (reasoned: time
  from sending the prompt to the first answer text, only when the model streamed
  reasoning; answered: time from first answer text to done)

Notes survive a redraw (a follow-up redraws the buffer from the session history; each
note is re-anchored to the k-th heading of its kind).

### Context and content blocks

The prompt buffer carries only the user's question. The code being discussed is the
conversation's context, captured when the command runs (`buffer`, `range`) and frozen when
the prompt opens — a visual selection changed later does not shift it.

A multiline prompt is sent verbatim; in the answer buffer its first line is the `## `
heading and the remaining lines follow below it (so the whole prompt is visible).

Question and context are sent as **two separate content blocks**:

```lua
{
  { type = "text", text = question },
  { type = "text", text = "path, lines X-Y:\n\n<code>" },
}
```

After the first request in a conversation, the session history already holds the context,
so a follow-up sends a single question block. If the context buffer is gone/unloaded by
submit time, the context is dropped with a warning and the question is sent alone.

## Chat

`chat` is a plain chat with no file or selection context: `:AIChat refactor the parser` or
`:AIChat` (default prompt) sends only the question block to the model, with whatever tools
(`list_buffers`, `bash`, `web_search`, `web_fetch`, `propose_patch`, `update_patch`, ...)
and `tools_config` are configured for it — so the model can investigate, stage patch
chunks, and run commands in the current working directory. Everything else is shared with the other plugins: hidden answer
buffer (`CHAT: N`), prompt bar follow-ups, `gm` render, `gF` fork, `:AIModel`,
`:AIChatHistory`, metrics, folding.

A chat conversation is keyed by the chat slot (the current buffer when `:AIChat` runs), like
`explain` is keyed by the file: `:AIChat` again from the same buffer continues the same
conversation (follow-ups send only the new question; the session history holds the rest),
and running `:AIChat` from another buffer starts a separate conversation.

## History

Conversations are saved by AgentSDK (`save = true` on every session) under
`stdpath("data")/agentsdk/sessions` — one file per conversation, user-readable only and
not encrypted (it holds the conversation, including any file contents sent). Sessions are
kept per adapter and per working directory, and shared by `explain`, `review` and `trace`
using the same adapter.

`:AIExplainHistory` / `:AIReviewHistory` / `:AITraceHistory` lists the saved conversations for
the current directory and adapter (`sdk.past_sessions(adapter)`) — the first line of the
first prompt and its updated time. With fzf-lua available it opens an fzf picker whose
preview pane shows the conversation rendered as markdown-ish text (`## question`,
`### Round N`, `**Reasoning**`, `### Answer`, tool lines) read from the session file;
without fzf-lua it falls back to a plain `vim.ui.select`. Picking one resumes it into the
current file buffer's conversation slot (replacing any conversation open there): the
saved messages are replayed and the answer buffer is redrawn in the same layout.
Follow-ups continue that conversation and it is saved over its old copy.

## Fork

`gF` in the answer buffer (no `:XFork` command) forks the conversation: a new standalone
conversation — its own hidden answer buffer (`EXPLAIN: N`, listed in `:buffers`) and its
own session — that starts from a copy of the current history (`session.messages` copied
with `session:set_messages`). No window opens; switch to the fork like any buffer (or run
`:AIExplain` on the file again to keep the original in the file slot — the original stays
in its slot untouched). The fork's answer buffer is redrawn from the copied messages
(questions, reasoning, answers, tool calls); prompting in either continues from the same
context and the two diverge independently. A fork can itself be forked. On an ACP agent
(`set_messages` not supported — the agent owns its history) forking warns and does
nothing.

Forking is allowed while a reply (or a subagent) is still running; the fork copies
`session.messages`, which only holds completed turns, so the in-flight question is not in
the fork. Busy warnings (`:AIExplain` again, prompt submit, model change) suggest
`<C-c>` to stop or `gF` to fork and work elsewhere.

## Naming conversations

Conversations start as `<PLUGIN>: <number>` (e.g. `CHAT: 12`). The model can name them:
the `name_conversation` tool (`{ name = "fix-login-bug" }`, safe/no approval) renames the
answer buffer to `<PLUGIN>: <slug>` — uppercase plugin, lowercase letters/digits/dashes,
max 40 chars, collisions get `-2`, `-3`, … — and renames the scratch prompt buffer
(`<PLUGIN>: <slug> [prompt]`) and an open md-render `[render]` buffer to match. When the
tool is configured the system prompt asks the model to call it once early with a short
kebab-case topic (2–4 words) and again only if the topic changes.

`:buffers` / `:ls` shows `CHAT: fix-login-bug` (the internal buffer name is a file-like
path resolved under the cwd, so it displays relative to the cwd). The topic also shows in
the winbar (`CHAT: fix-login-bug │ …`). Rename manually with the buffer-local command
`:Rename <name>` on the answer, prompt or render buffer (there is no top-level `:AIRename`).
The saved session title in `:XHistory` is still derived by AgentSDK from the first prompt.

## Model choice

`:AIModel` is one shared command registered by the assistant core (once, by the first
plugin `setup()`). It opens an fzf-lua **multi-select** list of the plugins that are set
up (each line shows the plugin and its saved model); Tab marks the plugins, Enter then
asks for a model per chosen plugin (its adapter's model list from `session.options`, set
with `session:set_option`). Each model's line shows what is known about it — its context
window and whether it reasons or takes images, e.g. `DeepSeek V4.1 Flash  [1M reasoning
vision]` — from the adapter's `model_info(id)` when it has one (providers whose details
come from their API, like Command Code) or its `models` entry. With no fzf-lua it falls
back to `vim.ui.select` on one plugin. The pick is saved per plugin, per adapter at
`stdpath("data")/nxtcoder17/ai/assistant/<plugin>.json`:

```json
{ "adapter": "commandcode", "model": "deepseek/deepseek-v4.1-flash" }
```

A saved model is used for new conversations only when the adapter name matches; it wins
over the model in `setup()`.

## Permissions

Every session uses `sdk.permissions.allow({ "read", "search" })`: an ACP agent may read and
search, anything else is rejected.

## Tools

The plugins can give the model tools to work with (`setup({ tools = { ... } })`). The
tool registry is `nxtcoder17.ai.assistant.tools`:

```lua
local tools = require("nxtcoder17.ai.assistant.tools")

-- Built-ins are registered already; enable them per plugin by name:
require("nxtcoder17.ai.explain").setup({
  adapter = "commandcode",
  tools = { "list_buffers", "bash", "web_search", "web_fetch",
    "name_conversation", "propose_patch", "update_patch", "subagent" },
  tools_config = { bash = { allow = { "git", "rg", "ls" }, timeout = 30 } },
})

-- Add your own tool once (available to every plugin that enables it by name):
tools.add({
  name = "count_words",
  description = "Count the words in a piece of text",
  parameters = { type = "object", properties = { text = { type = "string" } }, required = { "text" } },
  needs_approval = false,
  summary = function(args) return ("count words (%d chars)"):format(#(args.text or "")) end,
  -- Return the result text (or nil, err). For async tools, take ctx and call
  -- ctx.respond(text) / ctx.fail(err) later instead.
  run = function(args)
    local n = #vim.split(args.text or "", "%s+")
    return ("%d words"):format(n)
  end,
})
```

Built-in tools:

| Tool | Asks first? | What it does |
| --- | --- | --- |
| `list_buffers` | no | List loaded buffers (number, name, filetype, lines, modified) and the cwd |
| `propose_patch` | no | Stage a change as a reviewable patch chunk in the conversation's PATCH buffer (disk untouched): modify (`old_string`/`new_string`, unique unless `all`), create (`create = true` + `content`), or delete (`delete = true`) |
| `update_patch` | no | Revise an existing patch chunk in place by id (`p1`, ...), recomputing the diff from the current file on disk; bumps the revision |
| `bash` | **yes** unless on the allow-list | Run a command with `bash -c` in the project directory (or `cwd`), timeout 30s (configurable), returns stdout/stderr and exit code |
| `web_search` | no | Search the web via Jina AI (`s.jina.ai`), returning results text |
| `web_fetch` | no | Fetch a page via Jina AI reader (`r.jina.ai`) as markdown text |
| `name_conversation` | no | Rename the conversation buffer to `<PLUGIN>: <slug>` from a short topic (`{ name }`); shows in the winbar |
| `subagent` | no | Delegate a self-contained task to a subagent running in its own read-only chat buffer; returns its final answer. Call multiple times in one reply to run tasks in parallel |

**Approval.** Tools with `needs_approval = true` (like `bash` on non-allow-listed commands)
ask before running; `needs_approval` can also be a function of the arguments. `bash` decides
per command: if every segment of the command (split on `&&`, `||`, `;`, `|`, newlines)
starts with an entry in `tools_config.bash.allow` (e.g. `"git"` allows `git status`, not
`rm -rf /`), it runs without asking; anything else asks. The prompt is:
`explain: run bash (git push)?` with `Allow` / `Allow all` / `Reject`
via `vim.ui.select` (one question at a time). `Allow all` covers the rest of that reply
only; the next prompt asks again. Read-only tools run without asking. Pending questions
are dropped when a reply ends or is stopped.

**Tool calls in the answer.** Each call is a folded one-liner blockquote — `> <tool>:
\`<argument>\` <status>` — with its status `✓` done / `✗` failed. The call's output is
inside the fold: `za` on the line expands it, and the result is hidden again when the fold
is closed. Consecutive calls stack as adjacent lines:

```markdown
> bash: `git status` ✓
> propose_patch: `lua/foo.lua` ✓

▸ Reasoning · 8 lines
```

The output itself sits between the tool line and its closing fold marker, so expanding
shows the raw result (`bash` stdout/stderr, `web_search` results, patch ids, ...).
Tool results are capped at 20k chars (`tools.truncate`).

The progress notification names the running tool: `explain: working… 2.1s · bash`.
Tool results are capped at 20k chars (`tools.truncate`).

**Jina key.** `web_search` and `web_fetch` call Jina AI with `curl`. Set `JINA_API_KEY`,
or store a key in the keyring (like the Command Code key):

```sh
nix run nixpkgs#libsecret -- store --label='Jina API Key' service jina
```

Without a key the requests go out anonymously — `web_fetch` works (rate-limited), while
`web_search` requires a key. With no key configured `web_search` fails fast without a
network call, telling the model the key is missing and to use `web_fetch` instead
(so it doesn't retry into a 401).

## Project instructions

When a conversation starts, instruction files from the project root (the git top-level, or
the cwd) are read and appended to the system prompt inside
`<project_instructions path="AGENTS.md">…</project_instructions>`:

- Default file list: `AGENTS.md`, then `CLAUDE.md`; override with
  `setup({ instructions = { "AGENTS.md", ".ai/rules.md" } })`, disable with
  `instructions = false`.
- Every listed file that exists is included (in order) up to 16 KB total; the rest is
  truncated with a note. Read once per conversation (also for subagents); a resumed
  conversation re-reads them.

## Context compaction

Long conversations stay usable without hitting the model's context window:

- **Automatic**: after each finished reply, if the last known context usage reached
  `compact.threshold` (80%) of the model's `context_window`, or the message list reached
  `compact.max_messages`, the conversation is compacted.
- **Manual**: call `explain.compact()` (or the other plugin's `.compact()`), or enable the
  `compact_conversation` tool (enabled in the nvim config) so the model can trigger it: the
  tool schedules the compaction and it runs when the reply ends.
- **What it does**: a fresh one-off session summarizes the older turns into a handoff note
  (≤400 words); the session history is replaced with the last `compact.keep_turns` turns,
  and the summary is attached as a context block on the next user message. The answer
  buffer is redrawn with an italic `_Context compacted — <summary>_` line; the kept turns
  remain.

## Patch chunks and the PATCH buffer

When `propose_patch` / `update_patch` are enabled (the nvim config enables both for every
plugin), the model stages every code change as a **patch chunk** instead of editing source
files directly. The user reviews and applies/rejects each chunk themselves.

- A chunk has a stable id (`p1`, `p2`, ...) and a title, plus the target path and the
  unified diff generated from its raw `base`/`post` bytes (the diff itself is display only;
  nothing parses it back). New files and deletes are supported (`create`/`delete`).
- `propose_patch({ title, path, old_string, new_string, all? })` adds a chunk and returns
  its id; `update_patch({ id, ... })` revises it in place, recomputing from the file on
  disk. The source file is never modified by either tool.
- The chunks live in one listed, read-only buffer per conversation, named
  `<answer> [patch]` (e.g. `CHAT: fix-login-bug [patch]`), created hidden (no window opens)
  and renamed along with the conversation. Each chunk is a section whose header carries
  the path as plain text, so native `gf` / `<C-w>f` / `<C-w>v` on the path opens the file.
- Status is derived against the disk every time (no persisted state, no index):

  | Status                    | Meaning                                                                               |
  | ---                       | ---                                                                                   |
  | `● pending`               | file matches the chunk's base (or merges cleanly)                                     |
  | `✓ applied`               | the chunk's change is in the file                                                     |
  | `✗ rejected`              | rejected by the user (`gr`), kept for discussion                                      |
  | `⚠ conflict`              | the file changed so the chunk no longer applies/merges cleanly                        |
  | `r1 applied · r2 pending` | the chunk was applied at rev 1 and revised to rev 2; revise again with `update_patch` |

- **Approval by the user only**: applying is a PATCH buffer keystroke (`ga`), running a
  3-way merge (`git merge-file`) when the file changed since the chunk was generated
  (e.g. an earlier chunk touched nearby lines), writing atomically and leaving the change
  as an **unstaged worktree edit** (the git index is never touched). If a target buffer has
  unsaved changes the apply is refused with a warning; clean open buffers are reloaded
  with their cursor/scroll restored. A conflict leaves the file untouched.
- **Follow-up**: `gF` in a chunk section opens the prompt (in the same conversation) with
  the chunk id prefilled and attaches the chunk's current diff as a context block on the
  sent message; the model revises it with `update_patch`. Applied chunks keep `r1 applied`
  while the new revision is pending; rejected chunks reset to pending on revision.
- **Persisted & auditable**: chunks are saved as files under the project root,
  `<root>/.secrets/patches/<plugin>-<conversation key>/` (`<root>` = git top-level, or the
  cwd), keyed by a random key per conversation (shown in the directory name). Per chunk:
  `p1.patch` (standard unified diff — `git apply -p1` accepts it; CRLF files and missing
  trailing newlines handled), `p1.json` (id, title, path, op, rev, rejected,
  prev_rejected, applied_rev), `p1.base` / `p1.post` (raw bytes for the 3-way merge and
  later revisions), plus an append-only `events.jsonl` audit log (`propose` / `update` /
  `reject` / `apply` / `revert`, timestamps). Applied state stays derived from disk. Resuming a
  conversation (`:XHistory`) reloads its patches into the PATCH buffer; a rejected chunk
  revised later becomes `● pending (was rejected)`. `.secrets/` is gitignored.

Keys in the PATCH buffer (cursor anywhere in a chunk's section targets that chunk; winbar
shows the hints):

| Key         | Action                                                                       |
| ---         | ---                                                                          |
| `ga`        | Apply the chunk under the cursor                                             |
| `gr`        | Toggle reject / restore to pending                                           |
| `gR`        | Revert an applied chunk: restore the file to its pre-patch bytes (refuses if the file changed after apply or the buffer has unsaved edits) |
| `gF`        | Follow up on the chunk (same conversation prompt, preloaded + chunk context) |
| `]]` / `[[` | Next / previous patch section                                                |
| `q`         | Hide the PATCH window (buffer stays listed)                                  |

## Subagents

With the `subagent` tool enabled (the nvim config enables it for every plugin), the model
can delegate a self-contained task:

```lua
subagent({ prompt = "find where login retries are implemented and list files",
  title = "investigate retries", system_prompt = "Focus on src/auth." })
```

- **Own child conversation**: a fresh adapter copy/session (`save = false`, never in
  `:XHistory`), same model as the parent, its own system prompt (a short subagent prompt
  plus `system_prompt`), and only the `prompt` (not the parent conversation). Child tools
  are the parent's tools minus `name_conversation` and `subagent`; its
  `propose_patch`/`update_patch` stage chunks in the **parent's** PATCH buffer.
- **Peekable, read-only buffer**: each child gets a listed, `nomodifiable` buffer named
  `<answer> [subagent N <slug>]` (e.g. `CHAT: fix-login [subagent 1 investigate-retries]`)
  streaming the same answer layout; open it in a split/tab to watch. Its winbar shows
  `SUBAGENT N · <title> │ q hide`; `q` hides the window. No prompt buffer, no `<CR>`, no
  `:Rename`, no history entry. The buffer is closed and deleted when the child finishes
  (parent tool fold keeps the final answer). Wiping the buffer cancels the child.
- **Parallel children**: call `subagent` multiple times in one reply — each child runs
  concurrently in its own session/buffer, and the parent gets all results when they
  finish. Parent tool calls are async; the parent reply waits for its children (no detached
  background across turns — use `gF` fork to work elsewhere meanwhile).
- **Approvals**: child tool calls that need approval queue on the parent conversation
  (one `vim.ui.select` at a time, never overlapping) and are labeled
  `explain: subagent <title> · run bash (…)?`; `Allow all` covers the rest of the parent
  reply. Stopping the parent (`<C-c>`), closing it, or an error closes all active child
  sessions and deletes their buffers.

## Answer buffer layout and folding

Each turn is laid out so a multi-round reply reads at a glance — folded by default, the
buffer shows only the question, one line per reasoning block / tool call, and the final
answer:

```markdown
## <question>

> web_search: `query` ✓
> web_fetch: `https://…` ✓

▸ Reasoning · 12 lines

> bash: `git status` ✓

▸ Reasoning · 5 lines

### Answer

<the turn's final text>
```

In the source buffer the folds are explicit marker pairs (HTML comments, hidden in the
rendered view and concealed in the source view, `conceallevel=2`):

```markdown
<!-- >>> -->
<reasoning text>
<!-- <<< -->

> bash: `git status` ✓ <!-- >>> -->
<the tool output, inside the fold>
<!-- <<< -->
```

- `## <question>` — the turn boundary; `]]` / `[[` jump between turns.
- Reasoning blocks — plain text (not italic) enclosed in fold markers, folded by default.
  Fold text shows `▸ Reasoning · N lines`; `za` opens it.
- Tool calls — one-liner blockquotes `> <tool>: \`<arg>\` <status>`, folded by default;
  the output is inside the fold. Consecutive calls are adjacent lines.
- `### Answer` — only the turn's **final** text; `]a` / `[a` jump between answers.
  Intermediate text the model writes before a tool call stays as a plain paragraph.
- Folding uses `foldmethod=marker` with the explicit marker pairs (`foldlevel=0`), so it
  does not depend on text heuristics. `za` toggles the block under the cursor; `zR`/`zM`
  open/close everything. Markers are concealed with extmark conceal, and the folding
  window options apply to any window the answer buffer is shown in.
- Streaming writes chunks as they arrive: consecutive reasoning (or text) deltas land on
  the same line; switching from reasoning to text (or a tool call) closes the reasoning
  fold and starts a new block. Reasoning folds are closed before the tool call that
  follows them, so the live buffer has the same folded shape as the settled one.
- The window follows the stream only when you are at the end (cursor on the last line /
  closed fold line and the end visible). Move away to read earlier output or open a fold
  and new chunks no longer move your cursor; `G` at the end resumes following.
- At `done` the final answer gets its `### Answer` heading inserted in place — no redraw,
  so open folds, scroll position and cursor stay where they were. `render_history`
  (resume/fork) produces the same layout as the live stream.

## Markdown rendering (md-render.nvim)

Answer buffers have `filetype = "markdown"`, and
[md-render.nvim](https://github.com/delphinus/md-render.nvim) renders them to the
terminal. It is installed in the nvim config (lazy on `ft = "markdown"`).

From the answer buffer press `gm` to run md-render's **toggle** view — the rendered
answer replaces the answer buffer in place in the same window (and `gm` again swaps back
to the source answer). There is no `*Render` command: `plugin.render(kind)` stays callable
from Lua if you script it (if the answer buffer is not in a window yet, it shows it in the
current window first):

| `render(kind)`     | md-render view                                                                                  |
| ---                | ---                                                                                             |
| `toggle` (default) | In-place: the answer window swaps to the rendered view; `gm` again returns to the source answer |
| `float`            | Floating preview of the answer; follows streaming edits live; `q`/`<Esc>` closes                |
| `tab`              | Preview in a new tab (toggle)                                                                   |
| `split`            | Source answer + rendered view side by side                                                      |
| `pager`            | Full-screen pager (md-render's own pager mode)                                                  |

In the toggle's render view the winbar becomes `explain rendered │ gm back to the answer`
and `gm` is mapped on that render buffer too; `<CR>`/`za` fold, click links, etc.
(`q`/`<Esc>` don't close there — md-render's design; toggle back with `gm`).
md-render's float/tab/pager windows keep their own keys (`q`/`<Esc>`/`<C-c>` close,
`za`/`<CR>` fold/expand, click links). The scratch prompt buffers (`EXPLAIN: N [prompt]`,
`REVIEW: N [prompt]`) are never rendered: they stay raw so the markdown you type is shown
as-is. The in-place render buffer is named `<answer> [render]`; a conversation can still
be resolved from it (so `q`/`gm`/`<CR>` still work from the render view), and md-render
updates it from the answer buffer as the reply streams.

## Tests

```sh
nvim --headless --clean -u NONE \
  +'set rtp^=.' \
  +'lua vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/lazy/agentsdk.nvim"))' \
  +'lua vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/lazy/mini.nvim"))' \
  +'lua require("mini.test").setup()' \
  +'lua MiniTest.run_file("lua/nxtcoder17/ai/explain/explain_spec.lua")' +qa
```

The specs live next to their plugin: `lua/nxtcoder17/ai/explain/explain_spec.lua`,
`lua/nxtcoder17/ai/review/review_spec.lua`, `lua/nxtcoder17/ai/trace/trace_spec.lua`,
`lua/nxtcoder17/ai/chat/chat_spec.lua`, `lua/nxtcoder17/ai/assistant/tools_spec.lua`,
`lua/nxtcoder17/ai/assistant/patch_spec.lua`,
`lua/nxtcoder17/ai/assistant/subagent_spec.lua`. They use the AgentSDK scripted test
adapter and need no network or API keys.
