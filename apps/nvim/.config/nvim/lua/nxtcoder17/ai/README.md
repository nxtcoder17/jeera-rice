# nxtcoder17 assistant plugins

Small Neovim plugins built on [AgentSDK.nvim](https://agentsdk.olimorris.dev) that
share one core (`nxtcoder17.ai.assistant`).

- **`explain`** — `lua/nxtcoder17/ai/explain/init.lua`: explain the file or selected lines
- **`review`** — `lua/nxtcoder17/ai/review/init.lua`: bug + security review of the file or selected lines
- **`trace`** — `lua/nxtcoder17/ai/trace/init.lua`: trace how data and requests flow through the file or selected lines
- **`chat`** — `lua/nxtcoder17/ai/chat/init.lua`: plain chat — ask the model to work on something (with the tools), no file context
- **`assistant`** — `lua/nxtcoder17/ai/assistant/`: shared conversations, views, prompt buffer, model choice, history, tools

Requires Neovim 0.13+, `curl`, and AgentSDK 0.2.x (`olimorris/agentsdk.nvim`). Adapters
are configured once in `require("agentsdk").setup({ adapters = { ... } })`; the plugins
only name the adapter you give them.

## Setup

```lua
require("nxtcoder17.ai.explain").setup({ adapter = "myai" })
require("nxtcoder17.ai.review").setup({ adapter = "myai" })
require("nxtcoder17.ai.trace").setup({ adapter = "myai" })
require("nxtcoder17.ai.chat").setup({ adapter = "myai", tools = { "read_buffer", "bash" } })
```

`adapter` is an adapter name, or `{ name = "myai", model = "deepseek/deepseek-v4-flash" }`.
The same options apply to all plugins (`chat` additionally sets its own `build_prompt`
that sends only the question):

| Option | Default | Meaning |
| --- | --- | --- |
| `adapter` | none | Adapter name, or `{ name, model }` |
| `system_prompt` | plugin default | Instructions sent with every request |
| `default_question` | plugin default | Question used when no inline question is given |
| `prompt.filetype` | `"markdown"` | Filetype of the scratch prompt buffer |
| `prompt.height` | `8` | Height of the prompt split |
| `prompt.submit_normal` | `"<CR>"` | Normal-mode key that submits the prompt |
| `prompt.submit_insert` | `"<C-s>"` | Insert-mode key that submits the prompt |
| `tools` | `{}` | Tools the model can call: registry names and/or inline tool specs (see Tools) |
| `tools_config` | `{}` | Built-in tool options, e.g. `{ bash = { allow = { "git", "rg" }, timeout = 30 } }` |

The `prompt` table is merged into the defaults, so a partial table is fine.

## Commands

Each plugin has just two commands: its `AI*` entry point and its history. Everything else
is a buffer key (`q`, `gm`, `gF`, `<C-c>`) or one shared global command (`:AIModel`).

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

**No window opens.** `:AIExplain` / `:AIReview` / `:AITrace` / `:AIChat` (and `:XHistory`
resuming) create the conversation, stream into the hidden answer buffer (listed in
`:buffers` as `explain://N`, `review://N`, `trace://N`, `chat://N`) and show progress in
notifications + the waiting line. Open that buffer in any window like any other buffer (it
gets a key-hints winbar, markdown folds and its keys work there). Resumed conversations
likewise stay hidden until you open the buffer.

`:AITrace` traces the flow through the code under `## Trace`; `:AIChat` is the plain chat
(see Chat).

## Answer buffer keys

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | normal | Open the prompt buffer (ask a follow-up) |
| `<C-c>` | normal | Stop the reply |
| `q` | normal | Hide the answer — it stays in `:buffers`, the session stays alive |
| `gm` | normal | Render the answer in place (md-render toggle; again to swap back) |
| `gF` | normal | Fork the conversation: a new hidden conversation with a copy of the same history |
| `]]` / `[[` | normal | Next / previous question (`## …`), wrapping around |
| `]a` / `[a` | normal | Next / previous answer (`### Answer`), wrapping around |

Every window showing the answer buffer carries a winbar with these keys and what they do:
`explain │ ]] [[ question │ ]a [a answer │ <C-c> stop │ <CR> ask │ gm render │ gF fork │ q hide` (the `AssistantKey` /
`AssistantWinBar` / `AssistantWinBarSep` highlight groups are linked to `SpecialKey` /
`WinBar` / `Comment` unless you define them).

Closing the answer window hides the buffer (listed in `:buffers` as `explain://N` /
`review://N`), it does not end the conversation. Reopen it with `:buffer N`, or run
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
_waiting for myai  1.4s_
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
(`read_buffer`, `write_buffer`, `bash`, `web_search`, `web_fetch`) and `tools_config` are
configured for it — so the model can investigate, change buffers, and run commands in the
current working directory. Everything else is shared with the other plugins: hidden answer
buffer (`chat://N`), prompt bar follow-ups, `gm` render, `gF` fork, `:AIModel`,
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
conversation — its own hidden answer buffer (`explain://N`, listed in `:buffers`) and its
own session — that starts from a copy of the current history (`session.messages` copied
with `session:set_messages`). No window opens; switch to the fork like any buffer (or run
`:AIExplain` on the file again to keep the original in the file slot — the original stays
in its slot untouched). The fork's answer buffer is redrawn from the copied messages
(questions, reasoning, answers, tool calls); prompting in either continues from the same
context and the two diverge independently. A fork can itself be forked. On an ACP agent
(`set_messages` not supported — the agent owns its history) forking warns and does
nothing.

## Model choice

`:AIModel` is one shared command registered by the assistant core (once, by the first
plugin `setup()`). It opens an fzf-lua **multi-select** list of the plugins that are set
up (each line shows the plugin and its saved model); Tab marks the plugins, Enter then
asks for a model per chosen plugin (its adapter's model list from `session.options`, set
with `session:set_option`). With no fzf-lua it falls back to `vim.ui.select` on one
plugin. The pick is saved per plugin, per adapter at
`stdpath("data")/nxtcoder17/ai/assistant/<plugin>.json`:

```json
{ "adapter": "myai", "model": "deepseek/deepseek-v4.1-flash" }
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
  adapter = "myai",
  tools = { "read_buffer", "list_buffers", "write_buffer", "bash", "web_search", "web_fetch" },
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
| `read_buffer` | no | Read a buffer by number/name/path (including unsaved changes) or a file from disk, numbered lines; optional `start_line`/`end_line` |
| `list_buffers` | no | List loaded buffers (number, name, filetype, lines, modified) and the cwd |
| `write_buffer` | **yes** | Replace/append/rewrite lines in a buffer (leaves it unsaved) |
| `bash` | **yes** unless on the allow-list | Run a command with `bash -c` in the project directory (or `cwd`), timeout 30s (configurable), returns stdout/stderr and exit code |
| `web_search` | no | Search the web via Jina AI (`s.jina.ai`), returning results text |
| `web_fetch` | no | Fetch a page via Jina AI reader (`r.jina.ai`) as markdown text |

**Approval.** Tools with `needs_approval = true` (like `write_buffer`) ask before running;
`needs_approval` can also be a function of the arguments. `bash` decides per command: if
every segment of the command (split on `&&`, `||`, `;`, `|`, newlines) starts with an entry
in `tools_config.bash.allow` (e.g. `"git"` allows `git status`, not `rm -rf /`), it runs
without asking; anything else asks. The prompt is:
`explain: run write_buffer (edit foo.lua lines 3-3)?` with `Allow` / `Allow all` / `Reject`
via `vim.ui.select` (one question at a time). `Allow all` covers the rest of that reply
only; the next prompt asks again. Read-only tools run without asking. Pending questions
are dropped when a reply ends or is stopped.

**Tool calls in the answer.** Each call is a folded one-liner blockquote — `> <tool>:
\`<argument>\` <status>` — with its status `✓` done / `✗` failed. The call's output is
inside the fold: `za` on the line expands it, and the result is hidden again when the fold
is closed. Consecutive calls stack as adjacent lines:

```markdown
> read_buffer: `lua/foo.lua` ✓
> bash: `git status` ✓

▸ Reasoning · 8 lines
```

The output itself sits between the tool line and its closing fold marker, so expanding
shows the raw result (`read_buffer` numbered lines, `bash` stdout/stderr, `web_search`
results, ...). Tool results are capped at 20k chars (`tools.truncate`).

The progress notification names the running tool: `explain: working… 2.1s · read_buffer`.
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

> read_buffer: `lua/foo.lua` ✓ <!-- >>> -->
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

| `render(kind)` | md-render view |
| --- | --- |
| `toggle` (default) | In-place: the answer window swaps to the rendered view; `gm` again returns to the source answer |
| `float` | Floating preview of the answer; follows streaming edits live; `q`/`<Esc>` closes |
| `tab` | Preview in a new tab (toggle) |
| `split` | Source answer + rendered view side by side |
| `pager` | Full-screen pager (md-render's own pager mode) |

In the toggle's render view the winbar becomes `explain rendered │ gm back to the answer`
and `gm` is mapped on that render buffer too; `<CR>`/`za` fold, click links, etc.
(`q`/`<Esc>` don't close there — md-render's design; toggle back with `gm`).
md-render's float/tab/pager windows keep their own keys (`q`/`<Esc>`/`<C-c>` close,
`za`/`<CR>` fold/expand, click links). The scratch prompt buffers (`explain-prompt://N`,
`review-prompt://N`) are never rendered: they stay raw so the markdown you type is shown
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
`lua/nxtcoder17/ai/chat/chat_spec.lua`, `lua/nxtcoder17/ai/assistant/tools_spec.lua`. They use
the AgentSDK scripted test adapter and need no network or API keys.
