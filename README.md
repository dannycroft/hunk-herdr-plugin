# Hunk Diff

Herdr plugin for opening Hunk diffs in a split pane or tab. Written in Zig.

## Install

Herdr installs a plugin by shallow-fetching a git ref, so there are two paths.

### Prebuilt (no toolchain)

The `dist` branch carries prebuilt binaries for Linux and macOS (x86_64 and
aarch64), published by CI on each release.

```bash
herdr plugin install dannycroft/hunk-herdr-plugin --ref dist
```

The `hunk-herdr` launcher picks the binary for your platform. Nothing to build.

### From source

```bash
herdr plugin install dannycroft/hunk-herdr-plugin
zig build -Doptimize=ReleaseSafe
```

Installing without `--ref dist` fetches `main`, which is source only. The
launcher builds on first run if Zig is present, but running `zig build` once
up front is clearer. Requires Zig 0.16.

## Actions

Each action renders a diff and opens it next to your work. Splits stack below
the focused pane; tabs open full screen.

| Action id | Shows | Opens in |
|---|---|---|
| `hunk.diff.worktree-split` | Unstaged working-tree changes (`hunk diff`) | split |
| `hunk.diff.worktree-tab` | Unstaged working-tree changes | tab |
| `hunk.diff.staged-split` | Staged changes (`hunk diff --staged`) | split |
| `hunk.diff.staged-tab` | Staged changes | tab |
| `hunk.diff.branch-split` | Branch vs its upstream, else `origin/main`… (`hunk diff <base>..<branch>`) | split |
| `hunk.diff.branch-tab` | Branch vs its upstream | tab |

Invoke one directly with:

```bash
herdr plugin action invoke hunk.diff.worktree-split
```

## Keybindings

Herdr ships no default keys for plugin actions, so bind them yourself in
`~/.config/herdr/config.toml`. Each binding is a `[[keys.command]]` block with
`type = "plugin_action"` and `command` set to the qualified action id:

```toml
[[keys.command]]
key = "prefix+d"
type = "plugin_action"
command = "hunk.diff.worktree-split"
description = "hunk worktree diff (split)"

[[keys.command]]
key = "prefix+alt+d"
type = "plugin_action"
command = "hunk.diff.branch-tab"
description = "hunk branch diff (tab)"
```

`prefix` is your herdr prefix key (default `ctrl+b`), so `prefix+d` means
`ctrl+b` then `d`. `description` shows up in the keybind help panel
(`prefix+?`). Reload with `herdr server reload-config` (or `prefix+shift+r`).

### Suggested bindings

- `prefix+d` → `worktree-split`: the everyday "what have I changed right now"
  glance. A split keeps your terminal visible beside the diff.
- `prefix+alt+d` → `branch-tab`: a full-screen review of the whole branch.
  Herdr's own config uses `alt` chords for user commands, and it avoids the
  taken `prefix+shift+d` (close workspace).

Pick keys that are free in your setup: the default map already uses most plain
`prefix+<letter>` keys, so `alt`/`shift` chords are the safest room to grow (see
`prefix+?` for what is bound).

## Requirements

- Herdr `0.7.0` or newer
- `hunk` or `bunx hunkdiff`
- Zig `0.16.0` only when building from source

## Theme

Set `HUNK_THEME` to pass an explicit Hunk theme:

```bash
HUNK_THEME=catppuccin-mocha
```

## How the launcher resolves the binary

`hunk-herdr` (invoked by every action) tries, in order:

1. `bin/hunk-herdr-<os>-<arch>` - the prebuilt binary shipped on `dist`.
2. `zig-out/bin/hunk-herdr` - a local `zig build`.
3. `zig build` on the fly if Zig is installed.

## Development

```bash
zig build test                       # unit tests
zig build                            # zig-out/bin/hunk-herdr
zig build run -- worktree split      # run directly
zig build -Dtarget=aarch64-linux-gnu # cross-compile check
```

## Releasing

Push a `v*` tag (or run the `release` workflow). CI cross-compiles all four
targets, force-updates the `dist` branch with source plus `bin/`, and attaches
the binaries to the GitHub Release.
