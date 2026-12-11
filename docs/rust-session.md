# Rust session settings

In a Rust buffer, press **Space r s** (`<leader>rs`) or run `:RustSession`.
Wait for Rust Analyzer to attach before opening the picker.

- `j` / `k`: move between settings.
- `Space` / `Enter`: toggle a feature or open the target selector.
- `q` / `Esc`, or closing the window: apply the choices.
- `Ctrl-C`: discard this round of edits.
- `r`: restore the selected package's project defaults and close.

For `micro-tictactoe/src/bin/sim-ui.rs`, choose:

1. **Target → Host: aarch64-apple-darwin**.
2. **Check → bin: sim-ui (requires simulator)**.
3. Enable **simulator** under Declared features.
4. Close with `q` or `Esc`.

The binary selector keeps Cargo from checking the firmware binary for your
desktop. Default features can stay enabled for this project, whose default
feature set is empty.

## Scope and behavior

Choices live only in this Neovim process, keyed by Rust Analyzer's workspace.
They survive server restarts and settings reloads within that process. Restarting
Neovim restores the usual configuration. No project files, toolchains, or
installed targets are changed.

The current buffer determines the Cargo package, regardless of Neovim's working
directory. A virtual workspace prompts for a member. Cargo metadata supplies
declared features, optional dependency features, binaries, examples, tests, and
libraries. Metadata discovery is offline and does not build the project.

**Cargo default** lets Cargo use its normal configuration hierarchy and
environment. **Host** supplies an explicit target triple, overriding an embedded
default. The target selector puts installed targets first, followed by the
toolchain's other supported targets. Selecting an unavailable target requires
installing its standard library separately; the picker never installs it.

Feature checkboxes represent explicit requests. Cargo may also enable features
through defaults, dependencies, or other features. **All features** retains your
explicit selections so you can turn it off without losing them. Feature names
are qualified by package to avoid workspace ambiguity. Choices retained for
other members remain available to analysis; member Cargo checks receive only
applicable feature requests. Switching members clears the previous binary or
example selection.

Settings affect every buffer sharing the Rust Analyzer client. One client has
one analysis target and one current package/check scope. A member selection does
not hide other workspace members from analysis. Use separate Neovim sessions
when you need simultaneous firmware and desktop targets. If Rustaceanvim has
combined unrelated workspaces into one client, the picker refuses to configure
a secondary workspace through the primary client's settings.

Closing the picker updates both live LSP settings and the generated Cargo
check/build-script commands, then notifies Rust Analyzer to refresh. The existing
member-directory Cargo configuration discovery and Clippy selection are kept.
Explicit custom override commands remain untouched; the picker reports that
their arguments need separate management rather than applying partial settings.

## Layout and verification

- `lua/configs/lsp/rust.lua`: Rustaceanvim integration and buffer mapping.
- `lua/configs/lsp/rust/session.lua`: discovery, in-memory choices, Cargo commands,
  and live LSP updates.
- `lua/configs/lsp/rust/picker.lua`: native floating window and selectors.
- `scripts/rust-session-smoke.lua`: settings, workspace isolation, reset, command
  flags, quoting, and runtime watcher preservation checks.

Run the existing `scripts/rust-settings-smoke.lua` and the new
`scripts/rust-session-smoke.lua` after normal startup, using the same invocation
style as `scripts/smoke.lua`.

Validation passed on Neovim 0.12.5 and 0.11.7. Live integration checks used an offline temporary workspace with a
feature-gated simulator, a different default target, and incompatible firmware
and simulator settings. They exercised discovery and picker actions, then checked
compiler diagnostics appearing, clearing, and returning without a server restart,
including a settings reload.

References: [Rust Analyzer settings](https://rust-analyzer.github.io/book/configuration.html),
[Cargo features](https://doc.rust-lang.org/cargo/reference/features.html),
[Cargo configuration](https://doc.rust-lang.org/cargo/reference/config.html).
