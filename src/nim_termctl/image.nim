## nim_termctl/image.nim - terminal image emission.
##
## Capability detection + protocol dispatch, and the encoders: Kitty graphics
## and iTerm2 (PNG passthrough) and Sixel (RGBA pixels, `nim_termctl/sixel`).
##
## What ships now:
##   * `Image` value `object` with raw bytes + format tag.
##   * `ImagePlacement` for absolute / inline placement.
##   * `ImageProtocols` capability-detection result.
##   * `detectImageSupport()` capability detection via env-var heuristics
##     (TERM_PROGRAM, KITTY_WINDOW_ID, LC_TERMINAL).
##   * `drawImage` and `drawImageInline` raise `NotImplementedDefer` so
##     callers compiling against the stable API surface get a clear
##     deferred-feature error rather than silent missing output.

import std/[os, base64, strutils]

import ./sixel
import ./graphics
import ./capabilities
export sixel, graphics, capabilities

type
  ImageFormat* = enum
    ifAuto       ## Pick the best supported protocol at draw time.
    ifSixel
    ifKitty
    ifITerm2

  SourceFormat* = enum
    sfPng, sfJpeg, sfGif, sfRgba

  ImageId* = distinct uint32

  ImageProtocols* = object
    ## Capability-detection result. All flags are independent.
    sixel*: bool
    kitty*: bool
    iterm2*: bool

  Image* = object
    ## Value-typed image. Owns its bytes via `seq[byte]`.
    bytes*: seq[byte]
    format*: SourceFormat
    width*, height*: int  ## Optional - 0 means "let the encoder figure it out".
    preferredFormat*: ImageFormat

  ImagePlacement* = object
    ## How and where to put the image.
    col*, row*: int  ## Anchor in cells, 0-based.
    cols*, rows*: int  ## Cell footprint; 0 = encoder default.
    id*: ImageId  ## Optional Kitty image ID; 0 = auto.

  ImageError* = object of CatchableError
  ImageNotImplementedDefer* = object of ImageError
    ## Raised by encoder paths that haven't shipped yet.

# ---------------------------------------------------------------------------
# Capability detection.
# ---------------------------------------------------------------------------

proc detectImageSupport*(): ImageProtocols =
  ## Best-effort capability sniffing using env vars - the ANSI query
  ## form (Kitty graphics query / DA1 Sixel response) requires raw mode
  ## to round-trip, which we leave to a follow-up. The env-var heuristics
  ## here cover modern macOS (Terminal/iTerm2), Kitty, and WezTerm
  ## reliably enough for capability gating.
  let term = getEnv("TERM")
  let termProgram = getEnv("TERM_PROGRAM")
  let lcTerminal = getEnv("LC_TERMINAL")
  let kittyId = getEnv("KITTY_WINDOW_ID")
  result = ImageProtocols()
  if kittyId.len > 0 or termProgram == "kitty" or term.contains("kitty"):
    result.kitty = true
  if termProgram == "iTerm.app" or lcTerminal == "iTerm2" or
     termProgram == "WezTerm":
    result.iterm2 = true
  # Sixel detection is conservative - a few terminals advertise via $TERM
  # `xterm-256color` while gating Sixel via DA1; we trust the env hint.
  if term.contains("sixel") or term == "mlterm" or term == "yaft-256color":
    result.sixel = true

# ---------------------------------------------------------------------------
# iTerm2 inline-image encoding (small, ships in this pass).
# ---------------------------------------------------------------------------
#
# OSC 1337 ; File = inline=1 ; size=N : <base64 bytes> ST
# This protocol is conveniently format-agnostic (the terminal decodes the
# payload as PNG/JPEG/GIF itself) so we don't need a pixel decoder.

proc emitITerm2Inline*(img: Image): string =
  ## Build the iTerm2 inline-image escape. Returns a string that the
  ## caller writes to the terminal (via `write` / `queue`).
  let b64 = base64.encode(img.bytes)
  result = "\x1b]1337;File=inline=1;size=" & $img.bytes.len & ":" &
           b64 & "\x07"

# ---------------------------------------------------------------------------
# Kitty graphics (small, ships in this pass).
# ---------------------------------------------------------------------------
#
# Kitty splits image data into 4 KiB base64 chunks: a=T,f=100,m=1 .. m=0.
# `f=100` says the payload is PNG (the terminal decodes); other values
# request RGBA passthrough but require pixel decoding upstream which we
# defer.

const kittyChunkBytes = 4096

proc emitKittyChunked*(img: Image; id: uint32 = 0): string =
  ## Build the Kitty graphics escape (a chunked APC sequence). Only PNG
  ## passthrough is supported here (`f=100`). For RGBA passthrough see
  ## the deferred sixel encoder once it ships.
  if img.format != sfPng:
    raise newException(ImageNotImplementedDefer,
      "Kitty graphics: only PNG passthrough ships in this pass; " &
      "RGBA encoder is in the deferred follow-up")
  let b64 = base64.encode(img.bytes)
  var buf = ""
  var pos = 0
  let total = b64.len
  while pos < total:
    let chunkEnd = min(pos + kittyChunkBytes, total)
    let chunk = b64[pos ..< chunkEnd]
    let isFirst = pos == 0
    let isLast = chunkEnd >= total
    let m = if isLast: 0 else: 1
    var ctrl = ""
    if isFirst:
      ctrl = "a=T,f=100"
      if id != 0: ctrl.add ",i=" & $id
      ctrl.add ",m=" & $m
    else:
      ctrl = "m=" & $m
    buf.add "\x1b_G"
    buf.add ctrl
    buf.add ";"
    buf.add chunk
    buf.add "\x1b\\"
    pos = chunkEnd
  result = buf

# ---------------------------------------------------------------------------
# Sixel.
# ---------------------------------------------------------------------------

proc emitSixel*(img: Image): string =
  ## The Sixel escape for an RGBA image (`sfRgba` with its `width` and
  ## `height`), through `nim_termctl/sixel.encodeSixel`: up to 256 colour
  ## registers, median cut and Floyd-Steinberg dithering above that.
  ## Encoded sources (PNG, JPEG, GIF) must be decoded by the caller first:
  ## a terminal decodes them for Kitty and iTerm2, but Sixel carries pixels.
  if img.format != sfRgba:
    raise newException(ImageError,
      "Sixel: the image must be RGBA pixels (sfRgba); decode " & $img.format &
      " first")
  try:
    encodeSixel(img.bytes, img.width, img.height)
  except SixelError as e:
    raise newException(ImageError, e.msg)

# ---------------------------------------------------------------------------
# Public emission API.
# ---------------------------------------------------------------------------

proc drawImage*(img: Image; placement: ImagePlacement = ImagePlacement()): string =
  ## Returns the byte string to write to the terminal. Callers with a
  ## QueueWriter pass the returned string to `queue`; one-shots can
  ## write directly via `terminal.write(...)`.
  ##
  ## Picks the best supported protocol based on `img.preferredFormat` and
  ## the env-detected capabilities. Falls back to a text placeholder
  ## (`[image]`) if no protocol is supported.
  let caps = detectImageSupport()
  let chosen = case img.preferredFormat
    of ifKitty:
      if caps.kitty: ifKitty else: ifAuto
    of ifSixel:
      if caps.sixel: ifSixel else: ifAuto
    of ifITerm2:
      if caps.iterm2: ifITerm2 else: ifAuto
    of ifAuto:
      if caps.kitty: ifKitty
      elif caps.iterm2: ifITerm2
      elif caps.sixel: ifSixel
      else: ifAuto
  case chosen
  of ifKitty: emitKittyChunked(img, uint32(placement.id))
  of ifITerm2: emitITerm2Inline(img)
  of ifSixel: emitSixel(img)
  of ifAuto: "[image]"

proc deleteImage*(id: ImageId): string =
  ## Kitty graphics: delete an image by ID. No-op string for protocols
  ## that don't support it (caller should detect via capability flags).
  "\x1b_Ga=d,i=" & $uint32(id) & "\x1b\\"

# ---------------------------------------------------------------------------
# 7-Tier Capability-Aware Dispatch & Viewport Slicing
# ---------------------------------------------------------------------------

type
  ImageCropRect* = object
    ## Visible viewport clip window in source pixels (0-based).
    ## `width <= 0` or `height <= 0` means uncropped full image.
    x*, y*, width*, height*: int

proc drawImageForCaps*(img: Image; caps: TerminalCaps;
                       placement: ImagePlacement = ImagePlacement();
                       crop: ImageCropRect = ImageCropRect();
                       sixelMode: SixelPaletteMode = pmFast666;
                       label: string = ""): string =
  ## Dispatch image rendering across the full 7-tier graphics ladder based on
  ## negotiated `TerminalCaps`. Applies viewport slicing (`crop`) for RGBA
  ## sources so off-screen pixels are never quantized or emitted.
  let cols = if placement.cols > 0: placement.cols
             elif img.width > 0 and caps.cellPxW > 0:
               max(1, (img.width + caps.cellPxW - 1) div caps.cellPxW)
             else: 8
  let rows = if placement.rows > 0: placement.rows
             elif img.height > 0 and caps.cellPxH > 0:
               max(1, (img.height + caps.cellPxH - 1) div caps.cellPxH)
             else: 4

  var effBytes = img.bytes
  var effW = img.width
  var effH = img.height
  if img.format == sfRgba and crop.width > 0 and crop.height > 0 and
     img.width > 0 and img.height > 0:
    let x0 = max(0, crop.x)
    let y0 = max(0, crop.y)
    let x1 = min(img.width, crop.x + crop.width)
    let y1 = min(img.height, crop.y + crop.height)
    if x1 <= x0 or y1 <= y0:
      return ""
    effBytes = cropRgba(img.bytes, img.width, img.height,
                        x0, y0, x1 - x0, y1 - y0)
    effW = x1 - x0
    effH = y1 - y0

  let imgId = if uint32(placement.id) != 0'u32: uint32(placement.id) else: 1'u32

  case caps.tier
  of gtKittyPlaceholder:
    if img.format == sfRgba and effW > 0 and effH > 0:
      var opts = defaultKittyUploadOptions(imgId, cols, rows)
      opts.transport = caps.kittyTransport
      opts.compressZlib = caps.isRemote
      opts.passthroughDepth = caps.passthroughDepth
      let upload = emitKittyPlaceholderUpload(effBytes, effW, effH, opts)
      let grid = emitKittyPlaceholderGrid(imgId, cols, rows,
                                          placement.col, placement.row)
      return upload & grid
    elif img.format == sfPng:
      var ctrl = "a=T,U=1,q=2,i=" & $imgId & ",f=100,c=" & $cols &
                 ",r=" & $rows & ",z=-1,t=d"
      let b64 = base64.encode(effBytes)
      var upload = ""
      var pos = 0
      while pos < b64.len:
        let stop = min(pos + KittyChunkBytes, b64.len)
        let m = if stop >= b64.len: 0 else: 1
        upload.add "\x1b_G"
        if pos == 0:
          upload.add ctrl & ",m=" & $m
        else:
          upload.add "m=" & $m
        upload.add ";" & b64[pos ..< stop] & "\x1b\\"
        pos = stop
      if caps.passthroughDepth > 0:
        upload = wrapDcsTmux(upload, caps.passthroughDepth)
      let grid = emitKittyPlaceholderGrid(imgId, cols, rows,
                                          placement.col, placement.row)
      return upload & grid
    else:
      return emitAsciiFallback(cols, rows, label, effW, effH,
                               placement.col, placement.row)
  of gtKittyDirect:
    if img.format == sfRgba and effW > 0 and effH > 0:
      return emitKittyDirect(effBytes, effW, effH, imgId, cols, rows,
                             placement.col, placement.row, zIndex = -1,
                             transport = caps.kittyTransport,
                             usePng = caps.isRemote,
                             compressZlib = false,
                             passthroughDepth = caps.passthroughDepth)
    elif img.format == sfPng:
      var body = emitKittyChunked(img, imgId)
      if caps.passthroughDepth > 0:
        body = wrapDcsTmux(body, caps.passthroughDepth)
      return "\x1b[" & $(placement.row + 1) & ";" & $(placement.col + 1) & "H" & body
    else:
      return emitAsciiFallback(cols, rows, label, effW, effH,
                               placement.col, placement.row)
  of gtSixelNative:
    if img.format != sfRgba or effW <= 0 or effH <= 0:
      return emitAsciiFallback(cols, rows, label, effW, effH,
                               placement.col, placement.row)
    let strips = encodeSixelStrips(effBytes, effW, effH, mode = sixelMode,
                                   cellPxH = max(1, caps.sixelCellPxH))
    result = ""
    for s in strips:
      let targetRow = placement.row + s.rowOffset
      result.add "\x1b[" & $(targetRow + 1) & ";" & $(placement.col + 1) & "H"
      result.add s.payload
  of gtITerm2Direct:
    if img.format == sfRgba and effW > 0 and effH > 0:
      return emitITerm2Rgba(effBytes, effW, effH, cols, rows,
                            preserveAspectRatio = false,
                            anchorCol = placement.col,
                            anchorRow = placement.row,
                            passthroughDepth = caps.passthroughDepth)
    elif img.format in {sfPng, sfJpeg, sfGif}:
      return emitITerm2Png(effBytes, cols, rows,
                           preserveAspectRatio = false,
                           anchorCol = placement.col,
                           anchorRow = placement.row,
                           passthroughDepth = caps.passthroughDepth)
    else:
      return emitAsciiFallback(cols, rows, label, effW, effH,
                               placement.col, placement.row)
  of gtUnicodeOctant:
    if img.format == sfRgba and effW > 0 and effH > 0:
      return emitUnicodeOctant(effBytes, effW, effH, cols, rows,
                               placement.col, placement.row)
    return emitAsciiFallback(cols, rows, label, effW, effH,
                             placement.col, placement.row)
  of gtUnicodeSextant:
    if img.format == sfRgba and effW > 0 and effH > 0:
      return emitUnicodeSextant(effBytes, effW, effH, cols, rows,
                                placement.col, placement.row)
    return emitAsciiFallback(cols, rows, label, effW, effH,
                             placement.col, placement.row)
  of gtUnicodeHalfBlock:
    if img.format == sfRgba and effW > 0 and effH > 0:
      return emitUnicodeHalfBlock(effBytes, effW, effH, cols, rows,
                                  placement.col, placement.row)
    return emitAsciiFallback(cols, rows, label, effW, effH,
                             placement.col, placement.row)
  of gtAsciiFallback:
    return emitAsciiFallback(cols, rows, label, effW, effH,
                             placement.col, placement.row)
