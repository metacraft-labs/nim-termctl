## tests/test_termctl_end_of_input.nim
##
## End of input on a pipe and on a pseudo-terminal, plus `position()`
## with a time limit. Each case runs in a child with a wall-clock
## deadline so a hang fails the suite instead of stalling it. The
## busy-loop case measures process CPU time, not only elapsed time.
## EAGAIN and EINTR call `readInput` so the `read` itself is reached.
## Later cases cover a worker-thread reader, a bounded leftover buffer,
## and reuse of a descriptor number after `dup2`.

when defined(windows):
  import std/unittest
  suite "end of input (POSIX pipe and pty)":
    test "skipped on Windows":
      skip()
else:
  import std/[monotimes, options, os, posix, strutils, times, unicode, unittest]
  import nim_termctl
  import nim_termctl/event_reader
  import test_helpers

  const
    CaseTimeoutMs = 3000
    PollTimeoutMs = 200
    PositionWaitMs = 1500
    PositionManyWaitMs = 30000
    PositionManyCount = 1000

  proc cpuTimeMs(): int64 =
    var ru: Rusage
    doAssert getrusage(RUSAGE_SELF, addr ru) == 0
    result = (int64(ru.ru_utime.tv_sec) + int64(ru.ru_stime.tv_sec)) * 1000 +
      (int64(ru.ru_utime.tv_usec) + int64(ru.ru_stime.tv_usec)) div 1000

  proc writeAll(fd: cint; s: string) =
    if s.len == 0: return
    var off = 0
    while off < s.len:
      let n = posix.write(fd, unsafeAddr s[off], s.len - off)
      doAssert n > 0, "write failed"
      off += int(n)

  proc setNonblock(fd: cint) =
    let fl = fcntl(fd, F_GETFL)
    doAssert fl >= 0
    doAssert fcntl(fd, F_SETFL, fl or O_NONBLOCK) >= 0

  proc waitChild(pid: Pid; timeoutMs: int): tuple[exited, timedOut: bool; status: cint] =
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    var status: cint = 0
    while getMonoTime() < deadline:
      let w = waitpid(pid, status, WNOHANG)
      if w == pid:
        return (true, false, status)
      sleep(10)
    discard kill(pid, SIGKILL)
    discard waitpid(pid, status, 0)
    (false, true, status)

  proc childSucceeded(r: tuple[exited, timedOut: bool; status: cint]): bool =
    r.exited and not r.timedOut and WIFEXITED(r.status) and WEXITSTATUS(r.status) == 0

  proc runChild(body: proc() {.nimcall.}): tuple[exited, timedOut: bool; status: cint] =
    let pid = fork()
    doAssert pid >= 0, "fork failed"
    if pid == 0:
      try:
        body()
        quit(0)
      except CatchableError:
        quit(1)
      except Defect:
        quit(1)
    waitChild(pid, CaseTimeoutMs)

  # -----------------------------------------------------------------------
  # Pipe: hang-up / close
  # -----------------------------------------------------------------------

  proc casePipeDeliversThenIdle() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    writeAll(fds[1], "q")
    doAssert close(fds[1]) == 0
    var er = newEventReader(fds[0])
    let first = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert first.isSome
    doAssert first.get().kind == ekKey
    doAssert first.get().key.rune == Rune('q')
    let cpu0 = cpuTimeMs()
    let t0 = getMonoTime()
    let second = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    let elapsed = int((getMonoTime() - t0).inMilliseconds)
    let cpu = cpuTimeMs() - cpu0
    doAssert second.isNone, "pollEvent after EOF must return none"
    doAssert elapsed < 80, "pollEvent after EOF waited " & $elapsed & " ms"
    doAssert cpu < 40, "pollEvent after EOF used " & $cpu & " ms CPU"
    discard close(fds[0])

  proc casePipeLoneEscape() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    writeAll(fds[1], "\x1b")
    doAssert close(fds[1]) == 0
    var er = newEventReader(fds[0])
    let first = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert first.isSome, "lone Escape at EOF must be delivered"
    doAssert first.get().kind == ekKey
    doAssert first.get().key.code == kcEsc
    let second = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert second.isNone
    discard close(fds[0])

  proc casePipeReadEventEnds() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    writeAll(fds[1], "a")
    doAssert close(fds[1]) == 0
    var er = newEventReader(fds[0])
    let ev = readEvent(er)
    doAssert ev.kind == ekKey
    doAssert ev.key.rune == Rune('a')
    var raised = false
    try:
      discard readEvent(er)
    except TermctlError:
      raised = true
    doAssert raised, "readEvent at EOF must raise TermctlError"
    discard close(fds[0])

  proc casePipeEmptyCloseCpu() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    doAssert close(fds[1]) == 0
    var er = newEventReader(fds[0])
    let cpu0 = cpuTimeMs()
    let t0 = getMonoTime()
    let ev = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    let elapsed = int((getMonoTime() - t0).inMilliseconds)
    let cpu = cpuTimeMs() - cpu0
    doAssert ev.isNone
    doAssert elapsed < 80, "closed empty pipe poll waited " & $elapsed & " ms"
    doAssert cpu < 40, "closed empty pipe poll used " & $cpu & " ms CPU"
    discard close(fds[0])

  proc casePipeNonblockEagain() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    setNonblock(fds[0])
    var er = newEventReader(fds[0])
    # Call `read` itself. `pollEvent` would `select` until timeout and
    # never enter the EAGAIN path.
    let kind = readInput(er)
    doAssert kind == irkWouldBlock, "empty non-blocking read must be EAGAIN, not EOF"
    let noneYet = pollEvent(er, initDuration(milliseconds = 40))
    doAssert noneYet.isNone, "EAGAIN must not look like EOF"
    writeAll(fds[1], "z")
    let ev = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert ev.isSome
    doAssert ev.get().key.rune == Rune('z')
    discard close(fds[0])
    discard close(fds[1])

  proc casePipeHangupWithBufferedData() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    writeAll(fds[1], "xy")
    doAssert close(fds[1]) == 0
    var er = newEventReader(fds[0])
    let a = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    let b = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert a.isSome and a.get().key.rune == Rune('x')
    doAssert b.isSome and b.get().key.rune == Rune('y')
    let c = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert c.isNone
    discard close(fds[0])

  proc onUsr1(sig: cint) {.noconv.} =
    discard sig

  proc casePipeEintr() =
    var fds: array[2, cint]
    doAssert pipe(fds) == 0
    var sa: Sigaction
    sa.sa_handler = onUsr1
    doAssert sigemptyset(sa.sa_mask) == 0
    sa.sa_flags = 0  # no SA_RESTART: read must see EINTR
    doAssert sigaction(SIGUSR1, sa, nil) == 0
    let parent = getpid()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      sleep(30)
      discard kill(parent, SIGUSR1)
      quit(0)
    var er = newEventReader(fds[0])
    # Blocking `read` with no data: the signal interrupts `read`, not
    # `select`. EINTR must not look like hang-up.
    let kind = readInput(er)
    var status: cint
    discard waitpid(pid, status, 0)
    doAssert kind == irkWouldBlock, "EINTR on read must be retryable, not EOF"
    writeAll(fds[1], "k")
    let ev = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert ev.isSome, "EINTR must not drop the later key or look like EOF"
    doAssert ev.get().key.rune == Rune('k')
    discard close(fds[0])
    discard close(fds[1])

  # -----------------------------------------------------------------------
  # Pseudo-terminal hang-up
  # -----------------------------------------------------------------------

  proc casePtyHangupDeliversThenIdle() =
    let (master, slave) = openPtyPair()
    var raw = enableRawMode(slave)
    writeAll(master, "m")
    var er = newEventReader(slave)
    # Linux drops unread slave bytes when the master closes, so the
    # pending key is consumed first; hang-up with data still queued is
    # covered by the pipe case above.
    let first = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    doAssert first.isSome
    doAssert first.get().key.rune == Rune('m')
    doAssert close(master) == 0
    let cpu0 = cpuTimeMs()
    let t0 = getMonoTime()
    let second = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
    let elapsed = int((getMonoTime() - t0).inMilliseconds)
    let cpu = cpuTimeMs() - cpu0
    doAssert second.isNone
    doAssert elapsed < 80, "pty hang-up poll waited " & $elapsed & " ms"
    doAssert cpu < 40, "pty hang-up poll used " & $cpu & " ms CPU"
    disableRawMode(raw)
    discard close(slave)

  proc casePtyReadEventEnds() =
    let (master, slave) = openPtyPair()
    var raw = enableRawMode(slave)
    doAssert close(master) == 0
    var er = newEventReader(slave)
    var raised = false
    try:
      discard readEvent(er)
    except TermctlError:
      raised = true
    doAssert raised, "readEvent after pty hang-up must raise TermctlError"
    disableRawMode(raw)
    discard close(slave)

  # -----------------------------------------------------------------------
  # position()
  # -----------------------------------------------------------------------

  proc drainMaster(master: cint; timeoutMs: int): string =
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    var buf: array[256, char]
    while getMonoTime() < deadline:
      var pfd = TPollfd(fd: master, events: POLLIN, revents: 0)
      let rc = posix.poll(addr pfd, Tnfds(1), cint(20))
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        let n = posix.read(master, addr buf[0], buf.len)
        if n > 0:
          for i in 0 ..< int(n):
            result.add buf[i]
          if result.contains("\x1b[6n") and result.contains("\x1b[c"):
            return
        elif n == 0:
          return

  proc casePositionTimeout() =
    let (master, slave) = openPtyPair()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      var raw = enableRawMode()
      var raised = false
      try:
        discard position()
      except TermctlError:
        raised = true
      disableRawMode(raw)
      quit(if raised: 0 else: 2)
    discard close(slave)
    discard drainMaster(master, 400)
    # No cursor report and no DA1 reply.
    let waited = waitChild(pid, PositionWaitMs)
    discard close(master)
    doAssert not waited.timedOut, "position() blocked past its time limit"
    doAssert childSucceeded(waited), "position() must raise TermctlError on timeout"

  proc casePositionKeepsTypedKeys() =
    let (master, slave) = openPtyPair()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      var raw = enableRawMode()
      var er = newEventReader()
      let pos = position()
      doAssert pos.col == 2 and pos.row == 4, "got col=" & $pos.col & " row=" & $pos.row
      let q = pollEvent(er, initDuration(milliseconds = 300))
      doAssert q.isSome, "key typed before the report must remain"
      doAssert q.get().key.rune == Rune('q')
      let a = pollEvent(er, initDuration(milliseconds = 300))
      doAssert a.isSome, "key typed after the report must remain"
      doAssert a.get().key.rune == Rune('a')
      disableRawMode(raw)
      quit(0)
    discard close(slave)
    let query = drainMaster(master, 800)
    doAssert query.contains("\x1b[6n"), "position() did not send CSI 6n"
    # `q` before the report, then the report, then `a`. Reply to DA1 if
    # the query included the capabilities-style end marker.
    writeAll(master, "q\x1b[5;3Ra")
    if query.contains("\x1b[c"):
      writeAll(master, "\x1b[?1;2c")
    else:
      # Base branch sends only CSI 6n. Give the child a moment to read
      # the report, then send DA1 in case a later implementation waits
      # a short drain after the report.
      sleep(20)
    let waited = waitChild(pid, PositionWaitMs)
    discard close(master)
    doAssert not waited.timedOut, "position() / leftover-key read hung"
    doAssert childSucceeded(waited), "typed keys around the report were lost or position failed"

  proc casePositionReaderKeepsTypedKeys() =
    let (master, slave) = openPtyPair()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      var raw = enableRawMode()
      var er = newEventReader()
      let pos = position(er)
      doAssert pos.col == 2 and pos.row == 4, "got col=" & $pos.col & " row=" & $pos.row
      doAssert heldInputPending() == 0, "position(er) must not use the per-thread buffer"
      let q = pollEvent(er, initDuration(milliseconds = 300))
      doAssert q.isSome, "key typed before the report must remain in the reader"
      doAssert q.get().key.rune == Rune('q')
      let a = pollEvent(er, initDuration(milliseconds = 300))
      doAssert a.isSome, "key typed after the report must remain in the reader"
      doAssert a.get().key.rune == Rune('a')
      disableRawMode(raw)
      quit(0)
    discard close(slave)
    let query = drainMaster(master, 800)
    doAssert query.contains("\x1b[6n"), "position(er) did not send CSI 6n"
    writeAll(master, "q\x1b[5;3Ra")
    if query.contains("\x1b[c"):
      writeAll(master, "\x1b[?1;2c")
    let waited = waitChild(pid, PositionWaitMs)
    discard close(master)
    doAssert not waited.timedOut, "position(er) / leftover-key read hung"
    doAssert childSucceeded(waited), "typed keys around the report were lost from the reader"

  proc replyUntilChildDone(master: cint; pid: Pid; timeoutMs: int): tuple[exited, timedOut: bool; status: cint] =
    ## Answer every `CSI 6 n` / `CSI c` pair until `pid` exits.
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    var pending = ""
    var status: cint = 0
    var buf: array[256, char]
    while getMonoTime() < deadline:
      let w = waitpid(pid, status, WNOHANG)
      if w == pid:
        return (true, false, status)
      var pfd = TPollfd(fd: master, events: POLLIN, revents: 0)
      let rc = posix.poll(addr pfd, Tnfds(1), cint(20))
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        let n = posix.read(master, addr buf[0], buf.len)
        if n > 0:
          for i in 0 ..< int(n):
            pending.add buf[i]
          while pending.contains("\x1b[6n"):
            let at = pending.find("\x1b[6n")
            pending = pending[at + 4 .. ^1]
            writeAll(master, "\x1b[5;3R\x1b[?1;2c")
        elif n == 0:
          break
    discard kill(pid, SIGKILL)
    discard waitpid(pid, status, 0)
    (false, true, status)

  proc casePositionThousandTimesBounded() =
    let (master, slave) = openPtyPair()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      var raw = enableRawMode()
      for i in 0 ..< PositionManyCount:
        let pos = position()
        doAssert pos.col == 2 and pos.row == 4, "got col=" & $pos.col & " row=" & $pos.row
      let held = heldInputPending()
      doAssert held == 0, "position() kept " & $held & " bytes after " &
        $PositionManyCount & " queries with no poll"
      disableRawMode(raw)
      quit(0)
    discard close(slave)
    let waited = replyUntilChildDone(master, pid, PositionManyWaitMs)
    discard close(master)
    doAssert not waited.timedOut, "1000 position() calls hung"
    doAssert childSucceeded(waited), "held input grew or position() failed"

  proc caseDup2DoesNotDeliverOldTerminalKeys() =
    let oldTerm = openPtyPair()
    let newTerm = openPtyPair()
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard close(oldTerm.master)
      discard close(newTerm.master)
      discard dup2(oldTerm.slave, STDIN_FILENO)
      discard dup2(oldTerm.slave, STDOUT_FILENO)
      var rawOld = enableRawMode()
      var rawNew = enableRawMode(newTerm.slave)
      let pos = position()
      doAssert pos.col == 2 and pos.row == 4, "got col=" & $pos.col & " row=" & $pos.row
      # Replace fd 0 with a different terminal. Held input keyed only by
      # the descriptor number would still belong to the old pty.
      doAssert dup2(newTerm.slave, STDIN_FILENO) >= 0
      var er = newEventReader()
      let ev = pollEvent(er, initDuration(milliseconds = 400))
      doAssert ev.isSome, "new terminal key must be delivered"
      doAssert ev.get().kind == ekKey
      doAssert ev.get().key.rune == Rune('z'),
        "reader received the old terminal's key after dup2"
      disableRawMode(rawNew)
      disableRawMode(rawOld)
      quit(0)
    discard close(oldTerm.slave)
    discard close(newTerm.slave)
    let query = drainMaster(oldTerm.master, 800)
    doAssert query.contains("\x1b[6n"), "position() did not send CSI 6n"
    writeAll(oldTerm.master, "q\x1b[5;3R")
    if query.contains("\x1b[c"):
      writeAll(oldTerm.master, "\x1b[?1;2c")
    writeAll(newTerm.master, "z")
    let waited = waitChild(pid, PositionWaitMs)
    discard close(oldTerm.master)
    discard close(newTerm.master)
    doAssert not waited.timedOut, "dup2 descriptor-reuse case hung"
    doAssert childSucceeded(waited), "new reader received the old terminal's keys"

  when compileOption("threads"):
    var workerSawKey: bool

    proc workerOwnsReader() {.thread.} =
      var fds: array[2, cint]
      if pipe(fds) != 0:
        return
      writeAll(fds[1], "w")
      discard close(fds[1])
      var er = newEventReader(fds[0])
      let ev = pollEvent(er, initDuration(milliseconds = PollTimeoutMs))
      workerSawKey = ev.isSome and ev.get().kind == ekKey and
        ev.get().key.rune == Rune('w')
      discard close(fds[0])

    proc caseWorkerThreadOwnReader() =
      workerSawKey = false
      var th: Thread[void]
      createThread(th, workerOwnsReader)
      joinThread(th)
      doAssert workerSawKey, "worker thread reader did not deliver its key"

  suite "end of input on a pipe":
    test "pending bytes then pollEvent returns none without spinning":
      check childSucceeded(runChild(casePipeDeliversThenIdle))

    test "lone Escape at EOF is delivered once":
      check childSucceeded(runChild(casePipeLoneEscape))

    test "readEvent after the last event raises TermctlError":
      check childSucceeded(runChild(casePipeReadEventEnds))

    test "closed empty pipe uses little CPU":
      check childSucceeded(runChild(casePipeEmptyCloseCpu))

    test "EAGAIN on a non-blocking pipe is not EOF":
      check childSucceeded(runChild(casePipeNonblockEagain))

    test "hang-up with data still buffered delivers every byte":
      check childSucceeded(runChild(casePipeHangupWithBufferedData))

    test "EINTR retries and still delivers the key":
      check childSucceeded(runChild(casePipeEintr))

  suite "end of input on a pseudo-terminal":
    test "hang-up delivers pending bytes then pollEvent is idle":
      check childSucceeded(runChild(casePtyHangupDeliversThenIdle))

    test "readEvent after hang-up raises TermctlError":
      check childSucceeded(runChild(casePtyReadEventEnds))

  suite "position() time limit and leftover input":
    test "no reply raises TermctlError within the time limit":
      check childSucceeded(runChild(casePositionTimeout))

    test "keys typed around the report stay available in order":
      check childSucceeded(runChild(casePositionKeepsTypedKeys))

    test "position(er) leaves typed keys in that reader":
      check childSucceeded(runChild(casePositionReaderKeepsTypedKeys))

    test "thousand position() calls leave the held buffer empty":
      casePositionThousandTimesBounded()

    test "dup2 of another terminal does not deliver the old keys":
      check childSucceeded(runChild(caseDup2DoesNotDeliverOldTerminalKeys))

  when compileOption("threads"):
    suite "EventReader on a worker thread":
      test "worker compiles and reads from its own reader":
        caseWorkerThreadOwnReader()
        check workerSawKey
