# Contributing to straps-buff

Contributors must run each spec in a separate Neovim process and retain Chromium's sandbox. The commands below describe verification procedures. The current status section records the latest results and remaining platform limits.

## Sources and shells

The root flake pins its nixpkgs inputs by revision in `flake.nix`, and the tracked `flake.lock` records them. The default shell selects Neovim from revision `3ec636362e1816bc2f0888fa0fa2c69f1bc9e504`; `nvim-0_11` selects Neovim from `ac62194c3917d5f474c1a844b6fd6da2db95077d`. Each shell takes Neovim, LuaJIT busted and nlua from the same revision, because busted runs specs through nlua and nlua's shebang names its own revision's Neovim. Linux shells also provide Chromium. Probe `nlua -e 'print(tostring(vim.version()))' < /dev/null` in each shell before reporting version-specific acceptance; `nvim --version` alone does not show which Neovim runs the specs.

Install direnv on the host and enable its shell hook (`eval "$(direnv hook bash)"` for Bash, or `direnv hook zsh` through `eval` for Zsh). From the repository root, run `direnv allow` once. `.envrc` loads the default flake shell and prepares pinned dependencies. Nix, direnv's host hook, and checkout authorization must exist before automatic entry; the development shell also supplies the direnv executable.

Without direnv, enter either shell from the repository root:

```sh
nix develop path:. --no-write-lock-file
nix develop path:.#nvim-0_11 --no-write-lock-file
```

Both shells provide Neovim, busted, nlua, direnv, coreutils, and `fetch-deps`; Linux adds Chromium. Preparation creates missing dependencies or refreshes changed pins. Matching source markers preserve local edits and avoid repeat backups. A preparation failure aborts shell entry before its command runs. `.envrc` repeats preparation after loading the environment so cached nix-direnv environments also repair missing dependencies.

Force a refresh with `fetch-deps` inside the shell or:

```sh
nix run path:.#fetch-deps --no-write-lock-file
```

The app stages both copies before replacing `.deps/buff` and `.deps/straps`. Existing copies move to a unique `.deps/backup.XXXXXX/{buff,straps}` directory. Backups remain until you remove them. A failed replacement returns nonzero and prints recovery locations; installation can be partial. Recover each dependency from the printed backup or its unchanged destination before rerunning. The fetcher never deletes backups. Concurrent preparation is rejected by `.deps/.fetch-lock`; retry after the active fetch finishes. If a process is killed before cleanup, remove that empty lock directory only after confirming no fetch is running. `.deps/` is ignored and is not part of the repository.

Revisions live in `flake.nix`; update those pins and the documented revisions together. Package checks use Nix source inputs and need no local `.deps` directories. `tests/minimal_init.lua` loads buff.nvim from `STRAPS_BUFF_BUFF_PATH`, else `.deps/buff`. It loads Straps from `STRAPS_ROOT`, else `STRAPS_BUFF_STRAPS_PATH` (a compatibility fallback), else `.deps/straps`. Shells and package checks set `STRAPS_ROOT` to the pinned Straps input, and package checks also set `STRAPS_BUFF_BUFF_PATH`. Specs run in a shell therefore load buff.nvim from `.deps/buff` and Straps from the pinned input; those specs do not load an edit under `.deps/straps`. Override either variable with an absolute path. The `.busted` helper adds sources to runtimepath without setup, permission grants, or guard changes.

Run from the repository root. The distributed plugin source excludes `.deps`, tests, and development configuration. No command below creates a lockfile or a result symlink.

## Focused and full tests

Run focused specs:

```sh
nix develop path:. --no-write-lock-file --command busted tests/adapter_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/permissions_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/session_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/drive_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/chromium_spec.lua
```

Run the full suite with one busted process per spec:

```sh
nix develop path:. --no-write-lock-file --command bash -c 'fail=0; count=0; for spec in tests/*_spec.lua; do [ -f "$spec" ] || continue; count=$((count + 1)); busted "$spec" || fail=1; done; [ "$count" -gt 0 ] && [ "$fail" -eq 0 ]'
nix develop path:.#nvim-0_11 --no-write-lock-file --command bash -c 'fail=0; count=0; for spec in tests/*_spec.lua; do [ -f "$spec" ] || continue; count=$((count + 1)); busted "$spec" || fail=1; done; [ "$count" -gt 0 ] && [ "$fail" -eq 0 ]'
```

`tests/chromium_spec.lua` has no skip path; it fails when no browser starts. Only the buff.nvim suite under `.deps/buff` reads `BUFF_REQUIRE_CHROME`; there, `BUFF_REQUIRE_CHROME=1` makes browser unavailability a failure. Set `BUFF_CHROME` to an executable path when Chrome is not on PATH. Do not add `--no-sandbox`. macOS users must supply Chrome; macOS runtime acceptance is pending.

Run package checks and build:

```sh
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

The flake defines unit checks for the default Neovim, Neovim 0.11 and Neovim nightly, with isolated HOME and XDG directories. Each check runs specs in separate processes and excludes `tests/chromium_spec.lua`. These checks fail when no unit specs exist. They do not replace the real-browser development-shell suite.

The `unit-tests-nightly` check runs the same specs on the Neovim nightly that `flake.lock` pins, on every system that the flake supports. A weekly CI run uses the newest nightly.

Run the fetched buff.nvim dependency's full per-file suite using the root shell's tools:

```sh
nix develop path:. --no-write-lock-file --command bash -c 'cd .deps/buff && fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
nix develop path:.#nvim-0_11 --no-write-lock-file --command bash -c 'cd .deps/buff && fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
```

To verify a coordinated Straps core change, set `STRAPS_ROOT` to the changed checkout after `--command`, for example `--command env STRAPS_ROOT=/absolute/path/to/straps bash -c '...'`. The shell's default points to the pinned upstream input. Run the focused setup and permission specs and both full adapter suites against the changed core.

The pinned buff.nvim revision does not support screenshots. For screenshot acceptance, use local checkouts with screenshot support and require the feature in both shells (replace the two absolute paths):

```sh
for shell in path:. path:.#nvim-0_11; do
  nix develop "$shell" --no-write-lock-file --command env \
    STRAPS_ROOT=/absolute/path/to/straps STRAPS_BUFF_BUFF_PATH=/absolute/path/to/buff \
    BUFF_REQUIRE_SCREENSHOT=1 bash -c '
      fail=0; count=0
      for spec in tests/*_spec.lua; do
        [ -f "$spec" ] || continue
        count=$((count + 1))
        busted "$spec" || fail=1
      done
      [ "$count" -gt 0 ] && [ "$fail" -eq 0 ]
    ' || exit 1
done
```

`BUFF_REQUIRE_SCREENSHOT=1` fails the Chromium spec if buff.nvim does not advertise screenshot support. If it does, the spec registers screenshot support before opening a Straps session and checks the model suggestion, the human's independent `:StrapsCaptureBrowser` selection, and send confirmation against local fixture pages. The test replaces the provider transport; no request leaves the test process.

## Platform acceptance

The flake declares `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`. Evaluate every platform's package, shells, and unit checks without claiming a build or runtime result:

```sh
nix flake check path:. --all-systems --no-build --no-write-lock-file
```

Runtime acceptance requires a machine for each platform. On each machine, run both root per-file commands and both buff.nvim per-file commands above, then run the package checks and build. On macOS, set `BUFF_CHROME` to the installed Chrome executable for both shells. Keep the sandbox enabled. Record the architecture, Neovim version, Chrome version, and full test outcomes. A derivation evaluation or a package build does not establish browser runtime acceptance.

## Current status

On `x86_64-linux`, every root spec passed on Neovim 0.12.6 and 0.11.5 (confirmed with `nlua` in each shell) with local Straps and buff.nvim checkouts at the time of that run. With the pinned dependencies, `permissions_spec` passes (9 successes), and the pinned `chromium_spec` runs 9 tests instead of 10 because the pinned buff.nvim lacks `features.screenshot`. A Chromium cleanup assertion error that appeared in earlier baseline runs has no verified cause. An `aarch64-darwin` host passed the root specs on Neovim 0.12.6 with Google Chrome 158 and its sandbox enabled, without the buff.nvim suite, package checks or build; full `aarch64-darwin` and `aarch64-linux` runtime acceptance is not complete.

The verification host is `x86_64-linux`; `nix config show builders` returned no configured remote builders there. `aarch64-linux` and `aarch64-darwin` runtime acceptance require additional execution environments.

## Change acceptance

A change must keep tests for capability coverage, model-origin permission decisions, scoped grants, read-only children, existing guards, unchanged setup, shared sessions, stale identities, dirty buffers, disconnect, startup cancellation, reconciliation, and unknown outcomes. Sandboxed Chromium tests must assert browser effects. Assert observable effects, including model-origin Straps permission decisions. A direct registry call does not test tool admission. For every new assertion, invert its condition, observe failure, restore it, and rerun. Run the full suites after fixes. Report skipped tests and unavailable platforms as unverified.

The adapter, drive, screenshot, session, permissions, and setup specs print `ASSERTIONS=N`. After each restored passing run, run every assertion index from 1 through that spec's reported N with `STRAPS_BUFF_INVERT` set. Each run must fail at the selected assertion; an unrelated failure does not establish the assertion's sensitivity. For example, these commands invert assertion 1:

```sh
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/adapter_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/session_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/permissions_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/drive_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/screenshot_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/setup_spec.lua
```

List real-browser assertion names with `BUFF_CHECK_LIST=1`, then run each reported name through `BUFF_COUNTERFACTUAL`. Replace `CHECK_NAME` with one exact name from that run; each inversion must fail at that check. These variables select assertion inversions and do not replace the restored browser run:

```sh
nix develop path:. --no-write-lock-file --command env BUFF_CHECK_LIST=1 busted tests/chromium_spec.lua
nix develop path:. --no-write-lock-file --command env BUFF_COUNTERFACTUAL=CHECK_NAME busted tests/chromium_spec.lua
```

Run restored focused tests and both full per-file commands after counterfactual checks. To repeat a focused or inversion command on the baseline shell, use `path:.#nvim-0_11` in place of `path:.`.

Behavior changes go in `doc/straps-buff.txt` in the same change. Change `README.md` only when the change alters the description, the requirements, the install steps, the quick start, the listed features or a data disclosure; the README holds no full option reference, limits or edge cases. Record schema changes in DESIGN.md too. Code and documentation receive separate fresh reviews. Source inspection establishes what the implementation declares; runtime tests must establish its behavior before release. Keep pinned dependency revisions and unverified platforms visible. Keep the current status section to the latest results; do not add dated test logs. Do not create commits, tags, branches, or lockfiles as part of verification.
