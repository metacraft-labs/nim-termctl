## nim_termctl/posix_backend.nim - POSIX backend for nim-termctl.
##
## Wraps termios save/restore, alt-screen toggling, mouse-mode toggling,
## bracketed-paste, focus reporting, ioctl(TIOCGWINSZ) for terminal size,
## SIGWINCH-via-self-pipe for async-signal-safe resize delivery, and
## SIGINT/SIGTERM/SIGHUP handlers for clean restoration on signals.
##
## Charter §1 invariants:
##   * `RawMode`, `AltScreen`, `MouseCapture`, `BracketedPaste`,
##     `FocusReporting` are value `object`s. `=copy` is disabled.
##     `=destroy` releases.
##   * No `ref object`. No raw `ptr` in the public API.
##   * `cast` only at the FFI boundary, with comments.

{.push hint[XDeclaredButNotUsed]: off.}

import std/[oserrors, posix, termios]
export termios.Termios

# SIGWINCH is not declared by std/posix - importc it directly. Same for
# the few other constants we need beyond the std/posix vocabulary.
var
  SIGWINCH {.importc, header: "<signal.h>".}: cint

# ---------------------------------------------------------------------------
# FFI declarations
# ---------------------------------------------------------------------------

type
  WinsizeC {.importc: "struct winsize", header: "<sys/ioctl.h>",
             pure, final.} = object
    ws_row: cushort
    ws_col: cushort
    ws_xpixel: cushort
    ws_ypixel: cushort

var
  TIOCGWINSZ {.importc, header: "<sys/ioctl.h>".}: culong
  EAGAIN {.importc, header: "<errno.h>".}: cint

proc cIoctl(fd: cint; request: culong): cint
  {.importc: "ioctl", header: "<sys/ioctl.h>", varargs.}

# `tcgetattr`, `tcsetattr` come from std/termios as `tcGetAttr` / `tcSetAttr`.
# `cfmakeraw` is not in std/termios (BSD extension), so we declare it.
proc cCfmakeraw(t: ptr Termios)
  {.importc: "cfmakeraw", header: "<termios.h>".}

proc cWrite(fd: cint; buf: pointer; count: csize_t): clong
  {.importc: "write", header: "<unistd.h>".}

proc cRead(fd: cint; buf: pointer; count: csize_t): clong
  {.importc: "read", header: "<unistd.h>".}

when defined(linux):
  proc cPipe2(p: ptr cint; flags: cint): cint
    {.importc: "pipe2", header: "<unistd.h>".}

proc openSelfPipe(fds: var array[2, cint]): OSErrorCode =
  ## A pipe whose two ends are non-blocking and close-on-exec. Linux has
  ## `pipe2(2)`, which sets both atomically. macOS has no `pipe2`
  ## (https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/pipe.2.html),
  ## so there the flags are set with `fcntl(2)` right after `pipe(2)`.
  ## The window in between only matters to a concurrent `fork`+`exec`,
  ## which could inherit the two descriptors; they carry no secret.
  ## Returns `OSErrorCode(0)` on success, else the failing call's errno
  ## (captured before any cleanup can overwrite it).
  when defined(linux):
    if cPipe2(addr fds[0], O_NONBLOCK or O_CLOEXEC) != 0:
      return osLastError()
  else:
    if pipe(fds) != 0:
      return osLastError()
    for fd in fds:
      let fl = fcntl(fd, F_GETFL)
      if fl < 0 or fcntl(fd, F_SETFL, fl or O_NONBLOCK) < 0 or
          fcntl(fd, F_SETFD, FD_CLOEXEC) < 0:
        result = osLastError()
        discard posix.close(fds[0])
        discard posix.close(fds[1])
        return
  result = OSErrorCode(0)

proc cClose(fd: cint): cint
  {.importc: "close", header: "<unistd.h>".}

proc cAtexit(fn: proc () {.cdecl.}): cint
  {.importc: "atexit", header: "<stdlib.h>".}

# `STDIN_FILENO`, `STDOUT_FILENO`, `O_NONBLOCK`, `O_CLOEXEC` come from
# std/posix.  `TCSAFLUSH`, `TCSANOW` come from std/termios.

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

type
  TermctlError* = object of CatchableError
    ## Raised when a termios / ioctl / write fails.

proc raiseOSError(ctx: string) {.noreturn.} =
  let e = osLastError()
  raise newException(TermctlError,
    ctx & ": " & osErrorMsg(e) & " (errno=" & $int(e) & ")")

# ---------------------------------------------------------------------------
# Async-signal-safe restoration state.
# ---------------------------------------------------------------------------
#
# The whole point of this module is that *any* path that could leave the
# terminal in raw mode must restore it. That includes:
#   * Normal scope exit (destructor).
#   * SIGINT / SIGTERM / SIGHUP delivered while raw mode is active.
#   * `atexit` (covers `quit()` and unhandled exception paths).
#   * Panic via destructor calls during stack unwinding.
#
# All of these except the destructor must be async-signal-safe: only
# `tcsetattr` and `write(2)` are allowed - no malloc, no Nim-level
# allocation. We therefore keep the saved termios in a module-level
# variable and run the restore logic from a single C-callable function.
#
# `gActiveTty` holds the FD we last enabled raw mode on (typically
# STDIN_FILENO). `gSavedTermios` holds the original attributes of that
# FD — the state before the FIRST handle on it. `gNeedsRestore` is true
# while any raw-mode handle is still held.
#
# Raw mode is counted per descriptor in a fixed table: a nested
# `enableRawMode` must not overwrite the first save, and cooked mode
# returns only when the last handle on that FD is released. The table is
# a fixed array so the signal restore can walk it without allocating.
#
# Alternate screen, mouse, paste, focus and key reporting are counted
# the same way. `restoreTerminalSafe` undoes every count that is still
# non-zero; it is not gated on raw mode, so releasing raw mode while
# another mode is still held cannot skip the rest of the restore.
#
# Process-wide, NOT `{.threadvar.}`, and so is every other variable a signal
# handler reads (the Ctrl-C callback, the SIGWINCH pipe). A signal sent to the
# process (`kill`, a hangup) is delivered to whichever of its threads does not
# block it, so in an application with worker threads the handler runs on a
# worker some of the time. The terminal belongs to the process: kept per
# thread, a handler on a worker read "nothing to restore", wrote nothing, and
# the process died with the terminal left in the alternate screen, raw mode
# and the Kitty keyboard protocol
# (tests/test_termctl_restore_from_any_thread.nim).

const
  RawTtyCap = 8
    ## Distinct descriptors that can hold raw mode at once. Fixed so the
    ## restore path never allocates.

type
  RawTtySlot = object
    fd: cint
    holds: cint
      ## Outstanding `RawMode` handles on `fd`. Zero means the slot is free.
    saved: Termios
      ## Attributes before the first handle on this FD.
    raw: Termios
      ## Attributes `enableRawMode` applied, put back after a continue.

var
  gActiveTty: cint = -1
    ## -1 until `enableRawMode`; the restore and the SIGCONT path test
    ## `>= 0`, and descriptor 0 is a real descriptor (standard input).
  gSavedTermios: Termios
  gNeedsRestore: bool
  gRawSlots: array[RawTtyCap, RawTtySlot]
  gAltScreenHolds: cint
  gMouseHolds: cint
  gPasteHolds: cint
  gFocusHolds: cint
  gKeyReportingHolds: cint
  gAltScreenActive: bool
  gMouseActive: bool
  gPasteActive: bool
  gFocusActive: bool
  gKeyReportingActive: int
    ## Which extended key reporting `enableKeyReporting` turned on: 0 none,
    ## 1 Kitty, 2 `modifyOtherKeys`. An int and not a string so the signal
    ## handler reads a word and writes a constant, allocating and freeing
    ## nothing.
  gAtexitInstalled: bool
  gSigHandlersInstalled: bool
  gRawTermios: Termios
    ## The raw attributes `enableRawMode` set — put back after a stop
    ## (SIGTSTP) is continued.

const
  ExtraRestoreCapacity* = 512
    ## Bytes an application may add to the restore (`setExtraRestore`).

var
  gResumed: bool
    ## A stop was continued since `takeResumed` last answered.
  gExtraResume: array[ExtraRestoreCapacity, char]
  gExtraResumeLen: int
    ## The bytes that put the APPLICATION'S modes back after a stop is
    ## continued (`setExtraResume`) — the counterpart of `gExtraRestore`.
  gExtraRestore: array[ExtraRestoreCapacity, char]
  gExtraRestoreLen: int
    ## The APPLICATION'S modes, reset by the same async-signal-safe restore
    ## as the ones this library sets: synchronized output (2026), grapheme
    ## clustering (2027), pixel and any-motion mouse (1016, 1003), a pointer
    ## shape pushed with OSC 22 — whatever the application turned on that is
    ## not raw mode, the alternate screen, mouse capture, paste, focus or
    ## extended keys. A FIXED array, written by `write(2)` from the signal
    ## handler: nothing is allocated on the restore path.

const
  altScreenLeaveSeq = "\x1b[?1049l"
  mouseLeaveSeq = "\x1b[?1006l\x1b[?1000l"
  pasteLeaveSeq = "\x1b[?2004l"
  focusLeaveSeq = "\x1b[?1004l"
  showCursorSeqLocal = "\x1b[?25h"
  kittyPopSeqLocal = "\x1b[<u"
  modifyOtherKeysOffSeqLocal = "\x1b[>4;0m"

proc writeAllSafe(fd: cint; s: string) =
  ## Async-signal-safe `write(2)` - no Nim allocation. Used by the signal
  ## handler. Best-effort - we ignore short writes because we may be in
  ## an aborting process.
  if s.len == 0: return
  # cast: turn `cstring` into a raw `pointer` for the libc write.
  # Justified: cstring is the Nim view of the immutable string buffer;
  # no allocation, no copy.
  let buf = cstring(s)
  discard cWrite(fd, cast[pointer](buf), csize_t(s.len))

proc anyRawHeld(): bool =
  ## Async-signal-safe: walk the fixed raw-mode table.
  for i in 0 ..< RawTtyCap:
    if gRawSlots[i].holds > 0:
      return true
  false

proc syncRawGlobals() =
  ## Keep the historical single-FD view (`gActiveTty`, `gSavedTermios`,
  ## `gNeedsRestore`, `gRawTermios`) aligned with the slot table. Prefers
  ## the last FD that still has a hold, else -1.
  gNeedsRestore = false
  var chosen = -1
  for i in 0 ..< RawTtyCap:
    if gRawSlots[i].holds > 0:
      gNeedsRestore = true
      if gRawSlots[i].fd == gActiveTty:
        chosen = i
        break
      if chosen < 0:
        chosen = i
  if chosen >= 0:
    gActiveTty = gRawSlots[chosen].fd
    gSavedTermios = gRawSlots[chosen].saved
    gRawTermios = gRawSlots[chosen].raw
  else:
    gActiveTty = -1

proc restoreNeeded(): bool =
  ## True while this library still holds any mode the restore must undo.
  ## Raw mode is one of those modes, not the gate for the others.
  anyRawHeld() or gAltScreenHolds > 0 or gMouseHolds > 0 or
    gPasteHolds > 0 or gFocusHolds > 0 or gKeyReportingHolds > 0

proc restoreTerminalSafe() {.cdecl.} =
  ## Async-signal-safe terminal restore. Called from atexit and from
  ## signal handlers. Idempotent: every hold is cleared before the
  ## matching undo so a nested restore is a no-op.
  if not restoreNeeded():
    return
  # Snapshot, then clear, so a signal that arrives during the writes
  # sees nothing left to restore rather than restoring twice.
  let keyMode = gKeyReportingActive
  let keyHolds = gKeyReportingHolds
  let altHolds = gAltScreenHolds
  let mouseHolds = gMouseHolds
  let pasteHolds = gPasteHolds
  let focusHolds = gFocusHolds
  gKeyReportingHolds = 0
  gKeyReportingActive = 0
  gAltScreenHolds = 0
  gAltScreenActive = false
  gMouseHolds = 0
  gMouseActive = false
  gPasteHolds = 0
  gPasteActive = false
  gFocusHolds = 0
  gFocusActive = false
  var rawFds: array[RawTtyCap, cint]
  var rawSaved: array[RawTtyCap, Termios]
  var rawCount = 0
  for i in 0 ..< RawTtyCap:
    if gRawSlots[i].holds > 0:
      rawFds[rawCount] = gRawSlots[i].fd
      rawSaved[rawCount] = gRawSlots[i].saved
      inc rawCount
      gRawSlots[i].holds = 0
  gNeedsRestore = false
  gActiveTty = -1
  # Order matters: undo extended key reporting FIRST — the Kitty protocol
  # keeps one flag stack per screen, so its pop must reach the alternate
  # screen it was pushed on, before that screen is left. A terminal left in
  # disambiguate mode sends `CSI 99 ; 5 u` for Ctrl+c to the user's shell.
  # Then leave alt-screen and mouse mode so the visible output (cursor
  # visibility, normal scroll buffer) is what users see post-restore. Then
  # drop termios back to cooked.
  if keyHolds > 0:
    if keyMode == 1:
      writeAllSafe(STDOUT_FILENO, kittyPopSeqLocal)
    elif keyMode == 2:
      writeAllSafe(STDOUT_FILENO, modifyOtherKeysOffSeqLocal)
  # The application's own modes, on the screen they were set on.
  if gExtraRestoreLen > 0:
    discard cWrite(STDOUT_FILENO, cast[pointer](addr gExtraRestore[0]),
                   csize_t(gExtraRestoreLen))
  if altHolds > 0:
    writeAllSafe(STDOUT_FILENO, altScreenLeaveSeq)
  if mouseHolds > 0:
    writeAllSafe(STDOUT_FILENO, mouseLeaveSeq)
  if pasteHolds > 0:
    writeAllSafe(STDOUT_FILENO, pasteLeaveSeq)
  if focusHolds > 0:
    writeAllSafe(STDOUT_FILENO, focusLeaveSeq)
  writeAllSafe(STDOUT_FILENO, showCursorSeqLocal)
  for i in 0 ..< rawCount:
    discard tcSetAttr(rawFds[i], TCSAFLUSH, addr rawSaved[i])

proc setExtraRestore*(sequence: string): bool =
  ## Register the bytes that undo the application's own terminal modes (see
  ## `gExtraRestore`), REPLACING any earlier registration. They are written by
  ## the restore on EVERY exit path — `atexit`, SIGINT / SIGTERM / SIGHUP /
  ## SIGQUIT, a crash — after extended keys are undone and before the
  ## alternate screen is left; `writeExtraRestore` writes the same bytes on
  ## a normal exit, so one buffer serves every path. False (and nothing
  ## changed) when `sequence` is longer than `ExtraRestoreCapacity`.
  if sequence.len > ExtraRestoreCapacity:
    return false
  # The length is cleared first and set last, so a signal arriving while the
  # bytes are copied writes either nothing or the whole new sequence.
  gExtraRestoreLen = 0
  for i, c in sequence:
    gExtraRestore[i] = c
  gExtraRestoreLen = sequence.len
  true

proc extraRestore*(): string =
  ## The registered bytes (for a test, and for the report).
  result = newString(gExtraRestoreLen)
  for i in 0 ..< gExtraRestoreLen:
    result[i] = gExtraRestore[i]

proc setExtraResume*(sequence: string): bool =
  ## Register the bytes that put the application's own terminal modes back
  ## when the process continues after a stop (SIGTSTP, then SIGCONT): the
  ## stop wrote the restore (`setExtraRestore`) and gave the terminal back;
  ## the continue takes it again — raw mode, the alternate screen, mouse,
  ## paste, focus and extended keys as they were — and then writes these.
  ## REPLACES any earlier registration; false (and nothing changed) when
  ## `sequence` is longer than `ExtraRestoreCapacity`.
  if sequence.len > ExtraRestoreCapacity:
    return false
  gExtraResumeLen = 0
  for i, c in sequence:
    gExtraResume[i] = c
  gExtraResumeLen = sequence.len
  true

proc extraResume*(): string =
  ## The registered resume bytes (for a test).
  result = newString(gExtraResumeLen)
  for i in 0 ..< gExtraResumeLen:
    result[i] = gExtraResume[i]

proc takeResumed*(): bool =
  ## Whether a stop (SIGTSTP) was continued since the last call: the
  ## terminal was given back and taken again, so what it shows is not what
  ## the application last drew — it must paint a whole frame.
  result = gResumed
  gResumed = false

proc writeExtraRestore*(fd: cint = STDOUT_FILENO) =
  ## The registered bytes, written now — the normal exit's half of the one
  ## buffer. Leaves the registration in place.
  if gExtraRestoreLen > 0:
    discard cWrite(fd, cast[pointer](addr gExtraRestore[0]),
                   csize_t(gExtraRestoreLen))

type
  CtrlCallback* = proc () {.gcsafe.}
    ## User-supplied Ctrl-C / Ctrl-Break notification callback. Mirrors
    ## the Windows-side surface (=signals_windows.nim=) so cross-platform
    ## consumers register a single shape regardless of OS. On POSIX the
    ## callback is dispatched from the SIGINT / SIGTERM signal handler,
    ## so it MUST be async-signal-safe: no Nim allocation, no I/O beyond
    ## =write(2)= / =setEvent= equivalents. Most callers should just push
    ## a token into a self-pipe.

var
  gCtrlCallback: CtrlCallback
  gCtrlEventReceived: bool

proc raiseHere(sig: cint): cint {.importc: "raise", header: "<signal.h>".}
  ## `raise(3)`: the signal is sent to THIS thread, not to the process.
  ## Both handlers below re-raise with it. The handler runs on whichever
  ## thread the kernel picked, and that thread is the one known to take the
  ## signal once the handler returns. A `kill(getpid(), sig)` is aimed at the
  ## process, and XNU picks its thread at send time. When every thread blocks
  ## the signal at that moment (the handler's own thread does while the
  ## handler runs), it can choose one that keeps it blocked for good. The
  ## process then survived the signal it was meant to die of
  ## (tests/test_termctl_restore_from_any_thread.nim, on macOS).
  ## Async-signal-safe.

proc onSignal(sig: cint) {.noconv.} =
  ## Signal handler. Restore terminal state, dispatch the user's Ctrl-C
  ## callback if one is registered, then re-raise the signal with the
  ## default action so the process actually dies the way it would have.
  restoreTerminalSafe()
  gCtrlEventReceived = true
  let cb = gCtrlCallback
  if cb != nil:
    try:
      cb()
    except CatchableError:
      discard
  # Reset to default and re-raise so default action (terminate) runs.
  var sa = Sigaction()
  sa.sa_handler = SIG_DFL
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard sigaction(sig, sa, nil)
  discard raiseHere(sig)

let FatalSignals = [SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGABRT]
  ## A CRASH. The process is dying either way; what is ours to do is give the
  ## terminal back first — a terminal left in the alternate screen, in raw
  ## mode, or with the Kitty keyboard protocol on (`Ctrl+c` arriving at the
  ## user's shell as `CSI 99 ; 5 u`) is the crash's damage outliving it.
  ##
  ## `let`, NOT `const`, and that is forced by the platform rather than a
  ## preference. Nim's `posix` module defines these as compile-time values on
  ## Linux (`posix_linux_amd64_consts.nim`: `const SIGSEGV* = cint(11)`) but
  ## as C globals read from the header everywhere else
  ## (`posix_other_consts.nim`: `var SIGSEGV* {.importc: "SIGSEGV",
  ## header: "<signal.h>".}: cint`), which is what macOS uses. A `const`
  ## array of them therefore compiles on Linux and CANNOT compile on macOS:
  ## `Error: cannot evaluate at compile time: SIGSEGV`. Nothing here needs
  ## them at compile time — both uses below are ordinary runtime loops.

var gPreviousFatal: array[FatalSignals.len, Sigaction]
  ## Whatever handled each fatal signal before us (the language runtime's
  ## stack-trace printer, or the default). Not thread-local: a crash is
  ## delivered to whichever thread faulted.

var
  gHandOffSignal: cint
    ## The fatal signal whose previous action `onFatalSignal` is running right
    ## now (0: none), and the thread it runs on. Set only for the duration of
    ## that call, so it says exactly "we are inside the hand-off".
  gHandOffThread: Pthread

proc faultInsideHandOff(sig: cint): bool =
  ## Whether `sig` is a fault INSIDE the previous action we are handing
  ## another fatal signal to on this thread. Async-signal-safe.
  gHandOffSignal != 0 and gHandOffSignal != sig and
    pthread_equal(gHandOffThread, pthread_self()) != 0

proc dieOf(sig: cint) =
  ## End the process with `sig`'s default action: raise it, then unblock it
  ## in case this thread has it blocked, which delivers it at once.
  ## Async-signal-safe.
  var dfl = Sigaction()
  dfl.sa_handler = SIG_DFL
  discard sigemptyset(dfl.sa_mask)
  dfl.sa_flags = 0
  discard sigaction(sig, dfl, nil)
  discard raiseHere(sig)
  var only, old: Sigset
  discard sigemptyset(only)
  discard sigaddset(only, sig)
  discard pthread_sigmask(SIG_UNBLOCK, only, old)

proc isHandler(action: Sigaction): bool =
  ## Whether `action` runs a function, rather than being SIG_DFL or SIG_IGN.
  ## With SA_SIGINFO the function is `sa_sigaction`, which can be neither.
  (action.sa_flags and SA_SIGINFO) != 0 or
    (action.sa_handler != SIG_DFL and action.sa_handler != SIG_IGN)

proc onFatalSignal(sig: cint; info: ptr SigInfo; context: pointer) {.noconv.} =
  ## Restore the terminal, then hand the signal on to the action that was
  ## there before, and leave that action installed.
  ##
  ## SIG_DFL or SIG_IGN before us: reinstate it and raise the signal again on
  ## this thread. The signal is blocked while this handler runs, so the
  ## re-raise is delivered the moment this returns, whether the crash was a
  ## real fault or a `kill`.
  ##
  ## A handler before us (the language runtime's stack-trace printer): CALL
  ## it, here, with the signal unblocked and its disposition at SIG_DFL while
  ## it runs. That handler can itself crash, and the process must still die
  ## of the signal it was sent. Nim's own handler (installed unless
  ## `-d:noSignalHandler`) allocates its stack-trace text on the CURRENT
  ## thread's heap in builds with stack traces. Under `--mm:refc` that heap
  ## does not exist yet on a thread that is still starting (the signal can
  ## land in its `initGC`), nor ever on a thread the Nim runtime did not
  ## start, nor, on macOS, where thread-local storage is emulated, on a
  ## worker; and so it faults
  ## (tests/test_termctl_restore_from_any_thread.nim). Two cases:
  ##
  ## - It faults with the SAME signal it was handed (SIGSEGV inside the
  ##   SIGSEGV handler). Unblocked and at SIG_DFL, that fault is the default
  ##   action, and the process dies of it. Re-delivered to the previous
  ##   handler instead (reinstated, then raised), the fault arrives while the
  ##   signal is blocked by that handler's own entry, and XNU then neither
  ##   delivers it nor ends the process: the thread faulted for good, and the
  ##   process outlived the signal it was sent.
  ## - It faults with ANOTHER fatal signal (SIGSEGV inside the SIGABRT
  ##   handler). That reaches this handler, which is still installed for it;
  ##   `faultInsideHandOff` recognises it, and the process dies of the signal
  ##   that was handed off.
  ##
  ## Once the previous handler returns (one that recovers, as a runtime that
  ## uses SIGSEGV on purpose does), it is reinstated, as it would have been
  ## had we re-raised the signal to it.
  if faultInsideHandOff(sig):
    dieOf(gHandOffSignal)
  restoreTerminalSafe()
  for i, fatal in FatalSignals:
    if fatal != sig:
      continue
    var previous = gPreviousFatal[i]
    if not isHandler(previous):
      discard sigaction(sig, previous, nil)
      discard raiseHere(sig)
      return
    var dfl = Sigaction()
    dfl.sa_handler = SIG_DFL
    discard sigemptyset(dfl.sa_mask)
    dfl.sa_flags = 0
    discard sigaction(sig, dfl, nil)
    # What the previous action asked to have blocked while it runs, except the
    # signal itself; `entryMask` is this handler's mask, restored after.
    var blocked = previous.sa_mask
    discard sigdelset(blocked, sig)
    var entryMask, ignored: Sigset
    discard pthread_sigmask(SIG_BLOCK, blocked, entryMask)
    var only: Sigset
    discard sigemptyset(only)
    discard sigaddset(only, sig)
    discard pthread_sigmask(SIG_UNBLOCK, only, ignored)
    gHandOffThread = pthread_self()
    gHandOffSignal = sig
    if (previous.sa_flags and SA_SIGINFO) != 0:
      # Read into a local first: on Linux `sa_sigaction` is an accessor over
      # the C union, not a field, so `previous.sa_sigaction(...)` would pass
      # the arguments to the accessor.
      let action = previous.sa_sigaction
      action(sig, info, context)
    else:
      previous.sa_handler(sig)
    gHandOffSignal = 0
    discard pthread_sigmask(SIG_SETMASK, entryMask, ignored)
    discard sigaction(sig, previous, nil)
    return

proc isOurFatal(action: Sigaction): bool =
  ## Whether `action` is this module's own fatal-signal handler.
  if (action.sa_flags and SA_SIGINFO) == 0:
    return false
  let handler = action.sa_sigaction
  cast[pointer](handler) == cast[pointer](onFatalSignal)

proc onSuspend(sig: cint) {.noconv.}
  ## SIGTSTP — defined beside the SIGWINCH self-pipe it nudges.

proc installSuspendHandler() =
  var stop = Sigaction()
  stop.sa_handler = onSuspend
  discard sigemptyset(stop.sa_mask)
  stop.sa_flags = 0
  discard sigaction(SIGTSTP, stop, nil)

proc installSignalHandlers() =
  if gSigHandlersInstalled: return
  gSigHandlersInstalled = true
  var sa = Sigaction()
  sa.sa_handler = onSignal
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard sigaction(SIGINT, sa, nil)
  discard sigaction(SIGTERM, sa, nil)
  discard sigaction(SIGHUP, sa, nil)
  discard sigaction(SIGQUIT, sa, nil)
  # A STOP (`kill -TSTP`, a job-control suspend): the terminal is given back
  # before the process stops, and taken again when it is continued.
  installSuspendHandler()
  var fatal = Sigaction()
  # SA_SIGINFO: the previous action may want the siginfo and context, and
  # `onFatalSignal` passes on the ones the kernel gave it.
  fatal.sa_sigaction = onFatalSignal
  discard sigemptyset(fatal.sa_mask)
  fatal.sa_flags = SA_SIGINFO
  for i, sig in FatalSignals:
    # `uninstallCtrlCHandler` leaves these handlers in place, so a later install
    # finds `onFatalSignal` itself. It is never its own previous action: the
    # one saved at the first install stays, and the signal goes to it.
    var previous = Sigaction()
    if sigaction(sig, fatal, addr previous) == 0 and not isOurFatal(previous):
      gPreviousFatal[i] = previous

proc installCtrlCHandler*(callback: CtrlCallback) =
  ## POSIX-side parity surface for the Windows =installCtrlCHandler=. On
  ## POSIX the underlying signals are SIGINT / SIGTERM / SIGHUP /
  ## SIGQUIT (which the existing =installSignalHandlers= already wires
  ## up); this proc just slots the user callback into the same handler.
  ##
  ## Idempotent: calling it twice replaces the callback in place and
  ## does not re-register the underlying =sigaction=.
  gCtrlCallback = callback
  installSignalHandlers()

proc uninstallCtrlCHandler*() =
  ## Drop the user callback and reset the SIG_DFL sigactions for the
  ## four signals we manage. The fatal-signal handlers stay: a crash still
  ## restores the terminal. Intended for tests; production code rarely
  ## needs to uninstall (process is exiting).
  gCtrlCallback = nil
  if not gSigHandlersInstalled: return
  gSigHandlersInstalled = false
  var sa = Sigaction()
  sa.sa_handler = SIG_DFL
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard sigaction(SIGINT, sa, nil)
  discard sigaction(SIGTERM, sa, nil)
  discard sigaction(SIGHUP, sa, nil)
  discard sigaction(SIGQUIT, sa, nil)
  discard sigaction(SIGTSTP, sa, nil)

proc ctrlEventReceived*(): bool {.inline.} =
  ## True if a Ctrl-C / SIGINT / SIGTERM handler has fired since the last
  ## reset. Mirrors the Windows surface for cross-platform tests.
  gCtrlEventReceived

proc resetCtrlEventReceived*() {.inline.} =
  ## Clear the =ctrlEventReceived= flag. Tests call this between cases.
  gCtrlEventReceived = false

proc atexitTrampoline() {.cdecl.} =
  restoreTerminalSafe()

proc installAtexit() =
  if gAtexitInstalled: return
  gAtexitInstalled = true
  discard cAtexit(atexitTrampoline)

# ---------------------------------------------------------------------------
# RawMode handle
# ---------------------------------------------------------------------------

type
  RawMode* = object
    ## RAII handle for raw-mode acquisition. While alive, the terminal is
    ## in raw mode; on destruction (or signal/atexit) it returns to the
    ## previously-saved attributes.
    ##
    ## Charter §1: value `object`, no `ref`, `=copy` disabled, `=destroy`
    ## releases.
    fd*: cint
    saved*: Termios
    active*: bool

proc `=copy`*(dest: var RawMode; src: RawMode) {.error.}
  ## Raw-mode acquisition is a unique-ownership token. Move via `sink`.

proc rawSlotIndex(fd: cint): int =
  for i in 0 ..< RawTtyCap:
    if gRawSlots[i].holds > 0 and gRawSlots[i].fd == fd:
      return i
  -1

proc rawFreeSlot(): int =
  for i in 0 ..< RawTtyCap:
    if gRawSlots[i].holds <= 0:
      return i
  -1

proc releaseRawHold(fd: cint) =
  ## Drop one raw-mode hold on `fd`. Cooked attributes return only when
  ## the last handle on that FD is released, and they are the attributes
  ## saved by the FIRST handle.
  let idx = rawSlotIndex(fd)
  if idx < 0:
    return
  if gRawSlots[idx].holds > 1:
    dec gRawSlots[idx].holds
    syncRawGlobals()
    return
  # Last hold: restore first, then publish the slot as free, so a signal
  # that lands in between still sees a hold and restores the same saved
  # state.
  discard tcSetAttr(fd, TCSAFLUSH, addr gRawSlots[idx].saved)
  gRawSlots[idx].holds = 0
  syncRawGlobals()

proc disableRawModeImpl(rm: var RawMode) =
  if not rm.active: return
  rm.active = false
  releaseRawHold(rm.fd)

template rawModeDestroyBody(rm: untyped) =
  ## Shared body for the two destructor signatures (gcDestructors vs refc).
  ## Charter rule: don't `= discard` here; the synthesized destructor of
  ## the embedded `Termios` (a plain object) is trivial, so we can take
  ## over the body.
  if rm.active:
    releaseRawHold(rm.fd)

when defined(gcDestructors):
  proc `=destroy`*(rm: RawMode) =
    rawModeDestroyBody(rm)
else:
  proc `=destroy`*(rm: var RawMode) =
    rawModeDestroyBody(rm)

proc enableRawMode*(fd: cint = STDIN_FILENO): RawMode =
  ## Save the current termios on `fd` and switch to raw. Installs the
  ## signal/atexit handlers on first call so SIGINT etc. restore even if
  ## the destructor doesn't get to run.
  ##
  ## The returned `RawMode` value owns the restoration responsibility.
  ## Drop it (let it go out of scope, or move it into a `defer`) and the
  ## terminal returns to cooked.
  var saved: Termios
  if tcGetAttr(fd, addr saved) != 0:
    raiseOSError("tcgetattr")
  var idx = rawSlotIndex(fd)
  if idx >= 0:
    # Nested handle: keep the first save. Publish the extra hold before
    # touching termios so a signal in the middle still restores the
    # original attributes.
    saved = gRawSlots[idx].saved
    inc gRawSlots[idx].holds
  else:
    idx = rawFreeSlot()
    if idx < 0:
      raise newException(TermctlError, "too many raw-mode descriptors")
    gRawSlots[idx].fd = fd
    gRawSlots[idx].saved = saved
    gRawSlots[idx].holds = 1
  var raw = saved
  cCfmakeraw(addr raw)
  if tcSetAttr(fd, TCSAFLUSH, addr raw) != 0:
    dec gRawSlots[idx].holds
    syncRawGlobals()
    raiseOSError("tcsetattr (raw)")
  gRawSlots[idx].raw = raw
  gActiveTty = fd
  syncRawGlobals()
  installSignalHandlers()
  installAtexit()
  result = RawMode(fd: fd, saved: saved, active: true)

proc disableRawMode*(rm: var RawMode) =
  ## Explicit release. Idempotent.
  disableRawModeImpl(rm)

proc isActive*(rm: RawMode): bool {.inline.} = rm.active

proc savedAttributes*(rm: RawMode): Termios {.inline.} = rm.saved
  ## Read-only view of the saved attributes. Tests use this to verify the
  ## save/restore round-trip.

# ---------------------------------------------------------------------------
# AltScreen handle
# ---------------------------------------------------------------------------

type
  AltScreen* = object
    ## RAII handle for alt-screen acquisition.
    fd*: cint
    active*: bool

proc `=copy`*(dest: var AltScreen; src: AltScreen) {.error.}

proc writeStringRaw*(fd: cint; s: string) =
  ## Synchronous write to a raw FD. Returns silently on EAGAIN/EINTR.
  if s.len == 0: return
  var written: int = 0
  while written < s.len:
    # cast: see writeAllSafe rationale - bridge openArray[byte]/string to
    # the libc pointer. Charter-justified: FFI boundary only.
    let p = cast[pointer](addr s[written])
    let n = cWrite(fd, p, csize_t(s.len - written))
    if n == -1:
      let e = osLastError()
      if cint(e) == EINTR or cint(e) == EAGAIN:
        continue
      raiseOSError("write")
    written += int(n)

proc releaseAltHold(fd: cint) =
  if gAltScreenHolds <= 0:
    return
  if gAltScreenHolds > 1:
    dec gAltScreenHolds
    return
  discard cWrite(fd, cast[pointer](cstring("\x1b[?1049l")),
                 csize_t("\x1b[?1049l".len))
  gAltScreenHolds = 0
  gAltScreenActive = false

template altScreenDestroyBody(a: untyped) =
  if a.active:
    releaseAltHold(a.fd)

when defined(gcDestructors):
  proc `=destroy`*(a: AltScreen) =
    altScreenDestroyBody(a)
else:
  proc `=destroy`*(a: var AltScreen) =
    altScreenDestroyBody(a)

proc enterAltScreen*(fd: cint = STDOUT_FILENO): AltScreen =
  ## DEC mode 1049: switch to alt-screen, save cursor, clear. The
  ## destructor sends `?1049l` which restores the original screen.
  # Publish the hold before the enter sequence so a signal in the middle
  # still leaves the alternate screen.
  inc gAltScreenHolds
  gAltScreenActive = true
  writeStringRaw(fd, "\x1b[?1049h")
  result = AltScreen(fd: fd, active: true)

proc leaveAltScreen*(a: var AltScreen) =
  if not a.active: return
  a.active = false
  releaseAltHold(a.fd)

# ---------------------------------------------------------------------------
# Extended key reporting (the Kitty keyboard protocol, xterm modifyOtherKeys)
# ---------------------------------------------------------------------------

type
  KeyReportingMode* = enum
    ## How the terminal is asked to report keys.
    krmKitty        ## Kitty progressive enhancement, flag 1 (disambiguate)
    krmModifyOtherKeys ## xterm `modifyOtherKeys` level 2

  KeyReporting* = object
    ## RAII handle for extended key reporting. While alive the terminal
    ## reports modified keys unambiguously; on destruction, on
    ## `disableKeyReporting`, and from the signal / atexit restore, the mode is
    ## undone — the Kitty flags popped, `modifyOtherKeys` reset.
    fd*: cint
    mode*: KeyReportingMode
    active*: bool

const
  KittyPushDisambiguateSeq* = "\x1b[>1u"
  KittyPopSeq* = "\x1b[<u"
  ModifyOtherKeysOnSeq* = "\x1b[>4;2m"
  ModifyOtherKeysOffSeq* = "\x1b[>4;0m"

func keyReportingLeaveSeq*(mode: KeyReportingMode): string =
  ## The bytes that undo `mode`.
  case mode
  of krmKitty: KittyPopSeq
  of krmModifyOtherKeys: ModifyOtherKeysOffSeq

proc `=copy`*(dest: var KeyReporting; src: KeyReporting) {.error.}

proc releaseKeyReportingHold(fd: cint; mode: KeyReportingMode) =
  if gKeyReportingHolds <= 0:
    return
  if gKeyReportingHolds > 1:
    dec gKeyReportingHolds
    return
  let leave = keyReportingLeaveSeq(mode)
  discard cWrite(fd, cast[pointer](cstring(leave)), csize_t(leave.len))
  gKeyReportingHolds = 0
  gKeyReportingActive = 0

template keyReportingDestroyBody(k: untyped) =
  if k.active:
    releaseKeyReportingHold(k.fd, k.mode)

when defined(gcDestructors):
  proc `=destroy`*(k: KeyReporting) = keyReportingDestroyBody(k)
else:
  proc `=destroy`*(k: var KeyReporting) = keyReportingDestroyBody(k)

proc enableKeyReporting*(mode: KeyReportingMode;
                        fd: cint = STDOUT_FILENO): KeyReporting =
  ## Ask the terminal for extended key reporting. Call AFTER `enterAltScreen`:
  ## the Kitty flag stack is per screen. The undo sequence is registered with
  ## the async-signal-safe restore before this returns, so a SIGTERM, a SIGHUP
  ## or a crash from here on leaves the terminal in its legacy encoding.
  if gKeyReportingHolds == 0:
    gKeyReportingActive = (if mode == krmKitty: 1 else: 2)
  inc gKeyReportingHolds
  case mode
  of krmKitty: writeStringRaw(fd, KittyPushDisambiguateSeq)
  of krmModifyOtherKeys: writeStringRaw(fd, ModifyOtherKeysOnSeq)
  result = KeyReporting(fd: fd, mode: mode, active: true)

proc disableKeyReporting*(k: var KeyReporting) =
  if not k.active: return
  k.active = false
  releaseKeyReportingHold(k.fd, k.mode)

# ---------------------------------------------------------------------------
# Mouse capture / bracketed paste / focus reporting
# ---------------------------------------------------------------------------

type
  MouseCapture* = object
    fd*: cint
    active*: bool
  BracketedPaste* = object
    fd*: cint
    active*: bool
  FocusReporting* = object
    fd*: cint
    active*: bool

proc `=copy`*(dest: var MouseCapture; src: MouseCapture) {.error.}
proc `=copy`*(dest: var BracketedPaste; src: BracketedPaste) {.error.}
proc `=copy`*(dest: var FocusReporting; src: FocusReporting) {.error.}

proc releaseMouseHold(fd: cint) =
  if gMouseHolds <= 0: return
  if gMouseHolds > 1:
    dec gMouseHolds
    return
  discard cWrite(fd, cast[pointer](cstring("\x1b[?1006l\x1b[?1000l")),
                 csize_t("\x1b[?1006l\x1b[?1000l".len))
  gMouseHolds = 0
  gMouseActive = false

proc releasePasteHold(fd: cint) =
  if gPasteHolds <= 0: return
  if gPasteHolds > 1:
    dec gPasteHolds
    return
  discard cWrite(fd, cast[pointer](cstring("\x1b[?2004l")),
                 csize_t("\x1b[?2004l".len))
  gPasteHolds = 0
  gPasteActive = false

proc releaseFocusHold(fd: cint) =
  if gFocusHolds <= 0: return
  if gFocusHolds > 1:
    dec gFocusHolds
    return
  discard cWrite(fd, cast[pointer](cstring("\x1b[?1004l")),
                 csize_t("\x1b[?1004l".len))
  gFocusHolds = 0
  gFocusActive = false

template mouseDestroyBody(m: untyped) =
  if m.active:
    releaseMouseHold(m.fd)

template pasteDestroyBody(b: untyped) =
  if b.active:
    releasePasteHold(b.fd)

template focusDestroyBody(f: untyped) =
  if f.active:
    releaseFocusHold(f.fd)

when defined(gcDestructors):
  proc `=destroy`*(m: MouseCapture) = mouseDestroyBody(m)
  proc `=destroy`*(b: BracketedPaste) = pasteDestroyBody(b)
  proc `=destroy`*(f: FocusReporting) = focusDestroyBody(f)
else:
  proc `=destroy`*(m: var MouseCapture) = mouseDestroyBody(m)
  proc `=destroy`*(b: var BracketedPaste) = pasteDestroyBody(b)
  proc `=destroy`*(f: var FocusReporting) = focusDestroyBody(f)

proc enableMouseCapture*(fd: cint = STDOUT_FILENO): MouseCapture =
  ## Enable mouse reporting in SGR-1006 mode (the modern format - no
  ## coordinate truncation past column 95).
  inc gMouseHolds
  gMouseActive = true
  writeStringRaw(fd, "\x1b[?1000h\x1b[?1006h")
  result = MouseCapture(fd: fd, active: true)

proc disableMouseCapture*(m: var MouseCapture) =
  if not m.active: return
  m.active = false
  releaseMouseHold(m.fd)

proc enableBracketedPaste*(fd: cint = STDOUT_FILENO): BracketedPaste =
  inc gPasteHolds
  gPasteActive = true
  writeStringRaw(fd, "\x1b[?2004h")
  result = BracketedPaste(fd: fd, active: true)

proc disableBracketedPaste*(b: var BracketedPaste) =
  if not b.active: return
  b.active = false
  releasePasteHold(b.fd)

proc enableFocusReporting*(fd: cint = STDOUT_FILENO): FocusReporting =
  inc gFocusHolds
  gFocusActive = true
  writeStringRaw(fd, "\x1b[?1004h")
  result = FocusReporting(fd: fd, active: true)

proc disableFocusReporting*(f: var FocusReporting) =
  if not f.active: return
  f.active = false
  releaseFocusHold(f.fd)

# ---------------------------------------------------------------------------
# Terminal queries
# ---------------------------------------------------------------------------

proc terminalSize*(fd: cint = STDOUT_FILENO): tuple[cols, rows: int] =
  ## Returns the current terminal size via `ioctl(TIOCGWINSZ)`. Raises
  ## `TermctlError` on failure (e.g. when `fd` isn't a tty).
  var ws = WinsizeC()
  if cIoctl(fd, TIOCGWINSZ, addr ws) == -1:
    raiseOSError("ioctl(TIOCGWINSZ)")
  (cols: int(ws.ws_col), rows: int(ws.ws_row))

proc terminalPixelSize*(fd: cint = STDOUT_FILENO):
    tuple[cols, rows, xpixel, ypixel: int] =
  ## Returns `(cols, rows, xpixel, ypixel)` via `ioctl(TIOCGWINSZ)`.
  ## Returns all zeros on failure (e.g. non-tty fd) without raising.
  var ws = WinsizeC()
  if cIoctl(fd, TIOCGWINSZ, addr ws) == -1:
    return (0, 0, 0, 0)
  (cols: int(ws.ws_col), rows: int(ws.ws_row),
   xpixel: int(ws.ws_xpixel), ypixel: int(ws.ws_ypixel))

# ---------------------------------------------------------------------------
# SIGWINCH self-pipe
# ---------------------------------------------------------------------------
#
# Async-signal-safe path: SIGWINCH handler writes a single byte to a
# non-blocking pipe; pollers select on the read end and consume bytes
# in the foreground. The handler itself does NOT call ioctl - that
# might allocate or be interrupted again. The reader does the real work.

var
  gWinchPipeR: cint = -1
  gWinchPipeW: cint = -1
    ## Process-wide (see the note above `gActiveTty`): the handler runs on
    ## whichever thread takes SIGWINCH. -1 until `installWinchHandler`, as
    ## `winchPipeReadFd` documents. A zero here is standard input, which the
    ## handler would write to and `drainWinchPipe` would read from — the
    ## state a per-thread copy had on every thread but the installer's.
    ## Both are set before `sigaction` installs the handler.
  gWinchHandlerInstalled: bool

proc onWinch(sig: cint) {.noconv.} =
  if gWinchPipeW >= 0:
    var b: byte = 1
    discard cWrite(gWinchPipeW, addr b, csize_t(1))

proc winchPipeReadFd*(): cint =
  ## The read end of the SIGWINCH pipe. `event.nim` selects on this
  ## alongside stdin. Returns -1 if `installWinch` hasn't been called.
  gWinchPipeR

proc drainWinchPipe*() =
  ## Consume any pending SIGWINCH notifications.  Returns immediately if
  ## the pipe isn't installed.
  if gWinchPipeR < 0: return
  var buf: array[64, byte]
  while true:
    let n = cRead(gWinchPipeR, addr buf[0], csize_t(buf.len))
    if n <= 0: break
    if n < buf.len.clong: break

proc installWinchHandler*() =
  ## Install a SIGWINCH handler that writes to a self-pipe. Idempotent.
  if gWinchHandlerInstalled:
    return
  gWinchHandlerInstalled = true
  var fds: array[2, cint]
  let pipeError = openSelfPipe(fds)
  if pipeError != OSErrorCode(0):
    raiseOSError(pipeError, "self-pipe (winch)")
  gWinchPipeR = fds[0]
  gWinchPipeW = fds[1]
  var sa = Sigaction()
  sa.sa_handler = onWinch
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = SA_RESTART
  discard sigaction(SIGWINCH, sa, nil)

proc uninstallWinchHandler*() =
  ## Reverse `installWinchHandler`. Tests that exercise multiple installs
  ## use this to reset state between cases.
  if not gWinchHandlerInstalled: return
  var sa = Sigaction()
  sa.sa_handler = SIG_DFL
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard sigaction(SIGWINCH, sa, nil)
  if gWinchPipeR >= 0:
    discard cClose(gWinchPipeR); gWinchPipeR = -1
  if gWinchPipeW >= 0:
    discard cClose(gWinchPipeW); gWinchPipeW = -1
  gWinchHandlerInstalled = false

# ---------------------------------------------------------------------------
# SIGTSTP: give the terminal back before stopping, take it again on SIGCONT
# ---------------------------------------------------------------------------

type HeldModes = object
  ## What this process held of the terminal when it gave it back.
  held, alt, mouse, paste, focus: bool
  keys: int
  altHolds, mouseHolds, pasteHolds, focusHolds, keyHolds: cint
  rawHolds: array[RawTtyCap, cint]
  rawFds: array[RawTtyCap, cint]
  activeTty: cint

proc giveBack(): HeldModes =
  ## Records what is held and writes the restore every exit path writes, so
  ## the terminal has its screen, its cursor and cooked input. Async-signal-
  ## safe (`write(2)`, `tcsetattr`).
  result = HeldModes(held: anyRawHeld(), alt: gAltScreenHolds > 0,
    mouse: gMouseHolds > 0, paste: gPasteHolds > 0, focus: gFocusHolds > 0,
    keys: gKeyReportingActive, altHolds: gAltScreenHolds,
    mouseHolds: gMouseHolds, pasteHolds: gPasteHolds,
    focusHolds: gFocusHolds, keyHolds: gKeyReportingHolds,
    activeTty: gActiveTty)
  for i in 0 ..< RawTtyCap:
    result.rawHolds[i] = gRawSlots[i].holds
    result.rawFds[i] = gRawSlots[i].fd
  restoreTerminalSafe()

proc takeAgain(m: HeldModes) =
  ## Puts back what `giveBack` recorded: raw mode, the alternate screen,
  ## mouse, paste, focus and extended keys, then the application's own bytes
  ## (`setExtraResume`), and nudges the SIGWINCH self-pipe so a loop blocked
  ## in `select` wakes and paints a whole frame (`takeResumed`).
  ## Async-signal-safe.
  if m.held or m.alt or m.mouse or m.paste or m.focus or m.keys != 0:
    if m.held:
      for i in 0 ..< RawTtyCap:
        if m.rawHolds[i] > 0:
          discard tcSetAttr(gRawSlots[i].fd, TCSAFLUSH, addr gRawSlots[i].raw)
          gRawSlots[i].holds = m.rawHolds[i]
          gRawSlots[i].fd = m.rawFds[i]
      gActiveTty = m.activeTty
      syncRawGlobals()
    if m.alt:
      writeAllSafe(STDOUT_FILENO, "\x1b[?1049h")
      gAltScreenHolds = m.altHolds
      gAltScreenActive = true
    if m.mouse:
      writeAllSafe(STDOUT_FILENO, "\x1b[?1000h\x1b[?1006h")
      gMouseHolds = m.mouseHolds
      gMouseActive = true
    if m.paste:
      writeAllSafe(STDOUT_FILENO, "\x1b[?2004h")
      gPasteHolds = m.pasteHolds
      gPasteActive = true
    if m.focus:
      writeAllSafe(STDOUT_FILENO, "\x1b[?1004h")
      gFocusHolds = m.focusHolds
      gFocusActive = true
    if m.keys == 1:
      writeAllSafe(STDOUT_FILENO, KittyPushDisambiguateSeq)
    elif m.keys == 2:
      writeAllSafe(STDOUT_FILENO, ModifyOtherKeysOnSeq)
    gKeyReportingActive = m.keys
    gKeyReportingHolds = m.keyHolds
    if gExtraResumeLen > 0:
      discard cWrite(STDOUT_FILENO, cast[pointer](addr gExtraResume[0]),
                     csize_t(gExtraResumeLen))
    gResumed = true
    if gWinchHandlerInstalled and gWinchPipeW >= 0:
      var b: byte = 1
      discard cWrite(gWinchPipeW, addr b, csize_t(1))

proc onSuspend(sig: cint) {.noconv.} =
  ## A STOP. Async-signal-safe throughout (`write(2)`, `tcsetattr`,
  ## `sigaction`, `sigprocmask`, `kill`). The terminal is given back first
  ## (`giveBack`), so the shell the user returns to has its screen, its
  ## cursor and cooked input; then the process stops — the default action,
  ## raised with SIGTSTP unblocked so it takes effect HERE, inside the
  ## handler. When it is continued, `kill` returns and the terminal is taken
  ## again (`takeAgain`).
  let modes = giveBack()
  var dfl = Sigaction()
  dfl.sa_handler = SIG_DFL
  discard sigemptyset(dfl.sa_mask)
  dfl.sa_flags = 0
  discard sigaction(SIGTSTP, dfl, nil)
  var unblock, before: Sigset
  discard sigemptyset(unblock)
  discard sigaddset(unblock, SIGTSTP)
  discard sigprocmask(SIG_UNBLOCK, unblock, before)
  discard kill(getpid(), SIGTSTP)
  # Continued.
  installSuspendHandler()
  takeAgain(modes)

var
  gHandedBack: HeldModes
  gIsHandedBack: bool

proc handTerminalBack*() =
  ## Gives the terminal back for a while, as a stop does but without
  ## stopping: the screen, the cursor and cooked input are the terminal's,
  ## for a program that needs it (an editor, polkit's text agent asking for a
  ## password). `takeTerminalBack` takes it again. A second call before then
  ## does nothing.
  if gIsHandedBack: return
  gHandedBack = giveBack()
  gIsHandedBack = true

proc takeTerminalBack*() =
  ## Takes the terminal again after `handTerminalBack`, exactly as after a
  ## continued stop: `takeResumed` then answers true once, so the
  ## application paints a whole frame. Does nothing if it was not handed
  ## back.
  if not gIsHandedBack: return
  gIsHandedBack = false
  takeAgain(gHandedBack)

proc terminalHandedBack*(): bool =
  ## Whether the terminal is handed back (`handTerminalBack`) right now.
  gIsHandedBack

# ---------------------------------------------------------------------------
# Test-only hooks
# ---------------------------------------------------------------------------

proc isTty*(fd: cint): bool {.inline.} =
  ## True if `fd` refers to a real terminal device. Used by tests to
  ## skip themselves when running under CI without a tty.
  isatty(fd) == 1

proc rawSavedFd*(): cint {.inline.} = gActiveTty
proc rawNeedsRestore*(): bool {.inline.} = gNeedsRestore
  ## Test-only introspection of the global restore gate.

{.pop.}
