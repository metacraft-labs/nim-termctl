## Justfile - nim-termctl.
##
## Recipe taxonomy:
##   * Top-level aggregates: `build`, `test`, `lint`, `format` / `fmt`.
##   * `build` and `test` are `repro build` and `repro test`: the graph in
##     `repro.nim` compiles and runs every test file in the three `test-orc`
##     modes (orc + threads:on with -d:release, -d:debug, -d:danger). The
##     full charter matrix lives under `test-all` and the per-axis recipes
##     (`test-orc`, `test-arc`, `test-asan`, etc.), which call `nim`
##     directly -- those are what CI invokes per matrix cell.
##   * Hermetic flags (`--skipParentCfg --skipUserCfg`) are baked into
##     `nim-flags` so every invocation gets the same isolation.
##   * `--skipParentCfg` also switches off the repo-root `config.nims`, which
##     keeps every nimcache inside this checkout, so every `nim` invocation
##     below names its own `--nimcache:` under `.nimcache/`, in the same
##     layout the config uses: `.nimcache/<module dir>/<module>_<d|r|check>`.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

alias t := test
alias fmt := format

# Path lookups - keep the source layout discoverable.
src-paths := "--path:src --path:tests"

# Hermetic + style checks - applied to every nim invocation in this file.
nim-flags := "--skipParentCfg --skipUserCfg --styleCheck:usages --styleCheck:error"

# Per-checkout nimcache (see config.nims), relative to the recipe working
# directory, which is this file's directory.  Nim's default,
# `~/.cache/nim/<module>_<d|r>`, is shared by every checkout on the machine.
# (Relative on purpose: an absolute Windows path would lose its backslashes
# in the bash recipes.)
nimcache := ".nimcache"

# The ordered list of test files the direct `nim` recipes below run. A new
# test_*.nim goes here AND in `repro.nim`, which is what `just test` runs.
#
# The =test_windows_*= files are gated with =when defined(windows)=:
# on Linux they compile to a "skipped" suite (still a real compile) so
# that the Linux matrix catches Windows-side regressions to test
# scaffolding; on the `windows-latest` lane (=test-windows= recipe) the
# guards drop and the real-stack assertions execute.
# Three files drive POSIX-only machinery (signals, termios, openpty) and
# import std/posix, so they cannot compile for Windows; every other file
# adapts itself with `when defined(windows)` and runs on all platforms.
posix-only-tests := "tests/test_termctl_key_reporting_restore.nim tests/test_termctl_extra_restore.nim tests/test_termctl_no_leaks.nim tests/test_termctl_sigwinch_any_thread.nim tests/test_graphics_pty_negotiation.nim tests/test_termctl_end_of_input.nim"
windows-runnable-tests := "tests/test_termctl_raw_mode_round_trip.nim tests/test_termctl_restore_from_any_thread.nim tests/test_termctl_alt_screen_round_trip.nim tests/test_termctl_signal_safe_restore.nim tests/test_termctl_panic_safe_restore.nim tests/test_termctl_event_decode_corpus.nim tests/test_termctl_sigwinch_resize.nim tests/test_api_invariants.nim tests/test_windows_signals_compile.nim tests/test_windows_ctrl_c_handler.nim tests/test_windows_window_resize.nim tests/test_nimcache_is_worktree_local.nim tests/test_sixel_encoder.nim tests/test_graphics_protocols.nim"
tests := if os() == "windows" { windows-runnable-tests } else { "tests/test_termctl_raw_mode_round_trip.nim tests/test_termctl_alt_screen_round_trip.nim tests/test_termctl_signal_safe_restore.nim tests/test_termctl_panic_safe_restore.nim tests/test_termctl_key_reporting_restore.nim tests/test_termctl_restore_from_any_thread.nim tests/test_termctl_sigwinch_any_thread.nim tests/test_termctl_extra_restore.nim tests/test_termctl_event_decode_corpus.nim tests/test_termctl_sigwinch_resize.nim tests/test_termctl_no_leaks.nim tests/test_api_invariants.nim tests/test_windows_signals_compile.nim tests/test_windows_ctrl_c_handler.nim tests/test_windows_window_resize.nim tests/test_nimcache_is_worktree_local.nim tests/test_sixel_encoder.nim tests/test_graphics_protocols.nim tests/test_graphics_pty_negotiation.nim tests/test_termctl_end_of_input.nim" }

# Windows-only tests are now part of the main `tests` list (guarded with
# `when defined(windows)`). The `windows-tests` variable is kept for
# documentation / test-windows recipe symmetry but currently mirrors a
# subset of `tests`.
windows-tests := "tests/test_windows_ctrl_c_handler.nim tests/test_windows_window_resize.nim"

# --- Default targets (per repo-requirements.md) ---

# Build: the repro graph. This library has no product binary, so a bare
# `repro build` builds what its graph declares outside the `test` collection:
# every test binary, in each of the three `test-orc` modes (release, debug,
# danger). The graph is `repro.nim`.
build:
    repro build

# Test: the repro graph's `test` collection, which compiles and runs every
# test file in the three modes `test-orc` covers (orc + threads:on with
# -d:release, -d:debug and -d:danger), under the same style gate (config.nims).
# `test-orc` and the other matrix recipes below still call `nim` directly.
test:
    repro test

# Lint: nim check + nixfmt --check.
lint: lint-nim lint-nix

lint-nim:
    @mkdir -p test-logs
    nim check {{nim-flags}} {{src-paths}} --mm:orc --nimcache:{{nimcache}}/src/nim_termctl_check src/nim_termctl.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      nim check {{nim-flags}} {{src-paths}} --mm:orc --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_check $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/nim_termctl.nim src/nim_termctl/*.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

# Single-source-of-truth version bump.
bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' nim_termctl.nimble

# --- Charter matrix (memory managers x compile modes x threading) ---
#
# Each `test-<axis>` recipe runs the full test list under one configuration.
# CI runs them in parallel via the matrix in .github/workflows/ci.yml.

# Memory-manager axes.
test-arc:
    just _matrix arc release on
    just _matrix arc debug on
    just _matrix arc danger on

test-orc:
    just _matrix orc release on
    just _matrix orc debug on
    just _matrix orc danger on

test-refc:
    just _matrix refc release on
    just _matrix refc debug on
    just _matrix refc danger on

# Threading off - only meaningful on a couple of points; expensive to do
# combinatorially.
test-threads-off:
    just _matrix orc release off
    just _matrix arc release off

# Sanitizers (Linux/amd64 only).
test-asan:
    @mkdir -p test-logs
    @for mode in release danger; do \
      for t in {{tests}}; do \
        echo "[asan/$mode] $t"; \
        CC=clang CXX=clang++ \
        nim c {{nim-flags}} {{src-paths}} \
          --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
          --mm:orc -d:$mode -d:useMalloc \
          --cc:clang \
          --passC:-fsanitize=address --passL:-fsanitize=address \
          --debugger:native \
          -r $t 2>&1 | tee -a test-logs/asan-$mode.log; \
      done; \
    done

test-ubsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[ubsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --cc:clang \
        --passC:-fsanitize=undefined --passL:-fsanitize=undefined \
        -r $t 2>&1 | tee -a test-logs/ubsan.log; \
    done

test-tsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[tsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc --threads:on \
        --cc:clang \
        --passC:-fsanitize=thread --passL:-fsanitize=thread \
        -r $t 2>&1 | tee -a test-logs/tsan.log; \
    done

test-lsan:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[lsan] $t"; \
      CC=clang CXX=clang++ \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --cc:clang \
        --passC:-fsanitize=leak --passL:-fsanitize=leak \
        -r $t 2>&1 | tee -a test-logs/lsan.log; \
    done

# Valgrind memcheck - the secondary leak verification beyond LSan.
#
# `--child-silent-after-fork=yes` is required so spurious fork-time
# noise doesn't masquerade as a leak. `--error-exitcode=1` plus
# `set -euo pipefail` plus `${PIPESTATUS[0]}` means valgrind errors
# actually fail the recipe (without those, the `tee` pipe masks the
# exit code and the recipe always exits 0).
test-valgrind:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p test-logs
    for t in {{tests}}; do
      out=test-logs/valgrind-$(basename $t .nim)
      echo "[valgrind] $t"
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        --mm:orc -d:release -d:useMalloc \
        --debugger:native \
        -o:$out $t 2>&1 | tee -a test-logs/valgrind.log
      valgrind --leak-check=full --show-leak-kinds=all --error-exitcode=1 \
        --child-silent-after-fork=yes \
        --suppressions=tests/valgrind.supp \
        $out 2>&1 | tee -a test-logs/valgrind.log
      ec=${PIPESTATUS[0]}
      if [ $ec -ne 0 ]; then
        echo "valgrind reported errors for $t (exit=$ec)"
        exit $ec
      fi
    done

# Heavy-weight (100k cycle) leak tests - opt-in.
test-leaks-heavy:
    @mkdir -p test-logs
    nim c {{nim-flags}} {{src-paths}} \
      --nimcache:{{nimcache}}/tests/test_termctl_no_leaks_r \
      --mm:orc -d:release -d:nimTermctlHeavy \
      -r tests/test_termctl_no_leaks.nim 2>&1 | tee test-logs/leaks-heavy.log

# Convenience aggregate: everything CI runs on a Linux runner.
test-all: test-arc test-orc test-refc test-threads-off
    @echo "Charter primary matrix complete."

# Internal: one matrix cell.  $1=mm, $2=mode, $3=threads
_matrix mm mode threads:
    @mkdir -p test-logs
    @case "{{mode}}" in debug) sfx=_d;; *) sfx=_r;; esac; \
    for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      nim c {{nim-flags}} {{src-paths}} \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)$sfx \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

# Clean test-logs and nim caches - useful before a fresh CI-style run.
clean:
    rm -rf test-logs nim-cache .nimcache
    find tests -maxdepth 1 -type f -executable -name "test_*" -not -name "*.nim" -delete

# Benchmarks - placeholder; perf work lands with M9/M10 driver integrations.
bench:
    @echo "nim-termctl has no benchmarks yet - perf work lands with M9/M10."

# Compile the README quick-example itself so the documented event loop
# stays a real program (`pollEvent` takes the reader).
test-readme:
    @mkdir -p test-logs
    @awk 'BEGIN { p=0 } /^```nim$/ { p=1; next } /^```$/ { if (p) exit } p { print }' \
      README.md > test-logs/readme_example.nim
    nim check {{nim-flags}} {{src-paths}} --mm:orc \
      --nimcache:{{nimcache}}/tests/readme_example_check \
      test-logs/readme_example.nim 2>&1 | tee test-logs/readme.log

# --- Windows lane ---
#
# `check-windows-cross` cross-checks the Windows code path from a Linux
# host using `nim --os:windows`. This does NOT need a mingw cross
# compiler - Nim's frontend (lexer, parser, semantic check) runs to
# completion before the C compiler is invoked, so all the Windows-only
# imports (kernel32 procs, etc.) are validated.
#
# The Linux POSIX-only tests (e.g. =test_termctl_raw_mode_round_trip=)
# import =std/posix= unconditionally and therefore can't be checked
# under =--os:windows= - they are excluded from this recipe. CI's
# `windows-latest` lane (=just test-windows=) below actually executes
# the cross-platform tests + the Windows-only signal tests on a real
# Windows runner.
check-windows-cross:
    @mkdir -p test-logs
    nim check {{nim-flags}} {{src-paths}} --os:windows --mm:orc \
      --nimcache:{{nimcache}}/src/nim_termctl_check \
      src/nim_termctl.nim 2>&1 | tee test-logs/check-windows-cross.log
    @echo "[windows-cross-check] tests/test_windows_signals_compile.nim"
    nim check {{nim-flags}} {{src-paths}} --os:windows --mm:orc \
      --nimcache:{{nimcache}}/tests/test_windows_signals_compile_check \
      tests/test_windows_signals_compile.nim 2>&1 | \
      tee -a test-logs/check-windows-cross.log
    @for t in {{windows-tests}}; do \
      echo "[windows-cross-check] $t"; \
      nim check {{nim-flags}} {{src-paths}} --os:windows --mm:orc \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_check \
        $t 2>&1 | tee -a test-logs/check-windows-cross.log; \
    done
    # `nim check` stops before C generation, so it cannot see a header path
    # the C compiler will be handed. Generate the Windows C (no compiler is
    # run) and refuse an `#include` whose last separator is a backslash: on
    # a Linux host that is a path joined with the target's separator at
    # compile time, which mingw on Linux cannot open.
    @echo "[windows-cross-check] generated C include paths"
    nim c {{nim-flags}} {{src-paths}} --os:windows --cpu:amd64 --mm:orc \
      --threads:on --compileOnly \
      --nimcache:{{nimcache}}/src/nim_termctl_windows_c src/nim_termctl.nim
    ! grep -rn '#include "[^"]*\\[^"/\\]*"' {{nimcache}}/src/nim_termctl_windows_c

# Native Windows lane - run on `windows-latest` in CI. Builds and runs
# the Linux-portable test list AND the Windows-only signal tests.
test-windows:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[windows] $t"; \
      nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        -r $t 2>&1 | tee -a test-logs/windows.log; \
    done
    @for t in {{windows-tests}}; do \
      echo "[windows-only] $t"; \
      nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        --nimcache:{{nimcache}}/$(dirname $t)/$(basename $t .nim)_r \
        -r $t 2>&1 | tee -a test-logs/windows.log; \
    done
    @echo "[windows-control-ownership] original event controls and automatic owner lifetime"
    nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        --nimcache:{{nimcache}}/tests/windows_ctrl_event_control_r \
        -o:test-logs/windows_ctrl_event_control.exe tests/windows_ctrl_event_control.nim
    nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on \
        --nimcache:{{nimcache}}/tests/ctrl_owner_lifetime_controls_r \
        -o:test-logs/ctrl_owner_lifetime_controls.exe tests/ctrl_owner_lifetime_controls.nim
    pwsh -NoProfile -ExecutionPolicy Bypass -File ci/run-windows-control-probes.ps1 -OwnerImage test-logs/ctrl_owner_lifetime_controls.exe -EventImage test-logs/windows_ctrl_event_control.exe -MemoryManager orc -OutputDirectory test-logs

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
