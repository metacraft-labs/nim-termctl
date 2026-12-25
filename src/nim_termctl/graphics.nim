## nim_termctl/graphics.nim - 7-tier terminal graphics protocol encoders.
##
## Implements the complete normative graphics ladder from
## `isonim-tui-graphics.md`:
##   * Tier 1: `gtKittyPlaceholder` (Kitty `U=1`, `U+10EEEE` + official 297-entry
##             row/col diacritics + 24-bit FG `image_id`, `z=-1`, `a=f`/`a=a`
##             animation frames & dirty-rect updates, local POSIX shm `t=s` /
##             temp-file `t=t` + remote `t=d` chunked base64 with `o=z` zlib /
##             `f=100` PNG).
##   * Tier 2: `gtKittyDirect` (`C=1`, `q=2`, `z=-1`, `a=d` cleanup).
##   * Tier 3: `gtSixelNative` (delegates to `sixel.nim` `\x1bP9;0q` strip-chunked
##             fast 6x6x6/4x4x4 + optional 4x4 Bayer dither + dirty-band delta).
##   * Tier 4: `gtITerm2Direct` (`OSC 1337` with cell-unit `width`/`height` +
##             2x Retina PNG support).
##   * Tier 5: `gtUnicodeOctant` (Unicode 16.0 Legacy Computing Supplement
##             `U+1CD00..U+1CDE5` + 26 standard block glyphs = all 256 2x4
##             sub-pixel patterns with 24-bit TrueColor FG/BG).
##   * Tier 6: `gtUnicodeSextant` (`U+1FB00..U+1FB3B`, 2x3) &
##             `gtUnicodeHalfBlock` (`▀` U+2580, 1x2, 24-bit TrueColor).
##   * Tier 7: `gtAsciiFallback` (clean box-drawn alt-text card).
##
## Charter §1: value `object`s only, no `ref`, no raw `ptr` in public API.

import std/[base64, os, strutils, tempfiles]

when not defined(windows):
  import std/posix

type
  GraphicsTier* = enum
    gtKittyPlaceholder   ## Tier 1: Kitty U=1 virtual placement + U+10EEEE cells
    gtKittyDirect        ## Tier 2: Kitty direct placement (C=1, q=2, z=-1)
    gtSixelNative        ## Tier 3: Unwrapped P1=9 square-pixel strip-chunked Sixel
    gtITerm2Direct       ## Tier 4: iTerm2 OSC 1337 (cell-unit width/height + PNG)
    gtUnicodeOctant      ## Tier 5: Unicode 16.0 2x4 Octants (TrueColor FG/BG)
    gtUnicodeSextant     ## Tier 6a: Unicode 13.0 2x3 Sextants (TrueColor FG/BG)
    gtUnicodeHalfBlock   ## Tier 6b: Unicode 1x2 Half-Blocks (▀, TrueColor FG/BG)
    gtAsciiFallback      ## Tier 7: Plain ASCII/box-drawn alt-text card

  KittyTransport* = enum
    ktDirect             ## t=d (chunked base64 inline; works over SSH/ET)
    ktTempFile           ## t=t (local temp file containing "tty-graphics-protocol")
    ktSharedMem          ## t=s (local POSIX shared memory object)

  KittyUploadOptions* = object
    imageId*: uint32
    placementId*: uint32
    cols*: int
    rows*: int
    zIndex*: int
    transport*: KittyTransport
    compressZlib*: bool
    usePng*: bool
    passthroughDepth*: int
    quiet*: int
    shmPrefix*: string

  GraphicsError* = object of CatchableError

const
  KittyPlaceholderCodepoint* = 0x10EEEE'u32
  KittyPlaceholderChar* = "\xF4\x8E\xBB\xAE"
  KittyChunkBytes* = 4096

  ## Official 297-entry Kitty row/column combining diacritics table
  ## (`rowcolumn-diacritics.txt`, Unicode 6.0 Mn;230;NSM set).
  KittyRowColDiacritics*: array[297, uint32] = [
    0x0305'u32, 0x030D'u32, 0x030E'u32, 0x0310'u32, 0x0312'u32, 0x033D'u32, 0x033E'u32, 0x033F'u32,
    0x0346'u32, 0x034A'u32, 0x034B'u32, 0x034C'u32, 0x0350'u32, 0x0351'u32, 0x0352'u32, 0x0357'u32,
    0x035B'u32, 0x0363'u32, 0x0364'u32, 0x0365'u32, 0x0366'u32, 0x0367'u32, 0x0368'u32, 0x0369'u32,
    0x036A'u32, 0x036B'u32, 0x036C'u32, 0x036D'u32, 0x036E'u32, 0x036F'u32, 0x0483'u32, 0x0484'u32,
    0x0485'u32, 0x0486'u32, 0x0487'u32, 0x0592'u32, 0x0593'u32, 0x0594'u32, 0x0595'u32, 0x0597'u32,
    0x0598'u32, 0x0599'u32, 0x059C'u32, 0x059D'u32, 0x059E'u32, 0x059F'u32, 0x05A0'u32, 0x05A1'u32,
    0x05A8'u32, 0x05A9'u32, 0x05AB'u32, 0x05AC'u32, 0x05AF'u32, 0x05C4'u32, 0x0610'u32, 0x0611'u32,
    0x0612'u32, 0x0613'u32, 0x0614'u32, 0x0615'u32, 0x0616'u32, 0x0617'u32, 0x0657'u32, 0x0658'u32,
    0x0659'u32, 0x065A'u32, 0x065B'u32, 0x065D'u32, 0x065E'u32, 0x06D6'u32, 0x06D7'u32, 0x06D8'u32,
    0x06D9'u32, 0x06DA'u32, 0x06DB'u32, 0x06DC'u32, 0x06DF'u32, 0x06E0'u32, 0x06E1'u32, 0x06E2'u32,
    0x06E4'u32, 0x06E7'u32, 0x06E8'u32, 0x06EB'u32, 0x06EC'u32, 0x0730'u32, 0x0732'u32, 0x0733'u32,
    0x0735'u32, 0x0736'u32, 0x073A'u32, 0x073D'u32, 0x073F'u32, 0x0740'u32, 0x0741'u32, 0x0743'u32,
    0x0745'u32, 0x0747'u32, 0x0749'u32, 0x074A'u32, 0x07EB'u32, 0x07EC'u32, 0x07ED'u32, 0x07EE'u32,
    0x07EF'u32, 0x07F0'u32, 0x07F1'u32, 0x07F3'u32, 0x0816'u32, 0x0817'u32, 0x0818'u32, 0x0819'u32,
    0x081B'u32, 0x081C'u32, 0x081D'u32, 0x081E'u32, 0x081F'u32, 0x0820'u32, 0x0821'u32, 0x0822'u32,
    0x0823'u32, 0x0825'u32, 0x0826'u32, 0x0827'u32, 0x0829'u32, 0x082A'u32, 0x082B'u32, 0x082C'u32,
    0x082D'u32, 0x0951'u32, 0x0953'u32, 0x0954'u32, 0x0F82'u32, 0x0F83'u32, 0x0F86'u32, 0x0F87'u32,
    0x135D'u32, 0x135E'u32, 0x135F'u32, 0x17DD'u32, 0x193A'u32, 0x1A17'u32, 0x1A75'u32, 0x1A76'u32,
    0x1A77'u32, 0x1A78'u32, 0x1A79'u32, 0x1A7A'u32, 0x1A7B'u32, 0x1A7C'u32, 0x1B6B'u32, 0x1B6D'u32,
    0x1B6E'u32, 0x1B6F'u32, 0x1B70'u32, 0x1B71'u32, 0x1B72'u32, 0x1B73'u32, 0x1CD0'u32, 0x1CD1'u32,
    0x1CD2'u32, 0x1CDA'u32, 0x1CDB'u32, 0x1CE0'u32, 0x1DC0'u32, 0x1DC1'u32, 0x1DC3'u32, 0x1DC4'u32,
    0x1DC5'u32, 0x1DC6'u32, 0x1DC7'u32, 0x1DC8'u32, 0x1DC9'u32, 0x1DCB'u32, 0x1DCC'u32, 0x1DD1'u32,
    0x1DD2'u32, 0x1DD3'u32, 0x1DD4'u32, 0x1DD5'u32, 0x1DD6'u32, 0x1DD7'u32, 0x1DD8'u32, 0x1DD9'u32,
    0x1DDA'u32, 0x1DDB'u32, 0x1DDC'u32, 0x1DDD'u32, 0x1DDE'u32, 0x1DDF'u32, 0x1DE0'u32, 0x1DE1'u32,
    0x1DE2'u32, 0x1DE3'u32, 0x1DE4'u32, 0x1DE5'u32, 0x1DE6'u32, 0x1DFE'u32, 0x20D0'u32, 0x20D1'u32,
    0x20D4'u32, 0x20D5'u32, 0x20D6'u32, 0x20D7'u32, 0x20DB'u32, 0x20DC'u32, 0x20E1'u32, 0x20E7'u32,
    0x20E9'u32, 0x20F0'u32, 0x2CEF'u32, 0x2CF0'u32, 0x2CF1'u32, 0x2DE0'u32, 0x2DE1'u32, 0x2DE2'u32,
    0x2DE3'u32, 0x2DE4'u32, 0x2DE5'u32, 0x2DE6'u32, 0x2DE7'u32, 0x2DE8'u32, 0x2DE9'u32, 0x2DEA'u32,
    0x2DEB'u32, 0x2DEC'u32, 0x2DED'u32, 0x2DEE'u32, 0x2DEF'u32, 0x2DF0'u32, 0x2DF1'u32, 0x2DF2'u32,
    0x2DF3'u32, 0x2DF4'u32, 0x2DF5'u32, 0x2DF6'u32, 0x2DF7'u32, 0x2DF8'u32, 0x2DF9'u32, 0x2DFA'u32,
    0x2DFB'u32, 0x2DFC'u32, 0x2DFD'u32, 0x2DFE'u32, 0x2DFF'u32, 0xA66F'u32, 0xA67C'u32, 0xA67D'u32,
    0xA6F0'u32, 0xA6F1'u32, 0xA8E0'u32, 0xA8E1'u32, 0xA8E2'u32, 0xA8E3'u32, 0xA8E4'u32, 0xA8E5'u32,
    0xA8E6'u32, 0xA8E7'u32, 0xA8E8'u32, 0xA8E9'u32, 0xA8EA'u32, 0xA8EB'u32, 0xA8EC'u32, 0xA8ED'u32,
    0xA8EE'u32, 0xA8EF'u32, 0xA8F0'u32, 0xA8F1'u32, 0xAAB0'u32, 0xAAB2'u32, 0xAAB3'u32, 0xAAB7'u32,
    0xAAB8'u32, 0xAABE'u32, 0xAABF'u32, 0xAAC1'u32, 0xFE20'u32, 0xFE21'u32, 0xFE22'u32, 0xFE23'u32,
    0xFE24'u32, 0xFE25'u32, 0xFE26'u32, 0x10A0F'u32, 0x10A38'u32, 0x1D185'u32, 0x1D186'u32, 0x1D187'u32,
    0x1D188'u32, 0x1D189'u32, 0x1D1AA'u32, 0x1D1AB'u32, 0x1D1AC'u32, 0x1D1AD'u32, 0x1D242'u32, 0x1D243'u32,
    0x1D244'u32
  ]

# ---------------------------------------------------------------------------
# UTF-8 helper (pure Nim, zero OS dependencies)
# ---------------------------------------------------------------------------

func encodeUtf8*(cp: uint32): string =
  ## Encode a Unicode scalar value to UTF-8.
  if cp <= 0x7F'u32:
    result = newString(1)
    result[0] = char(cp)
  elif cp <= 0x7FF'u32:
    result = newString(2)
    result[0] = char(0xC0'u32 or (cp shr 6))
    result[1] = char(0x80'u32 or (cp and 0x3F'u32))
  elif cp <= 0xFFFF'u32:
    result = newString(3)
    result[0] = char(0xE0'u32 or (cp shr 12))
    result[1] = char(0x80'u32 or ((cp shr 6) and 0x3F'u32))
    result[2] = char(0x80'u32 or (cp and 0x3F'u32))
  else:
    result = newString(4)
    result[0] = char(0xF0'u32 or (cp shr 18))
    result[1] = char(0x80'u32 or ((cp shr 12) and 0x3F'u32))
    result[2] = char(0x80'u32 or ((cp shr 6) and 0x3F'u32))
    result[3] = char(0x80'u32 or (cp and 0x3F'u32))

func kittyDiacriticUtf8*(index: int): string =
  ## Return UTF-8 bytes for the Kitty row/col diacritic at `index` (0..296).
  if index < 0 or index >= KittyRowColDiacritics.len:
    return ""
  encodeUtf8(KittyRowColDiacritics[index])

func kittyDiacriticIndex*(cp: uint32): int =
  ## Reverse lookup: return the 0-based index (0..296) of a Kitty diacritic
  ## codepoint, or -1 if `cp` is not in `KittyRowColDiacritics`.
  var lo: int = 0
  var hi: int = int(KittyRowColDiacritics.high)
  while lo <= hi:
    let mid = (lo + hi) shr 1
    let v = KittyRowColDiacritics[mid]
    if v == cp: return mid
    elif v < cp: lo = mid + 1
    else: hi = mid - 1
  -1

# ---------------------------------------------------------------------------
# Multiplexer DCS passthrough wrappers
# ---------------------------------------------------------------------------

proc wrapDcsTmux*(payload: string; depth: int = 1): string =
  ## Wrap `payload` in `depth` layers of `DCS tmux;` passthrough
  ## (`\x1bPtmux;...\x1b\\`), doubling every embedded ESC (`\x1b`) per layer.
  ## `depth <= 0` returns `payload` unchanged.
  result = payload
  for _ in 0 ..< depth:
    var escaped = newStringOfCap(result.len + 32)
    escaped.add "\x1bPtmux;"
    for ch in result:
      if ch == '\x1b':
        escaped.add "\x1b\x1b"
      else:
        escaped.add ch
    escaped.add "\x1b\\"
    result = move(escaped)

proc wrapDcsScreen*(payload: string): string =
  ## Wrap `payload` in a GNU Screen DCS passthrough envelope (`\x1bP...\x1b\\`).
  result = newStringOfCap(payload.len + 16)
  result.add "\x1bP"
  result.add payload
  result.add "\x1b\\"

# ---------------------------------------------------------------------------
# Pure-Nim RFC 1950 Zlib & PNG encoder (for Kitty `o=z`, `f=100`, iTerm2 PNG)
# ---------------------------------------------------------------------------
# Uses RFC 1951 fixed-Huffman LZ77 compression with automatic stored-block
# fallback if incompressible. Zero C library dependencies -> compiles cleanly
# on every platform and memory manager.

proc adler32(data: openArray[byte]): uint32 =
  const modAdler = 65521'u32
  var a = 1'u32
  var b = 0'u32
  for x in data:
    a = (a + uint32(x)) mod modAdler
    b = (b + a) mod modAdler
  (b shl 16) or a

func buildCrc32Table(): array[256, uint32] =
  for n in 0'u32 .. 255'u32:
    var c = n
    for _ in 0 ..< 8:
      if (c and 1'u32) != 0'u32:
        c = 0xEDB88320'u32 xor (c shr 1)
      else:
        c = c shr 1
    result[n] = c

const crc32Table = buildCrc32Table()

func crc32(data: openArray[byte]): uint32 =
  var c = 0xFFFFFFFF'u32
  for x in data:
    c = crc32Table[(c xor uint32(x)) and 0xFF'u32] xor (c shr 8)
  c xor 0xFFFFFFFF'u32

type
  BitWriter = object
    buf: seq[byte]
    bitBuf: uint32
    bitCount: int

proc putBits(w: var BitWriter; val: uint32; count: int) {.inline.} =
  w.bitBuf = w.bitBuf or (val shl w.bitCount)
  w.bitCount += count
  while w.bitCount >= 8:
    w.buf.add byte(w.bitBuf and 0xFF'u32)
    w.bitBuf = w.bitBuf shr 8
    w.bitCount -= 8

proc putBitsRev(w: var BitWriter; code: uint32; count: int) {.inline.} =
  ## Write Huffman code MSB-first (RFC 1951 §3.1.1).
  var rev = 0'u32
  for i in 0 ..< count:
    if ((code shr (count - 1 - i)) and 1'u32) != 0'u32:
      rev = rev or (1'u32 shl i)
  w.putBits(rev, count)

proc flushBits(w: var BitWriter) =
  if w.bitCount > 0:
    w.buf.add byte(w.bitBuf and 0xFF'u32)
    w.bitBuf = 0
    w.bitCount = 0

proc emitFixedLiteral(w: var BitWriter; sym: int) {.inline.} =
  if sym <= 143:
    w.putBitsRev(uint32(0x30 + sym), 8)
  elif sym <= 255:
    w.putBitsRev(uint32(0x190 + (sym - 144)), 9)
  elif sym <= 279:
    w.putBitsRev(uint32(sym - 256), 7)
  else:
    w.putBitsRev(uint32(0xC0 + (sym - 280)), 8)

const
  lenBase: array[29, int] = [
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
  ]
  lenExtra: array[29, int] = [
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
  ]
  distBase: array[30, int] = [
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
    257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289,
    16385, 24577
  ]
  distExtra: array[30, int] = [
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
    7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
  ]

proc emitFixedMatch(w: var BitWriter; length, dist: int) =
  var li = 0
  while li < 28 and length >= lenBase[li + 1]:
    inc li
  w.emitFixedLiteral(257 + li)
  if lenExtra[li] > 0:
    w.putBits(uint32(length - lenBase[li]), lenExtra[li])
  var di = 0
  while di < 29 and dist >= distBase[di + 1]:
    inc di
  w.putBitsRev(uint32(di), 5)
  if distExtra[di] > 0:
    w.putBits(uint32(dist - distBase[di]), distExtra[di])

proc deflateStored(data: openArray[byte]): seq[byte] =
  result = newSeqOfCap[byte](data.len + (data.len div 65535 + 1) * 5 + 8)
  var pos = 0
  while true:
    let chunkLen = min(65535, data.len - pos)
    let isLast = pos + chunkLen >= data.len
    result.add (if isLast: 0x01'u8 else: 0x00'u8)
    let l16 = uint16(chunkLen)
    let nl16 = not l16
    result.add byte(l16 and 0xFF'u16)
    result.add byte(l16 shr 8)
    result.add byte(nl16 and 0xFF'u16)
    result.add byte(nl16 shr 8)
    for i in 0 ..< chunkLen:
      result.add data[pos + i]
    pos += chunkLen
    if isLast: break

proc deflateFixedLz77(data: openArray[byte]): seq[byte] =
  ## Fast single-block RFC 1951 fixed-Huffman LZ77 encoder.
  const hashBits = 13
  const hashSize = 1 shl hashBits
  const hashMask = hashSize - 1
  var head: array[hashSize, int32]
  for i in 0 ..< hashSize:
    head[i] = -1'i32

  func hash3(d: openArray[byte]; p: int): int {.inline.} =
    ((int(d[p]) shl 10) xor (int(d[p + 1]) shl 5) xor int(d[p + 2])) and hashMask

  var w = BitWriter(buf: newSeqOfCap[byte](data.len div 2 + 16))
  w.putBits(1'u32, 1)    # BFINAL = 1
  w.putBits(1'u32, 2)    # BTYPE  = 01 (fixed Huffman)

  var i = 0
  let n = data.len
  while i < n:
    var bestLen = 0
    var bestDist = 0
    if i + 3 <= n:
      let h = hash3(data, i)
      let prev = int(head[h])
      head[h] = int32(i)
      if prev >= 0:
        let dist = i - prev
        if dist >= 1 and dist <= 32768:
          let maxL = min(258, n - i)
          var l = 0
          while l < maxL and data[prev + l] == data[i + l]:
            inc l
          if l >= 3:
            bestLen = l
            bestDist = dist
    if bestLen >= 3:
      w.emitFixedMatch(bestLen, bestDist)
      # Update hash table for skipped positions (up to 8 bytes for speed).
      let stepLimit = min(i + bestLen, n - 2)
      var k = i + 1
      let cap = min(stepLimit, i + 8)
      while k < cap:
        head[hash3(data, k)] = int32(k)
        inc k
      i += bestLen
    else:
      w.emitFixedLiteral(int(data[i]))
      inc i

  w.emitFixedLiteral(256)  # End-of-block symbol
  w.flushBits()
  w.buf

proc encodeZlib*(data: openArray[byte]): seq[byte] =
  ## Compress `data` into a standard RFC 1950 zlib stream (CM=8, CINFO=7).
  let compressed = deflateFixedLz77(data)
  let stored = deflateStored(data)
  let body = if compressed.len < stored.len: compressed else: stored
  result = newSeqOfCap[byte](body.len + 6)
  result.add 0x78'u8
  result.add 0x01'u8
  for b in body:
    result.add b
  let sum = adler32(data)
  result.add byte((sum shr 24) and 0xFF'u32)
  result.add byte((sum shr 16) and 0xFF'u32)
  result.add byte((sum shr 8) and 0xFF'u32)
  result.add byte(sum and 0xFF'u32)

proc putBe32(buf: var seq[byte]; v: uint32) =
  buf.add byte((v shr 24) and 0xFF'u32)
  buf.add byte((v shr 16) and 0xFF'u32)
  buf.add byte((v shr 8) and 0xFF'u32)
  buf.add byte(v and 0xFF'u32)

proc addPngChunk(buf: var seq[byte]; tag: string; payload: openArray[byte]) =
  buf.putBe32(uint32(payload.len))
  var crcInput = newSeqOfCap[byte](4 + payload.len)
  for ch in tag:
    crcInput.add byte(ch)
  for b in payload:
    crcInput.add b
  for b in crcInput:
    buf.add b
  buf.putBe32(crc32(crcInput))

proc encodePngRgba*(rgba: openArray[byte]; width, height: int): seq[byte] =
  ## Encode an RGBA8888 buffer into a lossless 32-bit RGBA PNG image.
  if width <= 0 or height <= 0:
    raise newException(GraphicsError,
      "encodePngRgba: positive dimensions required, got " & $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(GraphicsError,
      "encodePngRgba: buffer length mismatch")
  # PNG signature
  result = @[0x89'u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
  # IHDR (13 bytes): width, height, bitDepth=8, colorType=6 (RGBA), 0, 0, 0
  var ihdr = newSeqOfCap[byte](13)
  ihdr.putBe32(uint32(width))
  ihdr.putBe32(uint32(height))
  ihdr.add 8'u8   # bit depth
  ihdr.add 6'u8   # RGBA
  ihdr.add 0'u8   # compression
  ihdr.add 0'u8   # filter
  ihdr.add 0'u8   # interlace
  result.addPngChunk("IHDR", ihdr)
  # Filtered scanlines: Sub filter (1) or None (0); None + LZ77 is clean & fast.
  let stride = width * 4
  var raw = newSeqOfCap[byte]((stride + 1) * height)
  for y in 0 ..< height:
    raw.add 0'u8  # filter type 0 (None)
    let rowStart = y * stride
    for x in 0 ..< stride:
      raw.add rgba[rowStart + x]
  let zdata = encodeZlib(raw)
  result.addPngChunk("IDAT", zdata)
  result.addPngChunk("IEND", newSeq[byte](0))

# ---------------------------------------------------------------------------
# Local POSIX Shared Memory (`t=s`) & Temp File (`t=t`) upload helpers
# ---------------------------------------------------------------------------

var gUploadSeq {.threadvar.}: uint64

when not defined(windows):
  proc cShmOpen(name: cstring; oflag: cint; mode: Mode): cint
    {.importc: "shm_open", header: "<sys/mman.h>".}
  proc cShmUnlink(name: cstring): cint
    {.importc: "shm_unlink", header: "<sys/mman.h>".}
  proc cFtruncate(fd: cint; length: Off): cint
    {.importc: "ftruncate", header: "<unistd.h>".}

  proc createKittyShmObject*(payload: openArray[byte];
                             prefix: string = "/isonim-gfx"): string =
    ## Create a POSIX shared memory object populated with `payload` for Kitty
    ## `t=s` zero-copy upload. Returns the shm name (e.g. `/isonim-gfx-...`),
    ## or "" if POSIX shm is unavailable (e.g. sandboxed `/dev/shm`).
    if payload.len == 0:
      return ""
    inc gUploadSeq
    let pfx = if prefix.len > 0 and prefix[0] == '/': prefix
              elif prefix.len > 0: "/" & prefix
              else: "/isonim-gfx"
    let name = pfx & "-" & $getpid() & "-" & $gUploadSeq
    let fd = cShmOpen(cstring(name), O_CREAT or O_EXCL or O_RDWR, Mode(0o600))
    if fd < 0:
      return ""
    if cFtruncate(fd, Off(payload.len)) != 0:
      discard close(fd)
      discard cShmUnlink(cstring(name))
      return ""
    let mapped = mmap(nil, payload.len, PROT_READ or PROT_WRITE, MAP_SHARED, fd, 0)
    if mapped == MAP_FAILED:
      discard close(fd)
      discard cShmUnlink(cstring(name))
      return ""
    copyMem(mapped, unsafeAddr payload[0], payload.len)
    discard munmap(mapped, payload.len)
    discard close(fd)
    name

  proc unlinkKittyShmObject*(name: string) =
    ## Remove a previously created POSIX shared memory object (used by tests
    ## or cleanup when no terminal consumes it).
    if name.len > 0:
      discard cShmUnlink(cstring(name))

  proc testPosixShmAvailable*(): bool =
    ## Quick probe verifying `/dev/shm` allows creating and unlinking a 1-byte
    ## shared memory object (catches container/sandbox isolation).
    let probe = [byte(0)]
    let name = createKittyShmObject(probe, "/isonim-shm-probe")
    if name.len == 0:
      return false
    unlinkKittyShmObject(name)
    true
else:
  proc createKittyShmObject*(payload: openArray[byte];
                             prefix: string = "/isonim-gfx"): string = ""
  proc unlinkKittyShmObject*(name: string) = discard
  proc testPosixShmAvailable*(): bool = false

proc createKittyTempFile*(payload: openArray[byte]): string =
  ## Create a temporary file whose path contains `tty-graphics-protocol` so
  ## Kitty automatically unlinks it after reading (`t=t`). The file is created
  ## exclusively, and on POSIX only its owner can read it. Returns "" on error,
  ## and leaves no file then.
  if payload.len == 0:
    return ""
  var f: File
  var path = ""
  try:
    (f, path) = createTempFile("tty-graphics-protocol-isonim-", ".bin")
  except CatchableError:
    return ""
  var complete = false
  try:
    complete = f.writeBuffer(unsafeAddr payload[0], payload.len) == payload.len
  except CatchableError:
    discard
  # Closing writes what is still buffered, and neither `flushFile` nor `close`
  # reports a failure to do so: the size of the closed file tells.
  f.close()
  try:
    complete = complete and getFileSize(path) == payload.len
  except CatchableError:
    complete = false
  if complete:
    return path
  discard tryRemoveFile(path)
  ""

# ---------------------------------------------------------------------------
# Tier 1 & Tier 2: Kitty Graphics Protocol (`KittyPlaceholder` & `KittyDirect`)
# ---------------------------------------------------------------------------

proc emitKittyChunkedPayload(firstCtrl: string; payloadBytes: openArray[byte];
                             passthroughDepth: int): string =
  let b64 = base64.encode(payloadBytes)
  var buf = newStringOfCap(b64.len + 128)
  if b64.len == 0:
    buf.add "\x1b_G"
    buf.add firstCtrl
    buf.add ";\x1b\\"
  else:
    var pos = 0
    let total = b64.len
    while pos < total:
      let chunkEnd = min(pos + KittyChunkBytes, total)
      let isFirst = pos == 0
      let isLast = chunkEnd >= total
      let m = if isLast: 0 else: 1
      buf.add "\x1b_G"
      if isFirst:
        buf.add firstCtrl
        buf.add ",m="
        buf.add $m
      else:
        buf.add "m="
        buf.add $m
      buf.add ";"
      buf.add b64[pos ..< chunkEnd]
      buf.add "\x1b\\"
      pos = chunkEnd
  if passthroughDepth > 0:
    wrapDcsTmux(buf, passthroughDepth)
  else:
    buf

proc defaultKittyUploadOptions*(imageId: uint32; cols, rows: int): KittyUploadOptions =
  KittyUploadOptions(
    imageId: max(1'u32, imageId),
    placementId: 0'u32,
    cols: cols,
    rows: rows,
    zIndex: -1,
    transport: ktDirect,
    compressZlib: false,
    usePng: false,
    passthroughDepth: 0,
    quiet: 2,
    shmPrefix: "/isonim-gfx"
  )

proc emitKittyUploadCore(rgba: openArray[byte]; width, height: int;
                         action: string; virtualPlaceholder: bool;
                         noCursorMove: bool; opts: KittyUploadOptions;
                         extraCtrl: string = ""): string =
  if width <= 0 or height <= 0:
    raise newException(GraphicsError,
      "kitty: positive dimensions required, got " & $width & "x" & $height)
  if rgba.len != width * height * 4:
    raise newException(GraphicsError,
      "kitty: RGBA length mismatch")

  var wireData: seq[byte]
  var fmtCode = 32
  var compressedFlag = false
  if opts.usePng:
    wireData = encodePngRgba(rgba, width, height)
    fmtCode = 100
  elif opts.compressZlib:
    wireData = encodeZlib(rgba)
    fmtCode = 32
    compressedFlag = true
  else:
    wireData = @rgba
    fmtCode = 32

  var ctrl = "a=" & action
  if virtualPlaceholder:
    ctrl.add ",U=1"
  if noCursorMove:
    ctrl.add ",C=1"
  if opts.quiet > 0:
    ctrl.add ",q=" & $opts.quiet
  if opts.imageId != 0'u32:
    ctrl.add ",i=" & $opts.imageId
  if opts.placementId != 0'u32:
    ctrl.add ",p=" & $opts.placementId
  ctrl.add ",f=" & $fmtCode
  if fmtCode != 100:
    ctrl.add ",s=" & $width & ",v=" & $height
  if compressedFlag:
    ctrl.add ",o=z"
  if opts.cols > 0:
    ctrl.add ",c=" & $opts.cols
  if opts.rows > 0:
    ctrl.add ",r=" & $opts.rows
  if opts.zIndex != 0 and action == "T":
    ctrl.add ",z=" & $opts.zIndex
  if extraCtrl.len > 0:
    ctrl.add "," & extraCtrl

  # Local zero-copy transport (`t=s` shm or `t=t` temp file) when requested.
  if opts.transport == ktSharedMem:
    let shmName = createKittyShmObject(wireData, opts.shmPrefix)
    if shmName.len > 0:
      ctrl.add ",t=s,S=" & $wireData.len
      let seqStr = "\x1b_G" & ctrl & ";" & base64.encode(shmName) & "\x1b\\"
      return if opts.passthroughDepth > 0: wrapDcsTmux(seqStr, opts.passthroughDepth)
             else: seqStr
  if opts.transport in {ktTempFile, ktSharedMem}:
    # If shm failed and caller asked for shm, degrade to temp file before direct.
    if opts.transport == ktTempFile or opts.transport == ktSharedMem:
      let tmpPath = createKittyTempFile(wireData)
      if tmpPath.len > 0:
        ctrl.add ",t=t,S=" & $wireData.len
        let seqStr = "\x1b_G" & ctrl & ";" & base64.encode(tmpPath) & "\x1b\\"
        return if opts.passthroughDepth > 0: wrapDcsTmux(seqStr, opts.passthroughDepth)
               else: seqStr

  ctrl.add ",t=d"
  emitKittyChunkedPayload(ctrl, wireData, opts.passthroughDepth)

proc emitKittyPlaceholderUpload*(rgba: openArray[byte]; width, height: int;
                                 opts: KittyUploadOptions): string =
  ## Tier 1 upload: emits `a=T,U=1,q=2,i=<id>,c=<cols>,r=<rows>,z=-1,...`
  ## using `t=s` (POSIX shm), `t=t` (temp file), or `t=d` (4096B base64 chunks
  ## with optional `o=z` zlib or `f=100` PNG), optionally wrapped in `DCS tmux;`.
  emitKittyUploadCore(rgba, width, height, "T", virtualPlaceholder = true,
                      noCursorMove = false, opts = opts)

proc kittyImageIdFgSeq*(imageId: uint32): string =
  ## Encode Kitty placeholder `image_id` into foreground color SGR:
  ## 256-color index for IDs <= 255, or 24-bit TrueColor `CSI 38;2;R;G;B m`.
  let id24 = imageId and 0x00FFFFFF'u32
  if id24 <= 255'u32:
    "\x1b[38;5;" & $id24 & "m"
  else:
    let r = (id24 shr 16) and 0xFF'u32
    let g = (id24 shr 8) and 0xFF'u32
    let b = id24 and 0xFF'u32
    "\x1b[38;2;" & $r & ";" & $g & ";" & $b & "m"

proc kittyPlacementIdUnderlineSeq*(placementId: uint32): string =
  ## Encode optional Kitty `placement_id` into underline color (`CSI 58`).
  if placementId == 0'u32:
    return ""
  let id24 = placementId and 0x00FFFFFF'u32
  if id24 <= 255'u32:
    "\x1b[58;5;" & $id24 & "m"
  else:
    let r = (id24 shr 16) and 0xFF'u32
    let g = (id24 shr 8) and 0xFF'u32
    let b = id24 and 0xFF'u32
    "\x1b[58;2;" & $r & ";" & $g & ";" & $b & "m"

proc emitKittyPlaceholderCell*(imageId: uint32; row, col: int;
                               placementId: uint32 = 0'u32): string =
  ## Build a single `U+10EEEE` + row/col diacritic (+ optional 3rd MSB diacritic)
  ## cell string with FG color encoding `imageId` (and optional underline color
  ## encoding `placementId`).
  result = kittyImageIdFgSeq(imageId)
  if placementId != 0'u32:
    result.add kittyPlacementIdUnderlineSeq(placementId)
  result.add KittyPlaceholderChar
  result.add kittyDiacriticUtf8(row)
  result.add kittyDiacriticUtf8(col)
  let msb = int((imageId shr 24) and 0xFF'u32)
  if msb > 0:
    result.add kittyDiacriticUtf8(msb)

proc emitKittyPlaceholderGrid*(imageId: uint32; cols, rows: int;
                               anchorCol: int = -1; anchorRow: int = -1;
                               placementId: uint32 = 0'u32;
                               compactCols: bool = false): string =
  ## Emit a `cols x rows` grid of `U+10EEEE` Unicode placeholder cells.
  ## When `anchorCol >= 0 and anchorRow >= 0`, each row is positioned via `CUP`.
  if cols <= 0 or rows <= 0:
    return ""
  let msb = int((imageId shr 24) and 0xFF'u32)
  let msbDia = if msb > 0: kittyDiacriticUtf8(msb) else: ""
  let fgSeq = kittyImageIdFgSeq(imageId)
  let ulSeq = kittyPlacementIdUnderlineSeq(placementId)
  result = newStringOfCap(rows * (cols * 10 + 24))
  for r in 0 ..< rows:
    if anchorCol >= 0 and anchorRow >= 0:
      result.add "\x1b["
      result.add $(anchorRow + r + 1)
      result.add ";"
      result.add $(anchorCol + 1)
      result.add "H"
    elif r > 0:
      result.add '\n'
    result.add fgSeq
    if ulSeq.len > 0:
      result.add ulSeq
    let rowDia = kittyDiacriticUtf8(r)
    for c in 0 ..< cols:
      result.add KittyPlaceholderChar
      if not compactCols or c == 0:
        result.add rowDia
        result.add kittyDiacriticUtf8(c)
        if msbDia.len > 0:
          result.add msbDia
    result.add "\x1b[39m"
    if ulSeq.len > 0:
      result.add "\x1b[59m"

proc emitKittyAnimFrame*(rgba: openArray[byte]; width, height: int;
                         imageId: uint32; frameNum: int = 1;
                         destX: int = 0; destY: int = 0;
                         replacePixels: bool = true;
                         transport: KittyTransport = ktDirect;
                         compressZlib: bool = false;
                         passthroughDepth: int = 0): string =
  ## Tier 1 in-place animation / dirty-rect update (`a=f`): updates pixels on
  ## `imageId` without moving the cursor or re-emitting placeholder cells.
  var opts = defaultKittyUploadOptions(imageId, 0, 0)
  opts.zIndex = 0
  opts.transport = transport
  opts.compressZlib = compressZlib
  opts.passthroughDepth = passthroughDepth
  var extra = "r=" & $max(1, frameNum)
  if destX > 0:
    extra.add ",x=" & $destX
  if destY > 0:
    extra.add ",y=" & $destY
  if replacePixels:
    extra.add ",X=1"
  emitKittyUploadCore(rgba, width, height, "f", virtualPlaceholder = false,
                      noCursorMove = false, opts = opts, extraCtrl = extra)

proc emitKittyAnimControl*(imageId: uint32; frameNum: int = 1;
                           state: int = 3; gapMs: int = 0;
                           passthroughDepth: int = 0): string =
  ## Kitty animation control (`a=a`): select/play/stop frame on `imageId`.
  ## `state`: 1=stop, 2=loading, 3=normal run.
  var ctrl = "a=a,q=2,i=" & $imageId & ",r=" & $max(1, frameNum) &
             ",s=" & $state
  if gapMs > 0:
    ctrl.add ",z=" & $gapMs
  let seqStr = "\x1b_G" & ctrl & ";\x1b\\"
  if passthroughDepth > 0: wrapDcsTmux(seqStr, passthroughDepth)
  else: seqStr

proc emitKittyDirect*(rgba: openArray[byte]; width, height: int;
                      imageId: uint32; cols, rows: int;
                      anchorCol: int = -1; anchorRow: int = -1;
                      zIndex: int = -1;
                      transport: KittyTransport = ktDirect;
                      usePng: bool = false;
                      compressZlib: bool = false;
                      passthroughDepth: int = 0): string =
  ## Tier 2 direct Kitty placement (`a=T,C=1,q=2,z=-1`). Does NOT move cursor.
  var opts = defaultKittyUploadOptions(imageId, cols, rows)
  opts.zIndex = zIndex
  opts.transport = transport
  opts.usePng = usePng
  opts.compressZlib = compressZlib
  opts.passthroughDepth = passthroughDepth
  var prefix = ""
  if anchorCol >= 0 and anchorRow >= 0:
    prefix = "\x1b[" & $(anchorRow + 1) & ";" & $(anchorCol + 1) & "H"
  prefix & emitKittyUploadCore(rgba, width, height, "T",
                               virtualPlaceholder = false,
                               noCursorMove = true, opts = opts)

proc emitKittyDelete*(imageId: uint32; passthroughDepth: int = 0): string =
  ## Kitty delete-by-ID (`a=d,d=i,i=<id>,q=2`).
  let seqStr = "\x1b_Ga=d,d=i,i=" & $imageId & ",q=2\x1b\\"
  if passthroughDepth > 0: wrapDcsTmux(seqStr, passthroughDepth)
  else: seqStr

proc emitKittyDeleteAll*(passthroughDepth: int = 0): string =
  ## Kitty delete all placements (`a=d,d=a,q=2`).
  let seqStr = "\x1b_Ga=d,d=a,q=2\x1b\\"
  if passthroughDepth > 0: wrapDcsTmux(seqStr, passthroughDepth)
  else: seqStr

# ---------------------------------------------------------------------------
# Tier 4: iTerm2 Inline Images (`OSC 1337`) with cell units + 2x Retina PNG
# ---------------------------------------------------------------------------

proc emitITerm2Png*(pngBytes: openArray[byte]; cols, rows: int;
                    preserveAspectRatio: bool = false;
                    anchorCol: int = -1; anchorRow: int = -1;
                    passthroughDepth: int = 0): string =
  ## Emit an iTerm2 `OSC 1337` inline image with explicit cell-unit `width`
  ## and `height` so 2x Retina PNG payloads render at full HiDPI sharpness.
  let b64 = base64.encode(pngBytes)
  var body = "\x1b]1337;File=inline=1;size=" & $pngBytes.len
  if cols > 0:
    body.add ";width=" & $cols
  if rows > 0:
    body.add ";height=" & $rows
  body.add ";preserveAspectRatio=" & (if preserveAspectRatio: "1" else: "0")
  body.add ":" & b64 & "\x07"
  if passthroughDepth > 0:
    body = wrapDcsTmux(body, passthroughDepth)
  if anchorCol >= 0 and anchorRow >= 0:
    return "\x1b[" & $(anchorRow + 1) & ";" & $(anchorCol + 1) & "H" & body
  body

proc emitITerm2Rgba*(rgba: openArray[byte]; width, height: int;
                     cols, rows: int;
                     preserveAspectRatio: bool = false;
                     anchorCol: int = -1; anchorRow: int = -1;
                     passthroughDepth: int = 0): string =
  ## Encode an RGBA8888 buffer (e.g. 2x Retina physical pixels) to PNG and
  ## emit an iTerm2 `OSC 1337` escape sized to `(cols, rows)` cell units.
  let png = encodePngRgba(rgba, width, height)
  emitITerm2Png(png, cols, rows, preserveAspectRatio,
                anchorCol, anchorRow, passthroughDepth)

# ---------------------------------------------------------------------------
# Tier 5: Unicode 16.0 Octants (`U+1CD00..U+1CDE5` + 26 legacy blocks)
# ---------------------------------------------------------------------------
# Bit layout for 2x4 sub-pixel cell:
#   row 0: bit 0 (0x01) | bit 1 (0x02)
#   row 1: bit 2 (0x04) | bit 3 (0x08)
#   row 2: bit 4 (0x10) | bit 5 (0x20)
#   row 3: bit 6 (0x40) | bit 7 (0x80)
# 26 bitmasks map to pre-existing Unicode blocks/quadrants/halves/quarters;
# the remaining 230 bitmasks map sequentially to U+1CD00..U+1CDE5.

func buildOctantTable(): array[256, uint32] =
  var nextCp = 0x1CD00'u32
  for mask in 0 .. 255:
    let cp = case mask
      of 0x00: 0x0020'u32   # SPACE
      of 0x01: 0x1CEA8'u32  # LEFT HALF UPPER ONE QUARTER BLOCK
      of 0x02: 0x1CEAB'u32  # RIGHT HALF UPPER ONE QUARTER BLOCK
      of 0x03: 0x1FB82'u32  # UPPER ONE QUARTER BLOCK
      of 0x05: 0x2598'u32   # QUADRANT UPPER LEFT
      of 0x0A: 0x259D'u32   # QUADRANT UPPER RIGHT
      of 0x0F: 0x2580'u32   # UPPER HALF BLOCK
      of 0x14: 0x1FBE6'u32  # MIDDLE LEFT ONE QUARTER BLOCK
      of 0x28: 0x1FBE7'u32  # MIDDLE RIGHT ONE QUARTER BLOCK
      of 0x3F: 0x1FB85'u32  # UPPER THREE QUARTERS BLOCK
      of 0x40: 0x1CEA3'u32  # LEFT HALF LOWER ONE QUARTER BLOCK
      of 0x50: 0x2596'u32   # QUADRANT LOWER LEFT
      of 0x55: 0x258C'u32   # LEFT HALF BLOCK
      of 0x5A: 0x259E'u32   # QUADRANT UPPER RIGHT AND LOWER LEFT
      of 0x5F: 0x259B'u32   # QUADRANT UPPER LEFT AND UPPER RIGHT AND LOWER LEFT
      of 0x80: 0x1CEA0'u32  # RIGHT HALF LOWER ONE QUARTER BLOCK
      of 0xA0: 0x2597'u32   # QUADRANT LOWER RIGHT
      of 0xA5: 0x259A'u32   # QUADRANT UPPER LEFT AND LOWER RIGHT
      of 0xAA: 0x2590'u32   # RIGHT HALF BLOCK
      of 0xAF: 0x259C'u32   # QUADRANT UPPER LEFT AND UPPER RIGHT AND LOWER RIGHT
      of 0xC0: 0x2582'u32   # LOWER ONE QUARTER BLOCK
      of 0xF0: 0x2584'u32   # LOWER HALF BLOCK
      of 0xF5: 0x2599'u32   # QUADRANT UPPER LEFT AND LOWER LEFT AND LOWER RIGHT
      of 0xFA: 0x259F'u32   # QUADRANT UPPER RIGHT AND LOWER LEFT AND LOWER RIGHT
      of 0xFC: 0x2586'u32   # LOWER THREE QUARTERS BLOCK
      of 0xFF: 0x2588'u32   # FULL BLOCK
      else:
        let c = nextCp
        inc nextCp
        c
    result[mask] = cp

const OctantCodepoints* = buildOctantTable()

func octantCodepoint*(mask: uint8): uint32 {.inline.} =
  ## Return the Unicode 16.0 codepoint for the 8-bit 2x4 octant bitmask.
  OctantCodepoints[int(mask)]

func octantUtf8*(mask: uint8): string =
  ## Return UTF-8 bytes for the Unicode 16.0 2x4 octant glyph.
  encodeUtf8(OctantCodepoints[int(mask)])

# ---------------------------------------------------------------------------
# Tier 6a: Unicode 13.0 Sextants (`U+1FB00..U+1FB3B` + 4 legacy blocks)
# ---------------------------------------------------------------------------
# Bit layout for 2x3 sub-pixel cell:
#   row 0: bit 0 (0x01) | bit 1 (0x02)
#   row 1: bit 2 (0x04) | bit 3 (0x08)
#   row 2: bit 4 (0x10) | bit 5 (0x20)

func buildSextantTable(): array[64, uint32] =
  var nextCp = 0x1FB00'u32
  for mask in 0 .. 63:
    let cp = case mask
      of 0x00: 0x0020'u32  # SPACE
      of 0x15: 0x258C'u32  # LEFT HALF BLOCK
      of 0x2A: 0x2590'u32  # RIGHT HALF BLOCK
      of 0x3F: 0x2588'u32  # FULL BLOCK
      else:
        let c = nextCp
        inc nextCp
        c
    result[mask] = cp

const SextantCodepoints* = buildSextantTable()

func sextantCodepoint*(mask: uint8): uint32 {.inline.} =
  ## Return the Unicode 13.0 codepoint for the 6-bit 2x3 sextant bitmask.
  SextantCodepoints[int(mask and 0x3F'u8)]

func sextantUtf8*(mask: uint8): string =
  ## Return UTF-8 bytes for the Unicode 13.0 2x3 sextant glyph.
  encodeUtf8(SextantCodepoints[int(mask and 0x3F'u8)])

# ---------------------------------------------------------------------------
# Sub-pixel sampling & 2-color mosaic partitioner (Octant / Sextant / HalfBlock)
# ---------------------------------------------------------------------------

proc sampleBoxRgb(rgba: openArray[byte]; width, height: int;
                  x0, y0, x1, y1: int): array[3, uint8] {.inline.} =
  let sx0 = clamp(x0, 0, width - 1)
  let sy0 = clamp(y0, 0, height - 1)
  let sx1 = max(sx0 + 1, clamp(x1, sx0 + 1, width))
  let sy1 = max(sy0 + 1, clamp(y1, sy0 + 1, height))
  var rSum, gSum, bSum, count = 0
  for y in sy0 ..< sy1:
    let rowBase = y * width * 4
    for x in sx0 ..< sx1:
      let p = rowBase + x * 4
      rSum += int(rgba[p])
      gSum += int(rgba[p + 1])
      bSum += int(rgba[p + 2])
      inc count
  if count <= 0:
    return [0'u8, 0'u8, 0'u8]
  [uint8(rSum div count), uint8(gSum div count), uint8(bSum div count)]

proc partitionSamples(samples: openArray[array[3, uint8]]):
    tuple[mask: uint8, fg: array[3, uint8], bg: array[3, uint8]] =
  ## Split N sub-pixel RGB samples into 2 optimal clusters (FG = set bits,
  ## BG = clear bits) along the channel with widest range, then refine 1 pass
  ## by Euclidean distance to cluster means.
  var lo = [255, 255, 255]
  var hi = [0, 0, 0]
  for s in samples:
    for ch in 0 .. 2:
      if int(s[ch]) < lo[ch]: lo[ch] = int(s[ch])
      if int(s[ch]) > hi[ch]: hi[ch] = int(s[ch])
  var bestCh = 0
  var bestSpread = hi[0] - lo[0]
  for ch in 1 .. 2:
    if hi[ch] - lo[ch] > bestSpread:
      bestSpread = hi[ch] - lo[ch]
      bestCh = ch

  if bestSpread == 0:
    return (0xFF'u8, samples[0], samples[0])

  let pivot = (lo[bestCh] + hi[bestCh]) div 2
  var mask = 0'u8
  var fgSum = [0, 0, 0]
  var bgSum = [0, 0, 0]
  var fgN = 0
  var bgN = 0
  for i, s in samples:
    if int(s[bestCh]) > pivot:
      mask = mask or (1'u8 shl i)
      for ch in 0 .. 2: fgSum[ch] += int(s[ch])
      inc fgN
    else:
      for ch in 0 .. 2: bgSum[ch] += int(s[ch])
      inc bgN

  if fgN == 0:
    let c = [uint8(bgSum[0] div bgN), uint8(bgSum[1] div bgN),
             uint8(bgSum[2] div bgN)]
    return (0'u8, c, c)
  if bgN == 0:
    let c = [uint8(fgSum[0] div fgN), uint8(fgSum[1] div fgN),
             uint8(fgSum[2] div fgN)]
    return (uint8((1 shl samples.len) - 1), c, c)

  var fg = [uint8(fgSum[0] div fgN), uint8(fgSum[1] div fgN),
            uint8(fgSum[2] div fgN)]
  var bg = [uint8(bgSum[0] div bgN), uint8(bgSum[1] div bgN),
            uint8(bgSum[2] div bgN)]

  # One Lloyd refinement pass improves diagonal & multi-hue edges noticeably.
  var mask2 = 0'u8
  fgSum = [0, 0, 0]
  bgSum = [0, 0, 0]
  fgN = 0
  bgN = 0
  for i, s in samples:
    let df = (int(s[0]) - int(fg[0])) * (int(s[0]) - int(fg[0])) +
             (int(s[1]) - int(fg[1])) * (int(s[1]) - int(fg[1])) +
             (int(s[2]) - int(fg[2])) * (int(s[2]) - int(fg[2]))
    let db = (int(s[0]) - int(bg[0])) * (int(s[0]) - int(bg[0])) +
             (int(s[1]) - int(bg[1])) * (int(s[1]) - int(bg[1])) +
             (int(s[2]) - int(bg[2])) * (int(s[2]) - int(bg[2]))
    if df <= db:
      mask2 = mask2 or (1'u8 shl i)
      for ch in 0 .. 2: fgSum[ch] += int(s[ch])
      inc fgN
    else:
      for ch in 0 .. 2: bgSum[ch] += int(s[ch])
      inc bgN
  if fgN > 0 and bgN > 0:
    fg = [uint8(fgSum[0] div fgN), uint8(fgSum[1] div fgN),
          uint8(fgSum[2] div fgN)]
    bg = [uint8(bgSum[0] div bgN), uint8(bgSum[1] div bgN),
          uint8(bgSum[2] div bgN)]
    return (mask2, fg, bg)
  (mask, fg, bg)

proc emitMosaicGrid(rgba: openArray[byte]; width, height: int;
                    cols, rows: int; subW, subH: int;
                    anchorCol, anchorRow: int;
                    glyphFn: proc (mask: uint8): string {.noSideEffect.}): string =
  if width <= 0 or height <= 0 or cols <= 0 or rows <= 0:
    return ""
  if rgba.len != width * height * 4:
    raise newException(GraphicsError, "mosaic: RGBA length mismatch")
  let totalSubW = cols * subW
  let totalSubH = rows * subH
  result = newStringOfCap(rows * cols * 24)
  var samples = newSeq[array[3, uint8]](subW * subH)

  for r in 0 ..< rows:
    if anchorCol >= 0 and anchorRow >= 0:
      result.add "\x1b["
      result.add $(anchorRow + r + 1)
      result.add ";"
      result.add $(anchorCol + 1)
      result.add "H"
    elif r > 0:
      result.add "\x1b[0m\n"
    var havePrev = false
    var prevFg = [0'u8, 0'u8, 0'u8]
    var prevBg = [0'u8, 0'u8, 0'u8]
    for c in 0 ..< cols:
      var si = 0
      for sy in 0 ..< subH:
        let py0 = ((r * subH + sy) * height) div totalSubH
        let py1 = ((r * subH + sy + 1) * height) div totalSubH
        for sx in 0 ..< subW:
          let px0 = ((c * subW + sx) * width) div totalSubW
          let px1 = ((c * subW + sx + 1) * width) div totalSubW
          samples[si] = sampleBoxRgb(rgba, width, height, px0, py0, px1, py1)
          inc si
      let (mask, fg, bg) = partitionSamples(samples)
      if not havePrev or fg != prevFg:
        result.add "\x1b[38;2;"
        result.add $fg[0]
        result.add ';'
        result.add $fg[1]
        result.add ';'
        result.add $fg[2]
        result.add 'm'
        prevFg = fg
      if not havePrev or bg != prevBg:
        result.add "\x1b[48;2;"
        result.add $bg[0]
        result.add ';'
        result.add $bg[1]
        result.add ';'
        result.add $bg[2]
        result.add 'm'
        prevBg = bg
      havePrev = true
      result.add glyphFn(mask)
  result.add "\x1b[0m"

proc emitUnicodeOctant*(rgba: openArray[byte]; width, height: int;
                        cols, rows: int;
                        anchorCol: int = -1; anchorRow: int = -1): string =
  ## Tier 5: Unicode 16.0 Octants (`U+1CD00..U+1CDE5` + 26 legacy blocks),
  ## 2x4 sub-pixels per character cell with 24-bit TrueColor FG/BG.
  emitMosaicGrid(rgba, width, height, cols, rows, 2, 4,
                 anchorCol, anchorRow, octantUtf8)

proc emitUnicodeSextant*(rgba: openArray[byte]; width, height: int;
                         cols, rows: int;
                         anchorCol: int = -1; anchorRow: int = -1): string =
  ## Tier 6a: Unicode 13.0 Sextants (`U+1FB00..U+1FB3B` + 4 legacy blocks),
  ## 2x3 sub-pixels per character cell with 24-bit TrueColor FG/BG.
  emitMosaicGrid(rgba, width, height, cols, rows, 2, 3,
                 anchorCol, anchorRow, sextantUtf8)

proc emitUnicodeHalfBlock*(rgba: openArray[byte]; width, height: int;
                           cols, rows: int;
                           anchorCol: int = -1; anchorRow: int = -1): string =
  ## Tier 6b: Universal guaranteed-render Unicode Half-Blocks (`▀` U+2580),
  ## 1x2 sub-pixels per character cell with 24-bit TrueColor FG (top) and
  ## BG (bottom). Works on 100% of TrueColor terminals, mosh, and nested tmux.
  if width <= 0 or height <= 0 or cols <= 0 or rows <= 0:
    return ""
  if rgba.len != width * height * 4:
    raise newException(GraphicsError, "halfblock: RGBA length mismatch")
  let totalSubH = rows * 2
  result = newStringOfCap(rows * cols * 24)
  for r in 0 ..< rows:
    if anchorCol >= 0 and anchorRow >= 0:
      result.add "\x1b["
      result.add $(anchorRow + r + 1)
      result.add ";"
      result.add $(anchorCol + 1)
      result.add "H"
    elif r > 0:
      result.add "\x1b[0m\n"
    var havePrev = false
    var prevFg = [0'u8, 0'u8, 0'u8]
    var prevBg = [0'u8, 0'u8, 0'u8]
    let py0Top = (r * 2 * height) div totalSubH
    let py1Top = ((r * 2 + 1) * height) div totalSubH
    let py0Bot = py1Top
    let py1Bot = ((r * 2 + 2) * height) div totalSubH
    for c in 0 ..< cols:
      let px0 = (c * width) div cols
      let px1 = ((c + 1) * width) div cols
      let topC = sampleBoxRgb(rgba, width, height, px0, py0Top, px1, py1Top)
      let botC = sampleBoxRgb(rgba, width, height, px0, py0Bot, px1, py1Bot)
      if not havePrev or topC != prevFg:
        result.add "\x1b[38;2;"
        result.add $topC[0]
        result.add ';'
        result.add $topC[1]
        result.add ';'
        result.add $topC[2]
        result.add 'm'
        prevFg = topC
      if not havePrev or botC != prevBg:
        result.add "\x1b[48;2;"
        result.add $botC[0]
        result.add ';'
        result.add $botC[1]
        result.add ';'
        result.add $botC[2]
        result.add 'm'
        prevBg = botC
      havePrev = true
      result.add "\xE2\x96\x80"  # U+2580 UPPER HALF BLOCK ▀
  result.add "\x1b[0m"

# ---------------------------------------------------------------------------
# Tier 7: ASCII / Box-Drawn Alt-Text Fallback
# ---------------------------------------------------------------------------

proc emitAsciiFallback*(cols, rows: int; label: string = "";
                        srcWidth: int = 0; srcHeight: int = 0;
                        anchorCol: int = -1; anchorRow: int = -1): string =
  ## Tier 7: Clean ASCII box-drawn alt-text card for `NO_COLOR`, `TERM=dumb`,
  ## non-TTY pipes, or 16-color consoles.
  let w = max(1, cols)
  let h = max(1, rows)
  var text = if label.len > 0: label else: "image"
  if srcWidth > 0 and srcHeight > 0:
    text.add " " & $srcWidth & "x" & $srcHeight
  else:
    text.add " " & $w & "x" & $h

  proc fitLine(innerW: int; s: string): string =
    if innerW <= 0: return ""
    if s.len >= innerW: return s[0 ..< innerW]
    let padLeft = (innerW - s.len) div 2
    let padRight = innerW - s.len - padLeft
    repeat(' ', padLeft) & s & repeat(' ', padRight)

  result = ""
  for r in 0 ..< h:
    if anchorCol >= 0 and anchorRow >= 0:
      result.add "\x1b["
      result.add $(anchorRow + r + 1)
      result.add ";"
      result.add $(anchorCol + 1)
      result.add "H"
    elif r > 0:
      result.add '\n'
    if h == 1:
      let bracketed = "[" & text & "]"
      result.add fitLine(w, bracketed)
    elif w <= 2:
      result.add repeat('#', w)
    elif r == 0 or r == h - 1:
      result.add '+' & repeat('-', w - 2) & '+'
    elif r == h div 2:
      result.add '|' & fitLine(w - 2, text) & '|'
    else:
      result.add '|' & repeat(' ', w - 2) & '|'
