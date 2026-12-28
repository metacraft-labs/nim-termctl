## nim_termctl/event_reader.nim - blocking and non-blocking event reads.
##
## Wraps `parser.nim` with the I/O machinery that drains stdin into the
## parser. POSIX uses `select(2)` on stdin + the SIGWINCH self-pipe so
## resizes interleave correctly with key/mouse events. Windows reads
## from the input handle (real implementation deferred alongside the
## structured-record decoder).
##
## Usage:
##
## ```nim
## var er = newEventReader()
## while true:
##   let ev = pollEvent(er, initDuration(milliseconds = 100))
##   if ev.isSome:
##     ...
## ```

import std/[options, monotimes, times, oserrors]
import ./parser
import ./event

when defined(windows):
  import ./windows_backend
else:
  import std/posix
  import ./posix_backend

type
  EventReader* = object
    ## Owns the parser plus a small read buffer. Hold by value; no
    ## destructor needed (the parser, buffer, and queue are all plain
    ## owned types managed by Nim's synthesized destructor).
    parser*: Parser
    readBuf*: array[4096, byte]
    fd*: cint  ## Input FD - usually STDIN_FILENO.
    when not defined(windows):
      hungUp: bool
        ## True after `read` reported end of input. Further polls deliver
        ## any leftover parser events, then return `none` without waiting.

proc `=copy`*(dest: var EventReader; src: EventReader) {.error.}

when not defined(windows):
  const HeldInputLimit* = 4096
    ## Cap on leftover bytes `position()` may keep for a later reader on
    ## this thread. Query replies are not stored here.

  # Per-thread leftover from `position()` when the caller did not pass an
  # `EventReader`. A `{.thread.}` worker never touches another thread's
  # buffer, and the storage is a fixed array so polling stays GC-safe.
  # The stash is tied to the open file (`st_dev` / `st_ino` / `st_rdev`),
  # not to the descriptor number, so `dup2` of another terminal onto the
  # same fd cannot deliver the previous terminal's keys.
  var heldValid {.threadvar.}: bool
  var heldFd {.threadvar.}: cint
  var heldDev {.threadvar.}: Dev
  var heldIno {.threadvar.}: Ino
  var heldRdev {.threadvar.}: Dev
  var heldLen {.threadvar.}: int
  var heldBytes {.threadvar.}: array[HeldInputLimit, byte]

  proc fdIdentity(fd: cint; dev: var Dev; ino: var Ino; rdev: var Dev): bool =
    var st: Stat
    if fstat(fd, st) != 0:
      return false
    dev = st.st_dev
    ino = st.st_ino
    rdev = st.st_rdev
    true

  proc heldMatches(fd: cint): bool =
    if not heldValid or heldFd != fd or heldLen <= 0:
      return false
    var dev: Dev
    var ino: Ino
    var rdev: Dev
    if not fdIdentity(fd, dev, ino, rdev):
      return false
    dev == heldDev and ino == heldIno and rdev == heldRdev

  proc clearHeld() =
    heldValid = false
    heldLen = 0
    heldFd = -1

  proc stashHeldInput*(fd: cint; bytes: openArray[byte]) =
    ## Remember leftover real input from `position()` for `fd` on this
    ## thread. Query replies must already have been stripped. Excess
    ## past `HeldInputLimit` is dropped.
    if bytes.len == 0: return
    var dev: Dev
    var ino: Ino
    var rdev: Dev
    if not fdIdentity(fd, dev, ino, rdev):
      return
    if not heldMatches(fd):
      clearHeld()
      heldValid = true
      heldFd = fd
      heldDev = dev
      heldIno = ino
      heldRdev = rdev
    for b in bytes:
      if heldLen >= HeldInputLimit:
        break
      heldBytes[heldLen] = b
      inc heldLen

  proc takeHeldInput(fd: cint): seq[byte] =
    if not heldValid:
      return
    if not heldMatches(fd):
      # Same descriptor number, different open file: drop the old keys.
      if heldFd == fd:
        clearHeld()
      return
    result = newSeq[byte](heldLen)
    for i in 0 ..< heldLen:
      result[i] = heldBytes[i]
    clearHeld()

  proc heldInputPending*(fd: cint = STDIN_FILENO): int =
    ## Bytes currently held back for `fd` on this thread. Tests use this
    ## to see whether `position()` kept query replies or grew without
    ## bound.
    if heldMatches(fd): heldLen else: 0

proc newEventReader*(fd: cint = STDIN_FILENO): EventReader =
  result.parser = initParser()
  result.fd = fd
  when not defined(windows):
    result.hungUp = false

proc enableKittyKeyboard*(er: var EventReader) =
  ## Tell the *parser* to decode `CSI ... u` as Kitty events. Does not
  ## emit the protocol-enable escape - call `pushKittyKeyboardSeq()` and
  ## write it yourself if you want the terminal to actually start
  ## sending Kitty events.
  enableKittyKeyboard(er.parser)

proc pushKittyKeyboardSeq*(flags: int = 1): string =
  ## Build the CSI `>{flags}u` sequence to push Kitty progressive
  ## enhancement flags. Default `flags=1` enables disambiguation.
  "\x1b[>" & $flags & "u"

proc popKittyKeyboardSeq*(): string = "\x1b[<u"

# ---------------------------------------------------------------------------
# POSIX poll/read implementation.
# ---------------------------------------------------------------------------

when not defined(windows):

  type
    InputReadKind* = enum
      ## Result of one `readInput` call. `irkWouldBlock` covers `EAGAIN`,
      ## `EWOULDBLOCK`, and `EINTR`.
      irkData, irkWouldBlock, irkEof, irkError

    ReadKind = enum
      rkData, rkWouldBlock, rkEof, rkError

  proc feedHeld(er: var EventReader): bool =
    let held = takeHeldInput(er.fd)
    if held.len == 0: return false
    er.parser.feed(held)
    true

  proc markHungUp(er: var EventReader) =
    er.parser.flush()
    er.hungUp = true

  proc readSomeInto(er: var EventReader): ReadKind =
    ## Read up to readBuf.len bytes. Distinguishes data, a retryable
    ## wait (`EINTR` / `EAGAIN`), end of input, and a hard error.
    ## Hang-up with bytes still queued returns those bytes first; EOF
    ## is reported on the following call.
    if feedHeld(er):
      return rkData
    let n = posix.read(er.fd, addr er.readBuf[0], er.readBuf.len)
    if n > 0:
      er.parser.feed(er.readBuf.toOpenArray(0, int(n) - 1))
      return rkData
    if n == 0:
      markHungUp(er)
      return rkEof
    let e = osLastError()
    if cint(e) == EINTR or cint(e) == EAGAIN or cint(e) == EWOULDBLOCK:
      return rkWouldBlock
    if cint(e) == EIO:
      # Linux ptys report hang-up as EIO once the master is gone and
      # the slave buffer is empty.
      markHungUp(er)
      return rkEof
    return rkError

  proc readInput*(er: var EventReader): InputReadKind =
    ## One `read` on `er.fd`, without `select`. Tests call this on a
    ## non-blocking descriptor with no data so the `EAGAIN` path is the
    ## `read` itself, and on a blocking descriptor so a signal can
    ## interrupt `read` with `EINTR`.
    case readSomeInto(er)
    of rkData: irkData
    of rkWouldBlock: irkWouldBlock
    of rkEof: irkEof
    of rkError: irkError

  proc drainReady(er: var EventReader): Option[Event] =
    ## Pull whatever is already queued or held, without waiting.
    if er.parser.pending() > 0:
      return er.parser.pop()
    if feedHeld(er) and er.parser.pending() > 0:
      return er.parser.pop()
    er.parser.tick()
    if er.parser.pending() > 0:
      return er.parser.pop()
    if er.hungUp:
      er.parser.flush()
      if er.parser.pending() > 0:
        return er.parser.pop()
    none(Event)

  proc pollEvent*(er: var EventReader; timeout: Duration): Option[Event] =
    ## Returns the next event if one arrives within `timeout`. Bytes
    ## that don't yet form a complete event accumulate in the parser's
    ## internal buffer and resolve on the next call.
    ##
    ## After the input hangs up, pending bytes (including a lone Escape)
    ## are delivered once. Later calls return `none` immediately and do
    ## not wait or spin.
    let ready = drainReady(er)
    if ready.isSome: return ready
    if er.hungUp: return none(Event)
    let deadline = getMonoTime() + timeout
    while true:
      var rs: TFdSet
      FD_ZERO(rs)
      FD_SET(er.fd, rs)
      var maxFd = er.fd
      let winchFd = winchPipeReadFd()
      if winchFd >= 0:
        FD_SET(winchFd, rs)
        if winchFd > maxFd: maxFd = winchFd
      let now = getMonoTime()
      if now >= deadline: return none(Event)
      let remaining = deadline - now
      var tv: Timeval
      tv.tv_sec = posix.Time(remaining.inSeconds)
      let ms = remaining.inMilliseconds - remaining.inSeconds * 1000
      tv.tv_usec = posix.Suseconds(ms * 1000)
      let n = select(cint(maxFd) + 1, addr rs, nil, nil, addr tv)
      if n == 0:
        # Tick the parser before giving up - a pending bare-Escape may
        # have aged past the disambiguation window.
        er.parser.tick()
        if er.parser.pending() > 0:
          return er.parser.pop()
        return none(Event)
      if n == -1:
        let e = osLastError()
        if cint(e) == EINTR: continue
        return none(Event)
      if winchFd >= 0 and FD_ISSET(winchFd, rs) != 0:
        drainWinchPipe()
        let sz = terminalSize()
        return some(Event(kind: ekResize,
                          resize: ResizeEvent(cols: sz.cols, rows: sz.rows)))
      if FD_ISSET(er.fd, rs) != 0:
        case readSomeInto(er)
        of rkData:
          if er.parser.pending() > 0:
            return er.parser.pop()
        of rkWouldBlock:
          discard
        of rkEof:
          if er.parser.pending() > 0:
            return er.parser.pop()
          er.parser.tick()
          if er.parser.pending() > 0:
            return er.parser.pop()
          return none(Event)
        of rkError:
          return none(Event)
      # Loop again; partial sequence still in flight.

  proc readEvent*(er: var EventReader): Event =
    ## Blocking read until an event arrives.
    ##
    ## The return type stays `Event`. End of input is reported by
    ## raising `TermctlError`, the same failure type `size()` and the
    ## other terminal queries use. There is no `Event` value that means
    ## "the stream ended", and returning a dummy key would be
    ## indistinguishable from a real event. Callers that prefer a
    ## non-raising path can use `pollEvent`, which returns `none` both
    ## on timeout and after hang-up once pending events are drained.
    ##
    ## This repository has no in-tree caller of `readEvent`; the README
    ## loop uses `pollEvent`.
    while true:
      let ready = drainReady(er)
      if ready.isSome: return ready.get()
      if er.hungUp:
        raise newException(TermctlError, "end of input")
      let ev = pollEvent(er, initDuration(seconds = 365 * 24 * 3600))
      if ev.isSome: return ev.get()
      if er.hungUp:
        raise newException(TermctlError, "end of input")
else:
  proc pollEvent*(er: var EventReader; timeout: Duration): Option[Event] =
    raise newException(TermctlUnimplementedError,
      "Windows event reader is deferred - structured-record decoder " &
      "ships alongside the ConPTY backend")
  proc readEvent*(er: var EventReader): Event =
    raise newException(TermctlUnimplementedError,
      "Windows event reader is deferred")

# ---------------------------------------------------------------------------
# Direct byte-feed - used by tests that pump a corpus through the parser
# without involving real stdin.
# ---------------------------------------------------------------------------

proc feedBytes*(er: var EventReader; bytes: openArray[byte]) =
  ## Feed bytes directly to the parser. Used by tests and by callers
  ## that read stdin themselves and want only the parsing logic.
  er.parser.feed(bytes)

proc feedString*(er: var EventReader; s: string) =
  if s.len == 0: return
  var b = newSeq[byte](s.len)
  for i in 0 ..< s.len: b[i] = byte(s[i])
  er.parser.feed(b)

proc drain*(er: var EventReader): seq[Event] =
  ## Pop every event currently in the queue. Used by tests.
  while er.parser.pending() > 0:
    let ev = er.parser.pop()
    if ev.isNone: break
    result.add ev.get()
