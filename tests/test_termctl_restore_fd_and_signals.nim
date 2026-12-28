## tests/test_termctl_restore_fd_and_signals.nim
##
## Two restore regressions from nested holds and from installing signal
## handlers over the application's:
##
##   1. A nested enable must not replace the descriptor used to restore
##      the terminal. The last release uses the caller's descriptor, and
##      the signal path keeps one that stays valid after the nested
##      descriptor is closed.
##   2. Installing restore hooks must leave an ignored signal ignored,
##      call an existing handler once after the terminal is restored, and
##      keep the default action's exit status. Raw mode and the other
##      modes both do this.
##
## Each case forks a child on a real pseudo-terminal. The parent waits
## for a byte or a process state; there is no fixed sleep.

when defined(windows):
  import std/unittest
  suite "restore fd and signals is POSIX-only":
    test "skipped on Windows":
      skip()
else:
  import std/[posix, strutils, termios, times, unittest]
  import nim_termctl
  import test_helpers

  proc cIoctl(fd: cint; request: culong): cint
    {.importc: "ioctl", header: "<sys/ioctl.h>", varargs.}

  var
    TIOCSCTTY {.importc, header: "<sys/ioctl.h>".}: culong

  const
    CaseBudgetSec = 30.0
    AltLeave = "\x1b[?1049l"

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

  proc dieChild() {.noreturn.} =
    exitnow(1)

  proc writeAll(fd: cint; s: string) =
    if s.len == 0: return
    discard posix.write(fd, cstring(s), s.len)

  proc waitForBytes(pid: Pid; master: cint; seen: var string;
                    needle: string): bool =
    let deadline = epochTime() + CaseBudgetSec
    while epochTime() <= deadline:
      seen.add readAll(master, 50)
      if seen.contains(needle):
        return true
      var status: cint
      if waitpid(pid, status, WNOHANG) == pid:
        seen.add readAll(master, 200)
        return seen.contains(needle)
    false

  proc waitForExit(pid: Pid; master: cint; seen: var string;
                   status: var cint): bool =
    let deadline = epochTime() + CaseBudgetSec
    while epochTime() <= deadline:
      seen.add readAll(master, 50)
      if waitpid(pid, status, WNOHANG) == pid:
        seen.add readAll(master, 200)
        return true
    discard posix.kill(pid, SIGKILL)
    discard waitpid(pid, status, 0)
    seen.add readAll(master, 200)
    false

  proc spawnOnPty(setup: proc () {.nimcall.}):
      tuple[pid: Pid; master, slave: cint; seen: string; pre: Termios] =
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
      try:
        setup()
      except CatchableError:
        dieChild()
      except Defect:
        dieChild()
      exitnow(0)
    var seen = ""
    if not waitForBytes(pid, master, seen, "READY"):
      var status: cint
      if waitpid(pid, status, WNOHANG) != pid:
        discard posix.kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
      discard close(master)
      discard close(slave)
      raise newException(AssertionDefect,
        "child was not READY; it wrote: " & seen.escape)
    (pid, master, slave, seen, pre)

  proc parkUntilByte() =
    writeAll(STDOUT_FILENO, "READY\n")
    var b: char
    discard posix.read(STDIN_FILENO, addr b, 1)

  proc reuseFdAsFile(fd: cint; path: string) =
    ## Close `fd` if it is still open, then make that number a regular file.
    discard close(fd)
    let opened = open(path.cstring, O_RDWR or O_CREAT or O_TRUNC, 0o600)
    doAssert opened >= 0
    if opened != fd:
      doAssert dup2(opened, fd) == fd
      discard close(opened)

  # --- 1. nested enable must not steal the restore descriptor ---

  proc setupNestedRawCloseThenRelease() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    let nested = dup(STDIN_FILENO)
    doAssert nested >= 0
    var inner = enableRawMode(nested)
    doAssert isActive(outer) and isActive(inner)
    disableRawMode(inner)
    reuseFdAsFile(nested, "/tmp/nim-termctl-nested-raw-release")
    disableRawMode(outer)
    writeAll(STDOUT_FILENO, "READY\n")
    writeAll(STDOUT_FILENO, "DONE\n")

  proc setupNestedRawCloseThenTerm() {.nimcall.} =
    var outer = enableRawMode(STDIN_FILENO)
    let nested = dup(STDIN_FILENO)
    doAssert nested >= 0
    var inner = enableRawMode(nested)
    doAssert isActive(outer) and isActive(inner)
    disableRawMode(inner)
    discard close(nested)
    parkUntilByte()

  proc setupNestedAltCloseThenRelease() {.nimcall.} =
    var outer = enterAltScreen(STDOUT_FILENO)
    let nested = dup(STDOUT_FILENO)
    doAssert nested >= 0
    var inner = enterAltScreen(nested)
    doAssert outer.active and inner.active
    leaveAltScreen(inner)
    reuseFdAsFile(nested, "/tmp/nim-termctl-nested-alt-release")
    leaveAltScreen(outer)
    writeAll(STDOUT_FILENO, "READY\n")
    writeAll(STDOUT_FILENO, "DONE\n")

  proc setupDevTtySameAsStdin() {.nimcall.} =
    ## `/dev/tty` and descriptor 0 name the same controlling terminal.
    let ttyFd = open("/dev/tty", O_RDWR)
    doAssert ttyFd >= 0
    var outer = enableRawMode(STDIN_FILENO)
    var inner = enableRawMode(ttyFd)
    disableRawMode(outer)
    writeAll(STDOUT_FILENO, "READY\n")
    var b: char
    discard posix.read(STDIN_FILENO, addr b, 1)
    disableRawMode(inner)
    discard close(ttyFd)
    writeAll(STDOUT_FILENO, "DONE\n")

  # --- 2. previous signal actions ---

  proc saveWork() {.noconv.} =
    writeAll(STDOUT_FILENO, "SAVED\n")

  proc setupHookThenAlt() {.nimcall.} =
    setControlCHook(saveWork)
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    parkUntilByte()

  proc setupHookThenRaw() {.nimcall.} =
    setControlCHook(saveWork)
    var raw = enableRawMode(STDIN_FILENO)
    doAssert isActive(raw)
    parkUntilByte()

  proc ignoreSignal(sig: cint) =
    var sa = Sigaction()
    sa.sa_handler = SIG_IGN
    discard sigemptyset(sa.sa_mask)
    sa.sa_flags = 0
    doAssert sigaction(sig, sa, nil) == 0

  proc setupIgnoreHupThenAlt() {.nimcall.} =
    ignoreSignal(SIGHUP)
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    parkUntilByte()
    writeAll(STDOUT_FILENO, "ALIVE\n")

  proc setupIgnoreHupThenRaw() {.nimcall.} =
    ignoreSignal(SIGHUP)
    var raw = enableRawMode(STDIN_FILENO)
    doAssert isActive(raw)
    parkUntilByte()
    writeAll(STDOUT_FILENO, "ALIVE\n")

  proc setupAltOnlyPark() {.nimcall.} =
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    parkUntilByte()

  proc setupRawOnlyPark() {.nimcall.} =
    var raw = enableRawMode(STDIN_FILENO)
    doAssert isActive(raw)
    parkUntilByte()

  proc setupAltParkForStop() {.nimcall.} =
    ## Canonical stdin so Ctrl-S is flow control, not a data byte.
    var alt = enterAltScreen(STDOUT_FILENO)
    doAssert alt.active
    parkUntilByte()

  proc readFileOrEmpty(path: string): string =
    try:
      result = readFile(path)
    except CatchableError:
      result = ""

  suite "1: nested enable keeps a valid restore descriptor":

    test "nested raw on a dup, close the dup, last release cooks the tty":
      let (master, slave) = openPtyPair()
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0
      let pid = fork()
      if pid == 0:
        discard close(master)
        discard dup2(slave, STDIN_FILENO)
        discard dup2(slave, STDOUT_FILENO)
        discard dup2(slave, STDERR_FILENO)
        discard close(slave)
        try:
          setupNestedRawCloseThenRelease()
        except CatchableError:
          dieChild()
        except Defect:
          dieChild()
        exitnow(0)
      var seen = ""
      var status: cint
      check waitForExit(pid, master, seen, status)
      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      discard close(master)
      discard close(slave)
      checkpoint seen.escape
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      check cooked(post)
      check post.c_lflag == pre.c_lflag
      check not readFileOrEmpty("/tmp/nim-termctl-nested-raw-release").contains(
        "\x1b")

    test "nested raw on a dup, close the dup, SIGTERM still cooks the tty":
      var spawned = spawnOnPty(setupNestedRawCloseThenTerm)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGTERM)
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      var post: Termios
      check tcGetAttr(spawned.slave, addr post) == 0
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFSIGNALED(status)
      check WTERMSIG(status) == SIGTERM
      check cooked(post)

    test "nested alt-screen on a dup, close the dup, last release writes leave to the tty":
      let r = spawnOnPty(setupNestedAltCloseThenRelease)
      var seen = r.seen
      var status: cint
      check waitForExit(r.pid, r.master, seen, status)
      discard close(r.master)
      discard close(r.slave)
      checkpoint seen.escape
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      check seen.contains(AltLeave)
      check not readFileOrEmpty("/tmp/nim-termctl-nested-alt-release").contains(
        AltLeave)

    test "/dev/tty and descriptor 0 share one raw-mode hold":
      let (master, slave) = openPtyPair()
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0
      let pid = fork()
      if pid == 0:
        discard close(master)
        discard setsid()
        discard dup2(slave, STDIN_FILENO)
        discard dup2(slave, STDOUT_FILENO)
        discard dup2(slave, STDERR_FILENO)
        discard cIoctl(STDIN_FILENO, TIOCSCTTY, 0)
        discard close(slave)
        try:
          setupDevTtySameAsStdin()
        except CatchableError:
          dieChild()
        except Defect:
          dieChild()
        exitnow(0)
      var seen = ""
      check waitForBytes(pid, master, seen, "READY")
      var mid: Termios
      check tcGetAttr(slave, addr mid) == 0
      check rawish(mid)
      discard posix.write(master, cstring("\n"), 1)
      check waitForBytes(pid, master, seen, "DONE")
      var status: cint
      check waitForExit(pid, master, seen, status)
      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      discard close(master)
      discard close(slave)
      checkpoint seen.escape
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      check cooked(post)
      check post.c_lflag == pre.c_lflag

  suite "2: restore hooks keep the previous signal action":

    test "setControlCHook then enterAltScreen: SIGINT calls the hook after restore":
      var spawned = spawnOnPty(setupHookThenAlt)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGINT)
      check waitForBytes(spawned.pid, spawned.master, seen, "SAVED")
      check seen.contains(AltLeave)
      check seen.find(AltLeave) < seen.find("SAVED")
      var still: cint
      if waitpid(spawned.pid, still, WNOHANG) == 0:
        discard posix.write(spawned.master, cstring("\n"), 1)
        var status: cint
        discard waitForExit(spawned.pid, spawned.master, seen, status)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check seen.contains("SAVED")

    test "setControlCHook then enableRawMode: SIGINT calls the hook after restore":
      var spawned = spawnOnPty(setupHookThenRaw)
      var seen = spawned.seen
      var rawNow: Termios
      check tcGetAttr(spawned.slave, addr rawNow) == 0
      check rawish(rawNow)
      discard posix.kill(spawned.pid, SIGINT)
      check waitForBytes(spawned.pid, spawned.master, seen, "SAVED")
      var cookedNow: Termios
      check tcGetAttr(spawned.slave, addr cookedNow) == 0
      check cooked(cookedNow)
      var still: cint
      if waitpid(spawned.pid, still, WNOHANG) == 0:
        discard posix.write(spawned.master, cstring("\n"), 1)
        var status: cint
        discard waitForExit(spawned.pid, spawned.master, seen, status)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check seen.contains("SAVED")

    test "ignored SIGHUP stays ignored after enterAltScreen":
      var spawned = spawnOnPty(setupIgnoreHupThenAlt)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGHUP)
      discard posix.write(spawned.master, cstring("\n"), 1)
      check waitForBytes(spawned.pid, spawned.master, seen, "ALIVE")
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFEXITED(status) and WEXITSTATUS(status) == 0

    test "ignored SIGHUP stays ignored after enableRawMode":
      var spawned = spawnOnPty(setupIgnoreHupThenRaw)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGHUP)
      # Raw mode: a single byte is enough to unblock read.
      discard posix.write(spawned.master, cstring("\n"), 1)
      check waitForBytes(spawned.pid, spawned.master, seen, "ALIVE")
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      var post: Termios
      check tcGetAttr(spawned.slave, addr post) == 0
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
      check cooked(post)

    test "default SIGTERM after enterAltScreen keeps signal exit status":
      var spawned = spawnOnPty(setupAltOnlyPark)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGTERM)
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFSIGNALED(status)
      check WTERMSIG(status) == SIGTERM
      check seen.contains(AltLeave)

    test "default SIGTERM after enableRawMode keeps signal exit status":
      var spawned = spawnOnPty(setupRawOnlyPark)
      var seen = spawned.seen
      discard posix.kill(spawned.pid, SIGTERM)
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      var post: Termios
      check tcGetAttr(spawned.slave, addr post) == 0
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFSIGNALED(status)
      check WTERMSIG(status) == SIGTERM
      check cooked(post)

    test "Ctrl-S does not hold a second signal until output resumes":
      var spawned = spawnOnPty(setupAltParkForStop)
      var seen = spawned.seen
      # Stop output, then deliver two fatal signals. The child must die
      # without waiting for Ctrl-Q.
      discard posix.write(spawned.master, cstring("\x13"), 1)
      discard posix.kill(spawned.pid, SIGTERM)
      discard posix.kill(spawned.pid, SIGINT)
      var status: cint
      check waitForExit(spawned.pid, spawned.master, seen, status)
      discard close(spawned.master)
      discard close(spawned.slave)
      checkpoint seen.escape
      check WIFSIGNALED(status)
