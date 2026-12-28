## nim_termctl/terminal.nim - high-level terminal operations.
##
## This is the user-facing wrapper that combines the platform backend
## (POSIX or Windows) with the cursor/style/queue helpers. The RAII
## handles `RawMode`, `AltScreen`, etc. come from the backend; this file
## adds the convenience procs (`size`, `clear`, `scrollUp`, `setTitle`,
## `position`, `write`).

import std/strutils
import ./cursor
export cursor

when defined(windows):
  import ./windows_backend
  export windows_backend
else:
  import std/posix
  import ./posix_backend
  export posix_backend

# ---------------------------------------------------------------------------
# Writers - the production sink for queue.nim and the bare-write helpers.
# ---------------------------------------------------------------------------

when not defined(windows):
  proc writeStdout(s: string) =
    ## Production stdout sink for `queue.nim`. Synchronous; raises on real
    ## errors (not on EAGAIN).
    if s.len > 0:
      writeStringRaw(STDOUT_FILENO, s)
else:
  proc writeStdout(s: string) =
    if s.len > 0:
      stdout.write s
      stdout.flushFile()

proc write*(s: string) {.inline.} =
  ## Write a string to stdout immediately. The terminal will see it on
  ## the next select/poll cycle.
  writeStdout(s)

proc writeBytes*(b: openArray[byte]) =
  ## Write raw bytes to stdout. Used by tests that need to feed
  ## arbitrary byte streams (e.g. an event-decode corpus replay).
  if b.len == 0: return
  var s = newString(b.len)
  for i, by in b: s[i] = char(by)
  writeStdout(s)

# ---------------------------------------------------------------------------
# Cursor wrappers - public 0-based coordinates.
# ---------------------------------------------------------------------------

proc moveTo*(col, row: int) {.inline.} =
  ## Move the cursor to (col, row), 0-based. The protocol is 1-based;
  ## this proc adds 1.
  writeStdout(moveToSeq(col, row))

proc moveUp*(n: int = 1) {.inline.} = writeStdout(moveUpSeq(n))
proc moveDown*(n: int = 1) {.inline.} = writeStdout(moveDownSeq(n))
proc moveLeft*(n: int = 1) {.inline.} = writeStdout(moveLeftSeq(n))
proc moveRight*(n: int = 1) {.inline.} = writeStdout(moveRightSeq(n))
proc moveToColumn*(col: int) {.inline.} = writeStdout(moveToColumnSeq(col))
proc moveToRow*(row: int) {.inline.} = writeStdout(moveToRowSeq(row))
proc moveToNextLine*(n: int = 1) {.inline.} =
  writeStdout(moveToNextLineSeq(n))
proc moveToPreviousLine*(n: int = 1) {.inline.} =
  writeStdout(moveToPreviousLineSeq(n))

proc savePosition*() {.inline.} = writeStdout(savePositionSeq())
proc restorePosition*() {.inline.} = writeStdout(restorePositionSeq())

proc hideCursor*() {.inline.} = writeStdout(hideCursorSeq())
proc showCursor*() {.inline.} = writeStdout(showCursorSeq())

proc setCursorShape*(s: CursorShape) {.inline.} =
  writeStdout(setCursorShapeSeq(s))

# ---------------------------------------------------------------------------
# Title / clear / scroll
# ---------------------------------------------------------------------------

proc setTitle*(s: string) =
  ## OSC 0/2 - set window title. We use OSC 2 (window title) which most
  ## terminals accept; OSC 0 sets icon+window which is unwanted on
  ## modern setups.
  writeStdout("\x1b]2;" & s & "\x07")

type
  ClearMode* = enum
    cmAll       ## Whole screen, scrollback preserved.
    cmFromCursorDown
    cmFromCursorUp
    cmCurrentLine
    cmFromCursorRight
    cmFromCursorLeft
    cmPurge     ## Whole screen + scrollback (CSI 3J).

proc clear*(mode: ClearMode = cmAll) =
  ## Clear part or all of the screen.
  case mode
  of cmAll: writeStdout("\x1b[2J\x1b[H")
  of cmFromCursorDown: writeStdout("\x1b[J")
  of cmFromCursorUp: writeStdout("\x1b[1J")
  of cmCurrentLine: writeStdout("\x1b[2K")
  of cmFromCursorRight: writeStdout("\x1b[K")
  of cmFromCursorLeft: writeStdout("\x1b[1K")
  of cmPurge: writeStdout("\x1b[2J\x1b[3J\x1b[H")

proc scrollUp*(n: int = 1) =
  ## CSI Ps S - scroll the visible area up by `n` lines (revealing
  ## blank lines at the bottom).
  if n <= 0: return
  writeStdout("\x1b[" & $n & "S")

proc scrollDown*(n: int = 1) =
  if n <= 0: return
  writeStdout("\x1b[" & $n & "T")

# ---------------------------------------------------------------------------
# size() - portable terminal-size query
# ---------------------------------------------------------------------------

proc size*(): tuple[cols, rows: int] {.inline.} =
  ## Returns the current terminal size in (cols, rows). Raises
  ## `TermctlError` if the call fails (e.g. fd isn't a tty).
  terminalSize()

# ---------------------------------------------------------------------------
# position() - synchronous cursor-position query
# ---------------------------------------------------------------------------
#
# Same shape as the capability probe in capabilities.nim: send the query,
# send a second query as an end marker (`DA1` / `CSI c`), and stop when
# that marker arrives or the time limit expires. Raw mode must be active
# so the replies arrive as bytes. Bytes that are not the cursor report
# are handed back to the event reader for this stdin fd.

const DefaultPositionTimeoutMs* = 500
  ## Time limit for `position()`. Matches a local capability probe's
  ## order of magnitude, with enough slack for a loaded host.

when not defined(windows):
  import std/[monotimes, oserrors, times]
  import std/posix as cposix
  import ./event_reader

  proc hasCompleteDa1(raw: string): bool =
    var i = 0
    while i + 3 <= raw.len:
      if raw[i] == '\x1b' and raw[i + 1] == '[' and raw[i + 2] == '?':
        var j = i + 3
        while j < raw.len and raw[j] in {'0'..'9', ';'}:
          inc j
        if j < raw.len and raw[j] == 'c':
          return true
        i = j
      else:
        inc i
    false

  proc parseCursorReport(raw: string): tuple[ok: bool, col, row: int] =
    var i = 0
    while i + 3 < raw.len:
      if raw[i] == '\x1b' and raw[i + 1] == '[':
        var j = i + 2
        while j < raw.len and raw[j] in {'0'..'9', ';'}:
          inc j
        if j < raw.len and raw[j] == 'R' and j > i + 2:
          let inner = raw[i + 2 ..< j]
          let parts = inner.split(';')
          if parts.len == 2:
            try:
              let row = parseInt(parts[0]) - 1
              let col = parseInt(parts[1]) - 1
              if row >= 0 and col >= 0:
                return (true, col, row)
            except CatchableError:
              discard
        i = j
      else:
        inc i
    (false, 0, 0)

  proc readStdinChunk(dst: var string; timeoutMs: int): bool =
    ## Wait up to `timeoutMs` for stdin, then append whatever `read`
    ## returns. `EINTR` and `EAGAIN` retry until the slice expires.
    ## Returns false on end of input.
    let sliceDeadline = getMonoTime() + initDuration(milliseconds = max(1, timeoutMs))
    while getMonoTime() < sliceDeadline:
      let remainingMs = max(1, int((sliceDeadline - getMonoTime()).inMilliseconds))
      var pfd = cposix.TPollfd(fd: STDIN_FILENO, events: cposix.POLLIN, revents: 0)
      let rc = cposix.poll(addr pfd, cposix.Tnfds(1), cint(min(remainingMs, 10)))
      if rc < 0:
        let e = osLastError()
        if cint(e) == cposix.EINTR: continue
        return true
      if rc == 0:
        continue
      if (pfd.revents and (cposix.POLLIN or cposix.POLLHUP or cposix.POLLERR)) == 0:
        continue
      var chunk: array[512, byte]
      let n = cposix.read(STDIN_FILENO, addr chunk[0], chunk.len)
      if n > 0:
        for k in 0 ..< int(n):
          dst.add char(chunk[k])
        return true
      if n == 0:
        return false
      let e = osLastError()
      if cint(e) == cposix.EINTR or cint(e) == cposix.EAGAIN or
          cint(e) == cposix.EWOULDBLOCK:
        continue
      if cint(e) == cposix.EIO:
        return false
      return true
    true

  proc position*(timeoutMs: int = DefaultPositionTimeoutMs): tuple[col, row: int] =
    ## Returns the current cursor position (0-based). Raw mode must be
    ## active for the reply to come through as raw bytes rather than
    ## being echoed.
    ##
    ## Sends `CSI 6 n` and then `CSI c` (DA1) as the end marker, the
    ## same pairing the capability probe uses so a terminal that ignores
    ## the cursor query still finishes. Waits at most `timeoutMs`.
    ## Raises `TermctlError` when the report does not arrive, matching
    ## `size()` and the other failing queries in this module.
    ##
    ## Every byte that is not consumed as part of waiting stays available
    ## to `pollEvent` / `readEvent` on stdin, in arrival order. The
    ## parser already drops the cursor report and ignores DA1.
    writeStdout(deviceStatusReportSeq())
    writeStdout("\x1b[c")

    let startT = getMonoTime()
    let deadline = startT + initDuration(milliseconds = max(10, timeoutMs))
    var rawBuf = ""
    var hungUp = false

    while getMonoTime() < deadline:
      let remainingMs = max(1, int((deadline - getMonoTime()).inMilliseconds))
      let alive = readStdinChunk(rawBuf, min(remainingMs, 10))
      if not alive:
        hungUp = true
        break
      if hasCompleteDa1(rawBuf):
        discard readStdinChunk(rawBuf, 2)
        break

    if rawBuf.len > 0:
      var held = newSeq[byte](rawBuf.len)
      for i, ch in rawBuf:
        held[i] = byte(ch)
      stashHeldInput(STDIN_FILENO, held)

    let parsed = parseCursorReport(rawBuf)
    if parsed.ok:
      return (col: parsed.col, row: parsed.row)
    if hungUp:
      raise newException(TermctlError, "position: end of input before cursor report")
    raise newException(TermctlError, "position: cursor report timed out")
else:
  proc position*(timeoutMs: int = DefaultPositionTimeoutMs): tuple[col, row: int] =
    ## Windows: query via the console screen buffer info. `timeoutMs` is
    ## accepted so the signature matches POSIX; the buffer query does
    ## not wait on a reply stream.
    discard timeoutMs
    cursorPositionFromBuffer()

# ---------------------------------------------------------------------------
# Style emission - thin wrappers
# ---------------------------------------------------------------------------

import ./style
export style

proc setForeground*(c: Color) {.inline.} = writeStdout(fgSeq(c))
proc setBackground*(c: Color) {.inline.} = writeStdout(bgSeq(c))
proc setAttributes*(attrs: Attrs) {.inline.} = writeStdout(attrSeq(attrs))
proc resetStyle*() {.inline.} = writeStdout(resetSeq())

# ---------------------------------------------------------------------------
# Queue / execute - re-export
# ---------------------------------------------------------------------------

import ./queue
export queue

proc stdoutSink*(s: string) =
  ## Default sink for QueueWriter.flush. Closure-typed.
  writeStdout(s)
