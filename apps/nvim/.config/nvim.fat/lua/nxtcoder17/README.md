# nxtcoder17 assistant plugins

Small Neovim plugins built on [AgentSDK.nvim](https://agentsdk.olimorris.dev) that
share one core (`nxtcoder17.assistant`).

- **`explain`** — `lua/nxtcoder17/explain/init.lua`: explain the file or selected lines
- **`review`** — `lua/nxtcoder17/review/init.lua`: bug + security review of the file or selected lines
- **`trace`** — `lua/nxtcoder17/trace/init.lua`: trace how data and requests flow through the file or selected lines
- **`assistant`** — `lua/nxtcoder17/assistant/`: shared conversations, views, prompt buffer, model choice, history

Requires Neovim 0.13+, `curl`, and AgentSDK 0.2.x (`olimorris/agentsdk.nvim`). Adapters
are configured once in `require("agentsdk").setup({ adapters = { ... } })`; the plugins
only name the adapter you give them.

## Setup

```lua
require("nxtcoder17.explain").setup({ adapter = "myai" })
require("nxtcoder17.review").setup({ adapter = "myai" })
```

`adapter` is an adapter name, or `{ name = "myai", model = "deepseek/deepseek-v4-flash" }`.
The same options apply to both plugins:

| Option | Default | Meaning |
| --- | --- | --- |
| `adapter` | none | Adapter name, or `{ name, model }` |
| `system_prompt` | plugin default | Instructions sent with every request |
| `default_question` | plugin default | Question used when no inline question is given |
| `prompt.filetype` | `"markdown"` | Filetype of the scratch prompt buffer |
| `prompt.height` | `8` | Height of the prompt split |
| `prompt.submit_normal` | `"<CR>"` | Normal-mode key that submits the prompt |
| `prompt.submit_insert` | `"<C-s>"` | Insert-mode key that submits the prompt |

The `prompt` table is merged into the defaults, so a partial table is fine.

## Commands

Each plugin prefixes its commands with its name (`Explain` / `Review`):

| Command | Action |
| --- | --- |
| `:Explain [question]` / `:'<,'>Explain [question]` | Ask about the file, or the selected lines |
| `:ExplainModel` | Pick the model for this conversation's session (saved, see below) |
| `:ExplainStop` | Stop the reply in progress |
| `:ExplainClose` | Close the conversation and its buffers |
| `:ExplainRender [toggle\|float\|tab\|split\|pager]` | Render the answer markdown with md-render (default `toggle`) |
| `:ExplainHistory` | Pick a saved conversation (this adapter, this directory) and resume it |

**No window opens.** `:Explain` / `:Review` / `:Trace` (and `:XHistory` resuming) create
the conversation, stream into the hidden answer buffer (listed in `:buffers` as
`explain://N`, `review://N`, `trace://N`) and show progress in notifications + the waiting
line. Open that buffer in any window like any other buffer (it gets a key-hints winbar,
markdown folds and its keys work there). Resumed conversations likewise stay hidden until
you open the buffer.

`:Review`, `:ReviewModel`, `:ReviewStop`, `:ReviewClose`, `:ReviewRender`,
`:ReviewHistory` work the same. `:Trace`, `:TraceModel`, `:TraceStop`, `:TraceClose`,
`:TraceRender`, `:TraceHistory` work the same too (`:Trace` traces the flow through the
code under `## Trace`).

## Answer buffer keys

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | normal | Open the prompt buffer (ask a follow-up) |
| `<C-c>` | normal | Stop the reply |
| `q` | normal | Hide the answer — it stays in `:buffers`, the session stays alive |
| `gm` | normal | Render the answer in place (md-render toggle; again to swap back) |

Every window showing the answer buffer carries a winbar with these keys and what they do:
`explain │ <C-c> stop │ <CR> ask │ gm render │ q hide` (the `AssistantKey` /
`AssistantWinBar` / `AssistantWinBarSep` highlight groups are linked to `SpecialKey` /
`WinBar` / `Comment` unless you define them).

Closing the answer window hides the buffer (listed in `:buffers` as `explain://N` /
`review://N`), it does not end the conversation. Reopen it with `:buffer N`, or run
`:Explain` / `:Review` on the file again, and keep asking. `:ExplainClose` /
`:ReviewClose` or wiping the answer buffer (`:bwipeout`) ends it.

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
`done`/`error`/`_Stopped_`. `:ExplainModel`/`:ReviewModel` also notify
`<plugin>: connecting to <adapter>…` while it connects to fetch the model list.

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
- after the `### Reasoning` heading: `reasoned for 12.4s` (time from sending the prompt to
  the first answer text; only when the model streamed reasoning)
- after the `### Answer` heading: `answered in 4.1s` (time from first answer text to done)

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

## History

Conversations are saved by AgentSDK (`save = true` on every session) under
`stdpath("data")/agentsdk/sessions` — one file per conversation, user-readable only and
not encrypted (it holds the conversation, including any file contents sent). Sessions are
kept per adapter and per working directory, and shared by `explain`, `review` and `trace`
using the same adapter.

`:ExplainHistory` / `:ReviewHistory` / `:TraceHistory` lists the saved conversations for
the current directory and adapter (`sdk.past_sessions(adapter)`) — the first line of the
first prompt and its updated time. With fzf-lua available it opens an fzf picker whose
preview pane shows the conversation rendered as markdown-ish text (`## question`,
`### Reasoning`, `### Answer`, tool lines) read from the session file; without fzf-lua it
falls back to a plain `vim.ui.select`. Picking one resumes it into the current file
buffer's conversation slot (replacing any conversation open there): the saved messages
are replayed and the answer buffer is redrawn (`## question`, `### Reasoning`,
`### Answer`). Follow-ups continue that conversation and it is saved over its old copy.

## Model choice

`:ExplainModel` / `:ReviewModel` connects the session, lists the adapter's models from
`session.options`, and sets the pick with `session:set_option`. The pick is saved per
plugin, per adapter at `stdpath("data")/nxtcoder17/assistant/<plugin>.json`:

```json
{ "adapter": "myai", "model": "deepseek/deepseek-v4.1-flash" }
```

A saved model is used for new conversations only when the adapter name matches; it wins
over the model in `setup()`.

## Permissions

Every session uses `sdk.permissions.allow({ "read", "search" })`: an ACP agent may read and
search, anything else is rejected.

## Markdown folding

Answer windows use treesitter markdown section folding:

- `foldmethod = expr`, `foldexpr = v:lua.vim.treesitter.foldexpr()`, `foldlevel = 99` → everything is
  **expanded by default**.
- Each markdown section is a fold: `## question`, `### Reasoning`, `### Answer`.
- With the cursor on `### Reasoning`, `za` folds the reasoning block (heading + its text)
  and leaves `### Answer` visible; `za` again reopens it.
- The folding window options are applied to any window the answer buffer is shown in
  (when you open it with `:buffer`, a picker, ...).

## Markdown rendering (md-render.nvim)

Answer buffers have `filetype = "markdown"`, and
[md-render.nvim](https://github.com/delphinus/md-render.nvim) renders them to the
terminal. It is installed in the nvim config (lazy on `ft = "markdown"`).

From the answer buffer press `gm` to run md-render's **toggle** view — the rendered
answer replaces the answer buffer in place in the same window (and `gm` again swaps back
to the source answer). Or use the command (if the answer buffer is not in a window yet,
`:ExplainRender` shows it in the current window first):

| `:ExplainRender …` / `:ReviewRender …` | md-render view |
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
be resolved from it (so `:ExplainRender` / `:ExplainStop` etc. work from the render
view), and md-render updates it from the answer buffer as the reply streams.

## Tests

```sh
nvim --headless --clean -u NONE \
  +'set rtp^=.' \
  +'lua vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/lazy/agentsdk.nvim"))' \
  +'lua vim.opt.rtp:append(vim.fn.expand("~/.local/share/nvim/lazy/mini.nvim"))' \
  +'lua require("mini.test").setup()' \
  +'lua MiniTest.run_file("lua/tests/explain_spec.lua")' +qa
```

The same for `lua/tests/review_spec.lua`. They use the AgentSDK scripted test adapter and
need no network or API keys.
