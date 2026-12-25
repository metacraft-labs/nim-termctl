## tests/test_termctl_restore_from_any_thread.nim - the restore runs whichever
## thread the kernel hands the signal to.
##
## A signal sent to a PROCESS (`kill(pid, sig)`, a `kill` from a shell, a
## terminal's hangup) is delivered to any one of its threads that does not
## block it, and the kernel picks. An application with worker threads (a
## syntax highlighter, a file reader) therefore runs its signal handler on a
## worker some of the time. The terminal is the process's, so the state the
## restore reads (what was turned on, the saved termios) has to be the
## process's too: kept per thread, a handler on a worker read "nothing to
## restore" and the process died with the terminal still in the alternate
## screen, in raw mode and in the Kitty keyboard protocol.
##
## No mocks: a forked child on a REAL pty turns the modes on from its main
## thread, starts a worker, then BLOCKS the signal on the main thread, so the
## kernel can deliver it only to the worker (SIGABRT and SIGSEGV, which a
## thread takes for its own fault, are sent to the worker directly). The parent reads what the child
## told the terminal and checks the termios it left behind.

when not compileOption("threads"):
  # Every case here needs a second thread, and a --threads:off build has
  # none to start: the property is untestable there, not violated.
  import std/unittest
  suite "restore from any thread":
    test "needs --threads:on":
      skip()
elif defined(windows):
  # Windows has no process-directed signals, but the same thing happens on
  # another road: a console control handler always runs on a NEW thread. So
  # the case here is the state set on the main thread, read from a thread
  # that did not set it, through the library's own accessors.
  import std/[unittest, strutils]
  import nim_termctl
  import windows_console_fixture

  const childCompleted = "TERMCTL_RESTORE_FROM_ANY_THREAD_COMPLETED"

  var seenNeedsRestore: bool
  var seenExtra: string

  proc reader() {.thread.} =
    {.cast(gcsafe).}:
      seenNeedsRestore = rawNeedsRestore()
      seenExtra = extraRestore()

  proc runWindowsCases() =
    let console = openOwnedTestConsole()
    countPrivateConsoleCases()
    suite "the restore state is the process's, not the thread's":
      test "raw mode and the extra restore set on main are seen from a worker":
        check setExtraRestore("\e[?2026l")
        var raw = enableRawMode()
        check rawNeedsRestore()
        var th: Thread[void]
        createThread(th, reader)
        joinThread(th)
        check seenNeedsRestore
        check seenExtra == "\e[?2026l"
        disableRawMode(raw)
        check not rawNeedsRestore()
        discard setExtraRestore("")
    discard console
    reportPrivateConsoleCompletion(childCompleted, 1)

  if isPrivateConsoleChild():
    runWindowsCases()
  else:
    suite "restore from any thread: retained private Windows console fixture":
      test "the native case completes with actual console and child wait":
        let run = runPrivateConsoleChild()
        checkpoint run.output
        check not run.timedOut
        check run.exitCode == 0
        check childCompleted in run.output
else:
  import std/[unittest, posix, strutils, termios]
  import nim_termctl
  import test_helpers

  var CHECKS = 0
  template ck(cond: untyped) =
    inc CHECKS
    check(cond)

  const childBudgetMs = 60_000
    ## How long a child may take to die. It ends itself after about 5 s when
    ## no signal does; the rest is room for a loaded host and for valgrind,
    ## under which a child has been seen to stay silent for over 3 s.

  proc drainUntilExit(master: cint; pid: Pid; status: var cint): string =
    ## Everything the child wrote, up to its death, and its wait status. The
    ## end of the child is what ends the read: the parent holds the slave side
    ## open (for the termios), so the master never reports EOF, and a period
    ## of silence says only that the child is slow.
    var waited = 0
    var exited = false
    var buf: array[4096, char]
    while true:
      var pfd = TPollfd(fd: master, events: POLLIN)
      # Once the child is gone, all it wrote is already in the pty.
      if poll(addr pfd, 1, (if exited: 0 else: 50)) > 0:
        let n = read(master, addr buf[0], buf.len)
        if n <= 0: break
        for i in 0 ..< n: result.add buf[i]
      elif exited:
        break
      else:
        exited = waitpid(pid, status, WNOHANG) == pid
        waited += 50
        if not exited and waited >= childBudgetMs:
          checkpoint("the child was still alive after its budget; killed")
          discard kill(pid, SIGKILL)
          discard waitpid(pid, status, 0)
          exited = true
    if not exited:
      discard waitpid(pid, status, 0)

  proc worker() {.thread.} =
    ## Takes the signal: the main thread blocks it.
    while true:
      discard posix.usleep(10_000)

  {.push stackTrace: off, lineTrace: off.}
  proc foreignWorker(arg: pointer): pointer {.noconv.} =
    ## The same, on a thread the Nim runtime did not start (as a C library's
    ## thread is): it has no Nim heap, which the runtime's own signal handler,
    ## the action ours hands a fatal signal on to, needs in builds with stack
    ## traces under refc. Runs no Nim code that needs one.
    while true:
      discard posix.usleep(10_000)
  {.pop.}

  type ChildEnd = tuple[bytes: string, signalled: bool, signal: cint,
                        cooked: bool]

  proc runChild(sig: cint; foreign = false; reinstall = false): ChildEnd =
    let (master, slave) = openPtyPair()
    var pre: Termios
    discard tcGetAttr(slave, addr pre)
    let pid = fork()
    if pid == 0:
      discard close(master)
      discard dup2(slave, STDIN_FILENO)
      discard dup2(slave, STDOUT_FILENO)
      discard close(slave)
      var raw = enableRawMode(STDIN_FILENO)
      var alt = enterAltScreen()
      var keys = enableKeyReporting(krmKitty)
      installCtrlCHandler(proc () {.gcsafe.} = discard)
      if reinstall:
        uninstallCtrlCHandler()
        installCtrlCHandler(proc () {.gcsafe.} = discard)
      var th: Thread[void]
      var tid: Pthread
      if foreign:
        discard pthread_create(addr tid, nil, foreignWorker, nil)
      else:
        createThread(th, worker)
      var only: Sigset
      discard sigemptyset(only)
      discard sigaddset(only, sig)
      var old: Sigset
      discard pthread_sigmask(SIG_BLOCK, only, old)
      discard posix.write(STDOUT_FILENO, cstring("<MARK>"), 6)
      if sig in [SIGABRT, SIGSEGV]:
        # Sent to the worker by name. A thread takes these for what it did
        # itself (abort, a bad access), and `kill` would not reach the worker
        # under ThreadSanitizer or valgrind: both keep them unblocked on host
        # threads of their own, and the kernel may pick any thread that does
        # not block the signal.
        discard pthread_kill((if foreign: tid else: Pthread(th.handle)), sig)
      else:
        discard kill(getpid(), sig)
      # The worker's handler ends the process; the main thread only waits.
      for _ in 0 ..< 500:
        discard posix.usleep(10_000)
      discard posix.write(STDOUT_FILENO, cstring("<SURVIVED>"), 10)
      exitnow(0)
    var status: cint
    result.bytes = drainUntilExit(master, pid, status)
    result.signalled = WIFSIGNALED(status)
    result.signal = (if result.signalled: WTERMSIG(status) else: 0)
    var post: Termios
    discard tcGetAttr(slave, addr post)
    result.cooked = post.c_lflag == pre.c_lflag and post.c_iflag == pre.c_iflag
    discard close(slave)
    discard close(master)

  proc after(bytes, mark: string): string =
    let at = bytes.find(mark)
    if at < 0: "" else: bytes[at + mark.len .. ^1]

  suite "the restore runs on a thread that did not turn the modes on":

    for (sig, name) in [(SIGTERM, "SIGTERM"), (SIGHUP, "SIGHUP"),
                        (SIGINT, "SIGINT"), (SIGABRT, "SIGABRT"),
                        (SIGSEGV, "SIGSEGV")]:
      test name & " taken by a worker thread restores the terminal":
        let r = runChild(sig)
        checkpoint("bytes " & r.bytes.escape)
        ck r.signalled
        ck r.signal == sig
        ck "<SURVIVED>" notin r.bytes
        let tail = r.bytes.after("<MARK>")
        ck tail.count(KittyPopSeq) == 1
        let leave = tail.find("\e[?1049l")
        ck leave >= 0
        ck tail.find(KittyPopSeq) < leave
        ck r.cooked

  suite "the handlers are installed again after an uninstall":
    for (sig, name) in [(SIGTERM, "SIGTERM"), (SIGABRT, "SIGABRT"),
                        (SIGSEGV, "SIGSEGV")]:
      test name & " still restores the terminal and ends the process":
        let r = runChild(sig, reinstall = true)
        checkpoint("bytes " & r.bytes.escape)
        ck r.signalled
        ck r.signal == sig
        ck "<SURVIVED>" notin r.bytes
        let tail = r.bytes.after("<MARK>")
        ck tail.count(KittyPopSeq) == 1
        let leave = tail.find("\e[?1049l")
        ck leave >= 0
        ck tail.find(KittyPopSeq) < leave
        ck r.cooked

  when defined(linux):
    # Linux only: where the runtime emulates thread-local storage (macOS), a
    # thread it did not start cannot run Nim code that keeps a stack trace,
    # and the handler that takes the signal is Nim code.
    suite "a thread the Nim runtime did not start takes the signal":
      test "SIGABRT taken by a foreign thread ends the process with SIGABRT":
        # Under refc with stack traces the runtime's handler, to which ours
        # hands the signal on after the restore, faults on such a thread; the
        # process must still die of the signal it was sent.
        let r = runChild(SIGABRT, foreign = true)
        checkpoint("bytes " & r.bytes.escape)
        ck r.signalled
        ck r.signal == SIGABRT
        ck "<SURVIVED>" notin r.bytes
        let tail = r.bytes.after("<MARK>")
        ck tail.count(KittyPopSeq) == 1
        let leave = tail.find("\e[?1049l")
        ck leave >= 0
        ck tail.find(KittyPopSeq) < leave
        ck r.cooked

  const foreignCases = (when defined(linux): 1 else: 0)

  suite "restore from any thread - assertion tally":
    test "CHECKS":
      echo "CHECKS: ", CHECKS
      check CHECKS == (5 + 3 + foreignCases) * 7
