## test_sixel_encoder.nim - the Sixel encoder, read back by a decoder written
## here from the DEC format (VT330/VT340 Programmer Reference, "Sixel
## Graphics"), not by the encoder's own code: a picture is encoded, the escape
## is parsed into pixels, and the pixels are compared with the source.
##
## No mocks: the encoder is called on real pixel buffers and its whole output
## is parsed.

import std/[strutils, unittest]

import nim_termctl/sixel
import nim_termctl/image

type Decoded = object
  width, height: int
  declaredW, declaredH: int
  pixels: seq[array[3, int]]
  registers: int

proc decode(s: string): Decoded =
  ## Parse a complete `DCS q ... ST` into pixels.
  doAssert s.startsWith("\x1bPq"), "no Sixel introducer"
  doAssert s.endsWith("\x1b\\"), "no string terminator"
  let body = s[3 ..< s.len - 2]
  var palette: seq[array[3, int]] = @[]
  var i = 0
  proc num(): int =
    result = 0
    while i < body.len and body[i] in {'0' .. '9'}:
      result = result * 10 + ord(body[i]) - ord('0')
      inc i
  if body[i] == '"':
    inc i
    discard num(); inc i
    discard num(); inc i
    result.declaredW = num(); inc i
    result.declaredH = num()
  result.width = result.declaredW
  result.height = result.declaredH
  result.pixels = newSeq[array[3, int]](result.width * result.height)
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
        doAssert num() == 2, "only RGB registers are written"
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
      let n = num()
      let bits = ord(body[i]) - 63
      for k in 0 ..< n:
        for dy in 0 ..< 6:
          if (bits and (1 shl dy)) != 0:
            let y = band * 6 + dy
            if y < result.height and x + k < result.width:
              result.pixels[y * result.width + x + k] = palette[color]
      x += n
      inc i
    else:
      let bits = ord(c) - 63
      doAssert bits >= 0 and bits < 64, "not a sixel character: " & $ord(c)
      for dy in 0 ..< 6:
        if (bits and (1 shl dy)) != 0:
          let y = band * 6 + dy
          if y < result.height and x < result.width:
            result.pixels[y * result.width + x] = palette[color]
      inc x
      inc i
  result.registers = palette.len

proc picture(w, h: int; f: proc (x, y: int): array[3, int]): seq[byte] =
  result = newSeq[byte](w * h * 4)
  for y in 0 ..< h:
    for x in 0 ..< w:
      let c = f(x, y)
      let i = (y * w + x) * 4
      result[i] = byte(c[0]); result[i + 1] = byte(c[1])
      result[i + 2] = byte(c[2]); result[i + 3] = 255

suite "Sixel: the encoder, read back":

  test "a few colours come back exactly, band by band, the last band short":
    # 7 wide, 13 tall: two full bands and a one-row third, which is where an
    # encoder that assumed whole bands would write outside the picture.
    let colours = [[255, 0, 0], [0, 128, 255], [20, 200, 40], [250, 250, 250]]
    let src = picture(7, 13, proc (x, y: int): array[3, int] =
      colours[(x * 3 + y * 5) mod 4])
    let s = encodeSixel(src, 7, 13)
    check s.contains("\"1;1;7;13")
    let d = decode(s)
    check d.registers == 4
    var exact = 0
    for y in 0 ..< 13:
      for x in 0 ..< 7:
        let want = colours[(x * 3 + y * 5) mod 4]
        let got = d.pixels[y * 7 + x]
        # Registers are percentages: within one percent step of the source.
        if abs(got[0] - want[0]) <= 2 and abs(got[1] - want[1]) <= 2 and
           abs(got[2] - want[2]) <= 2:
          inc exact
    check exact == 7 * 13

  test "a long run is one repeat introducer, and the escape is shorter for it":
    let src = picture(100, 6, proc (x, y: int): array[3, int] = [10, 20, 30])
    let s = encodeSixel(src, 100, 6)
    check s.contains("!100~")
    check s.len < 100
    let d = decode(s)
    check d.pixels[99] == [10, 20, 31]   # 30 -> 12 percent -> 31

  test "more colours than registers: a median-cut palette, dithered":
    # 64x64 with 4096 distinct colours. 256 registers cannot hold them, so
    # each 8x8 block's MEAN must survive: that is what dithering is for.
    let src = picture(64, 64, proc (x, y: int): array[3, int] =
      [x * 4, y * 4, (x + y) * 2])
    let pal = paletteFor(src, 64, 64)
    check pal.reduced
    check pal.colors.len <= DefaultMaxColors
    check pal.colors.len > 200
    let d = decode(encodeSixel(src, 64, 64))
    var worst = 0.0
    for by in 0 ..< 8:
      for bx in 0 ..< 8:
        var s = [0, 0, 0]
        var g = [0, 0, 0]
        for y in by * 8 ..< by * 8 + 8:
          for x in bx * 8 ..< bx * 8 + 8:
            let want = [x * 4, y * 4, (x + y) * 2]
            for k in 0 .. 2:
              s[k] += want[k]
              g[k] += d.pixels[y * 64 + x][k]
        for k in 0 .. 2:
          worst = max(worst, abs(float(s[k] - g[k]) / 64.0))
    checkpoint("worst block-mean error " & $worst)
    check worst < 4.0
    # THE TWIN: a palette that kept every colour is not reduced.
    check not paletteFor(picture(4, 4, proc (x, y: int): array[3, int] =
      [x * 50, y * 50, 0]), 4, 4).reduced

  test "a picture with no extent, or a short buffer, is refused by name":
    var refused = 0
    try:
      discard encodeSixel(newSeq[byte](0), 0, 4)
    except SixelError as e:
      check e.msg.contains("positive extent")
      inc refused
    try:
      discard encodeSixel(newSeq[byte](10), 2, 2)
    except SixelError as e:
      check e.msg.contains("needs 16 bytes")
      inc refused
    check refused == 2

  test "emitSixel draws RGBA and refuses an encoded source":
    let src = picture(3, 3, proc (x, y: int): array[3, int] = [x * 80, y * 80, 7])
    check emitSixel(Image(bytes: src, format: sfRgba, width: 3, height: 3)) ==
      encodeSixel(src, 3, 3)
    var refused = false
    try:
      discard emitSixel(Image(bytes: @[1'u8, 2, 3], format: sfPng))
    except ImageError as e:
      refused = e.msg.contains("decode")
    check refused

proc rgbaOf(w, h: int; f: proc (x, y: int): array[3, int]): seq[byte] =
  picture(w, h, f)

proc registerPercents(s: string): seq[array[3, int]] =
  ## Every `#n;2;r;g;b` register definition in an escape, in order.
  var i = 0
  proc num(): int =
    while i < s.len and s[i] in {'0' .. '9'}:
      result = result * 10 + ord(s[i]) - ord('0')
      inc i
  while i < s.len:
    if s[i] != '#':
      inc i
      continue
    inc i
    discard num()
    if i + 2 < s.len and s[i] == ';' and s[i + 1] == '2' and s[i + 2] == ';':
      i += 3
      let r = num(); inc i
      let g = num(); inc i
      let b = num()
      result.add [r, g, b]

proc rowsEndWithEmptyColumns(s: string): bool =
  ## Whether any sixel row ends with empty columns (`?`, possibly run-length
  ## encoded) right before `$`, `-` or the string terminator.
  let body = s[0 ..< s.len - 2] & "\x00"
  for i in 0 ..< body.len - 1:
    if body[i] == '?' and body[i + 1] in {'$', '-', '\x00'}:
      return true

suite "Sixel: the encoding rules the docs promise":

  test "runs of four or more are one repeat introducer, shorter runs are literal":
    # Row 0 of a 7x1 picture: 3 red columns then 4 blue ones.
    let src = rgbaOf(7, 1, proc (x, y: int): array[3, int] =
      if x < 3: [255, 0, 0] else: [0, 0, 255])
    let s = encodeSixel(src, 7, 1)
    check s.contains("@@@")
    check not s.contains("!3@")
    check s.contains("!4@")
    let n = encodeSixelNative(src, 7, 1)
    check n.contains("@@@")
    check not n.contains("!3@")
    check n.contains("!4@")

  test "trailing empty columns are not written":
    # A colour that only covers the left of a row stops where it stops.
    let src = rgbaOf(9, 6, proc (x, y: int): array[3, int] =
      if x < 2: [255, 255, 255] else: [0, 0, 0])
    check not rowsEndWithEmptyColumns(encodeSixel(src, 9, 6))
    check not rowsEndWithEmptyColumns(encodeSixelNative(src, 9, 6))
    let d = decode(encodeSixel(src, 9, 6))
    check d.pixels[0] == [255, 255, 255]
    check d.pixels[8] == [0, 0, 0]

  test "'-' separates bands: one fewer than the bands, none after the last":
    let src = rgbaOf(3, 13, proc (x, y: int): array[3, int] = [9, 9, 9])
    let s = encodeSixel(src, 3, 13)
    check s.count('-') == 2
    check not s.endsWith("-\x1b\\")
    let n = encodeSixelNative(src, 3, 13)
    check n.count('-') == 2
    check not n.endsWith("-\x1b\\")

  test "maxColors must be 1..1024":
    let src = rgbaOf(2, 2, proc (x, y: int): array[3, int] = [x * 100, y * 100, 0])
    for bad in [0, 1025]:
      var refused = false
      try:
        discard paletteFor(src, 2, 2, bad)
      except SixelError as e:
        refused = e.msg.contains("maxColors")
      check refused
    check paletteFor(src, 2, 2, 1).colors.len == 1
    check paletteFor(src, 2, 2, 1024).colors.len == 4

  test "a picture with exactly maxColors colours keeps them all, undithered":
    let src = rgbaOf(4, 4, proc (x, y: int): array[3, int] =
      [(x mod 2) * 200, (y mod 2) * 200, 0])
    let pal = paletteFor(src, 4, 4, 4)
    check not pal.reduced
    check pal.colors.len == 4

  test "colours that show the same are one register":
    # 0 and 1 are both 0 percent: the terminal cannot tell them apart.
    let src = rgbaOf(2, 1, proc (x, y: int): array[3, int] = [x, 0, 0])
    check paletteFor(src, 2, 1).colors.len == 1

  test "median cut splits at the weighted median: two clusters, two registers":
    # Four greys in two clusters. The median of four equal weights falls
    # between the second and the third, so the registers are the cluster
    # means, 5 and 205 (shown as 5 and 204).
    let greys = [0, 10, 200, 210]
    let src = rgbaOf(4, 1, proc (x, y: int): array[3, int] =
      [greys[x], greys[x], greys[x]])
    let pal = paletteFor(src, 4, 1, 2)
    check pal.reduced
    check pal.colors.len == 2
    if pal.colors.len == 2:
      for k in 0 .. 2:
        check abs(int(pal.colors[0][k]) - 5) <= 2
        check abs(int(pal.colors[1][k]) - 205) <= 2

  test "Floyd-Steinberg: 7/16 of a pixel's error moves its right neighbour":
    # Greys 0, 100 | 110, 255 make two registers, 51 and 181 (midpoint 116).
    # Alone, 110 is nearer 51. After 100 is drawn as 51, 7/16 of its +49
    # error lifts 110 to about 131, which is nearer 181.
    let row = [100, 110, 0, 255]
    let src = rgbaOf(4, 1, proc (x, y: int): array[3, int] =
      [row[x], row[x], row[x]])
    let pal = paletteFor(src, 4, 1, 2)
    check pal.reduced
    let reg = indexed(src, 4, 1, pal)
    check pal.colors[reg[0]][0] < 116
    check pal.colors[reg[1]][0] > 116

  test "a picture that kept every colour is not dithered":
    # 1 shows as 0 and 4 as 5: diffusing that rounding error would turn
    # some of the 1s into 4s.
    let src = rgbaOf(16, 16, proc (x, y: int): array[3, int] =
      if x == 0 and y == 0: [4, 0, 0] else: [1, 0, 0])
    let pal = paletteFor(src, 16, 16)
    check not pal.reduced
    let reg = indexed(src, 16, 16, pal)
    for i in 1 ..< reg.len:
      check reg[i] == reg[1]
    check reg[0] != reg[1]

  test "fast cubes round each channel to the nearest level":
    let grey = rgbaOf(1, 1, proc (x, y: int): array[3, int] = [128, 128, 128])
    # 6 levels: 128 is nearer 60 % (153) than 40 % (102).
    check registerPercents(encodeSixelNative(grey, 1, 1, pmFast666)) ==
      @[[60, 60, 60]]
    let light = rgbaOf(1, 1, proc (x, y: int): array[3, int] = [170, 170, 170])
    # 4 levels: 170 is the 2/3 level, 67 %.
    check registerPercents(encodeSixelNative(light, 1, 1, pmFast444)) ==
      @[[67, 67, 67]]

  test "the 4x4x4 Bayer mode dithers a flat field, the 4x4x4 fast mode does not":
    let flat = rgbaOf(8, 8, proc (x, y: int): array[3, int] = [128, 128, 128])
    check registerPercents(encodeSixelNative(flat, 8, 8, pmFast444)).len == 1
    check registerPercents(encodeSixelNative(flat, 8, 8, pmDither444)).len > 1

  test "strips are whole bands: heights round down to a multiple of 6":
    let src = rgbaOf(4, 40, proc (x, y: int): array[3, int] = [y * 6, 0, 0])
    let strips = encodeSixelStrips(src, 4, 40, stripHeightPx = 20)
    check strips.len == 3
    for st in strips:
      check st.yPx mod 6 == 0
    check strips[0].heightPx == 18
    check strips[1].yPx == 18
    check strips[2].heightPx == 4

  test "a single band over the byte cap is stepped down to the 4x4x4 cube":
    # 200 columns of noise in one band: the 6x6x6 escape is far over 1 KiB.
    let noisy = rgbaOf(200, 6, proc (x, y: int): array[3, int] =
      [(x * 37 + y * 13) mod 256, (x * 19 + y * 53) mod 256,
       (x * 71 + y * 29) mod 256])
    check encodeSixelNative(noisy, 200, 6, pmFast666).len > 1024
    let strips = encodeSixelStrips(noisy, 200, 6, pmFast666,
                                   stripHeightPx = 6, maxStripBytes = 1024)
    check strips.len == 1
    for p in registerPercents(strips[0].payload):
      for v in p:
        check v in [0, 33, 67, 100]

  test "delta strips are placed with 1-based CUP at the anchor":
    let frame = rgbaOf(4, 6, proc (x, y: int): array[3, int] = [1, 2, 3])
    var cache: SixelStripCache
    let d = emitSixelDelta(frame, 4, 6, anchorCol = 0, anchorRow = 0,
                           cellPxH = 6, cache = cache)
    check d.startsWith("\x1b[1;1H\x1bP9;0q")
