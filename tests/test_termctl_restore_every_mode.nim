## tests/test_termctl_restore_every_mode.nim
##
## Emergency restore and nested handles must give every changed terminal
## back. Each case forks a child on a real pseudo terminal, waits with a
## time limit, and a failed check in the child ends that child.
##
## The eight review sequences:
##   1. every Kitty / modifyOtherKeys push is popped
##   2. a failed enable does not keep a hold
##   3. counts follow the terminal, and restore writes to that terminal
##   4. two descriptors of one tty share one raw-mode save
##   5. a mode without raw mode still installs signal and exit restore
##   6. explicit release retries EINTR / EAGAIN / short writes
##   7. raw attributes are stored before the hold is published
##   8. a second signal during restore still finds the holds

when defined(windows):
  import std/unittest
  suite "restore every mode is POSIX-only":
    test "skipped on Windows":
      skip()
else:
  import std/[posix, strutils, termios, times, unittest]
  import nim_termctl
  import test_helpers

  const
    CaseBudgetSec = 30.0
    AltLeave = "\x1b[?1049l"
    MouseLeave = "\x1b[?1006l\x1b[?1000l"
    PasteLeave = "\x1b[?2004l"
    FocusLeave = "\x1b[?1004l"
    KittyPush = "\x1b[>1u"
    KittyPop = "\x1b[<u"
    ModifyOff = "\x1b[>4;0m"

  proc cooked(t: Termios): bool =
    (t.c_lflag and Cflag(ICANON)) != 0 and (t.c_lflag and Cflag(ECHO)) != 0

  proc rawish(t: Termios): bool =
    (t.c_lflag and Cflag(ICANON)) == 0 and (t.c_lflag and Cflag(ECHO)) == 0

  proc readAll(fd: cint; timeoutMs: int): string =
    var waited = 0
    var buf: array[4096, char]
    while waited < timeoutMs:
      var pfd = TPollfd(fd: fd, events: POLLIN)
      let r = poll(addr pfd, 1, 50)
      if r > 0:
        let n = posix.read(fd, addr buf[0], buf.len)
        if n <= 0: break
        for i in 0 ..< n: result.add buf[i]
      elif r == 0:
        waited += 50
      else:
        break

  proc waitReading(pid: Pid; master: cint; status: var cint;
                   options: cint = 0): string =
    let deadline = epochTime() + CaseBudgetSec
    while true:
      result.add readAll(master, 50)
      let r = waitpid(pid, status, options or WNOHANG)
      if r == pid: break
      doAssert r == 0, "waitpid failed"
      if epochTime() > deadline:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        raise newException(AssertionDefect,
          "child did not exit within " & $CaseBudgetSec & " s; it wrote: " &
          result.escape)

  proc dieChild() {.noreturn.} =
    exitnow(1)

  proc parkReady() =
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    while true:
      discard posix.usleep(50_000)

  proc spawnOnPty(setup: proc () {.nimcall.}; ownGroup = false):
      tuple[pid: Pid; master, slave: cint; seen: string; pre: Termios] =
    let (master, slave) = openPtyPair()
    var pre: Termios
    doAssert tcGetAttr(slave, addr pre) == 0
    let pid = fork()
    if pid == 0:
      discard close(master)
      if ownGroup:
        discard setpgid(0, 0)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      discard dup2(slave, STDERR_FILENO)
      discard close(slave)
      try:
        setup()
      except CatchableError:
        dieChild()
      except Defect:
        dieChild()
      exitnow(0)
    var seen = ""
    let deadline = epochTime() + CaseBudgetSec
    while true:
      seen.add readAll(master, 200)
      if seen.contains("READY"): break
      var status: cint
      if waitpid(pid, status, WNOHANG) == pid:
        discard close(master)
        discard close(slave)
        raise newException(AssertionDefect,
          "child ended before READY; it wrote: " & seen.escape)
      if epochTime() > deadline:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        discard close(master)
        discard close(slave)
        raise newException(AssertionDefect,
          "child was not READY within " & $CaseBudgetSec & " s; it wrote: " &
          seen.escape)
    (pid, master, slave, seen, pre)

  proc finish(pid: Pid; master, slave: cint; seen: var string): Termios =
    var status: cint
    seen.add waitReading(pid, master, status)
    seen.add readAll(master, 300)
    discard close(master)
    var post: Termios
    discard tcGetAttr(slave, addr post)
    discard close(slave)
    post

  proc killReady(sig: cint; setup: proc () {.nimcall.}):
      tuple[bytes: string; pre, post: Termios; signalled: bool] =
    var spawned = spawnOnPty(setup)
    discard posix.kill(spawned.pid, sig)
    result.bytes = spawned.seen
    result.pre = spawned.pre
    var status: cint
    result.bytes.add waitReading(spawned.pid, spawned.master, status)
    result.bytes.add readAll(spawned.master, 300)
    result.signalled = WIFSIGNALED(status)
    discard tcGetAttr(spawned.slave, addr result.post)
    discard close(spawned.master)
    discard close(spawned.slave)

  proc runUntilExit(setup: proc () {.nimcall.}):
      tuple[bytes: string; pre, post: Termios; exited: bool; code: cint] =
    var spawned = spawnOnPty(setup)
    result.bytes = spawned.seen
    result.pre = spawned.pre
    var status: cint
    result.bytes.add waitReading(spawned.pid, spawned.master, status)
    result.bytes.add readAll(spawned.master, 300)
    result.exited = WIFEXITED(status)
    result.code = (if result.exited: WEXITSTATUS(status) else: -1)
    discard tcGetAttr(spawned.slave, addr result.post)
    discard close(spawned.master)
    discard close(spawned.slave)

  proc countSeq(haystack, needle: string): int =
    haystack.count(needle)

  # --- original nested defects (fail on agents) ---

  proc setupTwoRaw() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    var inner = enableRawMode(STDIN_FILENO)
    doAssert isActive(outer) and isActive(inner)
    parkReady()

  proc setupRawThenAltReleaseRaw() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    var alt = enterAltScreen(STDOUT_FILENO)
    disableRawMode(raw)
    doAssert alt.active and not isActive(raw)
    parkReady()

  # --- 1. key reporting ---

  proc setupTwoKittyReleaseBoth() {.nimcall.} =
    var a = enableKeyReporting(krmKitty, STDOUT_FILENO)
    var b = enableKeyReporting(krmKitty, STDOUT_FILENO)
    disableKeyReporting(a)
    disableKeyReporting(b)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupKittyThenModifyReleaseInOrder() {.nimcall.} =
    var kitty = enableKeyReporting(krmKitty, STDOUT_FILENO)
    var modify = enableKeyReporting(krmModifyOtherKeys, STDOUT_FILENO)
    disableKeyReporting(kitty)
    disableKeyReporting(modify)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupTwoKittyHeld() {.nimcall.} =
    var a = enableKeyReporting(krmKitty, STDOUT_FILENO)
    var b = enableKeyReporting(krmKitty, STDOUT_FILENO)
    doAssert a.active and b.active
    parkReady()

  proc setupKittyThenModifyHeld() {.nimcall.} =
    var kitty = enableKeyReporting(krmKitty, STDOUT_FILENO)
    var modify = enableKeyReporting(krmModifyOtherKeys, STDOUT_FILENO)
    doAssert kitty.active and modify.active
    parkReady()

  # --- 2. failed enable ---

  proc setupFailedAltThenGood() {.nimcall.} =
    var raised = false
    try:
      discard enterAltScreen(-1)
    except TermctlError:
      raised = true
    doAssert raised
    var alt = enterAltScreen(STDOUT_FILENO)
    leaveAltScreen(alt)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupFailedMouseThenGood() {.nimcall.} =
    var raised = false
    try:
      discard enableMouseCapture(-1)
    except TermctlError:
      raised = true
    doAssert raised
    var m = enableMouseCapture(STDOUT_FILENO)
    disableMouseCapture(m)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupFailedPasteThenGood() {.nimcall.} =
    var raised = false
    try:
      discard enableBracketedPaste(-1)
    except TermctlError:
      raised = true
    doAssert raised
    var p = enableBracketedPaste(STDOUT_FILENO)
    disableBracketedPaste(p)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupFailedFocusThenGood() {.nimcall.} =
    var raised = false
    try:
      discard enableFocusReporting(-1)
    except TermctlError:
      raised = true
    doAssert raised
    var f = enableFocusReporting(STDOUT_FILENO)
    disableFocusReporting(f)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  proc setupFailedKeysThenGood() {.nimcall.} =
    var raised = false
    try:
      discard enableKeyReporting(krmKitty, -1)
    except TermctlError:
      raised = true
    doAssert raised
    var k = enableKeyReporting(krmKitty, STDOUT_FILENO)
    disableKeyReporting(k)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  # --- 3. two terminals ---

  proc spawnTwoTtys(child: proc (fdA, fdB: cint) {.nimcall.}):
      tuple[pid: Pid; masterA, slaveA, masterB, slaveB: cint; seenA, seenB: string] =
    let a = openPtyPair()
    let b = openPtyPair()
    let pid = fork()
    if pid == 0:
      discard close(a.master)
      discard close(b.master)
      try:
        child(a.slave, b.slave)
      except CatchableError:
        dieChild()
      except Defect:
        dieChild()
      exitnow(0)
    discard close(a.slave)
    discard close(b.slave)
    var seenA, seenB = ""
    let deadline = epochTime() + CaseBudgetSec
    while true:
      seenA.add readAll(a.master, 50)
      seenB.add readAll(b.master, 50)
      var status: cint
      let wr = waitpid(pid, status, WNOHANG)
      if wr == pid:
        seenA.add readAll(a.master, 200)
        seenB.add readAll(b.master, 200)
        discard close(a.master)
        discard close(b.master)
        if not WIFEXITED(status) or WEXITSTATUS(status) != 0:
          raise newException(AssertionDefect,
            "two-tty child failed; A=" & seenA.escape & " B=" & seenB.escape)
        return (pid, a.master, a.slave, b.master, b.slave, seenA, seenB)
      if epochTime() > deadline:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        discard close(a.master)
        discard close(b.master)
        raise newException(AssertionDefect,
          "two-tty child timed out; A=" & seenA.escape & " B=" & seenB.escape)

  proc childAltOnTwoThenLeave(fdA, fdB: cint) {.nimcall.} =
    var altA = enterAltScreen(fdA)
    var altB = enterAltScreen(fdB)
    leaveAltScreen(altA)
    leaveAltScreen(altB)
    exitnow(0)

  proc childAltOnTwoPark(fdA, fdB: cint) {.nimcall.} =
    discard enterAltScreen(fdA)
    discard enterAltScreen(fdB)
    discard posix.write(fdA, cstring("READY\n"), 6)
    while true:
      discard posix.usleep(50_000)

  # --- 4. two descriptors of one tty ---

  proc setupRawFd0And1() {.nimcall.} =
    # stdin and stdout are both the slave after dup2.
    var a = enableRawMode(0)
    var b = enableRawMode(1)
    doAssert isActive(a) and isActive(b)
    parkReady()

  proc setupRawFd0Then1Release0Then1() {.nimcall.} =
    var a = enableRawMode(0)
    var b = enableRawMode(1)
    disableRawMode(a)
    var mid: Termios
    doAssert tcGetAttr(0, addr mid) == 0
    doAssert rawish(mid)
    disableRawMode(b)
    var post: Termios
    doAssert tcGetAttr(0, addr post) == 0
    doAssert cooked(post)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    exitnow(0)

  # --- 5. no raw mode ---

  proc setupAltOnly() {.nimcall.} =
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    parkReady()

  proc setupAltOnlyQuit() {.nimcall.} =
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    quit(0)

  proc setupMouseOnly() {.nimcall.} =
    var m = enableMouseCapture(STDOUT_FILENO)
    doAssert m.active
    parkReady()

  proc setupPasteOnly() {.nimcall.} =
    var p = enableBracketedPaste(STDOUT_FILENO)
    doAssert p.active
    parkReady()

  proc setupFocusOnly() {.nimcall.} =
    var f = enableFocusReporting(STDOUT_FILENO)
    doAssert f.active
    parkReady()

  proc setupKeysOnly() {.nimcall.} =
    var k = enableKeyReporting(krmKitty, STDOUT_FILENO)
    doAssert k.active
    parkReady()

  # --- 6. explicit release retries a full non-blocking stdout ---

  proc fillNonblock(fd: cint) =
    let fl = fcntl(fd, F_GETFL)
    doAssert fl >= 0
    doAssert fcntl(fd, F_SETFL, fl or O_NONBLOCK) == 0
    var buf: array[512, char]
    for i in 0 ..< buf.len: buf[i] = 'x'
    while true:
      let n = posix.write(fd, addr buf[0], buf.len)
      if n < 0:
        let e = errno
        if e == EAGAIN or e == EWOULDBLOCK:
          break
        dieChild()
    # Leave the descriptor non-blocking: a single unchecked write of the
    # leave sequence then fails with EAGAIN and the bytes are lost.

  proc setupFillThenLeaveAlt() {.nimcall.} =
    var alt = enterAltScreen(STDOUT_FILENO)
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    # Parent pauses reading after READY so this fill stays full.
    discard posix.usleep(200_000)
    fillNonblock(STDOUT_FILENO)
    leaveAltScreen(alt)
    # Blocking again so LEFT can wait for the parent to drain.
    let fl = fcntl(STDOUT_FILENO, F_GETFL)
    if fl >= 0:
      discard fcntl(STDOUT_FILENO, F_SETFL, fl and not O_NONBLOCK)
    discard posix.write(STDOUT_FILENO, cstring("LEFT\n"), 5)
    exitnow(0)

  # --- 7. stop / continue re-applies stored raw attributes ---

  proc setupRawPark() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    doAssert isActive(raw)
    var now: Termios
    doAssert tcGetAttr(STDIN_FILENO, addr now) == 0
    doAssert rawish(now)
    parkReady()

  # --- 8. second signal during restore ---

  proc setupFillThenParkAlt() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert isActive(raw) and alt.active
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    discard posix.usleep(200_000)
    fillNonblock(STDOUT_FILENO)
    # Restore stays blocking so a restore write can stall on a full pty
    # while a second signal is delivered.
    let fl = fcntl(STDOUT_FILENO, F_GETFL)
    if fl >= 0:
      discard fcntl(STDOUT_FILENO, F_SETFL, fl and not O_NONBLOCK)
    while true:
      discard posix.usleep(50_000)

  suite "nested restore defects on agents":

    test "two raw-mode handles still held: SIGTERM restores cooked termios":
      let r = killReady(SIGTERM, setupTwoRaw)
      checkpoint r.bytes.escape
      check r.signalled
      check cooked(r.post)
      check r.post.c_lflag == r.pre.c_lflag

    test "raw released before alternate screen: SIGTERM leaves alternate screen":
      let r = killReady(SIGTERM, setupRawThenAltReleaseRaw)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(AltLeave)
      check cooked(r.post)

  suite "1: every key-reporting push is popped":

    test "Kitty enabled twice, both released: two pops":
      let r = runUntilExit(setupTwoKittyReleaseBoth)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check countSeq(r.bytes, KittyPush) == 2
      check countSeq(r.bytes, KittyPop) == 2

    test "Kitty then modifyOtherKeys, released in that order, pops Kitty":
      let r = runUntilExit(setupKittyThenModifyReleaseInOrder)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(KittyPop)
      check r.bytes.contains(ModifyOff)

    test "two Kitty handles held: SIGTERM writes two pops":
      let r = killReady(SIGTERM, setupTwoKittyHeld)
      checkpoint r.bytes.escape
      check r.signalled
      check countSeq(r.bytes, KittyPop) == 2

    test "Kitty then modifyOtherKeys held: SIGTERM pops Kitty and turns modifyOtherKeys off":
      let r = killReady(SIGTERM, setupKittyThenModifyHeld)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(KittyPop)
      check r.bytes.contains(ModifyOff)

  suite "2: a failed enable does not keep its hold":

    test "enterAltScreen on a bad fd, then a good one, writes the leave sequence":
      let r = runUntilExit(setupFailedAltThenGood)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(AltLeave)

    test "mouse capture failed then good writes the leave sequence":
      let r = runUntilExit(setupFailedMouseThenGood)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(MouseLeave)

    test "bracketed paste failed then good writes the leave sequence":
      let r = runUntilExit(setupFailedPasteThenGood)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(PasteLeave)

    test "focus reporting failed then good writes the leave sequence":
      let r = runUntilExit(setupFailedFocusThenGood)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(FocusLeave)

    test "key reporting failed then good writes the pop":
      let r = runUntilExit(setupFailedKeysThenGood)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check r.bytes.contains(KittyPop)

  suite "3: holds follow the terminal, restore writes to that terminal":

    test "alternate screen on terminals A and B, leave both: each gets the leave sequence":
      let r = spawnTwoTtys(childAltOnTwoThenLeave)
      checkpoint ("A=" & r.seenA.escape & " B=" & r.seenB.escape)
      check r.seenA.contains(AltLeave)
      check r.seenB.contains(AltLeave)

    test "alternate screen on terminals A and B, SIGTERM writes leave to both":
      let a = openPtyPair()
      let b = openPtyPair()
      let pid = fork()
      if pid == 0:
        discard close(a.master)
        discard close(b.master)
        try:
          childAltOnTwoPark(a.slave, b.slave)
        except CatchableError:
          dieChild()
        except Defect:
          dieChild()
        exitnow(0)
      discard close(a.slave)
      discard close(b.slave)
      var seenA, seenB = ""
      let deadline = epochTime() + CaseBudgetSec
      var ready = false
      while epochTime() <= deadline:
        seenA.add readAll(a.master, 50)
        seenB.add readAll(b.master, 50)
        if seenA.contains("READY"):
          ready = true
          break
        var st: cint
        if waitpid(pid, st, WNOHANG) == pid:
          break
      check ready
      discard posix.kill(pid, SIGTERM)
      var status: cint
      let death = epochTime() + CaseBudgetSec
      var died = false
      while epochTime() <= death:
        seenA.add readAll(a.master, 50)
        seenB.add readAll(b.master, 50)
        if waitpid(pid, status, WNOHANG) == pid:
          died = true
          break
      if not died:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
      seenA.add readAll(a.master, 300)
      seenB.add readAll(b.master, 300)
      discard close(a.master)
      discard close(b.master)
      checkpoint ("A=" & seenA.escape & " B=" & seenB.escape)
      check died
      check WIFSIGNALED(status)
      check seenA.contains(AltLeave)
      check seenB.contains(AltLeave)

  suite "4: two descriptors of the same terminal share one raw-mode save":

    test "enableRawMode(0) and enableRawMode(1) on one tty: SIGTERM restores cooked":
      let r = killReady(SIGTERM, setupRawFd0And1)
      checkpoint r.bytes.escape
      check r.signalled
      check cooked(r.post)
      check r.post.c_lflag == r.pre.c_lflag

    test "release of 0 then 1 on one tty leaves cooked termios":
      let r = runUntilExit(setupRawFd0Then1Release0Then1)
      checkpoint r.bytes.escape
      check r.exited and r.code == 0
      check cooked(r.post)

  suite "5: a mode without raw mode still restores on signal and exit":

    test "enterAltScreen alone then SIGTERM leaves the alternate screen":
      let r = killReady(SIGTERM, setupAltOnly)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(AltLeave)

    test "enterAltScreen alone then quit writes the leave sequence":
      let r = runUntilExit(setupAltOnlyQuit)
      checkpoint r.bytes.escape
      check r.exited
      check r.bytes.contains(AltLeave)

    test "mouse capture alone then SIGTERM writes the leave sequence":
      let r = killReady(SIGTERM, setupMouseOnly)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(MouseLeave)

    test "bracketed paste alone then SIGTERM writes the leave sequence":
      let r = killReady(SIGTERM, setupPasteOnly)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(PasteLeave)

    test "focus reporting alone then SIGTERM writes the leave sequence":
      let r = killReady(SIGTERM, setupFocusOnly)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(FocusLeave)

    test "Kitty keys alone then SIGTERM writes the pop":
      let r = killReady(SIGTERM, setupKeysOnly)
      checkpoint r.bytes.escape
      check r.signalled
      check r.bytes.contains(KittyPop)

  suite "6: explicit release retries a full non-blocking descriptor":

    test "leaveAltScreen after filling stdout still writes the leave sequence":
      var spawned = spawnOnPty(setupFillThenLeaveAlt)
      var seen = spawned.seen
      var status: cint
      # Pause so the child can fill the pty; then drain so a retrying
      # write can finish.
      discard posix.usleep(400_000)
      let deadline = epochTime() + CaseBudgetSec
      var died = false
      while epochTime() <= deadline:
        seen.add readAll(spawned.master, 50)
        if waitpid(spawned.pid, status, WNOHANG) == spawned.pid:
          died = true
          break
      if not died:
        discard posix.kill(spawned.pid, SIGKILL)
        discard waitpid(spawned.pid, status, 0)
      seen.add readAll(spawned.master, 300)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check died
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      check seen.contains(AltLeave)
      check seen.contains("LEFT")

  suite "7: continue after stop re-applies the stored raw attributes":

    test "SIGTSTP gives cooked termios; SIGCONT puts the raw attributes back":
      var spawned = spawnOnPty(setupRawPark, ownGroup = true)
      var rawSnap: Termios
      check tcGetAttr(spawned.slave, addr rawSnap) == 0
      check rawish(rawSnap)
      discard posix.kill(spawned.pid, SIGTSTP)
      var status: cint
      var stopped = waitReading(spawned.pid, spawned.master, status, WUNTRACED)
      check WIFSTOPPED(status)
      var cookedNow: Termios
      check tcGetAttr(spawned.slave, addr cookedNow) == 0
      check cooked(cookedNow)
      discard posix.kill(spawned.pid, SIGCONT)
      var back: Termios
      var resumed = false
      let deadline = epochTime() + CaseBudgetSec
      while epochTime() <= deadline:
        stopped.add readAll(spawned.master, 50)
        if tcGetAttr(spawned.slave, addr back) == 0 and rawish(back):
          resumed = true
          break
      check resumed
      check back.c_iflag == rawSnap.c_iflag
      check back.c_oflag == rawSnap.c_oflag
      check back.c_cflag == rawSnap.c_cflag
      check back.c_lflag == rawSnap.c_lflag
      discard posix.kill(spawned.pid, SIGTERM)
      var seen = spawned.seen
      seen.add stopped
      discard finish(spawned.pid, spawned.master, spawned.slave, seen)

  suite "8: a second signal during restore still restores":

    test "SIGTERM then SIGINT while stdout is full still leaves alt screen and cooked termios":
      var spawned = spawnOnPty(setupFillThenParkAlt)
      var seen = spawned.seen
      discard posix.usleep(400_000)
      discard posix.kill(spawned.pid, SIGTERM)
      discard posix.kill(spawned.pid, SIGINT)
      var status: cint
      let deadline = epochTime() + CaseBudgetSec
      var died = false
      while epochTime() <= deadline:
        seen.add readAll(spawned.master, 50)
        if waitpid(spawned.pid, status, WNOHANG) == spawned.pid:
          died = true
          break
      if not died:
        discard posix.kill(spawned.pid, SIGKILL)
        discard waitpid(spawned.pid, status, 0)
      seen.add readAll(spawned.master, 500)
      var post: Termios
      check tcGetAttr(spawned.slave, addr post) == 0
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check died
      check WIFSIGNALED(status)
      check seen.contains(AltLeave)
      check cooked(post)
