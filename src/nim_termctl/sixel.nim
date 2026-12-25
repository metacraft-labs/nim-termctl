## nim_termctl/sixel.nim - a Sixel encoder for RGBA pixels.
##
## Sixel (DEC VT340, xterm `-ti vt340`, mlterm, foot, WezTerm, Windows
## Terminal, ...) draws a picture from a palette of at most a few hundred
## colour registers, six pixel rows ("a band") at a time. This module turns
## an RGBA8888 buffer into the complete escape - `DCS q`, the raster
## attributes, the palette, the bands, `ST` - in four steps:
##
##   1. **Palette.** A picture with at most `maxColors` distinct colours keeps
##      every one of them. One with more is reduced by MEDIAN CUT: the colour
##      box with the widest channel range is split at the median of that
##      channel until there are `maxColors` boxes, and each box's mean is a
##      register.
##   2. **Registers are percentages.** Sixel's `#n;2;r;g;b` takes 0-100 per
##      channel, so a register cannot hold every 8-bit value. The palette is
##      rounded to what the terminal will SHOW (`showable`) before any pixel is
##      mapped to it, so the error that is diffused is the error on screen.
##   3. **Dithering.** With a reduced palette each pixel is mapped to its
##      nearest register and the difference is spread Floyd-Steinberg
##      (7/16 right, 3/16 below-left, 5/16 below, 1/16 below-right). A picture
##      that kept every colour is not dithered: its only error is the
##      percentage rounding, which is below one step of any register.
##   4. **Bands.** For each band, each register used in it is written as a
##      row of sixel characters (`?` + the six-bit column mask) with `!n`
##      run-length compression, `$` back to the band's start, and `-` to the
##      next band.
##
## Pure Nim over values: no I/O, no `std/os`, so a caller compiled for the
## JavaScript backend can use it too.

import std/[algorithm, math, sequtils, strutils, tables]

type
  SixelError* = object of CatchableError

  SixelPalette* = object
    ## The colour registers, as the 8-bit colours the terminal shows for them.
    colors*: seq[array[3, uint8]]
    reduced*: bool
      ## Whether the picture had more colours than registers (median cut and
      ## dithering applied).

  SixelPaletteMode* = enum
    ## Quantization strategy for native Sixel emission (`encodeSixelNative` /
    ## `encodeSixelStrips`).
    pmFast666     ## Zero-dither 6x6x6 (216-color) cube: default for UI/text.
    pmFast444     ## Zero-dither 4x4x4 (64-color) cube: compact/low-bandwidth.
    pmDither666   ## 4x4 Bayer ordered dither onto 6x6x6 cube (photos).
    pmDither444   ## 4x4 Bayer ordered dither onto 4x4x4 cube (photos).
    pmMedianCut   ## Median-cut + Floyd-Steinberg (legacy high-cost path).

  SixelStrip* = object
    ## One horizontal strip of a multi-DCS Sixel frame.
    yPx*: int          ## Top pixel row in the source image: the top of a cell.
    heightPx*: int     ## Pixel height of this strip.
    rowOffset*: int    ## Cell row offset from anchorRow (yPx div cellPxH).
    hash*: uint64      ## FNV-1a content hash of raw RGBA strip bytes.
    payload*: string   ## Complete unwrapped `\x1bP9;0q...\x1b\\` sequence, or
                       ## `\x1bP9;1q...` for one that continues a cell.

  SixelStripCache* = object
    ## Per-strip content-hash state for dirty-band delta Sixel updates.
    stripHashes*: seq[uint64]
    width*: int
    height*: int
    stripHeightPx*: int
    cellPxH*: int
    mode*: SixelPaletteMode

const
  DefaultMaxColors* = 256
    ## xterm's and most emulators' register count.
  SixelIntroducer* = "\x1bPq"
  SixelSquareIntroducer* = "\x1bP9;0q"
    ## P1=9 selects explicit 1:1 square pixel aspect ratio (mandatory for
    ## iTerm2 and DEC-strict decoders to avoid legacy 2:1 vertical stretch).
  SixelContinuedIntroducer* = "\x1bP9;1q"
    ## The same with P2=1: pixels the picture does not set stay as they are.
  SixelTerminator* = "\x1b\\"
  SixelDefaultStripHeight* = 120
    ## Default strip height in pixels (20 sixel bands, multiple of 6).
  SixelMaxStripBytes* = 256 * 1024
    ## Target per-DCS ceiling (256 KiB), safely below tmux's 1 MiB input cap.

func toPercent(v: uint8): int = (int(v) * 100 + 127) div 255
func fromPercent(p: int): uint8 = uint8((p * 255 + 50) div 100)

func showable*(c: array[3, uint8]): array[3, uint8] =
  ## The colour a register defined from `c` shows: each channel through the
  ## 0-100 percentage Sixel registers are written in.
  [fromPercent(toPercent(c[0])), fromPercent(toPercent(c[1])),
   fromPercent(toPercent(c[2]))]

func pixel(rgba: openArray[byte]; i: int): array[3, uint8] =
  [uint8(rgba[i * 4]), uint8(rgba[i * 4 + 1]), uint8(rgba[i * 4 + 2])]

func key(c: array[3, uint8]): int = int(c[0]) shl 16 or int(c[1]) shl 8 or int(c[2])

proc medianCut(colors: seq[array[3, uint8]]; counts: seq[int];
               maxColors: int): seq[array[3, uint8]] =
  ## Split the box with the widest channel range at that channel's weighted
  ## median until there are `maxColors` boxes; each box's weighted mean is a
  ## register.
  type Box = seq[int]   # indices into `colors`
  var boxes: seq[Box] = @[toSeq(0 ..< colors.len)]
  proc spread(b: Box): (int, int) =
    var best = -1
    var bestCh = 0
    for ch in 0 .. 2:
      var lo = 255
      var hi = 0
      for i in b:
        lo = min(lo, int(colors[i][ch]))
        hi = max(hi, int(colors[i][ch]))
      if hi - lo > best:
        best = hi - lo
        bestCh = ch
    (best, bestCh)
  while boxes.len < maxColors:
    var pick = -1
    var pickSpread = 0
    var pickCh = 0
    for bi, b in boxes:
      if b.len < 2: continue
      let (s, ch) = spread(b)
      if s > pickSpread:
        pickSpread = s
        pick = bi
        pickCh = ch
    if pick < 0:
      break
    var b = boxes[pick]
    let ch = pickCh
    b.sort(proc (x, y: int): int = cmp(colors[x][ch], colors[y][ch]))
    var total = 0
    for i in b: total += counts[i]
    var acc = 0
    var cut = 1
    for j, i in b:
      acc += counts[i]
      if acc * 2 >= total:
        cut = max(1, min(b.len - 1, j + 1))
        break
    boxes[pick] = b[0 ..< cut]
    boxes.add b[cut .. ^1]
  for b in boxes:
    var s = [0, 0, 0]
    var n = 0
    for i in b:
      for ch in 0 .. 2:
        s[ch] += int(colors[i][ch]) * counts[i]
      n += counts[i]
    result.add [uint8(s[0] div n), uint8(s[1] div n), uint8(s[2] div n)]

proc paletteFor*(rgba: openArray[byte]; width, height: int;
                 maxColors = DefaultMaxColors): SixelPalette =
  ## The registers for a picture: every distinct colour when there are at
  ## most `maxColors`, else a median cut. Rounded to what is shown.
  if maxColors < 1 or maxColors > 1024:
    raise newException(SixelError, "sixel: maxColors must be 1..1024, got " &
      $maxColors)
  var index = initTable[int, int]()
  var colors: seq[array[3, uint8]] = @[]
  var counts: seq[int] = @[]
  for i in 0 ..< width * height:
    let c = pixel(rgba, i)
    let k = key(c)
    let at = index.getOrDefault(k, -1)
    if at < 0:
      index[k] = colors.len
      colors.add c
      counts.add 1
    else:
      inc counts[at]
  var chosen =
    if colors.len <= maxColors: colors
    else: medianCut(colors, counts, maxColors)
  result.reduced = colors.len > maxColors
  var seen = initTable[int, bool]()
  for c in chosen:
    let s = showable(c)
    if not seen.hasKey(key(s)):
      seen[key(s)] = true
      result.colors.add s

func nearest(p: SixelPalette; r, g, b: float): int =
  var best = Inf
  for i, c in p.colors:
    let dr = r - float(c[0])
    let dg = g - float(c[1])
    let db = b - float(c[2])
    let d = dr * dr + dg * dg + db * db
    if d < best:
      best = d
      result = i

proc indexed*(rgba: openArray[byte]; width, height: int;
              palette: SixelPalette): seq[int] =
  ## Each pixel's register. Floyd-Steinberg diffused when the palette was
  ## reduced; the nearest register otherwise.
  result = newSeq[int](width * height)
  if not palette.reduced:
    var memo = initTable[int, int]()
    for i in 0 ..< width * height:
      let c = pixel(rgba, i)
      let k = key(c)
      var at = memo.getOrDefault(k, -1)
      if at < 0:
        at = nearest(palette, float(c[0]), float(c[1]), float(c[2]))
        memo[k] = at
      result[i] = at
    return
  var err = newSeq[array[3, float]](width * height)
  for y in 0 ..< height:
    for x in 0 ..< width:
      let i = y * width + x
      let c = pixel(rgba, i)
      let r = clamp(float(c[0]) + err[i][0], 0.0, 255.0)
      let g = clamp(float(c[1]) + err[i][1], 0.0, 255.0)
      let b = clamp(float(c[2]) + err[i][2], 0.0, 255.0)
      let at = nearest(palette, r, g, b)
      result[i] = at
      let shown = palette.colors[at]
      let e = [r - float(shown[0]), g - float(shown[1]), b - float(shown[2])]
      for (dx, dy, w) in [(1, 0, 7.0 / 16.0), (-1, 1, 3.0 / 16.0),
                          (0, 1, 5.0 / 16.0), (1, 1, 1.0 / 16.0)]:
        let tx = x + dx
        let ty = y + dy
        if tx < 0 or tx >= width or ty >= height:
          continue
        let j = ty * width + tx
        for k in 0 .. 2:
          err[j][k] += e[k] * w

proc addRun(s: var string; ch: char; n: int) =
  if n <= 0: return
  if n >= 4:
    s.add '!'
    s.add $n
    s.add ch
  else:
    for _ in 0 ..< n: s.add ch

proc encodeSixel*(rgba: openArray[byte]; width, height: int;
                  maxColors = DefaultMaxColors): string =
  ## The complete Sixel escape for an RGBA8888 picture, row-major with no
  ## padding. Alpha is ignored: every pixel is painted.
  if width <= 0 or height <= 0:
    raise newException(SixelError, "sixel: a picture needs a positive extent, got " &
      $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(SixelError, "sixel: " & $width & "x" & $height &
      " needs " & $(width * height * 4) & " bytes, got " & $rgba.len)
  let palette = paletteFor(rgba, width, height, maxColors)
  let reg = indexed(rgba, width, height, palette)
  result = SixelIntroducer
  result.add "\"1;1;" & $width & ";" & $height
  for i, c in palette.colors:
    result.add "#" & $i & ";2;" & $toPercent(c[0]) & ";" & $toPercent(c[1]) &
               ";" & $toPercent(c[2])
  var used = newSeq[bool](palette.colors.len)
  var bits = newSeq[int](width)
  let bands = (height + 5) div 6
  for band in 0 ..< bands:
    let y0 = band * 6
    for i in 0 ..< used.len: used[i] = false
    for y in y0 ..< min(height, y0 + 6):
      for x in 0 ..< width:
        used[reg[y * width + x]] = true
    var first = true
    for color in 0 ..< used.len:
      if not used[color]: continue
      for x in 0 ..< width:
        var m = 0
        for dy in 0 ..< 6:
          let y = y0 + dy
          if y < height and reg[y * width + x] == color:
            m = m or (1 shl dy)
        bits[x] = m
      if not first:
        result.add '$'
      first = false
      result.add "#" & $color
      var x = 0
      # Trailing empty columns are not written: `$` returns to the band's
      # start whatever was drawn.
      var last = width - 1
      while last >= 0 and bits[last] == 0: dec last
      while x <= last:
        var n = 1
        while x + n <= last and bits[x + n] == bits[x]: inc n
        result.addRun(char(63 + bits[x]), n)
        x += n
    if band < bands - 1:
      result.add '-'
  result.add SixelTerminator

# ---------------------------------------------------------------------------
# Fast 6x6x6 & 4x4x4 native Sixel (P1=9 square pixels, zero-dither default,
# optional 4x4 Bayer ordered dither, horizontal strip chunking, dirty-band
# content-hash delta updates).
# ---------------------------------------------------------------------------

const
  bayer4x4: array[4, array[4, int]] = [
    [ 0,  8,  2, 10],
    [12,  4, 14,  6],
    [ 3, 11,  1,  9],
    [15,  7, 13,  5]
  ]
  cube6Pct: array[6, int] = [0, 20, 40, 60, 80, 100]
  cube4Pct: array[4, int] = [0, 33, 67, 100]

func quantizeChannelFast(v: uint8; levels: int): int {.inline.} =
  # Nearest level in 0 ..< levels: floor((v * (levels - 1) + 127) / 255).
  (int(v) * (levels - 1) + 127) div 255

func quantizeChannelBayer(v: uint8; x, y, levels: int): int {.inline.} =
  # 4x4 Bayer ordered dither scaled to one quantization step (255 / (levels-1)).
  let step = 255 div (levels - 1)
  let threshold = ((bayer4x4[y and 3][x and 3] * 2 - 15) * step) div 32
  let adjusted = clamp(int(v) + threshold, 0, 255)
  (adjusted * (levels - 1) + 127) div 255

func fnv1a64*(data: openArray[byte]; startIdx, byteLen: int): uint64 =
  ## FNV-1a 64-bit hash over a slice of bytes. Used for per-strip delta
  ## detection and frame content caching.
  result = 14695981039346656037'u64
  let stop = min(data.len, startIdx + byteLen)
  for i in max(0, startIdx) ..< stop:
    result = (result xor uint64(data[i])) * 1099511628211'u64

proc cropRgba*(rgba: openArray[byte]; srcW, srcH, cropX, cropY, cropW,
               cropH: int): seq[byte] =
  ## Extract a clamped rectangular sub-region from an RGBA8888 buffer.
  ## Returns an empty seq if the intersection is empty.
  if srcW <= 0 or srcH <= 0 or cropW <= 0 or cropH <= 0:
    return @[]
  if rgba.len < srcW * srcH * 4:
    raise newException(SixelError, "cropRgba: buffer smaller than srcW*srcH*4")
  let x0 = max(0, cropX)
  let y0 = max(0, cropY)
  let x1 = min(srcW, cropX + cropW)
  let y1 = min(srcH, cropY + cropH)
  if x1 <= x0 or y1 <= y0:
    return @[]
  let outW = x1 - x0
  let outH = y1 - y0
  result = newSeq[byte](outW * outH * 4)
  for row in 0 ..< outH:
    let srcOff = ((y0 + row) * srcW + x0) * 4
    let dstOff = row * outW * 4
    for i in 0 ..< outW * 4:
      result[dstOff + i] = rgba[srcOff + i]

proc encodeSixelNativeSlice(rgba: openArray[byte]; width, totalHeight: int;
                            yStart, stripH: int;
                            mode: SixelPaletteMode): string =
  ## Encode `stripH` pixel rows starting at `yStart` with `SixelSquareIntroducer`
  ## (`\x1bP9;0q"1;1;W;H`). Defines ONLY colors actually present in the strip,
  ## trims trailing zero columns, and uses `!Nch` RLE for runs >= 4.
  if mode == pmMedianCut:
    let sliceBytes = cropRgba(rgba, width, totalHeight, 0, yStart, width, stripH)
    let legacy = encodeSixel(sliceBytes, width, stripH, DefaultMaxColors)
    return SixelSquareIntroducer & legacy[SixelIntroducer.len .. ^1]

  let levels = if mode in {pmFast444, pmDither444}: 4 else: 6
  let useBayer = mode in {pmDither666, pmDither444}
  let cubeSize = levels * levels * levels  # 64 or 216

  var reg = newSeq[uint8](width * stripH)
  var cubeToReg: array[216, int16]
  for i in 0 ..< cubeSize:
    cubeToReg[i] = -1'i16
  var regToCube: array[216, int16]
  var regCount = 0

  for ly in 0 ..< stripH:
    let gy = yStart + ly
    let rowBase = gy * width * 4
    let dstBase = ly * width
    for x in 0 ..< width:
      let p = rowBase + x * 4
      let r = rgba[p]
      let g = rgba[p + 1]
      let b = rgba[p + 2]
      let ri = if useBayer: quantizeChannelBayer(r, x, gy, levels)
               else: quantizeChannelFast(r, levels)
      let gi = if useBayer: quantizeChannelBayer(g, x, gy, levels)
               else: quantizeChannelFast(g, levels)
      let bi = if useBayer: quantizeChannelBayer(b, x, gy, levels)
               else: quantizeChannelFast(b, levels)
      let cidx = (ri * levels + gi) * levels + bi
      var cid = cubeToReg[cidx]
      if cid < 0:
        cid = int16(regCount)
        cubeToReg[cidx] = cid
        regToCube[regCount] = int16(cidx)
        inc regCount
      reg[dstBase + x] = uint8(cid)

  result = newStringOfCap(width * stripH div 2 + regCount * 16 + 32)
  result.add SixelSquareIntroducer
  result.add "\"1;1;"
  result.add $width
  result.add ";"
  result.add $stripH

  for cid in 0 ..< regCount:
    let cidx = int(regToCube[cid])
    let bi = cidx mod levels
    let gi = (cidx div levels) mod levels
    let ri = cidx div (levels * levels)
    let rp = if levels == 6: cube6Pct[ri] else: cube4Pct[ri]
    let gp = if levels == 6: cube6Pct[gi] else: cube4Pct[gi]
    let bp = if levels == 6: cube6Pct[bi] else: cube4Pct[bi]
    result.add '#'
    result.add $cid
    result.add ";2;"
    result.add $rp
    result.add ';'
    result.add $gp
    result.add ';'
    result.add $bp

  var used = newSeq[bool](regCount)
  var bits = newSeq[int](width)
  let bands = (stripH + 5) div 6
  for band in 0 ..< bands:
    let y0 = band * 6
    let yEnd = min(stripH, y0 + 6)
    for i in 0 ..< regCount:
      used[i] = false
    for ly in y0 ..< yEnd:
      let base = ly * width
      for x in 0 ..< width:
        used[int(reg[base + x])] = true
    var first = true
    for cid in 0 ..< regCount:
      if not used[cid]:
        continue
      var last = -1
      for x in 0 ..< width:
        var m = 0
        for dy in 0 ..< (yEnd - y0):
          if int(reg[(y0 + dy) * width + x]) == cid:
            m = m or (1 shl dy)
        bits[x] = m
        if m != 0:
          last = x
      if last < 0:
        continue
      if not first:
        result.add '$'
      first = false
      result.add '#'
      result.add $cid
      var x = 0
      while x <= last:
        let cur = bits[x]
        var n = 1
        while x + n <= last and bits[x + n] == cur:
          inc n
        result.addRun(char(63 + cur), n)
        x += n
    if band < bands - 1:
      result.add '-'
  result.add SixelTerminator

proc encodeSixelNative*(rgba: openArray[byte]; width, height: int;
                        mode: SixelPaletteMode = pmFast666): string =
  ## Encode an RGBA8888 buffer into a spec-compliant unwrapped Sixel escape
  ## with square-pixel header `\x1bP9;0q"1;1;W;H`, zero-dither fast cube
  ## quantization (`pmFast666` default), used-only palette registers,
  ## trailing-zero trimming, and `!Nch` RLE.
  if width <= 0 or height <= 0:
    raise newException(SixelError,
      "sixel: a picture needs a positive extent, got " & $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(SixelError, "sixel: " & $width & "x" & $height &
      " needs " & $(width * height * 4) & " bytes, got " & $rgba.len)
  encodeSixelNativeSlice(rgba, width, height, 0, height, mode)

proc alignStripHeight(stripHeightPx: int): int {.inline.} =
  let h = max(6, stripHeightPx)
  # Round down to a multiple of 6 pixels (1 sixel band = 6 rows).
  max(6, (h div 6) * 6)

proc stripHeightFor(stripHeightPx, cellPxH: int): int =
  ## The strip height to use: whole sixel bands and whole cells, so that a
  ## strip ends where the next one can start. `stripHeightPx` rounded down to a
  ## multiple of both, or the smallest multiple if that is taller.
  let both = lcm(6, cellPxH)
  max(both, (alignStripHeight(stripHeightPx) div both) * both)

proc continuedInCell(payload: string; width, above, h: int): string =
  ## `payload`, a strip of `h` rows, as the continuation of a cell: drawn from
  ## the top of the cell with the first `above` rows (whole bands) left as
  ## they are.
  let shape = "\"1;1;" & $width & ";"
  let head = SixelSquareIntroducer & shape & $h
  doAssert payload.startsWith(head)
  SixelContinuedIntroducer & shape & $(above + h) & repeat('-', above div 6) &
    payload[head.len .. ^1]

proc emitStripSubRange(rgba: openArray[byte]; width, height: int;
                       y0, h: int; curMode: SixelPaletteMode;
                       capBytes, effCellH: int;
                       outStrips: var seq[SixelStrip]) =
  ## Append the strips for the `h` rows from `y0`, which is the top of a cell:
  ## the cursor that places a strip can go nowhere else.
  template add(rows: int; bytes: string) =
    outStrips.add SixelStrip(
      yPx: y0,
      heightPx: rows,
      rowOffset: y0 div effCellH,
      hash: fnv1a64(rgba, y0 * width * 4, rows * width * 4),
      payload: bytes
    )
  let payload = encodeSixelNativeSlice(rgba, width, height, y0, h, curMode)
  if payload.len <= capBytes:
    add(h, payload)
    return
  if h > effCellH:
    let cells = (h + effCellH - 1) div effCellH
    let firstH = (cells div 2) * effCellH
    emitStripSubRange(rgba, width, height, y0, firstH, curMode,
                      capBytes, effCellH, outStrips)
    emitStripSubRange(rgba, width, height, y0 + firstH, h - firstH, curMode,
                      capBytes, effCellH, outStrips)
    return
  # One row of cells is over the limit: a strip for each of its bands, each
  # drawn from the top of the cell.
  var above = 0
  while above < h:
    let rows = min(6, h - above)
    var band = encodeSixelNativeSlice(rgba, width, height, y0 + above, rows,
                                      curMode)
    # What the continuation adds: the empty bands, and a taller height.
    if band.len + above div 6 + 8 > capBytes and curMode != pmFast444:
      band = encodeSixelNativeSlice(rgba, width, height, y0 + above, rows,
                                    pmFast444)
    if above > 0:
      band = continuedInCell(band, width, above, rows)
    add(above + rows, band)
    above += rows

proc encodeSixelStrips*(rgba: openArray[byte]; width, height: int;
                        mode: SixelPaletteMode = pmFast666;
                        stripHeightPx: int = SixelDefaultStripHeight;
                        maxStripBytes: int = SixelMaxStripBytes;
                        cellPxH: int = 16): seq[SixelStrip] =
  ## Split a frame into horizontal Sixel strips to keep each DCS sequence within
  ## `maxStripBytes` (default 256 KiB, safely under tmux's 1 MiB input buffer
  ## cap). A strip over it is subdivided down to 6px bands (and stepped to 4x4x4
  ## if needed). A band is the smallest strip: that of a very wide picture can
  ## exceed a small limit.
  ##
  ## Every strip starts at the top of a cell of `cellPxH` pixels, `rowOffset`
  ## cells below the anchor. Its height is a multiple of `lcm(6, cellPxH)`:
  ## `stripHeightPx` rounded down to one, or the smallest if that is taller.
  ## A single row of cells over the limit becomes several strips at the same
  ## `rowOffset`, to be written in order: each leaves the rows above its own as
  ## they are (`SixelContinuedIntroducer`).
  if width <= 0 or height <= 0:
    raise newException(SixelError,
      "sixel: a picture needs a positive extent, got " & $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(SixelError, "sixel: " & $width & "x" & $height &
      " needs " & $(width * height * 4) & " bytes, got " & $rgba.len)
  let effCellH = max(1, cellPxH)
  let baseH = stripHeightFor(stripHeightPx, effCellH)
  let capBytes = max(1024, maxStripBytes)

  var y = 0
  while y < height:
    let h = min(baseH, height - y)
    emitStripSubRange(rgba, width, height, y, h, mode, capBytes, effCellH, result)
    y += h

proc reset*(cache: var SixelStripCache) =
  ## Clear cached strip hashes so the next `emitSixelDelta` repaints every strip.
  cache.stripHashes.setLen(0)
  cache.width = 0
  cache.height = 0
  cache.stripHeightPx = 0
  cache.cellPxH = 0

proc emitSixelDelta*(rgba: openArray[byte]; width, height: int;
                     anchorCol, anchorRow: int;
                     cellPxH: int;
                     cache: var SixelStripCache;
                     mode: SixelPaletteMode = pmFast666;
                     stripHeightPx: int = SixelDefaultStripHeight;
                     maxStripBytes: int = SixelMaxStripBytes): string =
  ## Emit ONLY horizontal Sixel strips whose RGBA content hash changed since
  ## the previous frame stored in `cache`. Each emitted strip is positioned via
  ## explicit 1-based `CUP` (`\x1b[<row+1>;<col+1>H`) followed by an unwrapped
  ## `\x1bP9;0q...\x1b\\` sequence (`\x1bP9;1q...` for one that continues a cell).
  ##
  ## Every strip starts at the top of a cell; see `encodeSixelStrips` for its
  ## height and for a row of cells that needs more than one strip.
  if width <= 0 or height <= 0:
    raise newException(SixelError,
      "sixel: a picture needs a positive extent, got " & $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(SixelError, "sixel: " & $width & "x" & $height &
      " needs " & $(width * height * 4) & " bytes, got " & $rgba.len)

  let effCellH = max(1, cellPxH)
  let alignedH = stripHeightFor(stripHeightPx, effCellH)
  let capBytes = max(1024, maxStripBytes)
  let geometryChanged = cache.width != width or cache.height != height or
                        cache.stripHeightPx != alignedH or
                        cache.cellPxH != effCellH or cache.mode != mode

  # Fast-path: compute per-strip hashes BEFORE encoding unchanged strips!
  var stripCount = (height + alignedH - 1) div alignedH
  if geometryChanged or cache.stripHashes.len != stripCount:
    cache.stripHashes = newSeq[uint64](stripCount)
    for i in 0 ..< stripCount:
      cache.stripHashes[i] = 0'u64
    cache.width = width
    cache.height = height
    cache.stripHeightPx = alignedH
    cache.cellPxH = effCellH
    cache.mode = mode

  result = ""
  var idx = 0
  var y = 0
  while y < height:
    let h = min(alignedH, height - y)
    let hash = fnv1a64(rgba, y * width * 4, h * width * 4)
    if geometryChanged or cache.stripHashes[idx] != hash:
      cache.stripHashes[idx] = hash
      var subStrips: seq[SixelStrip]
      emitStripSubRange(rgba, width, height, y, h, mode, capBytes, effCellH,
                        subStrips)
      for s in subStrips:
        let targetRow = anchorRow + s.rowOffset
        result.add "\x1b["
        result.add $(targetRow + 1)
        result.add ";"
        result.add $(anchorCol + 1)
        result.add "H"
        result.add s.payload
    y += h
    inc idx
