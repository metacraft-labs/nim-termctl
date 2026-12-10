## tests/test_style_sequences.nim - the SGR sequences `style.nim` builds.
##
## `setForeground` / `setBackground` / `setAttributes` / `resetStyle` write
## exactly what `fgSeq` / `bgSeq` / `attrSeq` / `resetSeq` return, so the
## bytes a terminal receives are pinned here against the ECMA-48 / xterm SGR
## codes: 30-37 / 90-97 foreground, 40-47 / 100-107 background, 38;5;n and
## 48;5;n for the 256-colour palette, 38;2;r;g;b and 48;2;r;g;b for
## truecolour, 39 / 49 for the defaults, and the attribute codes.

import std/unittest
import nim_termctl/style

suite "style: SGR sequences":

  test "named foreground colours: 30-37, bright 90-97":
    check fgSeq(named(ncBlack)) == "\x1b[30m"
    check fgSeq(named(ncRed)) == "\x1b[31m"
    check fgSeq(named(ncWhite)) == "\x1b[37m"
    check fgSeq(named(ncBrightBlack)) == "\x1b[90m"
    check fgSeq(named(ncBrightRed)) == "\x1b[91m"
    check fgSeq(named(ncBrightWhite)) == "\x1b[97m"

  test "named background colours: 40-47, bright 100-107":
    check bgSeq(named(ncBlack)) == "\x1b[40m"
    check bgSeq(named(ncWhite)) == "\x1b[47m"
    check bgSeq(named(ncBrightBlack)) == "\x1b[100m"
    check bgSeq(named(ncBrightWhite)) == "\x1b[107m"

  test "every named colour gets a distinct code in each plane":
    var fg, bg: seq[string]
    for c in NamedColor:
      check fgSeq(named(c)) notin fg
      check bgSeq(named(c)) notin bg
      fg.add fgSeq(named(c))
      bg.add bgSeq(named(c))

  test "256-colour palette: 38;5;n and 48;5;n":
    check fgSeq(indexed(0)) == "\x1b[38;5;0m"
    check fgSeq(indexed(196)) == "\x1b[38;5;196m"
    check bgSeq(indexed(255)) == "\x1b[48;5;255m"

  test "truecolour: 38;2;r;g;b and 48;2;r;g;b, channels in order":
    check fgSeq(rgb(255, 64, 1)) == "\x1b[38;2;255;64;1m"
    check bgSeq(rgb(1, 2, 3)) == "\x1b[48;2;1;2;3m"

  test "default colours: 39 foreground, 49 background":
    check fgSeq(reset()) == "\x1b[39m"
    check bgSeq(reset()) == "\x1b[49m"

  test "attribute codes":
    check attrSeq({atReset}) == "\x1b[0m"
    check attrSeq({atBold}) == "\x1b[1m"
    check attrSeq({atDim}) == "\x1b[2m"
    check attrSeq({atItalic}) == "\x1b[3m"
    check attrSeq({atUnderline}) == "\x1b[4m"
    check attrSeq({atBlink}) == "\x1b[5m"
    check attrSeq({atReverse}) == "\x1b[7m"
    check attrSeq({atHidden}) == "\x1b[8m"
    check attrSeq({atStrike}) == "\x1b[9m"
    check attrSeq({atDoubleUnderline}) == "\x1b[21m"
    check attrSeq({atOverline}) == "\x1b[53m"

  test "several attributes are one sequence, ';'-separated, in enum order":
    check attrSeq({atUnderline, atBold, atStrike}) == "\x1b[1;4;9m"

  test "an empty attribute set writes nothing (CSI m would be a reset)":
    check attrSeq({}) == ""

  test "reset is SGR 0 (the parameter may be omitted: it defaults to 0)":
    check resetSeq() in ["\x1b[0m", "\x1b[m"]
