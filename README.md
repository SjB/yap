# yap

An LLM agent whose conversation is an editable Neovim buffer. Yap can edit
files, run commands, and delegate to subagents. You work on the conversation
with the same editor you use for the code.

The Markdown buffer is the source of truth. Delete a message and the next
send leaves it out. Edit a reply and the model continues from your version.
Use undo to revisit a direction, or `:YapFork` to try another in a separate
session.

Inspired by pi and gptel.

<a href="https://www.youtube.com/watch?v=WDUlEsnRhfc">
  <img src="https://i.ibb.co/B7hzfbk/image.png" alt="Watch the demo video" width="800">
</a>
<br>
<em>Click the image to watch the demo.</em>

## A conversation is a file

Sessions are writable Markdown files and ordinary listed buffers. Switch
between them with your usual buffer navigation, arrange them in splits, and
save with `:write`. Rename a transcript with `:file` (`:f`) and write it to
give the session a permanent title instead of its generated description.

The editing details follow Neovim's conventions:

- Move between messages and tool regions with `]m`, `]u`, and `]t`; use text
  objects such as `dam` to edit whole messages.
- Fold replies, thinking, and tool output with `<leader>1/2/3`.
- Complete `@path` file references through LSP, alongside role headings and
  frontmatter. Built-in completion works by default; nvim-cmp and blink.cmp
  can use their LSP source.
- Use `:YapEval` to discuss a selection from any buffer, or `:YapEval!` to
  replace it with the model's output.

Open saved sessions with `+` for the current project or `g+` for all projects.
The picker shows live status and groups forks and subagents under their
parent. When earlier work or decisions matter, or conversational context is
missing, the agent can search past sessions and read only the relevant
messages. This is explicit retrieval, not automatic memory. Historical
content is evidence, not current instructions; stale claims need checking.
See the [reference](doc/yap.txt) under `yap-history` for the tool controls.

## Change direction while it runs

Replies stream into the conversation. You can stop a turn with `<C-c>`,
inspect running tool output with `<leader>t`, or open the scratch buffer
with `<leader>j` to prepare what comes next:

- **Steer:** submit a `# @steer` message to redirect the current turn at its
  next model boundary.
- **Queue:** submit a `# @queue` message to send one follow-up when the current
  turn finishes successfully.
- **Switch models:** use `<leader>m` to change this session's model, including
  during a turn. The change takes effect at the next model boundary without
  interrupting the current model step or tool call.

Submit scratch messages with `<C-s>`. Merely typing does not send them, and
editing an armed steer or queue cancels its authorization until you submit
it again. Transcript edits affect subsequent turns; steering is how you
change the instructions for a turn already in progress.

The winbar keeps the current task, model, spend, and context usage in view.
It also counts open sessions by state, including the one in view. Subagent
activity appears in the parent's winbar and live tool tail. Run `:YapAgents`
for a live split showing loaded children, including completed runs, their models,
rates, elapsed time, results and reported spending. Press `Enter` to inspect a
child or `x` to stop it; `q` closes the board without stopping work.

## Tools and context

Built-in tools read and edit files, run bash, fetch URLs, and delegate work
to subagents with their own session files. Independent read-only calls can
run concurrently. Parallel calls appear in the conversation before they run,
with queued or running status and their instructions available to inspect.
Each result fills its own tool region as it finishes; calls stay in their
original order. MCP servers add tools such as web search, GitHub access,
and browser control. Mark a server `lazy` to keep its tool definitions out
of context until the agent loads it.

Subagents do not inherit the parent's conversation history. Brief them on
relevant decisions and constraints. Grant `sessions` when history matters,
with a session path or search terms; the parent's directory works as a
`sessions` read path.

Templates and skills supply reusable instructions, even during a running
session. `:YapClear` replaces older tool output with audit-log references;
`:YapCompact` summarizes history. Provider-supported prompt caching reuses
stable history, while transcript edits remain authoritative.

Destructive commands and secret paths pause for Run/Deny approval. On Linux,
bash runs inside bubblewrap when it is installed; **without bubblewrap, bash
runs unsandboxed**. The optional session jail contains the editor, backend,
and other tools too. See the jail setup below.

## First run

If you already use an ACP agent such as OpenCode, build the Yap binary in
step 1 below and install the Neovim plugin. Use the agent's existing login
and configuration by adding its launch command to your Neovim setup.

```lua
require("harness").setup({
  acp_agents = { opencode = { "opencode", "acp" } },
})
```

Run `:Yap acp`, type under `# @user`, and press `<C-s>`. Use
`:Yap acp:opencode` to select the profile directly. The agent manages its
model, tools, permissions and sandbox. Yap saves the transcript as Markdown
and asks for explicit approval when the agent requests it. Follow-ups use
the original open session. After stopping, reopening, or losing the agent,
start a new ACP session. See `:help yap-acp`.

For Yap's built-in agent, follow the full setup below.

You need Neovim 0.13 or newer, Go to build the backend, and `rg` (ripgrep) on
`PATH`. Install `bwrap` (bubblewrap) on Linux for the bash sandbox.

1. From this repository, build the backend into a directory on Neovim's
   `PATH`:

   ```sh
   mkdir -p ~/.local/bin
   CGO_ENABLED=0 go build -o ~/.local/bin/yap ./agent
   ```
2. Configure a provider in `${XDG_CONFIG_HOME:-$HOME/.config}/yap/settings.json`:

   ```json
   {
     "providers": {
       "anthropic": {
         "api_key_env": "ANTHROPIC_API_KEY"
       }
     }
   }
   ```

   Set `ANTHROPIC_API_KEY` in your environment before starting Neovim. Yap
   reads provider credentials from the named environment variable; it does
   not store the credential in `settings.json`. If `XDG_CONFIG_HOME` is set,
   use that directory instead of `~/.config`.
3. Install this repository as a Neovim plugin, or append
   `vim.opt.rtp:append("/path/to/yap")` to your config, then configure a model:

   ```lua
   require("harness").setup({
     model_groups = { agent = "anthropic/claude-sonnet-5-5" },
   })
   ```

   Other setup options use their XDG-aware defaults unless you need to move
   them.
4. Run `:Yap`, type under the user heading, and press `<C-s>`.

For guided configuration after installing the plugin, run `:YapSetup` instead
of editing provider settings by hand. It asks for a credential environment-variable
name, never its value, and previews changes before writing. It preserves unrelated
settings and makes no login or paid test request. A selected model applies to this
editor; copy the displayed `model_groups` entry into your existing setup to persist
it. ChatGPT login still needs `yap login chatgpt` in a terminal.

If anything is off, run `:checkhealth harness`. It reports the editor version,
the backend binary, the provider settings and credentials, `rg`, the bash
sandbox, the session data directory and the model cache, each with the fix
when something is missing.

Native providers include OpenAI, Anthropic, Gemini, and DeepSeek. Other
OpenAI-compatible endpoints work with a `base_url`. For a ChatGPT plan
login, configure `{"providers": {"openai": {"auth": "chatgpt"}}}`, run
`yap login chatgpt`, and choose an OpenAI model in setup.

MCP is optional. Configure local stdio or HTTP servers in
`settings.json`; credentials are referenced through environment variables
rather than stored in the file. MCP calls pass through the static tool gate,
but no MCP rules are declared by default, so the server and its credentials
set their reach unless you add a rule. A server's separate elicitation request
still asks for Run/Deny approval. See `:help yap-configuration` for provider
and MCP setup.

## Controls to start with

| Key         | Action                                                                                 |
| ----------- | -------------------------------------------------------------------------------------- |
| `<C-s>`     | Send the conversation or submit a scratch message.                                     |
| `<C-c>`     | Stop the current turn.                                                                 |
| `<leader>j` | Open the scratch buffer to steer or queue. (You can just append # @user in the buffer) |
| `<leader>m` | Change this session's model.                                                           |
| `<leader>t` | Open the live tool tail.                                                               |
| `<leader>g` | Open or close the current session's guard board.                                       |
| `+` / `g+`  | Pick a saved session in this project / all projects.                                   |
| `<C-Enter>` | Pick and send a template in a session.                                                 |

In scratch, `<C-Enter>` inserts template text at the cursor without sending.
All shortcuts are configurable through `setup({ keymaps = ... })`.
See `:help yap-keymaps` for the full set.

## Display

Yap writes Markdown, so your renderer applies. Plugins that process entire
Markdown buffers can slow down on large transcripts.
[touchup](https://git.boers.email/martijn/touchup.nvim) understands Yap's
markers and renders each tool region as one block.

Tool and thinking regions are delimited by `<!-- yap:* -->` HTML comments,
which are display-only and never sent to the provider. In a plain buffer
they read as comment text, but
[render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim)
conceals HTML comments by default, hiding the marker lines and the thinking
or tool-header text inside them. Keep them visible with:

```lua
require('render-markdown').setup({
    html = {
        comment = { conceal = false },
    },
})
```

A Nerd Font is used by default. Set `nerd_font = false` in setup for plain
Unicode glyphs.

<details>
<summary>Optional Linux session jail</summary>

`programs.yap.jail` runs Neovim under bubblewrap with only the launch
directory, Yap config, and configured paths mounted. Unlike the per-command
bash sandbox, it contains the editor, backend, and other tools too. It does
not restrict network access by default; set `network = false` to disable
egress.

```nix
programs.yap = {
  enable = true;
  envFile = config.age.secrets.api-keys.path;
  jail = {
    enable = true;
    name = "nvim-investigate";
    preExec = [ "/run/wrappers/bin/tunnel" ]; # optional, runs outside bwrap
    agentsFile = "${config.home.homeDirectory}/.yap/INVESTIGATE.md";
  };
};
```

Start the launcher from the case directory; it becomes `:pwd`. See the
`programs.yap.jail.*` options for credential forwarding, extra paths, and
session-directory configuration. Session and cache roots are mounted at their
actual absolute host paths, not moved into the case directory. `sessionsDir`
selects the session root and must match `sessions_dir` in the harness config;
the cache root follows the XDG cache home. The former `sessionsInCwd` option
has been removed.

</details>

## How the agent works

Each session has a Lua frontend in Neovim and its own Go backend
(`yap serve`). On send, Yap reads the conversation from the buffer. The
backend calls the model, runs the tools it requests, and feeds their results
back until the model finishes. Replies stream into the same buffer.

```mermaid
flowchart LR
    A["Neovim buffer<br/>Editable Markdown conversation"]
    subgraph Backend["yap serve · one per session"]
        B["Agent loop"]
        C["Tools<br/>Files, bash, MCP, subagents"]
    end
    D["Provider API<br/>Selected model"]
    A -->|"Send conversation"| B
    B -->|"Request with conversation + results"| D
    D -->|"Stream reply + tool calls"| B
    B -->|"Run requested tools"| C
    C -->|"Return results"| B
    B -->|"Stream reply + tool output"| A
```

## Reference and contributing

The full reference is in [`doc/yap.txt`](doc/yap.txt), available in Neovim as
`:help yap`. Start with `yap-configuration`, `yap-keymaps`, `yap-lsp`, or
`yap-tools` for the details behind the workflows above.

Before changing behavior, read [AGENTS.md](AGENTS.md) for business rules like
the wire protocol, design rules, and test instructions. Update it when a change
affects those contracts. For contributing to the project, read
[CONTRIBUTING.md](CONTRIBUTING.md).
