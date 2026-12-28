## Reprobuild project file for nim-termctl.
##
## **Typed-Cross-Project-Deps rollout, Wave-0 leaf.** ``nim-termctl`` is a
## pure-Nim leaf library — cross-platform terminal control (raw mode,
## alt-screen, mouse capture, cursor/SGR control, structured key/mouse
## event decoding, signal-safe restoration, Win32 console-mode + ConPTY).
## It has NO in-scope sibling build dependency: it compiles purely against
## its own ``src/`` tree and the Nim stdlib (``std/posix``, ``std/termios``,
## Win32 ``importc`` surfaces). The ``test_helpers.nim`` module mentions
## nim-pty as an optional aid but the shipped code opens a pty pair via a
## direct ``openpty(3)`` ``importc`` — there is no ``../nim-pty`` path, no
## sibling binary, and no sibling ``requires`` — so there is no
## ``uses: "<sibling>"`` edge, only the toolchain floor.
##
## A Mode 1 / Mode 3 hybrid (per
## ``reprobuild-specs/Three-Mode-Convention-System.md``) modelled on the
## canonical ``runquota/repro.nim`` / ``nim-stackable-hooks/repro.nim``
## leaf recipes:
##
## * Declares the upstream tool dependencies via ``uses:`` so consumers
##   that depend on this repo (via ``uses: "nim_termctl"``) pick up the
##   same toolchain floor the nimble file's ``requires "nim >= 2.0.0"``
##   implies.
## * Declares ``library nim_termctl`` so consumers can express a workspace
##   dependency on this repo. The importable umbrella is
##   ``src/nim_termctl.nim`` (re-exporting the submodules under
##   ``src/nim_termctl/``); the ``src/`` tree is what the repo's
##   ``Justfile`` puts on ``--path`` (``--path:src``).
## * Emits, per test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>``
##   and an EXECUTE edge (``edge.testBinary.run``) that runs it — the
##   two-edge test template from ``reprobuild-specs/Package-Model.md``
##   §"The test template". The BUILD halves collect into ``test-builds``
##   and the EXECUTE halves into ``test`` so ``repro build test`` /
##   ``repro test`` materialise the runnable closure.
##
## **Module search path.** The ``Justfile`` supplies ``--path:src
## --path:tests`` explicitly on every ``nim c``. Every test ``import
## nim_termctl`` (from ``src/``) and the POSIX tests additionally ``import
## test_helpers`` (a sibling under ``tests/``), so each BUILD edge passes
## ``paths = @["src", "tests"]`` to reproduce the ``Justfile``'s ``--path``
## set exactly.
##
## **The test matrix point.** ``just test`` runs ``test-orc``: every test file
## under ``--mm:orc --threads:on`` in three compile modes, ``-d:release``,
## ``-d:debug`` and ``-d:danger``. The graph reproduces all three: each test
## file gets one BUILD + EXECUTE pair per mode (``testProfiles`` below), with
## its own binary (``build/test-bin/<stem>`` for release, ``<stem>_debug`` and
## ``<stem>_danger`` for the other two), its own action ids and therefore its
## own nimcache.
##
## **Style gate.** The ``Justfile``'s ``nim-flags`` pass ``--styleCheck:usages
## --styleCheck:error`` (with ``--skipParentCfg --skipUserCfg``). The engine
## compile reads the repository-root ``config.nims`` (it does not pass
## ``--skipParentCfg``), and that file turns the same style gate on for every
## compile in the checkout, so a style violation fails these BUILD edges as it
## fails the ``Justfile``'s ``nim c``. ``config.nims`` is therefore an input of
## every compile.
##
## **Per-test platform gating.** Each edge is gated at extraction to
## mirror the target file's own OS adaptation, so the corpus this host
## runs matches what the repo's own ``nim c -r`` would run:
##
##   * POSIX-only tests ``import std/posix`` (and often ``std/termios``)
##     unconditionally — they compile + run on Linux/macOS but not
##     Windows. Gated ``when not defined(windows)``:
##       ``test_api_invariants`` (``import std/[unittest, posix]``),
##       ``test_termctl_alt_screen_round_trip`` (``std/[unittest, posix,
##       strutils]``), ``test_termctl_raw_mode_round_trip`` /
##       ``test_termctl_panic_safe_restore`` /
##       ``test_termctl_signal_safe_restore`` /
##       ``test_termctl_no_leaks`` (all ``std/[unittest, posix, termios]``),
##       ``test_termctl_sigwinch_resize`` (``std/[unittest, posix]`` +
##       an ``importc "SIGWINCH"``). Their bodies further wrap the
##       Linux-specific ``/proc``/``ioctl`` checks in ``when defined(linux)``
##       arms, but the unconditional ``posix`` import is the compile gate:
##       Windows can't build them, this Linux host runs them to exit 0.
##   * Portable tests — no ``posix`` import, compile + run on every host:
##       ``test_termctl_event_decode_corpus`` (``std/[unittest, unicode]``
##       only); ``test_windows_signals_compile`` (references the
##       cross-platform ``installCtrlCHandler`` surface, real runtime
##       ``check``s on every host); and the two Windows runtime tests
##       ``test_windows_ctrl_c_handler`` / ``test_windows_window_resize``,
##       whose ``when not defined(windows): <skip() suite> else: <Win32
##       runtime>`` head compiles + runs to exit 0 off Windows (the
##       non-Windows arm is a passing ``skip()`` suite — a real unittest
##       run, exit 0); ``test_sixel_encoder`` (pure encoder, no OS gate);
##       ``test_nimcache_is_worktree_local`` (runs ``nim dump`` against this
##       checkout to check the ``config.nims`` nimcache layout; its execute
##       edge declares the files that probe reads and the ``nim`` it runs).
##
## ``tests/smoke.nim`` is intentionally excluded: it is a stale
## README-example stub that references a removed API (``moveToSeq``) and
## fails to compile even under ``nim check`` on this repo's own tip. It is
## not in the ``Justfile``'s ``tests`` list nor any recipe ``just build`` /
## ``just test`` / ``test-all`` run, so it is not a runnable test on any
## host and yields no edge.
##
## No test file is macOS-only or Linux-only *at compile time* here (unlike
## nim-stackable-hooks): the Linux/macOS split is a runtime ``when
## defined(linux)`` concern inside the POSIX files, not an ``{.error.}``
## compile gate. So on this Linux host every test file yields a runnable
## edge; only Windows would drop the POSIX-only set.
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + ``gcc`` on ``PATH``,
## so the weak-local PATH resolver is the right default. Without it
## ``repro build`` refuses to run with "typed tool provisioning is
## required for uses declarations".

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge below, and the
# ``edge.testBinary.run(...)`` UFCS dispatch for the EXECUTE edges. It
# re-exports ``repro_project_dsl`` so the import order is unimportant.
import ct_test_nim_unittest

type
  TermctlTestSpec = object
    ## One entry per test file. ``source`` is the repo-relative ``.nim``
    ## path; ``binary`` is the ``build/test-bin/<stem>`` output.
    source: string
    binary: string

const portableTestSpecs: seq[TermctlTestSpec] = @[
  # Tests that compile + run to exit 0 on every host (Linux/macOS/Windows).
  # ``test_termctl_event_decode_corpus`` imports only ``std/[unittest,
  # unicode]`` + ``nim_termctl`` — pure parser exercise, no OS gate.
  TermctlTestSpec(source: "tests/test_termctl_event_decode_corpus.nim",
    binary: "build/test-bin/test_termctl_event_decode_corpus"),
  # NOTE: ``tests/smoke.nim`` is deliberately NOT modelled. It is a stale
  # README-example stub that references a non-existent API (``moveToSeq``)
  # and does not compile even under ``nim check`` on this repo's own tip.
  # It is absent from the ``Justfile``'s ``tests`` list and from every
  # build/test recipe that ``just build`` / ``just test`` / ``test-all``
  # run (only the unused ``test-readme`` recipe touches it, via ``nim
  # check``). It is not a runnable test on this — or any — host, so it
  # yields no edge here.
  # ``test_windows_signals_compile`` references the cross-platform
  # ``installCtrlCHandler`` symbol and asserts it is non-nil on every
  # host; the Windows-only symbol block is behind ``when defined(windows)``.
  TermctlTestSpec(source: "tests/test_windows_signals_compile.nim",
    binary: "build/test-bin/test_windows_signals_compile"),
  # The two Windows runtime tests open with ``when not defined(windows):
  # <suite with skip()> else: <Win32 runtime>``. Off Windows they compile
  # to a passing ``skip()`` suite — a real unittest run that exits 0.
  TermctlTestSpec(source: "tests/test_windows_ctrl_c_handler.nim",
    binary: "build/test-bin/test_windows_ctrl_c_handler"),
  TermctlTestSpec(source: "tests/test_windows_window_resize.nim",
    binary: "build/test-bin/test_windows_window_resize"),
  # The terminal-control suites: a POSIX branch on a real pty, and a Windows
  # branch that runs the same contracts against a real private Win32 console
  # in an isolated child (``tests/windows_console_fixture.nim``).
  TermctlTestSpec(source: "tests/test_api_invariants.nim",
    binary: "build/test-bin/test_api_invariants"),
  TermctlTestSpec(source: "tests/test_termctl_raw_mode_round_trip.nim",
    binary: "build/test-bin/test_termctl_raw_mode_round_trip"),
  TermctlTestSpec(source: "tests/test_termctl_alt_screen_round_trip.nim",
    binary: "build/test-bin/test_termctl_alt_screen_round_trip"),
  TermctlTestSpec(source: "tests/test_termctl_signal_safe_restore.nim",
    binary: "build/test-bin/test_termctl_signal_safe_restore"),
  TermctlTestSpec(source: "tests/test_termctl_panic_safe_restore.nim",
    binary: "build/test-bin/test_termctl_panic_safe_restore"),
  TermctlTestSpec(source: "tests/test_termctl_sigwinch_resize.nim",
    binary: "build/test-bin/test_termctl_sigwinch_resize"),
  # The restore runs on a thread that did not turn the modes on: a forked
  # child on a real pty whose worker takes the signal (POSIX), the restore
  # state read from a worker thread in a private console (Windows).
  TermctlTestSpec(source: "tests/test_termctl_restore_from_any_thread.nim",
    binary: "build/test-bin/test_termctl_restore_from_any_thread"),
  TermctlTestSpec(source: "tests/test_sixel_encoder.nim",
    binary: "build/test-bin/test_sixel_encoder"),
  TermctlTestSpec(source: "tests/test_graphics_protocols.nim",
    binary: "build/test-bin/test_graphics_protocols"),
  TermctlTestSpec(source: "tests/test_nimcache_is_worktree_local.nim",
    binary: "build/test-bin/test_nimcache_is_worktree_local"),
]

type
  TermctlTestProfile = object
    ## One compile mode of the Justfile's ``test-orc`` (``_matrix orc <mode>
    ## on``). ``suffix`` keeps each mode's binary, action ids and nimcache
    ## apart; release keeps the historical unsuffixed names.
    define: string
    suffix: string

const testProfiles: seq[TermctlTestProfile] = @[
  TermctlTestProfile(define: "release", suffix: ""),
  TermctlTestProfile(define: "debug", suffix: "_debug"),
  TermctlTestProfile(define: "danger", suffix: "_danger"),
]

const nimcacheProbeSource = "tests/test_nimcache_is_worktree_local.nim"

const posixOnlyTestSpecs: seq[TermctlTestSpec] = @[
  # These ``import std/posix`` (and ``std/termios``) unconditionally and
  # drive POSIX-only machinery (signals, termios, ``openpty``) — they build
  # + run on Linux/macOS but not Windows. Gated ``when not defined(windows)``
  # at extraction below. The Justfile's ``posix-only-tests`` is the same set.
  TermctlTestSpec(source: "tests/test_termctl_key_reporting_restore.nim",
    binary: "build/test-bin/test_termctl_key_reporting_restore"),
  TermctlTestSpec(source: "tests/test_termctl_extra_restore.nim",
    binary: "build/test-bin/test_termctl_extra_restore"),
  TermctlTestSpec(source: "tests/test_termctl_nested_restore.nim",
    binary: "build/test-bin/test_termctl_nested_restore"),
  TermctlTestSpec(source: "tests/test_termctl_restore_every_mode.nim",
    binary: "build/test-bin/test_termctl_restore_every_mode"),
  TermctlTestSpec(source: "tests/test_termctl_restore_fd_and_signals.nim",
    binary: "build/test-bin/test_termctl_restore_fd_and_signals"),
  TermctlTestSpec(source: "tests/test_termctl_no_leaks.nim",
    binary: "build/test-bin/test_termctl_no_leaks"),
  # SIGWINCH taken by a worker thread still reaches the self-pipe.
  TermctlTestSpec(source: "tests/test_termctl_sigwinch_any_thread.nim",
    binary: "build/test-bin/test_termctl_sigwinch_any_thread"),
  TermctlTestSpec(source: "tests/test_graphics_pty_negotiation.nim",
    binary: "build/test-bin/test_graphics_pty_negotiation"),
]

package nim_termctl:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning "path"

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles every test binary (the ``buildNimUnittest.build``
    # edges below); the nimble file requires ``nim >= 2.0.0``. Nim uses
    # clang on macOS and gcc on the other declared platforms; bind the
    # actual backend identity to every compile action below.
    "nim >=2.0"
    when defined(macosx):
      "clang >=14"
    else:
      "gcc >=12"
    # The Justfile's direct recipes (``test-orc``, ``test-windows`` and the
    # rest of the matrix) run inside this environment on every leg. On
    # Linux and macOS the flake dev shell already supplies both tools; on
    # Windows nothing else does, so they are declared here (as
    # nim-stackable-hooks does). `sh` supplies the bash the Justfile's
    # `set shell` names.
    "just >=1"
    "sh"

  # Library declaration — the ``src/`` tree the ``Justfile`` puts on
  # ``--path:src`` is importable when this package is consumed via
  # ``uses: "nim_termctl"``. The umbrella is ``src/nim_termctl.nim``;
  # consumers may also import the submodules under ``src/nim_termctl/``.
  library nim_termctl

  build:
    # Two-edge test template (Package-Model.md §"The test template"): one
    # compile-only BUILD edge + one EXECUTE edge per test file. BUILD
    # halves collect into ``test-builds``; EXECUTE halves collect into
    # ``test`` (each execute edge transitively depends on its build edge).
    #
    # The ``Justfile`` compiles every
    # test with ``--path:src --path:tests``. The tests ``import
    # nim_termctl`` (src/) and the POSIX tests ``import test_helpers``
    # (tests/), so ``paths = @["src", "tests"]`` reproduces that search
    # set. Each test file is compiled and run in the three modes of the
    # ``Justfile``'s ``test-orc`` (``--mm:orc --threads:on`` with
    # ``-d:release``, ``-d:debug`` and ``-d:danger``; ``testProfiles``);
    # ``buildNimUnittest.build`` defaults ``threadsOn = true``.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    proc emitTestPair(source, baseBinary: string; profile: TermctlTestProfile;
                      buildActions, executeActions: var seq[BuildActionDef]) =
      let binary = baseBinary & profile.suffix
      var lastSlash = -1
      for i in 0 ..< binary.len:
        if binary[i] == '/' or binary[i] == '\\':
          lastSlash = i
      let stem =
        if lastSlash >= 0: binary[lastSlash + 1 .. ^1]
        else: binary
      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        defines = @[profile.define],
        paths = @["src", "tests"],
        mm = "orc",
        extraInputs = @["config.nims"],
        actionId = "nim_termctl.test_build." & stem)
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      buildActions.add(edge.action)
      let runtimeInputs =
        if source == nimcacheProbeSource:
          @["src", "tests", "config.nims", "nim_termctl.nimble"]
        else: newSeq[string]()
      let executeEdge = edge.testBinary.run(
        actionId = "nim_termctl.test_execute." & stem,
        registerImplicitName = false,
        extraInputs = runtimeInputs)
      if source == nimcacheProbeSource:
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["nim"])
      executeActions.add(executeEdge)

    for profile in testProfiles:
      for spec in portableTestSpecs:
        emitTestPair(spec.source, spec.binary, profile,
          testBuildActions, testExecuteActions)

      when not defined(windows):
        for spec in posixOnlyTestSpecs:
          emitTestPair(spec.source, spec.binary, profile,
            testBuildActions, testExecuteActions)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
