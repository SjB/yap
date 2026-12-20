## Agents policy

Keep changes narrow and local, so each one is reviewable against the `R-...` rules
in [doc/design-rules.md](doc/design-rules.md). This applies to AI agents.

## Working with the rules

Before changing a subsystem, read the relevant sections of
[doc/design-rules.md](doc/design-rules.md), including any rules they reference.
The rules are the design contract, identified by stable `R-...` slugs (not ordinal
numbers), so they can move between sections and new ones can be added without
renumbering anything. Code, tests, and discussions refer to them by slug. For a behavior
change, find the relevant rule, update it with the implementation, and add or adjust the
corresponding tests; preserve the reason for the rule, not just the current mechanics.

Code comments may add local clarity and may name a rule by slug to anchor a local
choice, but they must not restate a rule's contract, and they must not carry
project-level rationale. A durable design invariant, a deliberate trade-off, or a
"why this changed" note belongs in the relevant `R-*` rule (or `doc/yap.txt`) or in
the commit message — not in a code comment. If a comment is just re-explaining a rule
or the filename, delete it.

## Running the tests

Yap requires Neovim 0.13 or newer (`vim.uri`, `vim.fs.mkdir`, string buffer writes).
The devShell includes Neovim, Go, Python and mini.nvim:

```sh
nix develop --command tests/run.sh  # Go, attached UI, and Lua
nix develop --command tests/fast.sh # fast Lua cases only
```

Outside the devShell, `tests/run.sh` uses `nvim` on `PATH`. Set `YAP_MINI_NVIM`
to a mini.nvim checkout, or let the runner resolve one from nixpkgs.

```sh
CGO_ENABLED=0 go test ./...                 # Go only
YAP_TEST_FILTER=winbar tests/run.sh         # Lua cases with winbar in the name
nvim --headless -u NONE -l tests/minitest.lua  # Lua suite only (no Go build)
```

The shell runner builds the agent into the cache dir (`$XDG_CACHE_HOME/yap/bin/yap`)
and keeps the headless Neovim log there too, so the checkout stays clean. `tests/suite.lua`
runs each Lua script in its own Neovim with a private home and XDG directories. A first-line
`-- yap-test: mock_name` starts `tests/mock_name.py` on a private loopback port.
Add `slow` to that header for timing-sensitive cases that need to run serially.
Failures name the script and keep its home for inspection. `tests/yap_fold_ui.lua`
checks the rendered grid of a separate embedded Neovim over MessagePack RPC.

## Supported Neovim versions

The floor is Neovim 0.13. Use its URI helpers, `buf` autocmd/keymap options,
`nvim_win_resize`, `args.win`, and string-valued buffer writes directly; no
fallbacks for older versions are needed. The devShell pins the minimum release
so tests exercise the supported floor rather than an ambient nightly editor.
Keep the floor here, in `README.md`, the health check, and `flake.nix` in sync.

## Design-rule index

The full contracts and rationale live in [doc/design-rules.md](doc/design-rules.md).
Keep their `R-*` slugs stable when moving or updating rules.

- [Conversation document and persistence](doc/design-rules.md#conversation-document-and-persistence):
  parsing, attachments, ACP sessions, context, caching, cost guards, session files,
  frontmatter, templates, skills, scratch sections and eval.
- [Backend and wire protocol](doc/design-rules.md#backend-and-wire-protocol):
  provider adapters, retries and the framed stream.
- [Tools and audit trail](doc/design-rules.md#tools-and-audit-trail):
  tool regions, MCP, compiled tools, session retrieval, sandboxing, approvals,
  live output and audit records.
- [Neovim presentation and turn lifecycle](doc/design-rules.md#neovim-presentation-and-turn-lifecycle):
  errors, health checks, highlighting, folding, streaming and completion events.
