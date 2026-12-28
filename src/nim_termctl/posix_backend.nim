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
import std/sysatomics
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

proc cDup(fd: cint): cint
  {.importc: "dup", header: "<unistd.h>".}

proc cSigaction(sig: cint; act: ptr Sigaction; old: ptr Sigaction): cint
  {.importc: "sigaction", header: "<signal.h>".}
  ## Query or change a signal action. `act` may be nil to read the
  ## current action without installing a new one.

proc tcGetSid(fd: cint): Pid
  {.importc: "tcgetsid", header: "<termios.h>".}

when defined(linux):
  var TIOCGDEV {.importc, header: "<asm/ioctls.h>".}: culong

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
# terminal — the state before the FIRST handle on it. `gNeedsRestore` is
# true while any raw-mode handle is still held.
#
# Holds are counted per terminal, identified by `st_dev`+`st_ino` (or
# `st_rdev` when both descriptors name the same character device), not
# by the descriptor number. `enableRawMode(0)` and `enableRawMode(1)` on
# one tty therefore share one save. `/dev/tty` and descriptor 0 of the
# controlling terminal share one hold as well: Linux `TIOCGDEV` reports
# the same primary device for both, and elsewhere both answer `tcgetsid`
# with this process's session. The table holds at most
# `TerminalHoldCapacity` (8) distinct terminals; the ninth enable raises
# `TermctlError` and changes nothing.
#
# Each slot keeps a duplicated descriptor that stays open for the signal
# and exit restore. Explicit release uses the caller's descriptor, so a
# nested `dup` that the caller later closes cannot strand the last
# restore on a reused file.
#
# Alternate screen, mouse, paste and focus are counted per terminal the
# same way. Key reporting is a stack: every Kitty push and every
# `modifyOtherKeys` enable is its own entry, and every entry is undone
# on release and in the emergency restore.
#
# `restoreTerminalSafe` undoes every hold that is still published; it is
# not gated on raw mode, so releasing raw mode while another mode is
# still held cannot skip the rest of the restore. Holds are published
# only after the matching state is stored, and cleared only after the
# matching undo, so a handler on another thread never applies unfilled
# attributes and never skips a restore that is still in progress.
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
  TerminalHoldCapacity* = 8
    ## Distinct terminals this process can hold modes on at once. Fixed so
    ## the restore path never allocates. Enabling a mode on a ninth
    ## terminal raises `TermctlError` and leaves that terminal unchanged.
  RawTtyCap = TerminalHoldCapacity
  KeyHoldCap = 8
    ## Outstanding key-reporting enables per terminal. Each is undone on
    ## its own.

type
  KeyHold = object
    fd: cint
    mode: cint
      ## 1 Kitty, 2 `modifyOtherKeys`.
    live: cint
      ## 1 while this push still needs its pop. Published last.

  TermSlot = object
    used: cint
      ## 1 while this slot names a terminal. Identity is stored first.
    dev: Dev
    ino: Ino
    rdev: Dev
    ttyDev: cuint
      ## Linux `TIOCGDEV` of this terminal; 0 when unknown.
    sid: Pid
      ## `tcgetsid` of this terminal; -1 when it is not a session tty.
    rawFd: cint
    keepFd: cint
      ## Descriptor the signal path uses. `-1` until the slot owns one.
    keepOwned: cint
      ## 1 when `keepFd` is a `dup` this slot must close.
    rawHolds: cint
      ## Outstanding `RawMode` handles on this terminal. Published last.
    saved: Termios
      ## Attributes before the first raw-mode handle on this terminal.
    raw: Termios
      ## Attributes `enableRawMode` applied, put back after a continue.
    altHolds, altFd: cint
    mouseHolds, mouseFd: cint
    pasteHolds, pasteFd: cint
    focusHolds, focusFd: cint
    keys: array[KeyHoldCap, KeyHold]

var
  gActiveTty: cint = -1
    ## -1 until `enableRawMode`; the restore and the SIGCONT path test
    ## `>= 0`, and descriptor 0 is a real descriptor (standard input).
  gSavedTermios: Termios
  gNeedsRestore: bool
  gTerms: array[RawTtyCap, TermSlot]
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
  altScreenEnterSeq = "\x1b[?1049h"
  mouseEnterSeq = "\x1b[?1000h\x1b[?1006h"
  pasteEnterSeq = "\x1b[?2004h"
  focusEnterSeq = "\x1b[?1004h"
  # Signal-path copies: fixed bytes, no Nim string.
  altLeaveBytes = [char(0x1b), '[', '?', '1', '0', '4', '9', 'l']
  mouseLeaveBytes = [char(0x1b), '[', '?', '1', '0', '0', '6', 'l',
                     char(0x1b), '[', '?', '1', '0', '0', '0', 'l']
  pasteLeaveBytes = [char(0x1b), '[', '?', '2', '0', '0', '4', 'l']
  focusLeaveBytes = [char(0x1b), '[', '?', '1', '0', '0', '4', 'l']
  showCursorBytes = [char(0x1b), '[', '?', '2', '5', 'h']
  kittyPopBytes = [char(0x1b), '[', '<', 'u']
  modifyOffBytes = [char(0x1b), '[', '>', '4', ';', '0', 'm']
  altEnterBytes = [char(0x1b), '[', '?', '1', '0', '4', '9', 'h']
  mouseEnterBytes = [char(0x1b), '[', '?', '1', '0', '0', '0', 'h',
                     char(0x1b), '[', '?', '1', '0', '0', '6', 'h']
  pasteEnterBytes = [char(0x1b), '[', '?', '2', '0', '0', '4', 'h']
  focusEnterBytes = [char(0x1b), '[', '?', '1', '0', '0', '4', 'h']
  kittyPushBytes = [char(0x1b), '[', '>', '1', 'u']
  modifyOnBytes = [char(0x1b), '[', '>', '4', ';', '2', 'm']

proc loadHold(p: ptr cint): cint {.inline.} =
  atomicLoadN(p, ATOMIC_ACQUIRE)

proc storeHold(p: ptr cint; v: cint) {.inline.} =
  atomicStoreN(p, v, ATOMIC_RELEASE)

proc writeBytesSafe(fd: cint; buf: pointer; n: csize_t) =
  ## Async-signal-safe `write(2)` of a fixed buffer. Best-effort.
  ## The descriptor is made non-blocking for the write so a stopped
  ## terminal (Ctrl-S) cannot pin the restore, and a second signal is
  ## not held until output resumes. `fcntl` and `write` are
  ## async-signal-safe.
  if n == 0 or fd < 0: return
  let savedErrno = errno
  let fl = fcntl(fd, F_GETFL)
  if fl >= 0:
    discard fcntl(fd, F_SETFL, fl or O_NONBLOCK)
  var off = 0
  let bytes = cast[ptr UncheckedArray[char]](buf)
  while off < int(n):
    let w = cWrite(fd, addr bytes[off], n - csize_t(off))
    if w > 0:
      off += int(w)
    elif w < 0 and errno == EINTR:
      continue
    else:
      break
  if fl >= 0:
    discard fcntl(fd, F_SETFL, fl)
  errno = savedErrno

proc anyRawHeld(): bool =
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].rawHolds) > 0:
      return true
  false

proc slotHeld(i: int): bool =
  if loadHold(addr gTerms[i].rawHolds) > 0: return true
  if loadHold(addr gTerms[i].altHolds) > 0: return true
  if loadHold(addr gTerms[i].mouseHolds) > 0: return true
  if loadHold(addr gTerms[i].pasteHolds) > 0: return true
  if loadHold(addr gTerms[i].focusHolds) > 0: return true
  for k in 0 ..< KeyHoldCap:
    if loadHold(addr gTerms[i].keys[k].live) > 0:
      return true
  false

proc syncRawGlobals() =
  ## Keep the historical single-FD view aligned with the slot table.
  gNeedsRestore = false
  var chosen = -1
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].rawHolds) > 0:
      gNeedsRestore = true
      if gTerms[i].rawFd == gActiveTty:
        chosen = i
        break
      if chosen < 0:
        chosen = i
  if chosen >= 0:
    gActiveTty = gTerms[chosen].rawFd
    gSavedTermios = gTerms[chosen].saved
    gRawTermios = gTerms[chosen].raw
  else:
    gActiveTty = -1

proc restoreNeeded(): bool =
  for i in 0 ..< RawTtyCap:
    if slotHeld(i):
      return true
  false

proc ttyDeviceOf(fd: cint): cuint =
  when defined(linux):
    var dev: cuint = 0
    if cIoctl(fd, TIOCGDEV, addr dev) == 0:
      return dev
  0

proc sessionOf(fd: cint): Pid =
  let sid = tcGetSid(fd)
  if sid < 0: Pid(-1) else: sid

proc sameTerminal(slot: TermSlot; dev: Dev; ino: Ino; rdev: Dev;
                  ttyDev: cuint; sid: Pid): bool =
  if slot.dev == dev and slot.ino == ino:
    return true
  if rdev != 0 and slot.rdev == rdev:
    return true
  if ttyDev != 0 and slot.ttyDev == ttyDev:
    return true
  if sid >= 0 and slot.sid == sid and sid == getsid(0):
    return true
  false

proc identifyFd(fd: cint; dev: var Dev; ino: var Ino; rdev: var Dev;
                ttyDev: var cuint; sid: var Pid): bool =
  var st: Stat
  if fstat(fd, st) != 0:
    return false
  dev = st.st_dev
  ino = st.st_ino
  rdev = st.st_rdev
  ttyDev = ttyDeviceOf(fd)
  sid = sessionOf(fd)
  true

proc closeKeepFd(i: int) =
  if i < 0: return
  if gTerms[i].keepOwned != 0 and gTerms[i].keepFd >= 0:
    discard cClose(gTerms[i].keepFd)
  gTerms[i].keepFd = -1
  gTerms[i].keepOwned = 0

proc ensureKeepFd(i: int; fd: cint) =
  ## Duplicate `fd` once per slot so the signal path still has a live
  ## descriptor after the caller closes a nested `dup`.
  if i < 0 or gTerms[i].keepFd >= 0:
    return
  let kept = cDup(fd)
  if kept >= 0:
    discard fcntl(kept, F_SETFD, FD_CLOEXEC)
    gTerms[i].keepFd = kept
    gTerms[i].keepOwned = 1
  else:
    gTerms[i].keepFd = fd
    gTerms[i].keepOwned = 0

proc restoreFd(i: int; fallback: cint): cint =
  if i >= 0 and gTerms[i].keepFd >= 0:
    return gTerms[i].keepFd
  fallback

proc findTermSlot(fd: cint): int =
  var dev: Dev
  var ino: Ino
  var rdev: Dev
  var ttyDev: cuint
  var sid: Pid
  let identified = identifyFd(fd, dev, ino, rdev, ttyDev, sid)
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].used) == 0:
      continue
    if identified and sameTerminal(gTerms[i], dev, ino, rdev, ttyDev, sid):
      return i
    if not identified and (gTerms[i].rawFd == fd or gTerms[i].altFd == fd or
        gTerms[i].mouseFd == fd or gTerms[i].pasteFd == fd or
        gTerms[i].focusFd == fd or gTerms[i].keepFd == fd):
      return i
  -1

proc allocTermSlot(fd: cint): int =
  var idx = findTermSlot(fd)
  if idx >= 0:
    ensureKeepFd(idx, fd)
    return idx
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].used) == 0 and not slotHeld(i):
      var dev: Dev
      var ino: Ino
      var rdev: Dev
      var ttyDev: cuint
      var sid: Pid
      if identifyFd(fd, dev, ino, rdev, ttyDev, sid):
        gTerms[i].dev = dev
        gTerms[i].ino = ino
        gTerms[i].rdev = rdev
        gTerms[i].ttyDev = ttyDev
        gTerms[i].sid = sid
      else:
        gTerms[i].dev = 0
        gTerms[i].ino = 0
        gTerms[i].rdev = 0
        gTerms[i].ttyDev = 0
        gTerms[i].sid = -1
      gTerms[i].rawFd = fd
      gTerms[i].keepFd = -1
      gTerms[i].keepOwned = 0
      storeHold(addr gTerms[i].used, 1)
      ensureKeepFd(i, fd)
      return i
  -1

proc maybeFreeSlot(i: int) =
  if i < 0: return
  if not slotHeld(i):
    closeKeepFd(i)
    storeHold(addr gTerms[i].used, 0)

proc installRestoreHooks()

proc blockHandledSignals(old: var Sigset) =
  var blockSet: Sigset
  discard sigemptyset(blockSet)
  discard sigaddset(blockSet, SIGINT)
  discard sigaddset(blockSet, SIGTERM)
  discard sigaddset(blockSet, SIGHUP)
  discard sigaddset(blockSet, SIGQUIT)
  discard sigaddset(blockSet, SIGTSTP)
  discard sigaddset(blockSet, SIGSEGV)
  discard sigaddset(blockSet, SIGBUS)
  discard sigaddset(blockSet, SIGFPE)
  discard sigaddset(blockSet, SIGILL)
  discard sigaddset(blockSet, SIGABRT)
  discard pthread_sigmask(SIG_BLOCK, blockSet, old)

proc restoreTerminalSafe() {.cdecl.} =
  ## Async-signal-safe terminal restore. Called from atexit and from
  ## signal handlers. Handled signals are blocked for the duration, each
  ## hold is undone, and only then is the hold cleared.
  let savedErrno = errno
  var oldMask: Sigset
  blockHandledSignals(oldMask)
  if restoreNeeded():
    # Order matters: undo extended key reporting FIRST — the Kitty protocol
    # keeps one flag stack per screen, so its pop must reach the alternate
    # screen it was pushed on, before that screen is left.
    for i in 0 ..< RawTtyCap:
      var k = KeyHoldCap - 1
      while k >= 0:
        if loadHold(addr gTerms[i].keys[k].live) > 0:
          let keyFd = restoreFd(i, gTerms[i].keys[k].fd)
          if gTerms[i].keys[k].mode == 1:
            writeBytesSafe(keyFd, unsafeAddr kittyPopBytes[0],
                           csize_t(kittyPopBytes.len))
          elif gTerms[i].keys[k].mode == 2:
            writeBytesSafe(keyFd, unsafeAddr modifyOffBytes[0],
                           csize_t(modifyOffBytes.len))
        dec k
    if gExtraRestoreLen > 0:
      writeBytesSafe(STDOUT_FILENO, addr gExtraRestore[0],
                     csize_t(gExtraRestoreLen))
    for i in 0 ..< RawTtyCap:
      if loadHold(addr gTerms[i].altHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].altFd), unsafeAddr altLeaveBytes[0],
                       csize_t(altLeaveBytes.len))
      if loadHold(addr gTerms[i].mouseHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].mouseFd), unsafeAddr mouseLeaveBytes[0],
                       csize_t(mouseLeaveBytes.len))
      if loadHold(addr gTerms[i].pasteHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].pasteFd), unsafeAddr pasteLeaveBytes[0],
                       csize_t(pasteLeaveBytes.len))
      if loadHold(addr gTerms[i].focusHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].focusFd), unsafeAddr focusLeaveBytes[0],
                       csize_t(focusLeaveBytes.len))
    writeBytesSafe(STDOUT_FILENO, unsafeAddr showCursorBytes[0],
                   csize_t(showCursorBytes.len))
    for i in 0 ..< RawTtyCap:
      if loadHold(addr gTerms[i].rawHolds) > 0:
        discard tcSetAttr(restoreFd(i, gTerms[i].rawFd), TCSAFLUSH,
                          addr gTerms[i].saved)
    # Clear holds only after every undo, so a second signal still sees them.
    for i in 0 ..< RawTtyCap:
      for k in 0 ..< KeyHoldCap:
        storeHold(addr gTerms[i].keys[k].live, 0)
      storeHold(addr gTerms[i].altHolds, 0)
      storeHold(addr gTerms[i].mouseHolds, 0)
      storeHold(addr gTerms[i].pasteHolds, 0)
      storeHold(addr gTerms[i].focusHolds, 0)
      storeHold(addr gTerms[i].rawHolds, 0)
      storeHold(addr gTerms[i].used, 0)
    gAltScreenActive = false
    gMouseActive = false
    gPasteActive = false
    gFocusActive = false
    gKeyReportingActive = 0
    gNeedsRestore = false
    gActiveTty = -1
  var ignoredMask: Sigset
  discard pthread_sigmask(SIG_SETMASK, oldMask, ignoredMask)
  errno = savedErrno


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

let RestoreSignals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]
  ## `let`, not `const`: on macOS these signals are C globals, not
  ## compile-time constants.

var
  gPreviousRestore: array[RestoreSignals.len, Sigaction]
  gPreviousTstp: Sigaction
  gRestoreActionsSaved: bool

proc isHandler(action: Sigaction): bool
  ## Forward declaration: the restore handler calls this before the
  ## definition beside the fatal-signal path.

proc isIgnored(action: Sigaction): bool =
  (action.sa_flags and SA_SIGINFO) == 0 and action.sa_handler == SIG_IGN

proc previousRestoreAction(sig: cint): Sigaction =
  for i, handled in RestoreSignals:
    if handled == sig:
      return gPreviousRestore[i]
  Sigaction()

proc callPrevious(sig: cint; previous: Sigaction; info: ptr SigInfo;
                  context: pointer) =
  ## Run the handler that was installed before us, once. Async-signal-safe
  ## only to the extent that handler is.
  if (previous.sa_flags and SA_SIGINFO) != 0:
    let action = previous.sa_sigaction
    action(sig, info, context)
  elif previous.sa_handler != SIG_DFL and previous.sa_handler != SIG_IGN:
    previous.sa_handler(sig)

proc onSignal(sig: cint; info: ptr SigInfo; context: pointer) {.noconv.} =
  ## Restore the terminal, dispatch the Ctrl-C callback, then hand the
  ## signal to the action that was there before: an existing handler is
  ## called once; the default action is re-raised so the exit status is
  ## the signal's. An ignored signal never reaches this handler.
  let savedErrno = errno
  restoreTerminalSafe()
  errno = savedErrno
  gCtrlEventReceived = true
  let cb = gCtrlCallback
  if cb != nil:
    try:
      cb()
    except CatchableError:
      discard
  let previous = previousRestoreAction(sig)
  if isHandler(previous):
    callPrevious(sig, previous, info, context)
    return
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
  let savedErrno = errno
  restoreTerminalSafe()
  errno = savedErrno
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
  sa.sa_sigaction = onSignal
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = SA_SIGINFO
  for i, sig in RestoreSignals:
    var previous = Sigaction()
    if cSigaction(sig, nil, addr previous) != 0:
      continue
    if not gRestoreActionsSaved:
      gPreviousRestore[i] = previous
    if isIgnored(previous):
      continue
    discard sigaction(sig, sa, nil)
  gRestoreActionsSaved = true
  # A STOP (`kill -TSTP`, a job-control suspend): the terminal is given back
  # before the process stops, and taken again when it is continued.
  # An ignored SIGTSTP stays ignored; an existing handler is left for
  # `onSuspend` to call after the terminal is restored.
  var previousStop = Sigaction()
  if cSigaction(SIGTSTP, nil, addr previousStop) == 0:
    gPreviousTstp = previousStop
    if not isIgnored(previousStop):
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
  gRestoreActionsSaved = false
  for i, sig in RestoreSignals:
    discard sigaction(sig, gPreviousRestore[i], nil)
  discard sigaction(SIGTSTP, gPreviousTstp, nil)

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

proc installRestoreHooks() =
  ## Every handle that changes the terminal installs the same signal and
  ## exit restore that `enableRawMode` installs.
  installSignalHandlers()
  installAtexit()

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

proc releaseRawHold(fd: cint) =
  ## Drop one raw-mode hold on the terminal `fd` names. Cooked attributes
  ## return only when the last handle on that terminal is released, and
  ## they are the attributes saved by the FIRST handle.
  let idx = findTermSlot(fd)
  if idx < 0:
    return
  let holds = loadHold(addr gTerms[idx].rawHolds)
  if holds <= 0:
    return
  if holds > 1:
    storeHold(addr gTerms[idx].rawHolds, holds - 1)
    syncRawGlobals()
    return
  # Last hold: restore first, then publish the slot as free, so a signal
  # that lands in between still sees a hold and restores the same saved
  # state.
  discard tcSetAttr(fd, TCSAFLUSH, addr gTerms[idx].saved)
  storeHold(addr gTerms[idx].rawHolds, 0)
  maybeFreeSlot(idx)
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
  ##
  ## Nested handles on the same terminal, including two descriptors of
  ## one tty, share the first save. At most `TerminalHoldCapacity` (8)
  ## distinct terminals can be held at once; enabling raw mode on a
  ## ninth raises `TermctlError` and does not change that terminal.
  var saved: Termios
  if tcGetAttr(fd, addr saved) != 0:
    raiseOSError("tcgetattr")
  var idx = findTermSlot(fd)
  let nested = idx >= 0 and loadHold(addr gTerms[idx].rawHolds) > 0
  if nested:
    saved = gTerms[idx].saved
  else:
    idx = allocTermSlot(fd)
    if idx < 0:
      raise newException(TermctlError,
        "too many terminals (limit " & $TerminalHoldCapacity & ")")
    gTerms[idx].saved = saved
    gTerms[idx].rawFd = fd
  ensureKeepFd(idx, fd)
  var raw = saved
  cCfmakeraw(addr raw)
  # Store the raw attributes and publish the hold before `tcsetattr`, so a
  # signal that lands in between still restores the saved cooked state.
  gTerms[idx].raw = raw
  let next = loadHold(addr gTerms[idx].rawHolds) + 1
  storeHold(addr gTerms[idx].rawHolds, next)
  gActiveTty = fd
  syncRawGlobals()
  installRestoreHooks()
  if tcSetAttr(fd, TCSAFLUSH, addr raw) != 0:
    storeHold(addr gTerms[idx].rawHolds, next - 1)
    if not nested and loadHold(addr gTerms[idx].rawHolds) == 0:
      maybeFreeSlot(idx)
    syncRawGlobals()
    raiseOSError("tcsetattr (raw)")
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
    # cast: bridge string bytes to the libc pointer.
    # the libc pointer. Charter-justified: FFI boundary only.
    let p = cast[pointer](addr s[written])
    let n = cWrite(fd, p, csize_t(s.len - written))
    if n == -1:
      let e = osLastError()
      if cint(e) == EINTR or cint(e) == EAGAIN:
        continue
      raiseOSError("write")
    written += int(n)

proc anyAltHeld(): bool =
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].altHolds) > 0:
      return true
  false

proc dropAltHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0:
    return
  let holds = loadHold(addr gTerms[idx].altHolds)
  if holds <= 0:
    return
  if holds > 1:
    storeHold(addr gTerms[idx].altHolds, holds - 1)
    return
  writeBytesSafe(fd, unsafeAddr altLeaveBytes[0],
                 csize_t(altLeaveBytes.len))
  storeHold(addr gTerms[idx].altHolds, 0)
  maybeFreeSlot(idx)
  gAltScreenActive = anyAltHeld()

proc releaseAltHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0:
    return
  let holds = loadHold(addr gTerms[idx].altHolds)
  if holds <= 0:
    return
  if holds > 1:
    storeHold(addr gTerms[idx].altHolds, holds - 1)
    return
  writeStringRaw(fd, altScreenLeaveSeq)
  storeHold(addr gTerms[idx].altHolds, 0)
  maybeFreeSlot(idx)
  gAltScreenActive = anyAltHeld()

template altScreenDestroyBody(a: untyped) =
  if a.active:
    dropAltHold(a.fd)

when defined(gcDestructors):
  proc `=destroy`*(a: AltScreen) =
    altScreenDestroyBody(a)
else:
  proc `=destroy`*(a: var AltScreen) =
    altScreenDestroyBody(a)

proc enterAltScreen*(fd: cint = STDOUT_FILENO): AltScreen =
  ## DEC mode 1049: switch to alt-screen, save cursor, clear. The
  ## destructor sends `?1049l` which restores the original screen.
  ## Installs the signal and exit restore. At most
  ## `TerminalHoldCapacity` (8) terminals; a ninth raises `TermctlError`.
  let idx = allocTermSlot(fd)
  if idx < 0:
    raise newException(TermctlError,
      "too many terminals (limit " & $TerminalHoldCapacity & ")")
  if loadHold(addr gTerms[idx].altHolds) == 0:
    gTerms[idx].altFd = fd
  storeHold(addr gTerms[idx].altHolds, loadHold(addr gTerms[idx].altHolds) + 1)
  gAltScreenActive = true
  installRestoreHooks()
  try:
    writeStringRaw(fd, altScreenEnterSeq)
  except CatchableError:
    storeHold(addr gTerms[idx].altHolds, loadHold(addr gTerms[idx].altHolds) - 1)
    maybeFreeSlot(idx)
    gAltScreenActive = anyAltHeld()
    raise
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

proc refreshKeyReportingActive() =
  gKeyReportingActive = 0
  for i in 0 ..< RawTtyCap:
    for k in 0 ..< KeyHoldCap:
      if loadHold(addr gTerms[i].keys[k].live) > 0:
        gKeyReportingActive = int(gTerms[i].keys[k].mode)

proc finishKeyReportingHold(idx, found: int) =
  storeHold(addr gTerms[idx].keys[found].live, 0)
  maybeFreeSlot(idx)
  refreshKeyReportingActive()

proc dropKeyReportingHold(fd: cint; mode: KeyReportingMode) =
  let idx = findTermSlot(fd)
  if idx < 0:
    return
  let want = (if mode == krmKitty: 1 else: 2)
  var found = -1
  for k in countdown(KeyHoldCap - 1, 0):
    if loadHold(addr gTerms[idx].keys[k].live) > 0 and
        gTerms[idx].keys[k].mode == want:
      found = k
      break
  if found < 0:
    return
  if mode == krmKitty:
    writeBytesSafe(fd, unsafeAddr kittyPopBytes[0],
                   csize_t(kittyPopBytes.len))
  else:
    writeBytesSafe(fd, unsafeAddr modifyOffBytes[0],
                   csize_t(modifyOffBytes.len))
  finishKeyReportingHold(idx, found)

proc releaseKeyReportingHold(fd: cint; mode: KeyReportingMode) =
  let idx = findTermSlot(fd)
  if idx < 0:
    return
  let want = (if mode == krmKitty: 1 else: 2)
  var found = -1
  for k in countdown(KeyHoldCap - 1, 0):
    if loadHold(addr gTerms[idx].keys[k].live) > 0 and
        gTerms[idx].keys[k].mode == want:
      found = k
      break
  if found < 0:
    return
  writeStringRaw(fd, keyReportingLeaveSeq(mode))
  finishKeyReportingHold(idx, found)

template keyReportingDestroyBody(k: untyped) =
  if k.active:
    dropKeyReportingHold(k.fd, k.mode)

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
  let idx = allocTermSlot(fd)
  if idx < 0:
    raise newException(TermctlError,
      "too many terminals (limit " & $TerminalHoldCapacity & ")")
  var slot = -1
  for k in 0 ..< KeyHoldCap:
    if loadHold(addr gTerms[idx].keys[k].live) == 0:
      slot = k
      break
  if slot < 0:
    maybeFreeSlot(idx)
    raise newException(TermctlError, "too many key-reporting handles")
  gTerms[idx].keys[slot].fd = fd
  gTerms[idx].keys[slot].mode = (if mode == krmKitty: 1 else: 2)
  storeHold(addr gTerms[idx].keys[slot].live, 1)
  refreshKeyReportingActive()
  installRestoreHooks()
  try:
    case mode
    of krmKitty: writeStringRaw(fd, KittyPushDisambiguateSeq)
    of krmModifyOtherKeys: writeStringRaw(fd, ModifyOtherKeysOnSeq)
  except CatchableError:
    storeHold(addr gTerms[idx].keys[slot].live, 0)
    maybeFreeSlot(idx)
    refreshKeyReportingActive()
    raise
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

proc anyMouseHeld(): bool =
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].mouseHolds) > 0: return true
  false

proc anyPasteHeld(): bool =
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].pasteHolds) > 0: return true
  false

proc anyFocusHeld(): bool =
  for i in 0 ..< RawTtyCap:
    if loadHold(addr gTerms[i].focusHolds) > 0: return true
  false

proc dropMouseHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].mouseHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].mouseHolds, holds - 1)
    return
  writeBytesSafe(fd, unsafeAddr mouseLeaveBytes[0],
                 csize_t(mouseLeaveBytes.len))
  storeHold(addr gTerms[idx].mouseHolds, 0)
  maybeFreeSlot(idx)
  gMouseActive = anyMouseHeld()

proc releaseMouseHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].mouseHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].mouseHolds, holds - 1)
    return
  writeStringRaw(fd, mouseLeaveSeq)
  storeHold(addr gTerms[idx].mouseHolds, 0)
  maybeFreeSlot(idx)
  gMouseActive = anyMouseHeld()

proc dropPasteHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].pasteHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].pasteHolds, holds - 1)
    return
  writeBytesSafe(fd, unsafeAddr pasteLeaveBytes[0],
                 csize_t(pasteLeaveBytes.len))
  storeHold(addr gTerms[idx].pasteHolds, 0)
  maybeFreeSlot(idx)
  gPasteActive = anyPasteHeld()

proc releasePasteHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].pasteHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].pasteHolds, holds - 1)
    return
  writeStringRaw(fd, pasteLeaveSeq)
  storeHold(addr gTerms[idx].pasteHolds, 0)
  maybeFreeSlot(idx)
  gPasteActive = anyPasteHeld()

proc dropFocusHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].focusHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].focusHolds, holds - 1)
    return
  writeBytesSafe(fd, unsafeAddr focusLeaveBytes[0],
                 csize_t(focusLeaveBytes.len))
  storeHold(addr gTerms[idx].focusHolds, 0)
  maybeFreeSlot(idx)
  gFocusActive = anyFocusHeld()

proc releaseFocusHold(fd: cint) =
  let idx = findTermSlot(fd)
  if idx < 0: return
  let holds = loadHold(addr gTerms[idx].focusHolds)
  if holds <= 0: return
  if holds > 1:
    storeHold(addr gTerms[idx].focusHolds, holds - 1)
    return
  writeStringRaw(fd, focusLeaveSeq)
  storeHold(addr gTerms[idx].focusHolds, 0)
  maybeFreeSlot(idx)
  gFocusActive = anyFocusHeld()

template mouseDestroyBody(m: untyped) =
  if m.active:
    dropMouseHold(m.fd)

template pasteDestroyBody(b: untyped) =
  if b.active:
    dropPasteHold(b.fd)

template focusDestroyBody(f: untyped) =
  if f.active:
    dropFocusHold(f.fd)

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
  ## coordinate truncation past column 95). Installs the signal and exit
  ## restore. At most `TerminalHoldCapacity` (8) terminals.
  let idx = allocTermSlot(fd)
  if idx < 0:
    raise newException(TermctlError,
      "too many terminals (limit " & $TerminalHoldCapacity & ")")
  if loadHold(addr gTerms[idx].mouseHolds) == 0:
    gTerms[idx].mouseFd = fd
  storeHold(addr gTerms[idx].mouseHolds, loadHold(addr gTerms[idx].mouseHolds) + 1)
  gMouseActive = true
  installRestoreHooks()
  try:
    writeStringRaw(fd, mouseEnterSeq)
  except CatchableError:
    storeHold(addr gTerms[idx].mouseHolds, loadHold(addr gTerms[idx].mouseHolds) - 1)
    maybeFreeSlot(idx)
    gMouseActive = anyMouseHeld()
    raise
  result = MouseCapture(fd: fd, active: true)

proc disableMouseCapture*(m: var MouseCapture) =
  if not m.active: return
  m.active = false
  releaseMouseHold(m.fd)

proc enableBracketedPaste*(fd: cint = STDOUT_FILENO): BracketedPaste =
  let idx = allocTermSlot(fd)
  if idx < 0:
    raise newException(TermctlError,
      "too many terminals (limit " & $TerminalHoldCapacity & ")")
  if loadHold(addr gTerms[idx].pasteHolds) == 0:
    gTerms[idx].pasteFd = fd
  storeHold(addr gTerms[idx].pasteHolds, loadHold(addr gTerms[idx].pasteHolds) + 1)
  gPasteActive = true
  installRestoreHooks()
  try:
    writeStringRaw(fd, pasteEnterSeq)
  except CatchableError:
    storeHold(addr gTerms[idx].pasteHolds, loadHold(addr gTerms[idx].pasteHolds) - 1)
    maybeFreeSlot(idx)
    gPasteActive = anyPasteHeld()
    raise
  result = BracketedPaste(fd: fd, active: true)

proc disableBracketedPaste*(b: var BracketedPaste) =
  if not b.active: return
  b.active = false
  releasePasteHold(b.fd)

proc enableFocusReporting*(fd: cint = STDOUT_FILENO): FocusReporting =
  let idx = allocTermSlot(fd)
  if idx < 0:
    raise newException(TermctlError,
      "too many terminals (limit " & $TerminalHoldCapacity & ")")
  if loadHold(addr gTerms[idx].focusHolds) == 0:
    gTerms[idx].focusFd = fd
  storeHold(addr gTerms[idx].focusHolds, loadHold(addr gTerms[idx].focusHolds) + 1)
  gFocusActive = true
  installRestoreHooks()
  try:
    writeStringRaw(fd, focusEnterSeq)
  except CatchableError:
    storeHold(addr gTerms[idx].focusHolds, loadHold(addr gTerms[idx].focusHolds) - 1)
    maybeFreeSlot(idx)
    gFocusActive = anyFocusHeld()
    raise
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
  let savedErrno = errno
  if gWinchPipeW >= 0:
    var b: byte = 1
    discard cWrite(gWinchPipeW, addr b, csize_t(1))
  errno = savedErrno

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
  slots: array[RawTtyCap, TermSlot]
  activeTty: cint

proc giveBack(): HeldModes =
  ## Records what is held and writes the restore every exit path writes, so
  ## the terminal has its screen, its cursor and cooked input. Async-signal-
  ## safe (`write(2)`, `tcsetattr`).
  result.held = anyRawHeld()
  result.alt = gAltScreenActive
  result.mouse = gMouseActive
  result.paste = gPasteActive
  result.focus = gFocusActive
  result.keys = gKeyReportingActive
  result.activeTty = gActiveTty
  for i in 0 ..< RawTtyCap:
    result.slots[i] = gTerms[i]
  restoreTerminalSafe()

proc takeAgain(m: HeldModes) =
  ## Puts back what `giveBack` recorded: raw mode, the alternate screen,
  ## mouse, paste, focus and extended keys, then the application's own bytes
  ## (`setExtraResume`), and nudges the SIGWINCH self-pipe so a loop blocked
  ## in `select` wakes and paints a whole frame (`takeResumed`).
  ## Async-signal-safe.
  if m.held or m.alt or m.mouse or m.paste or m.focus or m.keys != 0:
    for i in 0 ..< RawTtyCap:
      gTerms[i] = m.slots[i]
      if loadHold(addr gTerms[i].rawHolds) > 0:
        discard tcSetAttr(restoreFd(i, gTerms[i].rawFd), TCSAFLUSH,
                          addr gTerms[i].raw)
      if loadHold(addr gTerms[i].altHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].altFd), unsafeAddr altEnterBytes[0],
                       csize_t(altEnterBytes.len))
      if loadHold(addr gTerms[i].mouseHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].mouseFd), unsafeAddr mouseEnterBytes[0],
                       csize_t(mouseEnterBytes.len))
      if loadHold(addr gTerms[i].pasteHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].pasteFd), unsafeAddr pasteEnterBytes[0],
                       csize_t(pasteEnterBytes.len))
      if loadHold(addr gTerms[i].focusHolds) > 0:
        writeBytesSafe(restoreFd(i, gTerms[i].focusFd), unsafeAddr focusEnterBytes[0],
                       csize_t(focusEnterBytes.len))
      for k in 0 ..< KeyHoldCap:
        if loadHold(addr gTerms[i].keys[k].live) > 0:
          let keyFd = restoreFd(i, gTerms[i].keys[k].fd)
          if gTerms[i].keys[k].mode == 1:
            writeBytesSafe(keyFd, unsafeAddr kittyPushBytes[0],
                           csize_t(kittyPushBytes.len))
          elif gTerms[i].keys[k].mode == 2:
            writeBytesSafe(keyFd, unsafeAddr modifyOnBytes[0],
                           csize_t(modifyOnBytes.len))
    gActiveTty = m.activeTty
    gAltScreenActive = m.alt
    gMouseActive = m.mouse
    gPasteActive = m.paste
    gFocusActive = m.focus
    gKeyReportingActive = m.keys
    syncRawGlobals()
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
  let savedErrno = errno
  let modes = giveBack()
  if isHandler(gPreviousTstp):
    if (gPreviousTstp.sa_flags and SA_SIGINFO) != 0:
      let action = gPreviousTstp.sa_sigaction
      action(sig, nil, nil)
    else:
      gPreviousTstp.sa_handler(sig)
    takeAgain(modes)
    errno = savedErrno
    return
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
  errno = savedErrno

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
