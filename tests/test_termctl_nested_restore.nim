## tests/test_termctl_nested_restore.nim
##
## Emergency restore (`restoreTerminalSafe`) must undo every mode this
## library still holds when the process is signalled, including:
##
##   * two raw-mode handles at once — the saved termios is the state
##     before the FIRST handle, and cooked mode returns only when the
##     LAST handle is released;
##   * a raw-mode handle released while the alternate screen (or mouse,
##     paste, focus, key reporting) is still on.
##
## No mocks: each case forks a child whose stdin/stdout is a real pty
## slave, the parent delivers SIGINT, SIGTERM or SIGHUP, and then reads
## the slave termios and the bytes the child wrote. Every wait is bounded.

when defined(windows):
  import std/unittest
  suite "nested restore is POSIX-only":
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
    KittyPop = "\x1b[<u"

  proc cooked(t: Termios): bool =
    (t.c_lflag and Cflag(ICANON)) != 0 and (t.c_lflag and Cflag(ECHO)) != 0

  proc rawish(t: Termios): bool =
    (t.c_lflag and Cflag(ICANON)) == 0 and (t.c_lflag and Cflag(ECHO)) == 0

  proc readAll(fd: cint; timeoutMs: int): string =
    var waited = 0
    var buf: array[512, char]
    while waited < timeoutMs:
      var pfd = TPollfd(fd: fd, events: POLLIN)
      let r = poll(addr pfd, 1, 50)
      if r > 0:
        let n = posix.read(fd, addr buf[0], buf.len)
        if n <= 0: break
        for i in 0 ..< n: result.add buf[i]
      else:
        waited += 50

  proc waitReading(pid: Pid; master: cint; status: var cint): string =
    ## Drain the master while waiting so TCSAFLUSH in the restore cannot
    ## deadlock against a parent that only reads after waitpid.
    let deadline = epochTime() + CaseBudgetSec
    while true:
      result.add readAll(master, 50)
      let r = waitpid(pid, status, WNOHANG)
      if r == pid: break
      doAssert r == 0, "waitpid failed"
      if epochTime() > deadline:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        raise newException(AssertionDefect,
          "child did not exit within " & $CaseBudgetSec & " s; it wrote: " &
          result.escape)

  proc spawnReady(setup: proc () {.nimcall.}): tuple[pid: Pid; master, slave: cint; seen: string; pre: Termios] =
    let (master, slave) = openPtyPair()
    var pre: Termios
    doAssert tcGetAttr(slave, addr pre) == 0
    let pid = fork()
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      discard dup2(slave, STDERR_FILENO)
      discard close(slave)
      setup()
      # setup parks forever with its handles still alive; a return would
      # drop them and restore the terminal before the parent can signal.
      exitnow(0)
    var seen = ""
    let deadline = epochTime() + CaseBudgetSec
    while true:
      let got = readAll(master, 200)
      seen.add got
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
    check WIFSIGNALED(status)
    var post: Termios
    check tcGetAttr(slave, addr post) == 0
    discard close(master)
    discard close(slave)
    post

  proc killReady(sig: cint; setup: proc () {.nimcall.}): tuple[bytes: string; pre, post: Termios] =
    var spawned = spawnReady(setup)
    discard posix.kill(spawned.pid, sig)
    result.bytes = spawned.seen
    result.pre = spawned.pre
    result.post = finish(spawned.pid, spawned.master, spawned.slave, result.bytes)

  proc parkReady() =
    discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
    while true:
      discard posix.usleep(50_000)

  proc setupOneRaw() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    doAssert isActive(raw)
    parkReady()

  proc setupTwoRaw() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    var inner = enableRawMode(STDIN_FILENO)
    doAssert isActive(outer) and isActive(inner)
    parkReady()

  proc setupTwoRawReleaseInner() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    var inner = enableRawMode(STDIN_FILENO)
    disableRawMode(inner)
    doAssert isActive(outer) and not isActive(inner)
    var mid: Termios
    doAssert tcGetAttr(STDIN_FILENO, addr mid) == 0
    doAssert rawish(mid)
    parkReady()

  proc setupTwoRawReleaseOuter() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    var inner = enableRawMode(STDIN_FILENO)
    disableRawMode(outer)
    doAssert isActive(inner) and not isActive(outer)
    var mid: Termios
    doAssert tcGetAttr(STDIN_FILENO, addr mid) == 0
    doAssert rawish(mid)
    parkReady()

  proc setupRawThenAltReleaseRaw() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    var alt = enterAltScreen(STDOUT_FILENO)
    disableRawMode(raw)
    doAssert alt.active and not isActive(raw)
    parkReady()

  proc setupRawAndAlt() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert isActive(raw) and alt.active
    parkReady()

  proc setupRawAltMousePasteFocusKeys() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    var alt = enterAltScreen(STDOUT_FILENO)
    var mouse = enableMouseCapture(STDOUT_FILENO)
    var paste = enableBracketedPaste(STDOUT_FILENO)
    var focus = enableFocusReporting(STDOUT_FILENO)
    var keys = enableKeyReporting(krmKitty, STDOUT_FILENO)
    disableRawMode(raw)
    doAssert alt.active and mouse.active and paste.active and focus.active
    doAssert keys.active
    parkReady()

  suite "nested restore on a real pty":

    test "control: one raw-mode handle restored on SIGTERM":
      let r = killReady(SIGTERM, setupOneRaw)
      checkpoint r.bytes.escape
      check cooked(r.post)
      check r.post.c_lflag == r.pre.c_lflag
      check r.post.c_iflag == r.pre.c_iflag

    test "two raw-mode handles still held: SIGTERM restores pre-first termios":
      let r = killReady(SIGTERM, setupTwoRaw)
      checkpoint r.bytes.escape
      check cooked(r.post)
      check r.post.c_lflag == r.pre.c_lflag

    test "two raw-mode handles still held: SIGINT restores pre-first termios":
      let r = killReady(SIGINT, setupTwoRaw)
      checkpoint r.bytes.escape
      check cooked(r.post)

    test "two raw-mode handles still held: SIGHUP restores pre-first termios":
      let r = killReady(SIGHUP, setupTwoRaw)
      checkpoint r.bytes.escape
      check cooked(r.post)

    test "inner raw handle released, outer still held: SIGTERM restores cooked":
      let r = killReady(SIGTERM, setupTwoRawReleaseInner)
      checkpoint r.bytes.escape
      check cooked(r.post)

    test "outer raw handle released, inner still held: SIGTERM restores cooked":
      let r = killReady(SIGTERM, setupTwoRawReleaseOuter)
      checkpoint r.bytes.escape
      check cooked(r.post)

    test "raw released before alternate screen: SIGTERM leaves alternate screen":
      let r = killReady(SIGTERM, setupRawThenAltReleaseRaw)
      checkpoint r.bytes.escape
      check r.bytes.contains(AltLeave)
      check cooked(r.post)

    test "raw released before alternate screen: SIGINT leaves alternate screen":
      let r = killReady(SIGINT, setupRawThenAltReleaseRaw)
      checkpoint r.bytes.escape
      check r.bytes.contains(AltLeave)

    test "raw released before alternate screen: SIGHUP leaves alternate screen":
      let r = killReady(SIGHUP, setupRawThenAltReleaseRaw)
      checkpoint r.bytes.escape
      check r.bytes.contains(AltLeave)

    test "control: raw and alternate screen both held: SIGTERM leaves alternate screen":
      let r = killReady(SIGTERM, setupRawAndAlt)
      checkpoint r.bytes.escape
      check r.bytes.contains(AltLeave)
      check cooked(r.post)

    test "raw released while mouse paste focus and keys still held: SIGTERM undoes them":
      let r = killReady(SIGTERM, setupRawAltMousePasteFocusKeys)
      checkpoint r.bytes.escape
      check r.bytes.contains(KittyPop)
      check r.bytes.contains(AltLeave)
      check r.bytes.contains(MouseLeave)
      check r.bytes.contains(PasteLeave)
      check r.bytes.contains(FocusLeave)
      check r.bytes.find(KittyPop) < r.bytes.find(AltLeave)

  suite "nested raw-mode release order without a signal":

    test "inner then outer restores cooked termios":
      let (master, slave) = openPtyPair()
      defer:
        discard close(master)
        discard close(slave)
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0
      var outer = enableRawMode(slave)
      var inner = enableRawMode(slave)
      disableRawMode(inner)
      var mid: Termios
      check tcGetAttr(slave, addr mid) == 0
      check rawish(mid)
      disableRawMode(outer)
      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      check cooked(post)
      check post.c_lflag == pre.c_lflag

    test "outer then inner restores cooked termios":
      let (master, slave) = openPtyPair()
      defer:
        discard close(master)
        discard close(slave)
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0
      var outer = enableRawMode(slave)
      var inner = enableRawMode(slave)
      disableRawMode(outer)
      var mid: Termios
      check tcGetAttr(slave, addr mid) == 0
      check rawish(mid)
      disableRawMode(inner)
      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      check cooked(post)
      check post.c_lflag == pre.c_lflag
