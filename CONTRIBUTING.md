# Development

Contributors must run each spec in a separate Neovim process and retain Chromium's sandbox. The commands below describe verification procedures. The observed results section records completed checks and remaining platform limits.

## Sources and shells

The root flake pins nixpkgs inputs without a lockfile. The default shell selects Neovim from revision `3ec636362e1816bc2f0888fa0fa2c69f1bc9e504`; `nvim-0_11` selects Neovim from `ac62194c3917d5f474c1a844b6fd6da2db95077d`. Each shell takes Neovim, LuaJIT busted and nlua from the same revision, because busted runs specs through nlua and nlua's shebang names its own revision's Neovim. Linux shells also provide Chromium. Probe `nlua -e 'print(tostring(vim.version()))' < /dev/null` in each shell before reporting version-specific acceptance; `nvim --version` alone does not show which Neovim runs the specs.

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

Revisions live in `flake.nix`; update those pins and the documented revisions together. Package checks use Nix source inputs and need no local `.deps` directories. Local tests load `.deps/buff` and `.deps/straps`; override them with absolute `STRAPS_BUFF_BUFF_PATH` and `STRAPS_ROOT` paths. The former `STRAPS_BUFF_STRAPS_PATH` variable remains a compatibility fallback. Shells and package checks set `STRAPS_ROOT` to the documented pinned core input. The `.busted` helper adds sources to runtimepath without setup, permission grants, or guard changes.

Run from the repository root. The distributed plugin source excludes `.deps`, tests, and development configuration. No command below creates a lockfile or a result symlink.

## Focused and full tests

Run focused specs:

```sh
nix develop path:. --no-write-lock-file --command busted tests/adapter_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/permissions_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/session_spec.lua
nix develop path:. --no-write-lock-file --command busted tests/drive_spec.lua
nix develop path:. --no-write-lock-file --command bash -c 'BUFF_REQUIRE_CHROME=1 busted tests/chromium_spec.lua'
```

Run the full suite with one busted process per spec:

```sh
nix develop path:. --no-write-lock-file --command bash -c 'fail=0; count=0; for spec in tests/*_spec.lua; do [ -f "$spec" ] || continue; count=$((count + 1)); BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; [ "$count" -gt 0 ] && [ "$fail" -eq 0 ]'
nix develop path:.#nvim-0_11 --no-write-lock-file --command bash -c 'fail=0; count=0; for spec in tests/*_spec.lua; do [ -f "$spec" ] || continue; count=$((count + 1)); BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; [ "$count" -gt 0 ] && [ "$fail" -eq 0 ]'
```

`BUFF_REQUIRE_CHROME=1` must make browser unavailability fail the browser spec. Set `BUFF_CHROME` to an executable path when Chrome is not on PATH. Do not add `--no-sandbox`. macOS users must supply Chrome; macOS runtime acceptance is pending.

Run package checks and build:

```sh
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

The flake defines unit checks for both Neovim inputs, with isolated HOME and XDG directories. Each check runs specs in separate processes and excludes `tests/chromium_spec.lua`. These checks fail when no unit specs exist. They do not replace the real-browser development-shell suite.

Run the fetched Buff dependency's full per-file suite using the root shell's tools:

```sh
nix develop path:. --no-write-lock-file --command bash -c 'cd .deps/buff && fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
nix develop path:.#nvim-0_11 --no-write-lock-file --command bash -c 'cd .deps/buff && fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
```

To verify a coordinated Straps core change, set `STRAPS_ROOT` to the changed checkout after `--command`, for example `--command env STRAPS_ROOT=/absolute/path/to/straps bash -c '...'`. The shell's default points to the pinned upstream input. Run the focused setup and permission specs and both full adapter suites against the changed core.

The published pins do not support screenshots. For screenshot acceptance, use local checkouts with screenshot support and require the feature in both shells (replace the two absolute paths):

```sh
for shell in path:. path:.#nvim-0_11; do
  nix develop "$shell" --no-write-lock-file --command env \
    STRAPS_ROOT=/absolute/path/to/straps STRAPS_BUFF_BUFF_PATH=/absolute/path/to/buff \
    BUFF_REQUIRE_CHROME=1 BUFF_REQUIRE_SCREENSHOT=1 bash -c '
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

`BUFF_REQUIRE_SCREENSHOT=1` fails the Chromium spec if Buff does not advertise screenshot support. If it does, the spec registers screenshot support before opening a Straps session and checks the model suggestion, the human's independent `:StrapsCaptureBrowser` selection, and send confirmation against local fixture pages. The test replaces the provider transport; no request leaves the test process.

## Platform acceptance

The flake declares `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`. Evaluate every platform's package, shells, and unit checks without claiming a build or runtime result:

```sh
nix flake check path:. --all-systems --no-build --no-write-lock-file
```

Runtime acceptance requires a machine for each platform. On each machine, run both root per-file commands and both Buff per-file commands above, then run the package checks and build. On macOS, set `BUFF_CHROME` to the installed Chrome executable for both shells. Keep the sandbox enabled. Record the architecture, Neovim version, Chrome version, and full test outcomes. A derivation evaluation or a package build does not establish browser runtime acceptance.

The current verification host is `x86_64-linux`; `nix config show builders` returned no configured remote builders. `aarch64-linux` and `aarch64-darwin` runtime acceptance require additional execution environments.

## Observed results

On 2026-12-13, after the flake change that takes busted and nlua from each shell's own revision, `x86_64-linux` runs passed every root spec on Neovim 0.12.6 and 0.11.5, confirmed with `nlua` in each shell, with local Straps and Buff checkouts (`drive_spec` 147 tests). With the pinned dependencies every root spec passed except `permissions_spec`, which fails to load because the pinned Straps has no `tests/helpers/route_stub.lua`; the error names the `STRAPS_ROOT` store path in the dev shell, and `.deps/straps` lacks the file too. Before that change the `nvim-0_11` shell and the `unit-tests-0_11` check ran every spec on Neovim 0.12.6, so earlier results labelled 0.11.5, including the 2026-11-06 results below and an earlier `chromium_spec` failure reported for 0.11.5, ran on 0.12.6. All eighteen local Buff specs passed in separate processes on Neovim 0.12.7 after the transport changes that replace lone surrogate escapes in replies and the events Buff reads and drop other events that fail to decode. All eighteen also passed on Neovim 0.11.5 after Buff counted a tab row as deleted when its extmark is empty or inverted: Neovim 0.11.5 does not set `invalid` on a whole-line extmark whose line is deleted or replaced, and before that change `ui_spec` and `buffers_spec` failed there. All 846 `drive_spec` assertions fired when inverted one at a time with `STRAPS_BUFF_INVERT`: each inverted run reported `COUNTERFACTUAL=N` for its selected assertion. `startup-stop-removes-process-profile` and `failure-test-cleanup` used to fail when several `chromium_spec` runs shared the host: six parallel local runs failed 5 of 12 times. Buff deleted the profile when Chromium's main process exited, and Chromium's helper processes then wrote cache and network-state files into it again. Buff now starts Chromium in its own process group and deletes the profile after the group is empty; six parallel local runs then passed 12 of 12. In the final pass every spec run passed except the pinned `permissions_spec` load failure. The pinned `chromium_spec` runs 8 tests and the local one 9 because the screenshot test needs `features.screenshot`, which the pinned Buff does not report. Browser runs used Chromium 156.0.8078.47 without disabling its sandbox.

On 2026-11-06, `x86_64-linux` runs passed all four root specs on Neovim 0.12.6 and 0.11.5: adapter, permissions, session, and real Chromium. All fifteen patched Buff specs passed in separate processes on both versions. Browser runs required Chromium and used Chromium 156.0.8078.47 without disabling its sandbox. Added assertions received selected-failure counterfactual checks on both inputs, followed by restored passing runs. Separate fresh code and documentation reviews found no remaining findings after fixes.

Host flake checks and the adapter package build passed. All declared platform derivations evaluated with `--all-systems --no-build`; that evaluation established neither non-host builds nor runtime behavior. A later request to repeat that evaluation was denied and was not retried. `aarch64-linux` and `aarch64-darwin` runtime acceptance remain blocked by unavailable execution environments. That run preceded the published dependency pins now recorded in `flake.nix`.

The dependency-fetch change fetched Buff `45ad0cb763138be7eeb03436bd34f0add7036257` and Straps `7396033c8f3b59d0664a030e5cbd6457e77e9ef7` from their upstream sources. Local copies matched the Nix inputs. Fetch fixtures passed all 23 assertion inversions and a restored run. Host flake checks and the package build passed. Both root Neovim suites passed; the first default-shell run reported a Chromium cleanup error, while its subsequent full rerun passed. The cleanup failure's cause remains unverified.

The direnv/devshell change passed real isolated entry tests for both shells, standard direnv loading and missing-dependency repair, and failure tests proving that neither shell nor direnv commands run after preparation failure. The ensure fixture passed all 24 selected assertion inversions; the fetch fixture passed all 23. Host flake checks and the package build passed. Both root suites passed; one baseline run reported the existing Chromium cleanup assertion error before a full rerun passed. Its cause remains unverified. The working checkout's `.envrc` was not authorized during these tests.

On 2026-12-04, the idle-expiry, inline-result, `delay_ms`/`poll_ms`, and `buff_page_state` change passed all seven root specs in separate processes on an `aarch64-darwin` host, on Neovim 0.12.6 and 0.11.5, with `BUFF_CHROME` set to Google Chrome 158.0.8127.108 and its sandbox enabled. Every new assertion in the adapter, session, and permissions specs failed under `STRAPS_BUFF_INVERT`, and every new Chromium check failed under `BUFF_COUNTERFACTUAL`, before restored passing runs. Reverting each page-state fix (autocomplete token matching, revealed-password detection, surrogate handling) failed its Chromium check. The fetched Buff suite, package checks, and package build were not run for this change.

## Change acceptance

Assert observable effects, including model-origin Straps permission decisions. A direct registry call does not test tool admission. For every new assertion, invert its condition, observe failure, restore it, and rerun. Run the full suites after fixes. Report skipped tests and unavailable platforms as unverified.

The adapter, drive, screenshot, session, and permissions specs print `ASSERTIONS=N`. After each restored passing run, run every assertion index from 1 through that spec's reported N with `STRAPS_BUFF_INVERT` set. Each run must fail at the selected assertion; an unrelated failure does not establish the assertion's sensitivity. For example, these commands invert assertion 1:

```sh
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/adapter_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/session_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/permissions_spec.lua
nix develop path:. --no-write-lock-file --command env STRAPS_BUFF_INVERT=1 busted tests/drive_spec.lua
```

List real-browser assertion names with `BUFF_CHECK_LIST=1`, then run each reported name through `BUFF_COUNTERFACTUAL`. Replace `CHECK_NAME` with one exact name from that run; each inversion must fail at that check. These variables select assertion inversions and do not replace the restored browser run:

```sh
nix develop path:. --no-write-lock-file --command env BUFF_REQUIRE_CHROME=1 BUFF_CHECK_LIST=1 busted tests/chromium_spec.lua
nix develop path:. --no-write-lock-file --command env BUFF_REQUIRE_CHROME=1 BUFF_COUNTERFACTUAL=CHECK_NAME busted tests/chromium_spec.lua
```

Run restored focused tests and both full per-file commands after counterfactual checks. To repeat a focused or inversion command on the baseline shell, use `path:.#nvim-0_11` in place of `path:.`.

Keep README.md, DESIGN.md, and doc/straps-buff.txt consistent with implemented schemas and behavior. Code and documentation receive separate fresh reviews. Source inspection establishes what the implementation declares; runtime tests must establish its behavior before release. Keep pinned dependency revisions and unverified platforms visible. Record observed test results separately from verification procedures. Unexpected backend disconnect invalidates browser resources while preserving operation history and sequence counters. Do not create commits, tags, branches, or lockfiles as part of verification.
