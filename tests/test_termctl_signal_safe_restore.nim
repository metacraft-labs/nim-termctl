when defined(windows):
  import std/[unittest, strutils]
  import nim_termctl
  import windows_console_fixture

  const childCompleted = "TERMCTL_PRIVATE_CONSOLE_RESTORE_BOUNDARIES_COMPLETED"

  proc currentStandardHandle(which: uint32): pointer
    {.importc: "GetStdHandle", header: "<windows.h>", stdcall.}

  proc runWindowsCases() =
    let console = openOwnedTestConsole()
    countPrivateConsoleCases()
    suite "L3: actual Windows raw-mode restoration boundaries":
      test "raw mode belongs to private standard handles and scope restores it":
        let pre = modes(console)
        block:
          var raw = enableRawMode()
          check isActive(raw)
          check rawNeedsRestore()
          check raw.inputHandle == currentStandardHandle(0xfffffff6'u32)
          check raw.outputHandle == currentStandardHandle(0xfffffff5'u32)
          check (modes(console).input and 7'u32) == 0
        check not rawNeedsRestore()
        check modes(console) == pre
      test "actual exception unwind restores complete private console modes":
        let pre = modes(console)
        var caught = false
        try:
          var raw = enableRawMode()
          check isActive(raw)
          check rawNeedsRestore()
          check (modes(console).input and 7'u32) == 0
          raise newException(ValueError, "synthetic panic")
        except ValueError:
          caught = true
        check caught
        check not rawNeedsRestore()
        check modes(console) == pre
      test "all eleven raw-mode acquire/release cycles restore exact modes":
        let pre = modes(console)
        for _ in 0 .. 10:
          block:
            var raw = enableRawMode()
            check isActive(raw)
            check rawNeedsRestore()
            check (modes(console).input and 7'u32) == 0
          check not rawNeedsRestore()
          check modes(console) == pre
    reportPrivateConsoleCompletion(childCompleted, 3)

  if isPrivateConsoleChild():
    runWindowsCases()
  else:
    suite "L3: retained private Windows console fixture":
      test "all native cases complete with actual console and child wait":
        let run = runPrivateConsoleChild()
        checkpoint run.output
        check not run.timedOut
        check run.exitCode == 0
        check childCompleted in run.output
else:
  ## tests/test_termctl_signal_safe_restore.nim - L3 spec test.
  ##
  ## Spawn a child process that:
  ##   1. Opens its slave pty as fd 0/1/2 (`openpty` then `dup2`).
  ##   2. Calls `enableRawMode` on its tty fd.
  ##   3. Is sent SIGINT by the parent.
  ##
  ## Without the signal-safe restore path, the child would die with the
  ## terminal still in raw mode and the parent would observe a corrupt
  ## post-state. With it, the parent observes that the slave's termios
  ## post-child equals its pre-child snapshot. The wait is bounded.

  import std/[unittest, posix, termios, times, strutils]
  import nim_termctl
  import test_helpers

  const SignalCaseBudgetSec = 30.0

  proc drainMaster(fd: cint; timeoutMs: int): string =
    var waited = 0
    var buf: array[256, char]
    while waited < timeoutMs:
      var pfd = TPollfd(fd: fd, events: POLLIN)
      if poll(addr pfd, 1, 50) > 0:
        let n = posix.read(fd, addr buf[0], buf.len)
        if n <= 0: break
        for i in 0 ..< n: result.add buf[i]
      else:
        waited += 50

  suite "L3: signal-safe restore":

    test "SIGINT delivered while raw mode active restores termios":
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
        var raw = enableRawMode(STDIN_FILENO)
        doAssert isActive(raw)
        doAssert rawNeedsRestore()
        discard posix.write(STDOUT_FILENO, cstring("READY\n"), 6)
        while true:
          discard posix.usleep(50_000)

      var seen = ""
      let readyDeadline = epochTime() + SignalCaseBudgetSec
      while not seen.contains("READY"):
        seen.add drainMaster(master, 200)
        var st: cint
        if waitpid(pid, st, WNOHANG) == pid:
          discard close(master)
          discard close(slave)
          check false
          break
        if epochTime() > readyDeadline:
          discard kill(pid, SIGKILL)
          discard waitpid(pid, st, 0)
          discard close(master)
          discard close(slave)
          check false
          break

      check seen.contains("READY")
      discard kill(pid, SIGINT)

      var status: cint
      var exited = false
      let deathDeadline = epochTime() + SignalCaseBudgetSec
      while epochTime() <= deathDeadline:
        seen.add drainMaster(master, 50)
        if waitpid(pid, status, WNOHANG) == pid:
          exited = true
          break
      if not exited:
        discard kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
      check exited
      check WIFSIGNALED(status)
      check WTERMSIG(status) == SIGINT

      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      check pre.c_lflag == post.c_lflag
      check pre.c_iflag == post.c_iflag
      discard close(master)
      discard close(slave)

    test "destructor running during exception unwind still restores":
      let (master, slave) = openPtyPair()
      defer:
        discard close(master)
        discard close(slave)
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0

      try:
        var raw = enableRawMode(slave)
        # Raise from inside raw-mode scope so the destructor runs during
        # unwinding.
        raise newException(ValueError, "synthetic panic")
      except ValueError:
        discard

      var post: Termios
      check tcGetAttr(slave, addr post) == 0
      check pre.c_lflag == post.c_lflag
      check pre.c_iflag == post.c_iflag

    test "multiple raw-mode acquire/release cycles all restore":
      let (master, slave) = openPtyPair()
      defer:
        discard close(master)
        discard close(slave)
      var pre: Termios
      check tcGetAttr(slave, addr pre) == 0

      for _ in 0 .. 10:
        block:
          var raw = enableRawMode(slave)
          var mid: Termios
          check tcGetAttr(slave, addr mid) == 0
          check (mid.c_lflag and Cflag(ICANON)) == 0
        var post: Termios
        check tcGetAttr(slave, addr post) == 0
        check pre.c_lflag == post.c_lflag
