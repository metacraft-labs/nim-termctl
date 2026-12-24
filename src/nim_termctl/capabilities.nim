## nim_termctl/capabilities.nim - 4-Phase Evidence-Based Terminal Graphics
## Negotiation, Retina HiDPI Normalization, DEC ?2026 Sync Output & DEC ?1004
## Focus-Aware Animation Throttling.
##
## Implements Spec §4, §5, §6 of `isonim-tui-graphics.md`:
##   * Phase 1: Passive environment & process-tree topology inspection (0 ms
##              budget, bounded 30 ms tmux display-message query, multi-signal
##              mosh-server ancestor walk including tmux `#{client_pid}`,
##              `ISONIM_TUI_GRAPHICS` & `ISONIM_TUI_CELL_PX` overrides).
##   * Phase 2: Single-RTT coalesced active capability probe (`XTVERSION`,
##              `CSI 16 t`, `CSI 14 t`, `DECRQM 2026/2027/2048`, Kitty `a=q` +
##              optional single-hop `DCS tmux;` probe, terminated by `DA1`
##              `CSI c` sentinel so unsupported terminals never hang!) +
##              in-the-wild Sixel anti-spoof guard.
##   * Phase 3: Pixel-accurate cell geometry & Retina HiDPI logical-point
##              normalization (`div 2` for Retina Sixel on iTerm2 while
##              preserving full physical pixels for Kitty / iTerm2 2x PNG).
##   * Phase 4: Deterministic 7-tier decision table + `describeGraphicsCaps`
##              diagnostic helper + `DEC ?2026` synchronized output wrapper +
##              `DEC ?1004` focus-aware animation throttling helper.
##
## Charter §1: value `object`s only, no `ref`, no raw `ptr` in public API.

import std/[os, strutils]
import ./graphics

when not defined(windows):
  import std/[monotimes, osproc, posix, streams, termios, times]
  import ./posix_backend
else:
  import ./windows_backend

type
  MuxKind* = enum
    mkNone
    mkTmux
    mkZellij
    mkScreen

  TransportKind* = enum
    ttLocal
    ttSsh
    ttEternalTerminal
    ttMosh

  GraphicsOverride* = enum
    goAuto
    goKittyPlaceholder
    goKittyDirect
    goSixel
    goITerm2
    goOctant
    goSextant
    goHalfBlock
    goNone

  ProbeEnv* = object
    ## Passive environment & OS topology snapshot (Phase 1 input).
    ## Populated automatically by `inspectPassiveEnv()` or constructed directly
    ## in deterministic unit/PTY tests.
    term*: string
    termProgram*: string
    lcTerminal*: string
    colorTerm*: string
    noColor*: string
    tmuxEnv*: string
    tmuxPane*: string
    zellijEnv*: string
    styEnv*: string
    sshConnection*: string
    sshTty*: string
    sshClient*: string
    etEnv*: string
    kittyWindowId*: string
    graphicsOverrideEnv*: string
    cellPxOverrideEnv*: string
    octantsEnv*: string
    isTty*: bool
    cols*: int
    rows*: int
    winszXPixel*: int
    winszYPixel*: int
    ancestorHasMosh*: bool
    tmuxClientTermName*: string
    tmuxClientTermFeatures*: string
    tmuxAllowPassthrough*: string
    tmuxClientTty*: string
    tmuxClientCellW*: int
    tmuxClientCellH*: int
    tmuxClientPid*: int
    tmuxClientHasMosh*: bool
    posixShmAvailable*: bool

  ProbeResponse* = object
    ## Parsed result of the Phase 2 coalesced single-RTT active probe.
    xtVersion*: string
    cellPxW*: int
    cellPxH*: int
    winPxW*: int
    winPxH*: int
    syncOutputSupported*: bool
    graphemeClusteringSupported*: bool
    inBandResizeSupported*: bool
    kittyDirectConfirmed*: bool
    kittyPassthroughConfirmed*: bool
    kittyPlaceholderConfirmed*: bool
    da1Seen*: bool
    da1Params*: seq[int]
    da1HasSixel*: bool
    probeElapsedMs*: int
    probeTimedOut*: bool
    rawBytes*: string

  TerminalCaps* = object
    ## Complete negotiated terminal graphics & compositor capabilities.
    tier*: GraphicsTier
    override*: GraphicsOverride
    isTty*: bool
    isRemote*: bool
    transport*: TransportKind
    muxKind*: MuxKind
    muxDepth*: int
    allowPassthrough*: bool
    passthroughDepth*: int
    xtVersion*: string
    trueColor*: bool
    syncOutput*: bool
    graphemeClustering*: bool
    inBandResize*: bool
    kittyDirect*: bool
    kittyPassthrough*: bool
    kittyPlaceholders*: bool
    kittyShm*: bool
    kittyTransport*: KittyTransport
    iterm2Native*: bool
    sixelConfirmed*: bool
    sixelSpoofRejected*: bool
    sixelSpoofReason*: string
    supportsOctants*: bool
    supportsSextants*: bool
    cols*: int
    rows*: int
    rawCellPxW*: int
    rawCellPxH*: int
    cellPxW*: int
    cellPxH*: int
    sixelCellPxW*: int
    sixelCellPxH*: int
    retinaNormalized*: bool
    probeElapsedMs*: int
    probeTimedOut*: bool
    tmuxClientTermName*: string
    tmuxClientTermFeatures*: string

  FocusThrottleState* = object
    ## Tracks terminal focus state (`DEC ?1004` FocusIn / FocusOut) to pause
    ## cursor-anchored continuous animations inside unfocused multiplexer panes.
    focused*: bool
    tier*: GraphicsTier
    muxDepth*: int
    pausedCount*: int
    resumedCount*: int

const
  SyncOutputBeginSeq* = "\x1b[?2026h"
  SyncOutputEndSeq* = "\x1b[?2026l"

  DefaultLocalProbeTimeoutMs* = 120
  DefaultRemoteProbeTimeoutMs* = 300
  DefaultTmuxQueryTimeoutMs* = 30

# ---------------------------------------------------------------------------
# Override parsers
# ---------------------------------------------------------------------------

proc parseGraphicsOverride*(val: string): GraphicsOverride =
  case val.strip().toLowerAscii()
  of "", "auto": goAuto
  of "kitty-placeholder", "kitty_placeholder", "kitty-u1", "u1": goKittyPlaceholder
  of "kitty", "kitty-direct", "kitty_direct": goKittyDirect
  of "sixel", "sixel-native": goSixel
  of "iterm2", "iterm", "osc1337": goITerm2
  of "octant", "octants": goOctant
  of "sextant", "sextants": goSextant
  of "halfblock", "half-block", "half_block": goHalfBlock
  of "none", "ascii", "off", "text": goNone
  else: goAuto

proc overrideToTier*(ov: GraphicsOverride): GraphicsTier =
  case ov
  of goKittyPlaceholder: gtKittyPlaceholder
  of goKittyDirect: gtKittyDirect
  of goSixel: gtSixelNative
  of goITerm2: gtITerm2Direct
  of goOctant: gtUnicodeOctant
  of goSextant: gtUnicodeSextant
  of goHalfBlock: gtUnicodeHalfBlock
  of goNone: gtAsciiFallback
  of goAuto: gtAsciiFallback

proc parseCellPxOverride*(val: string): tuple[ok: bool, w, h: int] =
  let cleaned = val.strip().toLowerAscii()
  let sep = cleaned.find('x')
  if sep <= 0 or sep >= cleaned.high:
    return (false, 0, 0)
  try:
    let w = parseInt(cleaned[0 ..< sep])
    let h = parseInt(cleaned[sep + 1 .. ^1])
    if w > 0 and h > 0 and w <= 512 and h <= 512:
      return (true, w, h)
  except CatchableError:
    discard
  (false, 0, 0)

# ---------------------------------------------------------------------------
# Phase 1: Process-tree mosh-server walk & bounded tmux query
# ---------------------------------------------------------------------------

when not defined(windows):
  proc readProcCommAndPpid(pid: int): tuple[ok: bool, comm: string, ppid: int] =
    if pid <= 1:
      return (false, "", 0)
    when defined(linux):
      let statPath = "/proc/" & $pid & "/stat"
      let commPath = "/proc/" & $pid & "/comm"
      try:
        var comm = ""
        if fileExists(commPath):
          comm = readFile(commPath).strip()
        if fileExists(statPath):
          let st = readFile(statPath)
          let rparen = st.rfind(')')
          if rparen > 0 and rparen + 2 < st.len:
            if comm.len == 0:
              let lparen = st.find('(')
              if lparen >= 0 and lparen < rparen:
                comm = st[lparen + 1 ..< rparen]
            let fields = st[rparen + 2 .. ^1].splitWhitespace()
            # fields[0] = state, fields[1] = ppid
            if fields.len >= 2:
              let ppid = parseInt(fields[1])
              return (true, comm, ppid)
      except CatchableError:
        return (false, "", 0)
      (false, "", 0)
    else:
      try:
        let p = startProcess("ps", args = ["-o", "ppid=,comm=", "-p", $pid],
                             options = {poUsePath, poStdErrToStdOut})
        defer: close(p)
        let deadline = getMonoTime() + initDuration(milliseconds = 15)
        while p.running and getMonoTime() < deadline:
          sleep(1)
        if p.running:
          p.terminate()
          return (false, "", 0)
        let outStr = p.outputStream.readAll().strip()
        let parts = outStr.splitWhitespace()
        if parts.len >= 2:
          let ppid = parseInt(parts[0])
          let comm = parts[1]
          return (true, comm, ppid)
      except CatchableError:
        return (false, "", 0)
      (false, "", 0)

  proc hasMoshAncestor*(startPid: int; maxDepth: int = 32): bool =
    ## Walk the POSIX ancestor process tree starting at `startPid` looking for
    ## `mosh-server` (mosh leaves no env var and sets TERM=xterm-256color).
    var pid = startPid
    for _ in 0 ..< maxDepth:
      if pid <= 1:
        break
      let info = readProcCommAndPpid(pid)
      if not info.ok:
        break
      let low = info.comm.toLowerAscii()
      if low == "mosh-server" or low.startsWith("mosh-server") or
         low.endsWith("/mosh-server"):
        return true
      if info.ppid <= 1 or info.ppid == pid:
        break
      pid = info.ppid
    false

  proc queryTmuxMetadata(env: var ProbeEnv; timeoutMs: int = DefaultTmuxQueryTimeoutMs) =
    ## Run a bounded-timeout `tmux display-message` query to discover nested
    ## mux depth, client features, allow-passthrough, cell geometry, and
    ## `#{client_pid}` (for mosh detection behind tmux).
    if env.tmuxEnv.len == 0:
      return
    let fmt = "#{client_termname}|#{client_termfeatures}|#{allow-passthrough}|" &
              "#{client_cell_width}|#{client_cell_height}|#{client_tty}|#{client_pid}"
    var args = @["display-message"]
    if env.tmuxPane.len > 0:
      args.add "-t"
      args.add env.tmuxPane
    args.add "-p"
    args.add fmt
    try:
      let p = startProcess("tmux", args = args,
                           options = {poUsePath})
      defer: close(p)
      let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
      while p.running and getMonoTime() < deadline:
        sleep(1)
      if p.running:
        p.kill()
        return
      if p.peekExitCode() != 0:
        return
      let line = p.outputStream.readAll().strip()
      let parts = line.split('|')
      if parts.len >= 7:
        env.tmuxClientTermName = parts[0].strip()
        env.tmuxClientTermFeatures = parts[1].strip()
        env.tmuxAllowPassthrough = parts[2].strip().toLowerAscii()
        try:
          if parts[3].strip().len > 0:
            env.tmuxClientCellW = parseInt(parts[3].strip())
        except CatchableError: discard
        try:
          if parts[4].strip().len > 0:
            env.tmuxClientCellH = parseInt(parts[4].strip())
        except CatchableError: discard
        env.tmuxClientTty = parts[5].strip()
        try:
          if parts[6].strip().len > 0:
            env.tmuxClientPid = parseInt(parts[6].strip())
        except CatchableError: discard
        if env.tmuxClientPid > 1:
          env.tmuxClientHasMosh = hasMoshAncestor(env.tmuxClientPid)
    except CatchableError:
      discard
else:
  proc hasMoshAncestor*(startPid: int; maxDepth: int = 32): bool = false

proc inspectPassiveEnv*(inFd: cint = STDIN_FILENO;
                        outFd: cint = STDOUT_FILENO;
                        queryTmux: bool = true;
                        tmuxQueryTimeoutMs: int = DefaultTmuxQueryTimeoutMs): ProbeEnv =
  ## Phase 1: Capture passive environment variables, TTY status, TIOCGWINSZ
  ## pixel geometry, mosh ancestor chain, and bounded tmux client metadata.
  ## `tmuxQueryTimeoutMs` bounds the `tmux display-message` query; when it
  ## expires the tmux fields stay empty (depth 1, no passthrough).
  result.term = getEnv("TERM")
  result.termProgram = getEnv("TERM_PROGRAM")
  result.lcTerminal = getEnv("LC_TERMINAL")
  result.colorTerm = getEnv("COLORTERM")
  result.noColor = getEnv("NO_COLOR")
  result.tmuxEnv = getEnv("TMUX")
  result.tmuxPane = getEnv("TMUX_PANE")
  result.zellijEnv =
    if getEnv("ZELLIJ").len > 0: getEnv("ZELLIJ")
    else: getEnv("ZELLIJ_SESSION_NAME")
  result.styEnv = getEnv("STY")
  result.sshConnection = getEnv("SSH_CONNECTION")
  result.sshTty = getEnv("SSH_TTY")
  result.sshClient = getEnv("SSH_CLIENT")
  result.etEnv =
    if getEnv("ET_VERSION").len > 0: getEnv("ET_VERSION")
    else: getEnv("ET_CLIENT")
  result.kittyWindowId = getEnv("KITTY_WINDOW_ID")
  result.graphicsOverrideEnv = getEnv("ISONIM_TUI_GRAPHICS")
  result.cellPxOverrideEnv = getEnv("ISONIM_TUI_CELL_PX")
  result.octantsEnv = getEnv("ISONIM_TUI_OCTANTS")

  when not defined(windows):
    result.isTty = (isatty(inFd) == 1) and (isatty(outFd) == 1)
    let px = terminalPixelSize(outFd)
    result.cols = px.cols
    result.rows = px.rows
    result.winszXPixel = px.xpixel
    result.winszYPixel = px.ypixel
    result.ancestorHasMosh = hasMoshAncestor(int(getpid()))
    if queryTmux and result.tmuxEnv.len > 0:
      queryTmuxMetadata(result, tmuxQueryTimeoutMs)
    result.posixShmAvailable = testPosixShmAvailable()
  else:
    result.isTty = isTty(outFd)
    let px = terminalPixelSize(outFd)
    result.cols = px.cols
    result.rows = px.rows
    result.winszXPixel = px.xpixel
    result.winszYPixel = px.ypixel
    result.posixShmAvailable = false

# ---------------------------------------------------------------------------
# Phase 2: Coalesced single-RTT active capability probe + response parser
# ---------------------------------------------------------------------------

proc buildCapabilityProbeSeq*(includeTmuxPassthroughKitty: bool = false): string =
  ## Build the single coalesced Phase 2 probe terminated by DA1 (`CSI c`)
  ## sentinel so unsupported terminals finish in 1 RTT and NEVER hang.
  ##
  ## Query IDs:
  ##   * `i=31`: direct Kitty graphics query (`a=q`)
  ##   * `i=32`: single-hop `DCS tmux;` wrapped Kitty query (`a=q`)
  ##   * `i=33`: Kitty `U=1` virtual placement probe (wrapped if tmux passthrough)
  result = ""
  result.add "\x1b[>0q"          # [1] XTVERSION
  result.add "\x1b[16t"          # [2] Cell pixel size (CSI 6;H;W t)
  result.add "\x1b[14t"          # [3] Window pixel size (CSI 4;H;W t)
  result.add "\x1b[?2026$p"      # [4] DECRQM Synchronized Output
  result.add "\x1b[?2027$p"      # [5] DECRQM Grapheme Clustering
  result.add "\x1b[?2048$p"      # [6] DECRQM In-Band Resize
  # [7] Kitty direct query
  result.add "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\"
  if includeTmuxPassthroughKitty:
    result.add wrapDcsTmux("\x1b_Gi=32,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\", 1)
    result.add wrapDcsTmux("\x1b_Gi=33,s=1,v=1,a=q,U=1,t=d,f=24;AAAA\x1b\\", 1)
  # [8] DA1 sentinel (guaranteed FIFO terminator)
  result.add "\x1b[c"

proc findStringTerminator(s: string; start: int): tuple[pos, skip: int] =
  var i = start
  while i < s.len:
    if s[i] == '\x07':
      return (i, 1)
    if s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '\\':
      return (i, 2)
    inc i
  (-1, 0)

proc hasCompleteDa1*(raw: string): bool =
  ## Return true once a complete Primary Device Attributes (`CSI ? ... c`)
  ## response has arrived in `raw`.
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

proc parseIntSeq(s: string): seq[int] =
  if s.len == 0: return @[]
  for tok in s.split(';'):
    if tok.len == 0:
      result.add 0
    else:
      try: result.add parseInt(tok)
      except CatchableError: result.add 0

proc parseProbeResponse*(raw: string): ProbeResponse =
  ## Parse the coalesced response bytes returned by a terminal (or simulated
  ## PTY harness) to `buildCapabilityProbeSeq()`.
  result.rawBytes = raw
  var i = 0
  while i < raw.len:
    if raw[i] != '\x1b' or i + 1 >= raw.len:
      inc i
      continue
    let next = raw[i + 1]
    case next
    of 'P':
      # DCS: look for XTVERSION `DCS > | <version> ST`
      let (stPos, stSkip) = findStringTerminator(raw, i + 2)
      if stPos < 0:
        break
      let body = raw[i + 2 ..< stPos]
      if body.startsWith(">|"):
        result.xtVersion = body[2 .. ^1].strip()
      i = stPos + stSkip
    of '_':
      # APC: look for Kitty response `APC G <meta>;<status> ST`
      let (stPos, stSkip) = findStringTerminator(raw, i + 2)
      if stPos < 0:
        break
      let body = raw[i + 2 ..< stPos]
      if body.len > 0 and body[0] == 'G':
        let rest = body[1 .. ^1]
        let semi = rest.find(';')
        let hdr = if semi >= 0: rest[0 ..< semi] else: rest
        let status = if semi >= 0: rest[semi + 1 .. ^1] else: ""
        if status == "OK":
          var idVal = 0
          for kv in hdr.split(','):
            if kv.startsWith("i="):
              try: idVal = parseInt(kv[2 .. ^1])
              except CatchableError: discard
          case idVal
          of 31: result.kittyDirectConfirmed = true
          of 32: result.kittyPassthroughConfirmed = true
          of 33:
            result.kittyPassthroughConfirmed = true
            result.kittyPlaceholderConfirmed = true
          else:
            # Some terminals echo OK without echoing id; count as direct.
            result.kittyDirectConfirmed = true
      i = stPos + stSkip
    of '[':
      # CSI: collect until final byte 0x40..0x7E
      var j = i + 2
      while j < raw.len and (ord(raw[j]) < 0x40 or ord(raw[j]) > 0x7E):
        inc j
      if j >= raw.len:
        break
      let finalByte = raw[j]
      let paramsStr = raw[i + 2 ..< j]
      case finalByte
      of 'c':
        if paramsStr.startsWith("?"):
          result.da1Seen = true
          result.da1Params = parseIntSeq(paramsStr[1 .. ^1])
          for p in result.da1Params:
            if p == 4:
              result.da1HasSixel = true
      of 't':
        let nums = parseIntSeq(paramsStr)
        if nums.len >= 3:
          if nums[0] == 6 and nums[1] > 0 and nums[2] > 0:
            # CSI 6 ; height ; width t
            result.cellPxH = nums[1]
            result.cellPxW = nums[2]
          elif nums[0] == 4 and nums[1] > 0 and nums[2] > 0:
            # CSI 4 ; height ; width t
            result.winPxH = nums[1]
            result.winPxW = nums[2]
      of 'y':
        # DECRQM reply: `CSI ? <mode> ; <value> $ y`
        if paramsStr.startsWith("?") and paramsStr.endsWith("$"):
          let inner = paramsStr[1 ..< paramsStr.len - 1]
          let nums = parseIntSeq(inner)
          if nums.len >= 2 and nums[1] in {1, 2}:
            case nums[0]
            of 2026: result.syncOutputSupported = true
            of 2027: result.graphemeClusteringSupported = true
            of 2048: result.inBandResizeSupported = true
            else: discard
      else:
        discard
      i = j + 1
    else:
      inc i

when not defined(windows):
  proc cCfmakerawLocal(t: ptr Termios)
    {.importc: "cfmakeraw", header: "<termios.h>".}

  proc runActiveProbe*(inFd: cint = STDIN_FILENO;
                       outFd: cint = STDOUT_FILENO;
                       timeoutMs: int = DefaultLocalProbeTimeoutMs;
                       includeTmuxPassthroughKitty: bool = false): ProbeResponse =
    ## Execute the Phase 2 coalesced active probe on a live TTY file descriptor
    ## pair, entering raw mode only for the duration of the single-RTT probe
    ## and stopping immediately upon receiving the `DA1` sentinel.
    if isatty(inFd) != 1 or isatty(outFd) != 1:
      return ProbeResponse()

    var saved: Termios
    var changedTermios = false
    if tcGetAttr(inFd, addr saved) == 0:
      var raw = saved
      cCfmakerawLocal(addr raw)
      raw.c_cc[VMIN] = '\0'
      raw.c_cc[VTIME] = '\0'
      if tcSetAttr(inFd, TCSANOW, addr raw) == 0:
        changedTermios = true
    defer:
      if changedTermios:
        discard tcSetAttr(inFd, TCSANOW, addr saved)

    let probeSeq = buildCapabilityProbeSeq(includeTmuxPassthroughKitty)
    writeStringRaw(outFd, probeSeq)

    let startT = getMonoTime()
    let deadline = startT + initDuration(milliseconds = max(10, timeoutMs))
    var rawBuf = newStringOfCap(512)
    var chunk: array[512, char]
    var gotDa1 = false

    while getMonoTime() < deadline:
      let remainingMs = max(1, int((deadline - getMonoTime()).inMilliseconds))
      var pfd = TPollfd(fd: inFd, events: POLLIN, revents: 0)
      let rc = posix.poll(addr pfd, Tnfds(1), cint(min(remainingMs, 10)))
      if rc > 0 and (pfd.revents and POLLIN) != 0:
        let n = posix.read(inFd, addr chunk[0], chunk.len)
        if n > 0:
          let oldLen = rawBuf.len
          rawBuf.setLen(oldLen + int(n))
          for k in 0 ..< int(n):
            rawBuf[oldLen + k] = chunk[k]
          if hasCompleteDa1(rawBuf):
            gotDa1 = true
            # Short 2ms drain for any trailing bytes in the same burst.
            var drainPfd = TPollfd(fd: inFd, events: POLLIN, revents: 0)
            if posix.poll(addr drainPfd, Tnfds(1), cint(2)) > 0 and
               (drainPfd.revents and POLLIN) != 0:
              let extra = posix.read(inFd, addr chunk[0], chunk.len)
              if extra > 0:
                let base = rawBuf.len
                rawBuf.setLen(base + int(extra))
                for k in 0 ..< int(extra):
                  rawBuf[base + k] = chunk[k]
            break
      elif rc < 0:
        break

    let elapsed = int((getMonoTime() - startT).inMilliseconds)
    result = parseProbeResponse(rawBuf)
    result.probeElapsedMs = elapsed
    result.probeTimedOut = not gotDa1
else:
  proc runActiveProbe*(inFd: cint = STDIN_FILENO;
                       outFd: cint = STDOUT_FILENO;
                       timeoutMs: int = DefaultLocalProbeTimeoutMs;
                       includeTmuxPassthroughKitty: bool = false): ProbeResponse =
    ProbeResponse()

# ---------------------------------------------------------------------------
# Phase 3 & Phase 4: Geometry normalization, anti-spoof guard & tier selection
# ---------------------------------------------------------------------------

proc versionAtLeast(verStr: string; majorReq, minorReq: int): bool =
  var digits: seq[int] = @[]
  var cur = 0
  var inNum = false
  for ch in verStr:
    if ch in {'0'..'9'}:
      cur = cur * 10 + (ord(ch) - ord('0'))
      inNum = true
    else:
      if inNum:
        digits.add cur
        cur = 0
        inNum = false
  if inNum:
    digits.add cur
  if digits.len == 0: return false
  let maj = digits[0]
  let minv = if digits.len >= 2: digits[1] else: 0
  (maj > majorReq) or (maj == majorReq and minv >= minorReq)

proc normalizeCellGeometry*(env: ProbeEnv; probe: ProbeResponse;
                            caps: var TerminalCaps) =
  ## Phase 3: Compute pixel-accurate cell geometry in strict priority order:
  ##   1. `ISONIM_TUI_CELL_PX` manual override
  ##   2. `CSI 16 t` cell pixel reply
  ##   3. `CSI 14 t` window pixel reply / `(cols, rows)`
  ##   4. `TIOCGWINSZ` (`ws_xpixel/ws_col`, `ws_ypixel/ws_row`) or tmux client cell
  ##   5. Fallback default `8x16`
  ##
  ## Also applies Retina Sixel logical-point normalization (`div 2` for iTerm2
  ## Retina backing store) while preserving full physical pixels in `cellPxW/H`.
  let cols = max(0, env.cols)
  let rows = max(0, env.rows)
  caps.cols = cols
  caps.rows = rows

  var rawW = 0
  var rawH = 0
  let manual = parseCellPxOverride(env.cellPxOverrideEnv)
  if manual.ok:
    rawW = manual.w
    rawH = manual.h
  elif probe.cellPxW > 0 and probe.cellPxH > 0:
    rawW = probe.cellPxW
    rawH = probe.cellPxH
  elif probe.winPxW > 0 and probe.winPxH > 0 and cols > 0 and rows > 0:
    rawW = probe.winPxW div cols
    rawH = probe.winPxH div rows
  elif env.winszXPixel > 0 and env.winszYPixel > 0 and cols > 0 and rows > 0:
    rawW = env.winszXPixel div cols
    rawH = env.winszYPixel div rows
  elif env.tmuxClientCellW > 0 and env.tmuxClientCellH > 0:
    rawW = env.tmuxClientCellW
    rawH = env.tmuxClientCellH

  caps.rawCellPxW = rawW
  caps.rawCellPxH = rawH

  if rawW <= 0 or rawH <= 0:
    caps.cellPxW = 8
    caps.cellPxH = 16
    caps.sixelCellPxW = 8
    caps.sixelCellPxH = 16
    caps.retinaNormalized = false
    return

  caps.cellPxW = rawW
  caps.cellPxH = rawH

  let xtLow = probe.xtVersion.toLowerAscii()
  let isITerm2 = xtLow.contains("iterm2") or env.termProgram == "iTerm.app" or
                 env.lcTerminal == "iTerm2"
  let isRetinaScale = (isITerm2 and rawH >= 24) or
                      (caps.muxDepth >= 1 and rawH >= 26)
  if isRetinaScale:
    caps.sixelCellPxW = max(6, (rawW + 1) div 2)
    caps.sixelCellPxH = max(12, (rawH + 1) div 2)
    caps.retinaNormalized = true
  else:
    caps.sixelCellPxW = rawW
    caps.sixelCellPxH = rawH
    caps.retinaNormalized = false

proc selectGraphicsTier*(caps: TerminalCaps): GraphicsTier =
  ## Phase 4: Deterministic 7-tier graphics protocol decision table (Spec §4).
  if caps.override != goAuto:
    return overrideToTier(caps.override)
  if not caps.isTty or caps.xtVersion == "dumb":
    return gtAsciiFallback
  if caps.transport == ttMosh:
    return if caps.supportsOctants: gtUnicodeOctant else: gtUnicodeHalfBlock

  if caps.muxDepth == 0:
    if caps.kittyPlaceholders: return gtKittyPlaceholder
    if caps.kittyDirect: return gtKittyDirect
    if caps.iterm2Native: return gtITerm2Direct
    if caps.sixelConfirmed: return gtSixelNative
  elif caps.muxDepth == 1:
    if caps.kittyPlaceholders and caps.allowPassthrough:
      return gtKittyPlaceholder
    if caps.sixelConfirmed:
      return gtSixelNative
    if (caps.kittyDirect or caps.kittyPassthrough) and caps.allowPassthrough:
      return gtKittyDirect
    if caps.iterm2Native and caps.allowPassthrough:
      return gtITerm2Direct
  else:
    # Nested multiplexers (muxDepth >= 2)
    if caps.sixelConfirmed:
      return gtSixelNative

  if caps.supportsOctants: return gtUnicodeOctant
  if caps.supportsSextants: return gtUnicodeSextant
  if caps.trueColor: return gtUnicodeHalfBlock
  gtAsciiFallback

proc negotiateTerminalCaps*(env: ProbeEnv; probe: ProbeResponse): TerminalCaps =
  ## Pure deterministic combiner of Phase 1 (`ProbeEnv`) + Phase 2
  ## (`ProbeResponse`) -> Phase 3 (geometry + anti-spoof) -> Phase 4 (`TerminalCaps`).
  result.isTty = env.isTty
  result.override = parseGraphicsOverride(env.graphicsOverrideEnv)
  result.xtVersion = probe.xtVersion
  result.probeElapsedMs = probe.probeElapsedMs
  result.probeTimedOut = probe.probeTimedOut
  result.tmuxClientTermName = env.tmuxClientTermName
  result.tmuxClientTermFeatures = env.tmuxClientTermFeatures

  # Phase 1: Multiplexer topology
  if env.tmuxEnv.len > 0:
    result.muxKind = mkTmux
    let cTerm = env.tmuxClientTermName.toLowerAscii()
    if cTerm.startsWith("tmux") or cTerm.startsWith("screen"):
      result.muxDepth = 2
    else:
      result.muxDepth = 1
    result.allowPassthrough = env.tmuxAllowPassthrough in ["on", "all"]
    if result.allowPassthrough and result.muxDepth == 1:
      result.passthroughDepth = 1
  elif env.zellijEnv.len > 0:
    result.muxKind = mkZellij
    result.muxDepth = 1
  elif env.styEnv.len > 0 or env.term.toLowerAscii().startsWith("screen"):
    result.muxKind = mkScreen
    result.muxDepth = 1
  else:
    result.muxKind = mkNone
    result.muxDepth = 0

  # Phase 1: Transport & remote detection (multi-signal mosh detection!)
  let hasSsh = env.sshConnection.len > 0 or env.sshTty.len > 0 or
               env.sshClient.len > 0
  if env.ancestorHasMosh or env.tmuxClientHasMosh:
    result.transport = ttMosh
    result.isRemote = true
  elif env.etEnv.len > 0:
    result.transport = ttEternalTerminal
    result.isRemote = true
  elif hasSsh:
    result.transport = ttSsh
    result.isRemote = true
  else:
    result.transport = ttLocal
    result.isRemote = false

  # TrueColor & NO_COLOR / TERM=dumb
  let termLow = env.term.toLowerAscii()
  let colorTermLow = env.colorTerm.toLowerAscii()
  if termLow == "dumb":
    result.isTty = false
    result.trueColor = false
  elif env.noColor.len > 0:
    result.trueColor = false
  else:
    result.trueColor = colorTermLow in ["truecolor", "24bit"] or
                       termLow.contains("direct") or
                       termLow.contains("256color") or
                       termLow.contains("kitty") or
                       termLow.contains("ghostty") or
                       termLow.contains("wezterm") or
                       termLow.contains("foot") or
                       termLow.contains("tmux") or
                       termLow.contains("xterm") or
                       probe.xtVersion.len > 0

  # Phase 2: DECRQM capabilities
  result.syncOutput = probe.syncOutputSupported
  result.graphemeClustering = probe.graphemeClusteringSupported
  result.inBandResize = probe.inBandResizeSupported

  # Phase 3: Cell pixel geometry & Retina HiDPI normalization
  normalizeCellGeometry(env, probe, result)

  # Identify terminal features from authoritative XTVERSION + active probes
  let xtLow = probe.xtVersion.toLowerAscii()
  let isKittyXt = xtLow.startsWith("kitty")
  let isGhosttyXt = xtLow.startsWith("ghostty")
  let isWezTermXt = xtLow.startsWith("wezterm")
  let isITerm2Xt = xtLow.contains("iterm2")
  let isFootXt = xtLow.startsWith("foot")
  let isContourXt = xtLow.startsWith("contour")

  if result.transport != ttMosh:
    result.kittyDirect = probe.kittyDirectConfirmed
    result.kittyPassthrough = probe.kittyPassthroughConfirmed
    if probe.kittyPlaceholderConfirmed:
      result.kittyPlaceholders = true
    elif (result.kittyDirect or result.kittyPassthrough) and
         ((isKittyXt and versionAtLeast(probe.xtVersion, 0, 28)) or
          (isGhosttyXt and versionAtLeast(probe.xtVersion, 1, 0))):
      result.kittyPlaceholders = true

    if not result.isRemote and (result.kittyDirect or result.kittyPlaceholders):
      result.kittyShm = env.posixShmAvailable
      result.kittyTransport = if env.posixShmAvailable: ktSharedMem else: ktTempFile
    else:
      result.kittyShm = false
      result.kittyTransport = ktDirect

    # iTerm2 native: trust authoritative XTVERSION or direct non-mux env
    result.iterm2Native = isITerm2Xt or
      (result.muxDepth == 0 and not result.isRemote and
       (env.termProgram == "iTerm.app" or env.lcTerminal == "iTerm2")) or
      (isWezTermXt and not result.kittyDirect and not result.kittyPlaceholders)

    # Sixel confirmation + in-the-wild anti-spoof guard!
    if probe.da1HasSixel:
      if result.muxDepth >= 1:
        # Cross-check corroborating pixel-geometry evidence to catch
        # misconfigured `,*:sixel` over upstream `mosh`!
        let rw = result.rawCellPxW
        let rh = result.rawCellPxH
        if rw <= 0 or rh <= 0:
          result.sixelConfirmed = false
          result.sixelSpoofRejected = true
          result.sixelSpoofReason =
            "DA1 advertised Sixel (;4;) inside multiplexer, but CSI 16t, " &
            "CSI 14t, TIOCGWINSZ, and tmux all reported 0x0 pixel geometry " &
            "(likely misconfigured ',*:sixel' over mosh or non-pixel TTY)"
        else:
          let aspect = float(rh) / float(rw)
          if aspect > 4.0 or aspect < 0.5:
            result.sixelConfirmed = false
            result.sixelSpoofRejected = true
            result.sixelSpoofReason =
              "DA1 advertised Sixel (;4;) inside multiplexer, but reported " &
              "cell geometry " & $rw & "x" & $rh & " has impossible aspect " &
              "ratio " & formatFloat(aspect, ffDecimal, 2) &
              " (stale mosh / spoof signature)"
          else:
            result.sixelConfirmed = true
      else:
        result.sixelConfirmed = true

  # Octant / Sextant glyph capability detection
  result.supportsOctants =
    env.octantsEnv == "1" or
    isKittyXt or isGhosttyXt or isWezTermXt or isFootXt or isContourXt
  result.supportsSextants =
    result.supportsOctants or isITerm2Xt or
    env.termProgram in ["iTerm.app", "WezTerm", "ghostty", "kitty"] or
    env.lcTerminal == "iTerm2"

  # Phase 4: Final deterministic tier selection
  result.tier = selectGraphicsTier(result)

proc detectTerminalCapabilities*(inFd: cint = STDIN_FILENO;
                                 outFd: cint = STDOUT_FILENO;
                                 runProbe: bool = true;
                                 timeoutMs: int = 0;
                                 tmuxQueryTimeoutMs: int = DefaultTmuxQueryTimeoutMs): TerminalCaps =
  ## Run the complete 4-phase evidence-based terminal graphics negotiation
  ## pipeline. Safe on non-TTYs, pipes, dumb terminals, mosh, and arbitrarily
  ## nested tmux chains (never hangs due to DA1 sentinel + hard timeout ceiling).
  let env = inspectPassiveEnv(inFd, outFd, tmuxQueryTimeoutMs = tmuxQueryTimeoutMs)
  let termLow = env.term.toLowerAscii()
  let isMosh = env.ancestorHasMosh or env.tmuxClientHasMosh
  var probe = ProbeResponse()
  if runProbe and env.isTty and termLow != "dumb" and not isMosh:
    let isRemote = env.sshConnection.len > 0 or env.sshTty.len > 0 or
                   env.sshClient.len > 0 or env.etEnv.len > 0
    let budget = if timeoutMs > 0: timeoutMs
                 elif isRemote: DefaultRemoteProbeTimeoutMs
                 else: DefaultLocalProbeTimeoutMs
    let singleHopTmuxPassthrough =
      env.tmuxEnv.len > 0 and
      not (env.tmuxClientTermName.toLowerAscii().startsWith("tmux") or
           env.tmuxClientTermName.toLowerAscii().startsWith("screen")) and
      env.tmuxAllowPassthrough in ["on", "all"]
    probe = runActiveProbe(inFd, outFd, budget, singleHopTmuxPassthrough)
  negotiateTerminalCaps(env, probe)

# ---------------------------------------------------------------------------
# Diagnostic report (`describeGraphicsCaps`)
# ---------------------------------------------------------------------------

proc describeGraphicsCaps*(caps: TerminalCaps): string =
  ## Format a human-readable diagnostic report for `isonim-tui --diagnose-graphics`
  ## showing detected topology, active tier, cell pixel geometry, protocol flags,
  ## and exact one-line remediation tips if degraded.
  var lines: seq[string] = @[]
  lines.add "IsoNim-TUI Graphics Capabilities"
  lines.add "  Active Tier:        " & $caps.tier &
            (if caps.override != goAuto: " (override=" & $caps.override & ")" else: "")
  lines.add "  TTY / TrueColor:    tty=" & $caps.isTty & " trueColor=" & $caps.trueColor
  lines.add "  Transport:          " & $caps.transport &
            (if caps.isRemote: " (remote)" else: " (local)")
  lines.add "  Multiplexer:        " & $caps.muxKind & " (depth=" & $caps.muxDepth &
            ", allow-passthrough=" & $caps.allowPassthrough & ")"
  lines.add "  XTVERSION:          " &
            (if caps.xtVersion.len > 0: caps.xtVersion else: "<none>")
  lines.add "  Terminal Grid:      " & $caps.cols & "x" & $caps.rows & " cells"
  var geomLine = "  Cell Geometry:      " & $caps.cellPxW & "x" & $caps.cellPxH & " px"
  if caps.retinaNormalized:
    geomLine.add " (Retina Sixel logical: " & $caps.sixelCellPxW & "x" &
                 $caps.sixelCellPxH & " px)"
  lines.add geomLine
  lines.add "  Protocols:          kittyPlaceholders=" & $caps.kittyPlaceholders &
            " kittyDirect=" & $caps.kittyDirect &
            " kittyTransport=" & $caps.kittyTransport &
            " sixel=" & $caps.sixelConfirmed &
            " iterm2=" & $caps.iterm2Native
  lines.add "  Unicode Mosaics:    octants=" & $caps.supportsOctants &
            " sextants=" & $caps.supportsSextants
  lines.add "  Modern Modes:       syncOutput(?2026)=" & $caps.syncOutput &
            " grapheme(?2027)=" & $caps.graphemeClustering &
            " inBandResize(?2048)=" & $caps.inBandResize
  lines.add "  Probe Latency:      " & $caps.probeElapsedMs & " ms" &
            (if caps.probeTimedOut: " (timed out)" else: " (DA1 sentinel)")

  if caps.sixelSpoofRejected:
    lines.add "  Anti-Spoof Guard:   REJECTED Sixel (" & caps.sixelSpoofReason & ")"

  # Actionable remediation tips if degraded
  if caps.transport == ttMosh:
    lines.add "  Remediation Tip:    mosh strips pixel escapes by design; use ssh or Eternal Terminal (et) for Kitty/Sixel pixel graphics."
  elif caps.muxKind == mkTmux and caps.tier in {gtUnicodeOctant, gtUnicodeSextant,
                                                gtUnicodeHalfBlock, gtAsciiFallback}:
    lines.add "  Remediation Tip:    Add to ~/.tmux.conf (tmux 3.4+):"
    lines.add "    set -as terminal-features \",tmux*:sixel\"   # native pane-clipped Sixel across nested tmux hops"
    lines.add "    set -g allow-passthrough on               # Kitty U+10EEEE upload in single-hop tmux"
    lines.add "    set -qs input-buffer-size 4194304         # 4 MiB headroom for large graphics payloads"
  elif caps.muxKind == mkTmux and caps.muxDepth == 1 and not caps.allowPassthrough and
       not caps.sixelConfirmed:
    lines.add "  Remediation Tip:    Enable `set -g allow-passthrough on` or `set -as terminal-features \",tmux*:sixel\"` in ~/.tmux.conf."

  lines.join("\n")

# ---------------------------------------------------------------------------
# DEC ?2026 Synchronized Output & DEC ?1004 Focus-Aware Animation Throttling
# ---------------------------------------------------------------------------

proc wrapSyncOutput*(body: string; enabled: bool = true): string =
  ## Wrap a compositor frame flush in `DEC ?2026` Synchronized Output markers
  ## (`\x1b[?2026h ... \x1b[?2026l`) when `enabled` is true.
  if not enabled or body.len == 0:
    return body
  result = newStringOfCap(body.len + SyncOutputBeginSeq.len + SyncOutputEndSeq.len)
  result.add SyncOutputBeginSeq
  result.add body
  result.add SyncOutputEndSeq

proc wrapSyncOutput*(body: string; caps: TerminalCaps): string =
  ## Wrap `body` in `DEC ?2026` Synchronized Output markers iff `caps.syncOutput`.
  wrapSyncOutput(body, caps.syncOutput)

func isCursorAnchored*(tier: GraphicsTier): bool =
  ## Protocols that anchor graphics to cursor position and therefore steal the
  ## shared outer TTY cursor if emitted from an unfocused multiplexer pane.
  ## Tier 1 `gtKittyPlaceholder` (with `a=f`) and Unicode mosaics do NOT move
  ## the cursor and are exempt from cursor-steal throttling (Spec §5.3).
  tier in {gtSixelNative, gtITerm2Direct, gtKittyDirect}

proc initFocusThrottle*(caps: TerminalCaps; focused: bool = true): FocusThrottleState =
  FocusThrottleState(
    focused: focused,
    tier: caps.tier,
    muxDepth: caps.muxDepth,
    pausedCount: 0,
    resumedCount: 0
  )

proc shouldPauseAnimation*(st: FocusThrottleState): bool =
  ## True when continuous background animations should pause to avoid cursor
  ## blink/input lag in another active multiplexer pane (Spec §5.3).
  (not st.focused) and (st.muxDepth >= 1) and isCursorAnchored(st.tier)

proc onFocusEvent*(st: var FocusThrottleState; focused: bool) =
  ## Update throttle state upon receiving `DEC ?1004` FocusIn (`\x1b[I`) or
  ## FocusOut (`\x1b[O`).
  let wasPaused = shouldPauseAnimation(st)
  st.focused = focused
  let nowPaused = shouldPauseAnimation(st)
  if (not wasPaused) and nowPaused:
    inc st.pausedCount
  elif wasPaused and (not nowPaused):
    inc st.resumedCount
