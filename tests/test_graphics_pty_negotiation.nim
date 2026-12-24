## tests/test_graphics_pty_negotiation.nim - real POSIX PTY capability probe
## tests (simulated Kitty U=1/shm, simulated Retina iTerm2 14x34, simulated
## mosh non-hanging DA1 sentinel, simulated misconfigured ,*:sixel anti-spoof,
## AND real 1-hop & 2-hop nested `tmux` PTY negotiation!).

import std/[monotimes, os, osproc, posix, strutils, tempfiles, times, unittest]
import nim_termctl
import test_helpers

type
  WinsizeTest {.importc: "struct winsize", header: "<sys/ioctl.h>",
                pure, final.} = object
    ws_row: cushort
    ws_col: cushort
    ws_xpixel: cushort
    ws_ypixel: cushort

var TIOCSWINSZ_TEST {.importc: "TIOCSWINSZ", header: "<sys/ioctl.h>".}: culong
proc cIoctlTest(fd: cint; request: culong): cint
  {.importc: "ioctl", header: "<sys/ioctl.h>", varargs.}

proc setPtyWinsize(fd: cint; cols, rows, xpx, ypx: int) =
  var ws = WinsizeTest(
    ws_row: cushort(rows),
    ws_col: cushort(cols),
    ws_xpixel: cushort(xpx),
    ws_ypixel: cushort(ypx)
  )
  discard cIoctlTest(fd, TIOCSWINSZ_TEST, addr ws)

const SimProbeTimeoutMs = 5000

proc runSimulatedTerminalProbe(replyPayload: string;
                               env: var ProbeEnv;
                               cols = 80; rows = 24;
                               xpx = 640; ypx = 384;
                               includeTmuxPassthrough = false):
    tuple[probe: ProbeResponse, caps: TerminalCaps, sawProbeSeq: string] =
  let (master, slave) = openPtyPair()
  defer:
    discard close(master)
    discard close(slave)
  setPtyWinsize(slave, cols, rows, xpx, ypx)
  env.isTty = true
  env.cols = cols
  env.rows = rows
  env.winszXPixel = xpx
  env.winszYPixel = ypx

  let pid = fork()
  doAssert pid >= 0, "fork failed"
  if pid == 0:
    # Child acts as simulated terminal emulator on `master`.
    discard close(slave)
    var seen = ""
    var buf: array[512, char]
    var waited = 0
    while waited < 500:
      var pfd = TPollfd(fd: master, events: POLLIN, revents: 0)
      let rc = posix.poll(addr pfd, Tnfds(1), cint(10))
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        let n = posix.read(master, addr buf[0], buf.len)
        if n > 0:
          for k in 0 ..< int(n): seen.add buf[k]
          if seen.contains("\x1b[c"):
            break
      waited += 10
    if replyPayload.len > 0:
      discard posix.write(master, unsafeAddr replyPayload[0], replyPayload.len)
    # Keep master open briefly until parent finishes reading.
    sleep(30)
    discard close(master)
    quit(0)

  # The probe's contract is to stop at the DA1 sentinel, not at its timeout.
  # The timeout is far above any scheduling delay on a loaded host, so a test
  # asserting "ended at the sentinel" (not timed out, well under the timeout)
  # cannot fail because the simulated terminal was scheduled late.
  let probe = runActiveProbe(slave, slave, timeoutMs = SimProbeTimeoutMs,
                             includeTmuxPassthroughKitty = includeTmuxPassthrough)
  var status: cint = 0
  discard waitpid(pid, status, 0)
  let caps = negotiateTerminalCaps(env, probe)
  (probe: probe, caps: caps, sawProbeSeq: "")

proc runProbeSubprocessMode() =
  ## Invoked inside a real 1-hop or 2-hop tmux pane to execute live
  ## `detectTerminalCapabilities` against the real tmux TTY!
  let outPath = getEnv("ISONIM_GFX_PROBE_OUT")
  # Both budgets are far above any scheduling delay: the probe stops at the
  # DA1 sentinel and the tmux query as soon as tmux answers, so they cost
  # nothing when the host is idle. With the library's defaults (tmux query
  # 30 ms) a loaded host lets the query expire, the tmux fields stay empty,
  # and the 2-hop pane reports depth 1: the test would be measuring the
  # host's load, not the negotiation.
  let caps = detectTerminalCapabilities(STDIN_FILENO, STDOUT_FILENO,
                                        runProbe = true, timeoutMs = 5000,
                                        tmuxQueryTimeoutMs = 5000)
  var report = ""
  report.add "tier=" & $caps.tier & "\n"
  report.add "muxKind=" & $caps.muxKind & "\n"
  report.add "muxDepth=" & $caps.muxDepth & "\n"
  report.add "sixelConfirmed=" & $caps.sixelConfirmed & "\n"
  report.add "sixelSpoofRejected=" & $caps.sixelSpoofRejected & "\n"
  report.add "allowPassthrough=" & $caps.allowPassthrough & "\n"
  report.add "rawCellPxW=" & $caps.rawCellPxW & "\n"
  report.add "rawCellPxH=" & $caps.rawCellPxH & "\n"
  report.add "cellPxW=" & $caps.cellPxW & "\n"
  report.add "cellPxH=" & $caps.cellPxH & "\n"
  report.add "xtVersion=" & caps.xtVersion & "\n"
  report.add "clientTerm=" & caps.tmuxClientTermName & "\n"
  report.add "elapsedMs=" & $caps.probeElapsedMs & "\n"
  report.add "timedOut=" & $caps.probeTimedOut & "\n"
  writeFile(outPath, report)

proc parseKvFile(path: string): seq[tuple[k, v: string]] =
  for line in readFile(path).splitLines():
    let eq = line.find('=')
    if eq > 0:
      result.add (line[0 ..< eq], line[eq + 1 .. ^1])

proc kvGet(kvs: seq[tuple[k, v: string]]; key: string): string =
  for pair in kvs:
    if pair.k == key: return pair.v
  ""

if getEnv("ISONIM_GFX_PROBE_MODE") == "1":
  runProbeSubprocessMode()
  quit(0)

proc createTmuxSocketDir(): string =
  ## A private directory for the sockets of this run's tmux servers. tmux does
  ## not remove its socket when the server exits, so with `-L` every run would
  ## leave dead files in the shared /tmp/tmux-<uid>.
  ##
  ## A Unix socket path has room for 103 bytes on macOS and 107 on Linux. When
  ## the temporary directory is too deep for that, /tmp takes its place.
  const
    Prefix = "gfx-"
    LongestName = Prefix.len + 12 + "/outer".len  # 12: the random part, ample
    MaxSocketPath = 103
  let base = getTempDir()
  createTempDir(Prefix, "",
                if base.len + LongestName <= MaxSocketPath: base else: "/tmp")

suite "Graphics PTY Negotiation: Simulated Terminals & Live Nested tmux":

  test "Simulated Direct Kitty PTY (U=1 + shm): single-RTT, ends at the DA1 sentinel":
    var env = ProbeEnv(term: "xterm-kitty", posixShmAvailable: true)
    let reply = "\x1bP>|kitty(0.40.1)\x1b\\" &
                "\x1b[6;32;16t" &
                "\x1b[?2026;2$y\x1b[?2027;1$y\x1b[?2048;2$y" &
                "\x1b_Gi=31;OK\x1b\\" &
                "\x1b[?62;22c"
    let res = runSimulatedTerminalProbe(reply, env, 100, 40, 1600, 1280)
    check not res.probe.probeTimedOut
    check res.probe.probeElapsedMs < SimProbeTimeoutMs div 2
    check res.probe.da1Seen
    check res.caps.tier == gtKittyPlaceholder
    check res.caps.kittyPlaceholders
    check res.caps.kittyTransport == ktSharedMem
    check res.caps.cellPxW == 16 and res.caps.cellPxH == 32
    check res.caps.syncOutput

  test "Simulated Retina iTerm2 PTY (14x34): selects ITerm2Direct & 7x17 Sixel logical":
    var env = ProbeEnv(term: "xterm-256color", termProgram: "iTerm.app")
    let reply = "\x1bP>|iTerm2 3.7.4\x1b\\\x1b[6;34;14t\x1b[?2026;2$y\x1b[?62;4c"
    let res = runSimulatedTerminalProbe(reply, env, 100, 35, 1400, 1190)
    check not res.probe.probeTimedOut
    check res.caps.tier == gtITerm2Direct
    check res.caps.cellPxW == 14 and res.caps.cellPxH == 34
    check res.caps.sixelCellPxW == 7 and res.caps.sixelCellPxH == 17
    check res.caps.retinaNormalized

  test "Simulated mosh / bare VT220 PTY: finishes via DA1 sentinel without hanging":
    var env = ProbeEnv(term: "xterm-256color", colorTerm: "truecolor")
    # mosh drops XTVERSION, CSI 16t, DECRQM, Kitty APC; answers bare VT220 DA1.
    let reply = "\x1b[?62;1;2c"
    let res = runSimulatedTerminalProbe(reply, env, 80, 24, 0, 0)
    check not res.probe.probeTimedOut
    check res.probe.probeElapsedMs < SimProbeTimeoutMs div 2
    check res.probe.da1Seen
    check not res.caps.sixelConfirmed
    check not res.caps.kittyDirect
    check not res.caps.iterm2Native
    check res.caps.tier == gtUnicodeHalfBlock

  test "Simulated misconfigured ,*:sixel anti-spoof PTY (0x0 and 14x99)":
    var envZero = ProbeEnv(term: "tmux-256color", colorTerm: "truecolor",
                           tmuxEnv: "/tmp/tmux-test,1,0")
    let replyZero = "\x1bP>|tmux 3.8\x1b\\\x1b[?62;4c"
    let resZero = runSimulatedTerminalProbe(replyZero, envZero, 80, 24, 0, 0)
    check not resZero.probe.probeTimedOut
    check resZero.caps.sixelSpoofRejected
    check not resZero.caps.sixelConfirmed
    check resZero.caps.tier == gtUnicodeHalfBlock

    var envStale = ProbeEnv(term: "tmux-256color", colorTerm: "truecolor",
                            tmuxEnv: "/tmp/tmux-test,1,0")
    let replyStale = "\x1bP>|tmux 3.8\x1b\\\x1b[6;99;14t\x1b[?62;4c"
    let resStale = runSimulatedTerminalProbe(replyStale, envStale, 80, 24, 0, 0)
    check resStale.caps.sixelSpoofRejected
    check not resStale.caps.sixelConfirmed
    check resStale.caps.tier == gtUnicodeHalfBlock

  test "Real 1-hop and 2-hop nested tmux PTY negotiation (live tmux binary)":
    let tmuxBin = findBin("tmux")
    if tmuxBin.len == 0:
      skip()
    else:
      let selfExe = getAppFilename()
      let pidTag = $getCurrentProcessId()
      let sockDir = createTmuxSocketDir()
      let sockOuter = sockDir / "outer"
      let sockInner = sockDir / "inner"
      let confPath = getTempDir() / ("isonim-gfx-tmux-" & pidTag & ".conf")
      let out1Path = getTempDir() / ("isonim-gfx-hop1-" & pidTag & ".txt")
      let out2Path = getTempDir() / ("isonim-gfx-hop2-" & pidTag & ".txt")
      let script1Path = getTempDir() / ("isonim-gfx-run1-" & pidTag & ".sh")
      let script2Path = getTempDir() / ("isonim-gfx-run2-" & pidTag & ".sh")

      writeFile(confPath,
        "set -g default-terminal \"tmux-256color\"\n" &
        "set -as terminal-features \",xterm*:sixel:RGB\"\n" &
        "set -as terminal-features \",tmux*:sixel:RGB\"\n" &
        "set -g allow-passthrough on\n" &
        "set -sg escape-time 10\n")

      # Inner (2-hop) script runs probe and exits inner tmux
      writeFile(script2Path,
        "#!/bin/sh\n" &
        "sleep 0.25\n" &
        "ISONIM_GFX_PROBE_MODE=1 ISONIM_GFX_PROBE_OUT=\"" & out2Path & "\" \"" & selfExe & "\"\n" &
        "exit 0\n")
      inclFilePermissions(script2Path, {fpUserExec})

      # Outer (1-hop) script runs hop-1 probe, then attaches nested hop-2 tmux
      writeFile(script1Path,
        "#!/bin/sh\n" &
        "sleep 0.25\n" &
        "ISONIM_GFX_PROBE_MODE=1 ISONIM_GFX_PROBE_OUT=\"" & out1Path & "\" \"" & selfExe & "\"\n" &
        "env -u TMUX \"" & tmuxBin & "\" -S \"" & sockInner & "\" -f \"" & confPath & "\" " &
          "new-session -s inner \"" & script2Path & "\"\n" &
        "exit 0\n")
      inclFilePermissions(script1Path, {fpUserExec})

      defer:
        discard execCmd(tmuxBin & " -S " & quoteShell(sockInner) & " kill-server 2>/dev/null || true")
        discard execCmd(tmuxBin & " -S " & quoteShell(sockOuter) & " kill-server 2>/dev/null || true")
        for p in [confPath, out1Path, out2Path, script1Path, script2Path]:
          if fileExists(p): removeFile(p)
        removeDir(sockDir)

      let (outerMaster, outerSlave) = openPtyPair()
      defer:
        discard close(outerMaster)
        discard close(outerSlave)
      setPtyWinsize(outerSlave, 80, 24, 640, 384)

      let childPid = fork()
      doAssert childPid >= 0, "fork failed"
      if childPid == 0:
        discard close(outerMaster)
        discard setsid()
        discard dup2(outerSlave, STDIN_FILENO)
        discard dup2(outerSlave, STDOUT_FILENO)
        discard dup2(outerSlave, STDERR_FILENO)
        if outerSlave > 2: discard close(outerSlave)
        putEnv("TERM", "xterm-256color")
        putEnv("COLORTERM", "truecolor")
        delEnv("TMUX")
        delEnv("TMUX_PANE")
        let argv = allocCStringArray([
          tmuxBin, "-S", sockOuter, "-f", confPath,
          "new-session", "-s", "outer", script1Path
        ])
        discard execv(cstring(tmuxBin), argv)
        quit(127)

      # Parent acts as a real Sixel-capable outer terminal emulator on `outerMaster`
      # answering tmux's DA1, DA2, XTVERSION, and CSI 16t queries!
      var rxTail = ""
      var buf: array[1024, char]
      # A wall-clock bound (the probes inside have 5 s budgets each), not a count
      # of 15 ms polls: a poll that returns early would otherwise use up the
      # bound in far less than its nominal time.
      let deadline = getMonoTime() + initDuration(seconds = 60)
      var childDone = false
      while getMonoTime() < deadline:
        var status: cint = 0
        if waitpid(childPid, status, WNOHANG) == childPid:
          childDone = true
          break
        var pfd = TPollfd(fd: outerMaster, events: POLLIN, revents: 0)
        let rc = posix.poll(addr pfd, Tnfds(1), cint(15))
        if rc > 0 and (pfd.revents and POLLIN) != 0:
          let n = posix.read(outerMaster, addr buf[0], buf.len)
          if n > 0:
            var chunk = newString(int(n))
            for k in 0 ..< int(n): chunk[k] = buf[k]
            rxTail.add chunk
            if rxTail.len > 4096:
              rxTail = rxTail[^1024 .. ^1]
            # Respond to outer queries tmux sends on attach!
            if chunk.contains("\x1b[>0q"):
              let r = "\x1bP>|xterm(390)\x1b\\"
              discard posix.write(outerMaster, unsafeAddr r[0], r.len)
            if chunk.contains("\x1b[c") or chunk.contains("\x1b[0c"):
              let r = "\x1b[?62;1;2;4;6;22c"
              discard posix.write(outerMaster, unsafeAddr r[0], r.len)
            if chunk.contains("\x1b[>c") or chunk.contains("\x1b[>0c"):
              let r = "\x1b[>41;390;0c"
              discard posix.write(outerMaster, unsafeAddr r[0], r.len)
            if chunk.contains("\x1b[16t"):
              let r = "\x1b[6;16;8t"
              discard posix.write(outerMaster, unsafeAddr r[0], r.len)
      if not childDone:
        discard kill(childPid, SIGKILL)
        var status: cint = 0
        discard waitpid(childPid, status, 0)

      checkpoint("hop1 exists=" & $fileExists(out1Path) & " hop2 exists=" & $fileExists(out2Path))
      check fileExists(out1Path)
      check fileExists(out2Path)
      if fileExists(out1Path):
        let kv1 = parseKvFile(out1Path)
        checkpoint("1-hop tmux:\n" & readFile(out1Path))
        check kvGet(kv1, "muxKind") == "mkTmux"
        check kvGet(kv1, "muxDepth") == "1"
        check kvGet(kv1, "sixelConfirmed") == "true"
        check kvGet(kv1, "sixelSpoofRejected") == "false"
        check kvGet(kv1, "tier") == "gtSixelNative"
      if fileExists(out2Path):
        let kv2 = parseKvFile(out2Path)
        checkpoint("2-hop nested tmux:\n" & readFile(out2Path))
        check kvGet(kv2, "muxKind") == "mkTmux"
        check kvGet(kv2, "muxDepth") == "2"
        check kvGet(kv2, "sixelConfirmed") == "true"
        check kvGet(kv2, "sixelSpoofRejected") == "false"
        check kvGet(kv2, "tier") == "gtSixelNative"
