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

- `hunk.diff.worktree-split`
- `hunk.diff.worktree-tab`
- `hunk.diff.staged-split`
- `hunk.diff.staged-tab`
- `hunk.diff.branch-split`
- `hunk.diff.branch-tab`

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
