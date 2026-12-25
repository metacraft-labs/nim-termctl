## tests/test_graphics_protocols.nim - comprehensive portable tests for the
## 7-tier graphics encoders, 4-phase capability negotiation, anti-spoof guard,
## Retina HiDPI normalization, DEC ?2026 sync output, and DEC ?1004 focus
## throttling.

import std/[base64, os, sets, strutils, tempfiles, unittest]
import nim_termctl
when not defined(windows):
  import std/posix

proc makeRgba(w, h: int; f: proc (x, y: int): array[3, uint8]): seq[byte] =
  result = newSeq[byte](w * h * 4)
  for y in 0 ..< h:
    for x in 0 ..< w:
      let c = f(x, y)
      let i = (y * w + x) * 4
      result[i] = byte(c[0])
      result[i + 1] = byte(c[1])
      result[i + 2] = byte(c[2])
      result[i + 3] = 255'u8

proc decodeSquareSixel(s: string): tuple[w, h: int, pixels: seq[array[3, int]]] =
  # P2=0, or P2=1 for a strip that leaves the pixels it does not set alone.
  # Those are [-1, -1, -1] in the result.
  doAssert s.startsWith("\x1bP9;0q") or s.startsWith("\x1bP9;1q"),
    "expected P1=9 square-pixel introducer"
  let keeps = s.startsWith("\x1bP9;1q")
  doAssert s.endsWith("\x1b\\"), "expected ST terminator"
  let body = s["\x1bP9;0q".len ..< s.len - 2]
  var i = 0
  proc num(): int =
    while i < body.len and body[i] in {'0'..'9'}:
      result = result * 10 + (ord(body[i]) - ord('0'))
      inc i
  doAssert i < body.len and body[i] == '"'
  inc i
  let pan = num(); doAssert pan == 1; inc i
  let pad = num(); doAssert pad == 1; inc i
  result.w = num(); inc i
  result.h = num()
  result.pixels = newSeq[array[3, int]](result.w * result.h)
  if keeps:
    for px in result.pixels.mitems: px = [-1, -1, -1]
  var palette: seq[array[3, int]] = @[]
  var color = 0
  var x = 0
  var band = 0
  while i < body.len:
    let c = body[i]
    case c
    of '#':
      inc i
      let n = num()
      if i < body.len and body[i] == ';':
        inc i
        doAssert num() == 2
        inc i
        let r = num(); inc i
        let g = num(); inc i
        let b = num()
        while palette.len <= n: palette.add [0, 0, 0]
        palette[n] = [(r * 255 + 50) div 100, (g * 255 + 50) div 100,
                      (b * 255 + 50) div 100]
      else:
        color = n
    of '$':
      x = 0; inc i
    of '-':
      x = 0; inc band; inc i
    of '!':
      inc i
      let rep = num()
      let bits = ord(body[i]) - 63
      for k in 0 ..< rep:
        for dy in 0 ..< 6:
          if (bits and (1 shl dy)) != 0:
            let y = band * 6 + dy
            if y < result.h and x + k < result.w:
              result.pixels[y * result.w + x + k] = palette[color]
      x += rep
      inc i
    else:
      let bits = ord(c) - 63
      doAssert bits >= 0 and bits < 64
      for dy in 0 ..< 6:
        if (bits and (1 shl dy)) != 0:
          let y = band * 6 + dy
          if y < result.h and x < result.w:
            result.pixels[y * result.w + x] = palette[color]
      inc x
      inc i

suite "Graphics Protocols: 7-Tier Encoders":
  when not defined(windows):
    test "Tier 1: a temporary file that cannot be written in full is removed":
      # No mock: the kernel refuses the write, by a limit on the size of files.
      # Small payloads fail when the file is closed, large ones on the write.
      const FileSizeLimit = cint(1) # RLIMIT_FSIZE on Linux, macOS and the BSDs
      let dir = createTempDir("termctl-short-write-", "")
      let hadTmp = existsEnv("TMPDIR")
      let oldTmp = getEnv("TMPDIR")
      putEnv("TMPDIR", dir)
      var ignore, oldAction: Sigaction
      ignore.sa_handler = SIG_IGN
      discard sigemptyset(ignore.sa_mask)
      check sigaction(SIGXFSZ, ignore, addr oldAction) == 0
      var before: RLimit
      check getrlimit(FileSizeLimit, before) == 0
      var results: seq[string]
      for (limit, size) in [(0, 100), (0, 9000), (4096, 5000), (4096, 100_000)]:
        var tight = before
        tight.rlim_cur = limit
        discard setrlimit(FileSizeLimit, tight)
        results.add createKittyTempFile(newSeq[byte](size))
        discard setrlimit(FileSizeLimit, before)
      var left: seq[string]
      for (_, path) in walkDir(dir): left.add path
      # The control: the same call without the limit.
      let whole = createKittyTempFile(newSeq[byte](100_000))
      let wholeSize = if whole.len > 0: getFileSize(whole) else: -1
      discard sigaction(SIGXFSZ, oldAction, nil)
      if hadTmp: putEnv("TMPDIR", oldTmp) else: delEnv("TMPDIR")
      removeDir(dir)
      check results == @["", "", "", ""]
      check left.len == 0
      check wholeSize == 100_000

  test "Official 297 Kitty diacritics table is unique, sorted, and round-trips":
    check KittyRowColDiacritics.len == 297
    check KittyRowColDiacritics[0] == 0x0305'u32
    check KittyRowColDiacritics[1] == 0x030D'u32
    check KittyRowColDiacritics[2] == 0x030E'u32
    check KittyRowColDiacritics[296] == 0x1D244'u32
    for idx in 0 ..< KittyRowColDiacritics.len:
      if idx > 0:
        check KittyRowColDiacritics[idx] > KittyRowColDiacritics[idx - 1]
      check kittyDiacriticIndex(KittyRowColDiacritics[idx]) == idx
      check kittyDiacriticUtf8(idx).len >= 2
    check kittyDiacriticIndex(0x0041'u32) == -1

  test "Pure-Nim zlib and PNG encoders produce valid streams and compress solid UI":
    let solid = makeRgba(32, 32, proc (x, y: int): array[3, uint8] =
      [40'u8, 120'u8, 220'u8])
    let z = encodeZlib(solid)
    check z.len > 6
    check z[0] == 0x78'u8
    check z[1] == 0x01'u8
    # Fixed-Huffman LZ77 should compress a 4096-byte solid RGBA frame dramatically.
    check z.len < 400
    let png = encodePngRgba(solid, 32, 32)
    check png.len > 33
    check png[0 .. 7] == @[0x89'u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    check png.len < 500

  test "Tier 1: KittyPlaceholder upload (t=d + o=z + f=100 + t=t + t=s), grid & a=f/a=a":
    let rgba = makeRgba(16, 16, proc (x, y: int): array[3, uint8] =
      [uint8(x * 16), uint8(y * 16), 128'u8])
    # Direct remote upload with zlib compression
    var opts = defaultKittyUploadOptions(imageId = 0x123456'u32, cols = 2, rows = 1)
    opts.transport = ktDirect
    opts.compressZlib = true
    let upZ = emitKittyPlaceholderUpload(rgba, 16, 16, opts)
    check upZ.startsWith("\x1b_Ga=T,U=1,q=2,i=1193046,f=32,s=16,v=16,o=z,c=2,r=1,z=-1,t=d,m=")
    check upZ.endsWith("\x1b\\")

    # PNG remote upload
    opts.compressZlib = false
    opts.usePng = true
    let upPng = emitKittyPlaceholderUpload(rgba, 16, 16, opts)
    check upPng.contains("a=T,U=1,q=2,i=1193046,f=100,c=2,r=1,z=-1,t=d")

    # Temp-file upload (`t=t`) creates file containing `tty-graphics-protocol`
    opts.usePng = false
    opts.transport = ktTempFile
    let upTmp = emitKittyPlaceholderUpload(rgba, 16, 16, opts)
    check upTmp.contains(",t=t,S=1024;")
    let semiIdx = upTmp.find(';')
    let stIdx = upTmp.rfind("\x1b\\")
    let decodedPath = base64.decode(upTmp[semiIdx + 1 ..< stIdx])
    check decodedPath.contains("tty-graphics-protocol")
    check fileExists(decodedPath)
    check readFile(decodedPath).len == 1024
    when not defined(windows):
      check getFilePermissions(decodedPath) == {fpUserRead, fpUserWrite}
    # Each upload has a file of its own.
    let second = createKittyTempFile(rgba)
    check second.len > 0
    check second != decodedPath
    removeFile(second)
    removeFile(decodedPath)
    check createKittyTempFile([]) == ""

    # POSIX shared-memory upload (`t=s`) on non-Windows when /dev/shm is available
    when not defined(windows):
      if testPosixShmAvailable():
        opts.transport = ktSharedMem
        let upShm = emitKittyPlaceholderUpload(rgba, 16, 16, opts)
        check upShm.contains(",t=s,S=1024;")
        let sIdx = upShm.find(';')
        let eIdx = upShm.rfind("\x1b\\")
        let shmName = base64.decode(upShm[sIdx + 1 ..< eIdx])
        check shmName.startsWith("/isonim-gfx-")
        unlinkKittyShmObject(shmName)

    # Single-hop DCS tmux passthrough wrap
    opts.transport = ktDirect
    opts.passthroughDepth = 1
    let upMux = emitKittyPlaceholderUpload(rgba, 16, 16, opts)
    check upMux.startsWith("\x1bPtmux;\x1b\x1b_G")
    check upMux.endsWith("\x1b\\")

    # Placeholder grid with 24-bit FG color for ID > 255 and 256-color for ID <= 255
    let grid24 = emitKittyPlaceholderGrid(0x123456'u32, cols = 3, rows = 2,
                                          anchorCol = 4, anchorRow = 5)
    check grid24.contains("\x1b[6;5H")
    check grid24.contains("\x1b[7;5H")
    check grid24.contains("\x1b[38;2;18;52;86m")
    check grid24.contains(KittyPlaceholderChar & kittyDiacriticUtf8(0) & kittyDiacriticUtf8(0))
    check grid24.contains(KittyPlaceholderChar & kittyDiacriticUtf8(1) & kittyDiacriticUtf8(2))

    let grid8 = emitKittyPlaceholderGrid(42'u32, cols = 2, rows = 1)
    check grid8.contains("\x1b[38;5;42m")

    # Animation frame dirty-rect update (`a=f`) & animation control (`a=a`)
    let patch = makeRgba(4, 4, proc (x, y: int): array[3, uint8] = [255'u8, 0, 0])
    let af = emitKittyAnimFrame(patch, 4, 4, imageId = 42'u32, frameNum = 2,
                                destX = 8, destY = 4, replacePixels = true)
    check af.contains("a=f,q=2,i=42,f=32,s=4,v=4,r=2,x=8,y=4,X=1,t=d")
    let aa = emitKittyAnimControl(42'u32, frameNum = 2, state = 3, gapMs = 16)
    check aa == "\x1b_Ga=a,q=2,i=42,r=2,s=3,z=16;\x1b\\"

  test "Tier 2: KittyDirect emits C=1, q=2, z=-1 and delete sequences":
    let rgba = makeRgba(4, 4, proc (x, y: int): array[3, uint8] = [10'u8, 20, 30])
    let direct = emitKittyDirect(rgba, 4, 4, imageId = 7'u32, cols = 2, rows = 1,
                                 anchorCol = 3, anchorRow = 2)
    check direct.startsWith("\x1b[3;4H\x1b_Ga=T,C=1,q=2,i=7,f=32,s=4,v=4,c=2,r=1,z=-1,t=d")
    check emitKittyDelete(7'u32) == "\x1b_Ga=d,d=i,i=7,q=2\x1b\\"
    check emitKittyDeleteAll() == "\x1b_Ga=d,d=a,q=2\x1b\\"

  test "Tier 3: SixelNative uses P1=9 square pixels, 6x6x6/4x4x4/Bayer, strip cap & delta cache":
    let rgba = makeRgba(24, 18, proc (x, y: int): array[3, uint8] =
      if y < 6: [255'u8, 0, 0]
      elif y < 12: [0'u8, 255, 0]
      else: [0'u8, 0, 255])
    let sx6 = encodeSixelNative(rgba, 24, 18, pmFast666)
    let dec = decodeSquareSixel(sx6)
    check dec.w == 24
    check dec.h == 18
    check dec.pixels[0] == [255, 0, 0]
    check dec.pixels[6 * 24] == [0, 255, 0]
    check dec.pixels[12 * 24] == [0, 0, 255]
    # Used-only palette: only 3 registers (#0, #1, #2) should be defined!
    check not sx6.contains("#3;2;")

    # 4x4x4 & Bayer dither modes decode cleanly
    let sx4 = encodeSixelNative(rgba, 24, 18, pmFast444)
    check decodeSquareSixel(sx4).w == 24
    let sxB = encodeSixelNative(rgba, 24, 18, pmDither666)
    check decodeSquareSixel(sxB).h == 18

    # Strip chunking enforces maxStripBytes strictly
    let noisy = makeRgba(120, 96, proc (x, y: int): array[3, uint8] =
      [uint8((x * 37 + y * 13) mod 256), uint8((x * 19 + y * 53) mod 256),
       uint8((x * 71 + y * 29) mod 256)])
    let strips = encodeSixelStrips(noisy, 120, 96, pmFast666,
                                   stripHeightPx = 48, maxStripBytes = 8192,
                                   cellPxH = 16)
    check strips.len >= 2
    var lastRow = -1
    for st in strips:
      check st.payload.len <= 8192
      # Only a further strip of the same row of cells leaves pixels as they are.
      check st.payload.startsWith(if st.rowOffset == lastRow: "\x1bP9;1q"
                                  else: "\x1bP9;0q")
      lastRow = st.rowOffset

    # Dirty-band delta cache: identical frame emits 0 bytes; 1-strip edit emits only 1 strip
    # 36px tall with 18px stripHeight (multiple of 6) and 18px cell height -> 2 exact strips
    var frame = makeRgba(24, 36, proc (x, y: int): array[3, uint8] =
      [50'u8, 100, 150])
    var cache: SixelStripCache
    let d1 = emitSixelDelta(frame, 24, 36, anchorCol = 2, anchorRow = 3,
                            cellPxH = 18, cache = cache, stripHeightPx = 18)
    check d1.count("\x1bP9;0q") == 2
    let d2 = emitSixelDelta(frame, 24, 36, anchorCol = 2, anchorRow = 3,
                            cellPxH = 18, cache = cache, stripHeightPx = 18)
    check d2.len == 0
    # Mutate one pixel in strip 1 (row 20)
    frame[(20 * 24 + 5) * 4] = 250'u8
    let d3 = emitSixelDelta(frame, 24, 36, anchorCol = 2, anchorRow = 3,
                            cellPxH = 18, cache = cache, stripHeightPx = 18)
    check d3.count("\x1bP9;0q") == 1
    check d3.startsWith("\x1b[5;3H\x1bP9;0q") # anchorRow=3 + rowOffset=1 -> 1-based row 5

  test "Tier 3: a new cell height repaints the whole Sixel picture":
    let frame = makeRgba(12, 48, proc (x, y: int): array[3, uint8] =
      [uint8(y * 5), 0, 0])
    var cache: SixelStripCache
    proc emit(cellH: int): string =
      emitSixelDelta(frame, 12, 48, anchorCol = 0, anchorRow = 0,
                     cellPxH = cellH, cache = cache, stripHeightPx = 48)
    check emit(16).len > 0
    check emit(16).len == 0
    # 48 rows are a strip for either height, so only the cells differ.
    check emit(24).len > 0

  test "Tier 3: every Sixel strip is painted on the pixel rows it shows":
    # The cursor can only be put on the top of a cell, so a strip shows the
    # right rows only if its first one is a cell's first row. The picture is
    # put together again from the emitted bytes alone, at the rows the cursor
    # moves name, and compared with one encoded as a whole.
    const w = 12
    const anchorRow = 3
    proc painted(s: string; cellH, h: int): seq[array[3, int]] =
      result = newSeq[array[3, int]](w * h)
      for px in result.mitems: px = [-1, -1, -1]
      var at = 0
      while at < s.len:
        doAssert s[at .. at + 1] == "\x1b["
        let moveEnd = s.find('H', at)
        let row = parseInt(s[at + 2 ..< s.find(';', at)]) - 1 - anchorRow
        let dcsEnd = s.find("\x1b\\", moveEnd)
        let strip = decodeSquareSixel(s[moveEnd + 1 .. dcsEnd + 1])
        for y in 0 ..< strip.h:
          for x in 0 ..< w:
            if strip.pixels[y * w + x] != [-1, -1, -1]:
              result[(row * cellH + y) * w + x] = strip.pixels[y * w + x]
        at = dcsEnd + 2
    for cellH in [1, 7, 12, 16, 17, 18, 20, 23, 34, 125]:
      for (h, capBytes) in [(300, SixelMaxStripBytes), (300, 1024), (121, 1024)]:
        checkpoint("cell height " & $cellH & ", picture height " & $h &
                   ", strip limit " & $capBytes)
        # Values of the 6x6x6 cube, so that either palette path is exact.
        var frame = makeRgba(w, h, proc (x, y: int): array[3, uint8] =
          [uint8((y mod 6) * 51), uint8(((y div 6) mod 6) * 51),
           uint8(((y div 36 + x) mod 6) * 51)])
        let whole = decodeSquareSixel(encodeSixelNative(frame, w, h)).pixels
        var cache: SixelStripCache
        let first = emitSixelDelta(frame, w, h, anchorCol = 0,
                                   anchorRow = anchorRow, cellPxH = cellH,
                                   cache = cache, maxStripBytes = capBytes)
        check painted(first, cellH, h) == whole
        var separate = ""
        for s in encodeSixelStrips(frame, w, h, maxStripBytes = capBytes,
                                   cellPxH = cellH):
          check s.yPx == s.rowOffset * cellH
          check s.payload.len <= capBytes
          separate.add "\x1b[" & $(anchorRow + s.rowOffset + 1) & ";1H" & s.payload
        check separate == first
        # One changed pixel: the picture is right again after the update alone.
        frame[(h - 1) * w * 4] = 255 - frame[(h - 1) * w * 4]
        let update = emitSixelDelta(frame, w, h, anchorCol = 0,
                                    anchorRow = anchorRow, cellPxH = cellH,
                                    cache = cache, maxStripBytes = capBytes)
        check painted(first & update, cellH, h) ==
          decodeSquareSixel(encodeSixelNative(frame, w, h)).pixels
    # The same through the call an application makes.
    let caps = TerminalCaps(tier: gtSixelNative, isTty: true,
                            cellPxW: 8, cellPxH: 16,
                            sixelCellPxW: 8, sixelCellPxH: 16)
    let tall = makeRgba(w, 300, proc (x, y: int): array[3, uint8] =
      [uint8((y mod 6) * 51), uint8(((y div 6) mod 6) * 51), 0])
    let drawn = drawImageForCaps(Image(bytes: tall, format: sfRgba, width: w,
                                       height: 300), caps,
                                 ImagePlacement(row: anchorRow))
    check painted(drawn, 16, 300) ==
      decodeSquareSixel(encodeSixelNative(tall, w, 300)).pixels

  test "Tier 4: ITerm2Direct emits cell-unit width/height + valid PNG":
    let retinaRgba = makeRgba(28, 34, proc (x, y: int): array[3, uint8] =
      [200'u8, 100, 50])
    let seqStr = emitITerm2Rgba(retinaRgba, 28, 34, cols = 2, rows = 1,
                                anchorCol = 1, anchorRow = 2)
    check seqStr.startsWith("\x1b[3;2H\x1b]1337;File=inline=1;size=")
    check seqStr.contains(";width=2;height=1;preserveAspectRatio=0:")
    check seqStr.endsWith("\x07")

  test "Tier 5 & 6 & 7: Unicode 16.0 Octants (256 patterns), Sextants (64), HalfBlocks & ASCII":
    # Verify all 256 octant codepoints are unique and map exact Unicode 16.0 range
    var seenOct = initHashSet[uint32]()
    var inSupplement = 0
    for m in 0 .. 255:
      let cp = octantCodepoint(uint8(m))
      check cp notin seenOct
      seenOct.incl cp
      if cp >= 0x1CD00'u32 and cp <= 0x1CDE5'u32:
        inc inSupplement
    check seenOct.len == 256
    check inSupplement == 230
    check octantCodepoint(0x00'u8) == 0x0020'u32
    check octantCodepoint(0x01'u8) == 0x1CEA8'u32
    check octantCodepoint(0x02'u8) == 0x1CEAB'u32
    check octantCodepoint(0x03'u8) == 0x1FB82'u32
    check octantCodepoint(0x04'u8) == 0x1CD00'u32
    check octantCodepoint(0x0F'u8) == 0x2580'u32
    check octantCodepoint(0x40'u8) == 0x1CEA3'u32
    check octantCodepoint(0x80'u8) == 0x1CEA0'u32
    check octantCodepoint(0xFE'u8) == 0x1CDE5'u32
    check octantCodepoint(0xFF'u8) == 0x2588'u32

    # Verify all 64 sextants
    var seenSex = initHashSet[uint32]()
    var inSextantBlock = 0
    for m in 0 .. 63:
      let cp = sextantCodepoint(uint8(m))
      check cp notin seenSex
      seenSex.incl cp
      if cp >= 0x1FB00'u32 and cp <= 0x1FB3B'u32:
        inc inSextantBlock
    check seenSex.len == 64
    check inSextantBlock == 60
    check sextantCodepoint(0x01'u8) == 0x1FB00'u32
    check sextantCodepoint(0x3E'u8) == 0x1FB3B'u32

    let img = makeRgba(8, 8, proc (x, y: int): array[3, uint8] =
      if y < 4: [255'u8, 0, 0] else: [0'u8, 0, 255])
    let oct = emitUnicodeOctant(img, 8, 8, cols = 4, rows = 2)
    check oct.contains("\x1b[38;2;")
    check oct.contains("\x1b[48;2;")
    let sex = emitUnicodeSextant(img, 8, 8, cols = 4, rows = 2)
    check sex.contains("\x1b[38;2;")
    let hb = emitUnicodeHalfBlock(img, 8, 8, cols = 4, rows = 4)
    check hb.contains("\xE2\x96\x80")
    check hb.contains("\x1b[38;2;255;0;0m")
    check hb.contains("\x1b[48;2;0;0;255m")

    let card = emitAsciiFallback(cols = 20, rows = 3, label = "diagram",
                                 srcWidth = 640, srcHeight = 480)
    check card.contains("+------------------+")
    check card.contains("diagram 640x480")

suite "Capability Negotiation: 4-Phase Decision Matrix & Guards":

  test "Direct local Kitty 0.40 selects Tier 1 KittyPlaceholder + POSIX shm + syncOutput":
    let env = ProbeEnv(term: "xterm-kitty", isTty: true, cols: 100, rows: 40,
                       posixShmAvailable: true)
    let raw = "\x1bP>|kitty(0.40.1)\x1b\\" &
              "\x1b[6;32;16t" &
              "\x1b[?2026;2$y\x1b[?2027;1$y\x1b[?2048;2$y" &
              "\x1b_Gi=31;OK\x1b\\" &
              "\x1b[?62;22c"
    let probe = parseProbeResponse(raw)
    check probe.da1Seen
    check probe.kittyDirectConfirmed
    check probe.syncOutputSupported
    check probe.graphemeClusteringSupported
    check probe.inBandResizeSupported
    let caps = negotiateTerminalCaps(env, probe)
    check caps.tier == gtKittyPlaceholder
    check caps.kittyPlaceholders
    check caps.kittyTransport == ktSharedMem
    check caps.cellPxW == 16 and caps.cellPxH == 32
    check caps.syncOutput
    check describeGraphicsCaps(caps).contains("gtKittyPlaceholder")

  test "Direct Retina iTerm2 3.7.4 selects ITerm2Direct with 14x34 physical & 7x17 Sixel logical":
    let env = ProbeEnv(term: "xterm-256color", termProgram: "iTerm.app",
                       isTty: true, cols: 120, rows: 40)
    let raw = "\x1bP>|iTerm2 3.7.4\x1b\\\x1b[6;34;14t\x1b[?2026;2$y\x1b[?62;4c"
    let caps = negotiateTerminalCaps(env, parseProbeResponse(raw))
    check caps.tier == gtITerm2Direct
    check caps.cellPxW == 14 and caps.cellPxH == 34
    check caps.sixelCellPxW == 7 and caps.sixelCellPxH == 17
    check caps.retinaNormalized

    # Forced Sixel override keeps 7x17 logical normalization
    var envForce = env
    envForce.graphicsOverrideEnv = "sixel"
    let forced = negotiateTerminalCaps(envForce, parseProbeResponse(raw))
    check forced.tier == gtSixelNative
    check forced.sixelCellPxW == 7 and forced.sixelCellPxH == 17

  test "mosh transport hard-disables all bitmaps and selects Unicode mosaic":
    let env = ProbeEnv(term: "xterm-256color", colorTerm: "truecolor",
                       isTty: true, cols: 80, rows: 24,
                       ancestorHasMosh: true)
    let raw = "\x1b[?62;1;2c"
    let caps = negotiateTerminalCaps(env, parseProbeResponse(raw))
    check caps.transport == ttMosh
    check not caps.sixelConfirmed
    check not caps.kittyDirect
    check not caps.iterm2Native
    check caps.tier == gtUnicodeHalfBlock
    check describeGraphicsCaps(caps).contains("mosh strips pixel escapes")

  test "Anti-spoof guard rejects spoofed ,*:sixel inside tmux on 0x0 or 14x99 geometry":
    # Case A: 0x0 pixel geometry (CSI 16t/14t/TIOCGWINSZ/tmux all 0x0)
    let envZero = ProbeEnv(term: "tmux-256color", colorTerm: "truecolor",
                           tmuxEnv: "/tmp/tmux-1000/default,123,0",
                           isTty: true, cols: 80, rows: 24)
    let spoofDa1 = parseProbeResponse("\x1bP>|tmux 3.8\x1b\\\x1b[?62;4c")
    let capsZero = negotiateTerminalCaps(envZero, spoofDa1)
    check capsZero.muxDepth == 1
    check capsZero.sixelSpoofRejected
    check not capsZero.sixelConfirmed
    check capsZero.tier == gtUnicodeHalfBlock

    # Case B: impossible 14x99 cell aspect ratio (stale mosh signature)
    let spoofRatio = parseProbeResponse("\x1bP>|tmux 3.8\x1b\\\x1b[6;99;14t\x1b[?62;4c")
    let capsRatio = negotiateTerminalCaps(envZero, spoofRatio)
    check capsRatio.sixelSpoofRejected
    check not capsRatio.sixelConfirmed
    check capsRatio.tier == gtUnicodeHalfBlock

  test "Nested 2-hop tmux with valid geometry & DA1 ;4; selects unwrapped SixelNative":
    let env2 = ProbeEnv(term: "tmux-256color", colorTerm: "truecolor",
                        tmuxEnv: "/tmp/tmux-1000/inner,456,0",
                        tmuxClientTermName: "tmux-256color",
                        tmuxClientTermFeatures: "RGB,sixel",
                        tmuxAllowPassthrough: "on",
                        isTty: true, cols: 80, rows: 24,
                        winszXPixel: 640, winszYPixel: 384)
    let probe = parseProbeResponse("\x1bP>|tmux 3.8\x1b\\\x1b[6;16;8t\x1b[?62;4c")
    let caps = negotiateTerminalCaps(env2, probe)
    check caps.muxDepth == 2
    check caps.sixelConfirmed
    check not caps.sixelSpoofRejected
    check caps.tier == gtSixelNative

  test "DEC ?2026 sync output wrapper and DEC ?1004 focus animation throttle":
    let envMux = ProbeEnv(term: "tmux-256color", colorTerm: "truecolor",
                          tmuxEnv: "/tmp/tmux-1000/default,1,0",
                          isTty: true, cols: 80, rows: 24,
                          winszXPixel: 640, winszYPixel: 384)
    let capsSixel = negotiateTerminalCaps(
      envMux, parseProbeResponse("\x1b[6;16;8t\x1b[?2026;2$y\x1b[?62;4c"))
    check capsSixel.syncOutput
    check wrapSyncOutput("FRAME", capsSixel) == "\x1b[?2026hFRAME\x1b[?2026l"

    var ft = initFocusThrottle(capsSixel, focused = true)
    check not shouldPauseAnimation(ft)
    onFocusEvent(ft, false)
    check shouldPauseAnimation(ft)
    check ft.pausedCount == 1
    onFocusEvent(ft, true)
    check not shouldPauseAnimation(ft)
    check ft.resumedCount == 1

    # KittyPlaceholder (U=1) is exempt from cursor-steal throttling!
    var capsKitty = capsSixel
    capsKitty.tier = gtKittyPlaceholder
    var ftKitty = initFocusThrottle(capsKitty, focused = true)
    onFocusEvent(ftKitty, false)
    check not shouldPauseAnimation(ftKitty)

  test "Viewport slicing crops RGBA cleanly across tiers":
    let full = makeRgba(16, 24, proc (x, y: int): array[3, uint8] =
      if y < 12: [255'u8, 0, 0] else: [0'u8, 255, 0])
    let img = Image(bytes: full, format: sfRgba, width: 16, height: 24)
    var caps = TerminalCaps(tier: gtSixelNative, isTty: true,
                            cellPxW: 8, cellPxH: 16,
                            sixelCellPxW: 8, sixelCellPxH: 16)
    let cropped = drawImageForCaps(
      img, caps,
      placement = ImagePlacement(col: 0, row: 0, cols: 2, rows: 1),
      crop = ImageCropRect(x: 0, y: 12, width: 16, height: 12))
    check cropped.contains("\"1;1;16;12")
    let sixelStart = cropped.find("\x1bP9;0q")
    let dec = decodeSquareSixel(cropped[sixelStart .. ^1])
    check dec.h == 12
    check dec.pixels[0] == [0, 255, 0]
