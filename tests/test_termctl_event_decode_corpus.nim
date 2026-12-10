## tests/test_termctl_event_decode_corpus.nim - L3 spec test.
##
## Feed a small but representative corpus of byte streams through the
## parser and assert on the typed events that come out. The corpus
## covers:
##
##   * Plain ASCII / UTF-8 keystrokes
##   * Control characters (Ctrl-letter, Tab, Enter, Backspace)
##   * Arrow keys (CSI form)
##   * Function keys (CSI ~ form for F5+, CSI <letter> for F1-F4)
##   * Modifier-mod arrows (CSI 1;5A = Ctrl+Up)
##   * SGR mouse press/release/drag (CSI < ... M / m)
##   * Bracketed paste (\x1b[200~ ... \x1b[201~)
##   * Focus events (\x1b[I and \x1b[O)
##   * Bare Escape via the `flush()` path
##
## All events are compared structurally - no mocks, no parsing of the
## byte stream by hand in the test.

import std/[unittest, unicode, options, monotimes, times]
import nim_termctl

proc parse(s: string): seq[Event] =
  ## Run the parser over `s` and return the queued events.
  var er = newEventReader()
  er.feedString(s)
  er.parser.flush()
  result = drain(er)

suite "L3: event decode corpus":

  test "plain ASCII -> char keys":
    let evs = parse("abc")
    check evs.len == 3
    check evs[0] == Event(kind: ekKey, key: charKey('a'))
    check evs[1] == Event(kind: ekKey, key: charKey('b'))
    check evs[2] == Event(kind: ekKey, key: charKey('c'))

  test "UTF-8 multi-byte rune across one feed":
    # 'ä' = 0xC3 0xA4
    let evs = parse("\xC3\xA4")
    check evs.len == 1
    check evs[0].kind == ekKey
    check evs[0].key.code == kcChar
    check evs[0].key.rune == Rune(0x00E4)

  test "UTF-8 emoji split across two feeds":
    # '🦀' = U+1F980 = 0xF0 0x9F 0xA6 0x80
    var er = newEventReader()
    er.feedString("\xF0\x9F")
    er.feedString("\xA6\x80")
    let evs = drain(er)
    check evs.len == 1
    check evs[0].kind == ekKey
    check evs[0].key.rune == Rune(0x1F980)

  test "control characters":
    let evs = parse("\x01\x09\x0D\x7F")
    check evs.len == 4
    # Ctrl+A
    check evs[0].kind == ekKey
    check evs[0].key.mods == {kmCtrl}
    # Tab
    check evs[1].kind == ekKey
    check evs[1].key.code == kcTab
    # Enter
    check evs[2].kind == ekKey
    check evs[2].key.code == kcEnter
    # Backspace (DEL)
    check evs[3].kind == ekKey
    check evs[3].key.code == kcBackspace

  test "arrow keys (CSI form)":
    let evs = parse("\x1b[A\x1b[B\x1b[C\x1b[D")
    check evs.len == 4
    check evs[0].key.code == kcUp
    check evs[1].key.code == kcDown
    check evs[2].key.code == kcRight
    check evs[3].key.code == kcLeft

  test "Ctrl+Up (CSI 1;5A)":
    let evs = parse("\x1b[1;5A")
    check evs.len == 1
    check evs[0].key.code == kcUp
    check evs[0].key.mods == {kmCtrl}

  test "function keys F1-F4 (SS3)":
    let evs = parse("\x1bOP\x1bOQ\x1bOR\x1bOS")
    check evs.len == 4
    check evs[0].key.code == kcF1
    check evs[1].key.code == kcF2
    check evs[2].key.code == kcF3
    check evs[3].key.code == kcF4

  test "function keys F5/F6 (CSI ~)":
    let evs = parse("\x1b[15~\x1b[17~")
    check evs.len == 2
    check evs[0].key.code == kcF5
    check evs[1].key.code == kcF6

  test "Home/End/PgUp/PgDn (CSI ~)":
    let evs = parse("\x1b[1~\x1b[4~\x1b[5~\x1b[6~")
    check evs.len == 4
    check evs[0].key.code == kcHome
    check evs[1].key.code == kcEnd
    check evs[2].key.code == kcPageUp
    check evs[3].key.code == kcPageDown

  test "SGR mouse press at (10, 5)":
    # CSI < 0 ; 10 ; 5 M  (left button down)
    let evs = parse("\x1b[<0;10;5M")
    check evs.len == 1
    check evs[0].kind == ekMouse
    check evs[0].mouse.kind == mkDown
    check evs[0].mouse.button == mbLeft
    check evs[0].mouse.col == 10
    check evs[0].mouse.row == 5

  test "SGR mouse release at (10, 5)":
    # CSI < 0 ; 10 ; 5 m
    let evs = parse("\x1b[<0;10;5m")
    check evs.len == 1
    check evs[0].kind == ekMouse
    check evs[0].mouse.kind == mkUp

  test "SGR mouse scroll up":
    let evs = parse("\x1b[<64;1;1M")
    check evs.len == 1
    check evs[0].kind == ekMouse
    check evs[0].mouse.kind == mkScrollUp

  test "bracketed paste":
    let evs = parse("\x1b[200~hello\x1b[201~")
    check evs.len == 1
    check evs[0].kind == ekPaste
    check evs[0].paste == "hello"

  test "focus in / focus out":
    let evs = parse("\x1b[I\x1b[O")
    check evs.len == 2
    check evs[0].kind == ekFocus
    check evs[0].focus.gained
    check evs[1].kind == ekFocus
    check (not evs[1].focus.gained)

  test "bare escape via flush":
    var er = newEventReader()
    er.feedString("\x1b")
    # Without flush, the parser is in psEscaped waiting for a follow-up.
    check er.parser.pending() == 0
    er.parser.flush()
    let evs = drain(er)
    check evs.len == 1
    check evs[0].key.code == kcEsc

  test "Alt+letter via ESC-prefix":
    let evs = parse("\x1ba")
    check evs.len == 1
    check evs[0].key.code == kcChar
    check evs[0].key.rune == Rune(int('a'))
    check evs[0].key.mods == {kmAlt}

  test "Shift+Tab":
    let evs = parse("\x1b[Z")
    check evs.len == 1
    check evs[0].key.code == kcBackTab
    check evs[0].key.mods == {kmShift}

  test "incremental CSI feeding (split mid-sequence)":
    var er = newEventReader()
    er.feedString("\x1b[")
    er.feedString("1;5")
    er.feedString("A")
    let evs = drain(er)
    check evs.len == 1
    check evs[0].key.code == kcUp
    check evs[0].key.mods == {kmCtrl}

# ---------------------------------------------------------------------------
# The rest of the decode table. Each test below pins one row of the
# byte -> event mapping that the corpus above leaves open: the xterm
# modifier bits, the remaining CSI `~` / CSI-letter / SS3 keys, the SGR
# mouse buttons and modifier bits, Kitty event types, the Alt-prefixed
# control keys, the sequences the parser must consume silently (OSC, DCS,
# APC, cursor-position reports, over-long CSI) and the bare-Escape timeout.
# ---------------------------------------------------------------------------

proc key(code: KeyCode; mods: KeyMods = {}): Event =
  Event(kind: ekKey, key: namedKey(code, mods))

proc ch(c: char; mods: KeyMods = {}): Event =
  Event(kind: ekKey, key: charKey(c, mods))

proc mouse(kind: MouseKind; button: MouseButton; col, row: int;
           mods: KeyMods = {}): Event =
  Event(kind: ekMouse, mouse: MouseEvent(kind: kind, button: button,
                                         col: col, row: row, mods: mods))

suite "L3: event decode corpus - the rest of the table":

  test "xterm modifier parameter: every bit maps to its own modifier":
    # The parameter is 1 + the bit mask: 2 Shift, 3 Alt, 5 Ctrl,
    # 9 Super, 17 Hyper, 33 Meta.
    check parse("\x1b[1;2A") == @[key(kcUp, {kmShift})]
    check parse("\x1b[1;3A") == @[key(kcUp, {kmAlt})]
    check parse("\x1b[1;5A") == @[key(kcUp, {kmCtrl})]
    check parse("\x1b[1;9A") == @[key(kcUp, {kmSuper})]
    check parse("\x1b[1;17A") == @[key(kcUp, {kmHyper})]
    check parse("\x1b[1;33A") == @[key(kcUp, {kmMeta})]
    check parse("\x1b[1;8A") == @[key(kcUp, {kmShift, kmAlt, kmCtrl})]

  test "CSI ~ keys: Insert, Delete, the alternative Home/End, F7-F12":
    check parse("\x1b[2~\x1b[3~\x1b[7~\x1b[8~") ==
      @[key(kcInsert), key(kcDelete), key(kcHome), key(kcEnd)]
    check parse("\x1b[18~\x1b[19~\x1b[20~\x1b[21~\x1b[23~\x1b[24~") ==
      @[key(kcF7), key(kcF8), key(kcF9), key(kcF10), key(kcF11), key(kcF12)]

  test "CSI ~ keys carry their modifier parameter":
    check parse("\x1b[3;5~") == @[key(kcDelete, {kmCtrl})]
    check parse("\x1b[15;2~") == @[key(kcF5, {kmShift})]

  test "CSI letter keys: Home, End and F1-F4 in CSI form":
    check parse("\x1b[H\x1b[F") == @[key(kcHome), key(kcEnd)]
    check parse("\x1b[P\x1b[Q\x1b[R\x1b[S") ==
      @[key(kcF1), key(kcF2), key(kcF3), key(kcF4)]
    check parse("\x1b[1;2P") == @[key(kcF1, {kmShift})]

  test "SS3 keys: application-mode arrows, Home/End, keypad Enter":
    check parse("\x1bOA\x1bOB\x1bOC\x1bOD") ==
      @[key(kcUp), key(kcDown), key(kcRight), key(kcLeft)]
    check parse("\x1bOH\x1bOF\x1bOM") ==
      @[key(kcHome), key(kcEnd), key(kcEnter)]

  test "SGR mouse: middle and right buttons, press and release":
    check parse("\x1b[<1;3;4M\x1b[<1;3;4m") ==
      @[mouse(mkDown, mbMiddle, 3, 4), mouse(mkUp, mbMiddle, 3, 4)]
    check parse("\x1b[<2;7;8M\x1b[<2;7;8m") ==
      @[mouse(mkDown, mbRight, 7, 8), mouse(mkUp, mbRight, 7, 8)]

  test "SGR mouse: the four wheel directions":
    check parse("\x1b[<64;1;2M\x1b[<65;1;2M\x1b[<66;1;2M\x1b[<67;1;2M") ==
      @[mouse(mkScrollUp, mbNone, 1, 2), mouse(mkScrollDown, mbNone, 1, 2),
        mouse(mkScrollLeft, mbNone, 1, 2), mouse(mkScrollRight, mbNone, 1, 2)]

  test "SGR mouse: drag with a button held, motion with none, legacy release":
    check parse("\x1b[<32;5;6M") == @[mouse(mkDrag, mbLeft, 5, 6)]
    check parse("\x1b[<34;5;6M") == @[mouse(mkDrag, mbRight, 5, 6)]
    check parse("\x1b[<35;5;6M") == @[mouse(mkMoved, mbNone, 5, 6)]
    check parse("\x1b[<3;5;6M") == @[mouse(mkUp, mbNone, 5, 6)]

  test "SGR mouse: Shift, Alt and Ctrl bits":
    check parse("\x1b[<4;1;1M") == @[mouse(mkDown, mbLeft, 1, 1, {kmShift})]
    check parse("\x1b[<8;1;1M") == @[mouse(mkDown, mbLeft, 1, 1, {kmAlt})]
    check parse("\x1b[<16;1;1M") == @[mouse(mkDown, mbLeft, 1, 1, {kmCtrl})]
    check parse("\x1b[<28;1;1M") ==
      @[mouse(mkDown, mbLeft, 1, 1, {kmShift, kmAlt, kmCtrl})]

  test "in-band resize report: CSI 48 ; rows ; cols t":
    let evs = parse("\x1b[48;24;80t")
    check evs.len == 1
    check evs[0].kind == ekResize
    check evs[0].resize == ResizeEvent(cols: 80, rows: 24)
    # Another window report (CSI 8 ; rows ; cols t) is not a resize.
    check parse("\x1b[8;24;80t").len == 0

  test "a cursor-position report is consumed without an event":
    check parse("\x1b[12;40R") == newSeq[Event]()
    check parse("\x1b[12;40Rx") == @[ch('x')]

  test "Kitty keyboard: named keys, text keys and event types":
    check parse("\x1b[13u\x1b[9u\x1b[127u\x1b[27u") ==
      @[key(kcEnter), key(kcTab), key(kcBackspace), key(kcEsc)]
    check parse("\x1b[32u") == @[ch(' ')]
    check parse("\x1b[97;5u") == @[ch('a', {kmCtrl})]
    var repeat = charKey('a')
    repeat.kind = kkRepeat
    var release = charKey('a')
    release.kind = kkRelease
    check parse("\x1b[97;1:1u") == @[ch('a')]
    check parse("\x1b[97;1:2u") == @[Event(kind: ekKey, key: repeat)]
    check parse("\x1b[97;1:3u") == @[Event(kind: ekKey, key: release)]

  test "control bytes: NUL, LF, BS and Ctrl+letter runes":
    check parse("\x00") == @[key(kcChar, {kmCtrl})]
    check parse("\x0A") == @[key(kcEnter)]
    check parse("\x08") == @[key(kcBackspace)]
    check parse("\x01\x1A") == @[ch('a', {kmCtrl}), ch('z', {kmCtrl})]

  test "UTF-8 three-byte rune":
    # '€' = U+20AC = 0xE2 0x82 0xAC
    let evs = parse("\xE2\x82\xACx")
    check evs.len == 2
    check evs[0].key.code == kcChar
    check evs[0].key.rune == Rune(0x20AC)
    check evs[1] == ch('x')

  test "ESC ESC: the first Escape is a key, the second starts a sequence":
    check parse("\x1b\x1b[A") == @[key(kcEsc), key(kcUp)]

  test "Alt + Tab, Enter and Backspace (ESC-prefixed control bytes)":
    check parse("\x1b\x09") == @[key(kcTab, {kmAlt})]
    check parse("\x1b\x0D") == @[key(kcEnter, {kmAlt})]
    check parse("\x1b\x08") == @[key(kcBackspace, {kmAlt})]

  test "Alt+Backspace (ESC DEL) and Alt+Ctrl+<key> (ESC + a control byte)":
    # Most terminals send Alt+Backspace as ESC followed by DEL.
    check parse("\x1b\x7F") == @[key(kcBackspace, {kmAlt})]
    # ESC + a control byte is the key that byte decodes to on its own, with
    # Alt added: a Ctrl+letter byte becomes Alt+Ctrl+<letter>.
    check parse("\x1b\x01") == @[ch('a', {kmCtrl, kmAlt})]
    check parse("\x1b\x1A") == @[ch('z', {kmCtrl, kmAlt})]
    check parse("\x1b\x00") == @[key(kcChar, {kmCtrl, kmAlt})]
    check parse("\x1b\x0A") == @[key(kcEnter, {kmAlt})]
    # In a stream neither key is lost, and the byte after each is a plain key.
    check parse("\x1b\x7Fx\x1b\x01y") ==
      @[key(kcBackspace, {kmAlt}), ch('x'), ch('a', {kmCtrl, kmAlt}), ch('y')]
    # Alt goes only to the key ESC + the control byte decodes to: after a
    # control byte the parser has no key for, the key before it is unchanged.
    let evs = parse("x\x1b\x1C")
    check evs.len >= 1 and evs[0] == ch('x')

  test "an over-long CSI is re-issued as the keys that were typed":
    # 33 parameter bytes with no final byte: past the 32-byte limit.
    var digits = ""
    for i in 0 ..< 33: digits.add char(ord('0') + i mod 10)
    let evs = parse("\x1b[" & digits)
    check evs.len == 2 + digits.len
    if evs.len == 2 + digits.len:
      check evs[0] == key(kcEsc)
      check evs[1] == ch('[')
      for i, c in digits:
        check evs[2 + i] == ch(c)
    # The parser is back in ground state afterwards.
    var er = newEventReader()
    er.feedString("\x1b[" & digits)
    discard drain(er)
    er.feedString("q")
    check drain(er) == @[ch('q')]

  test "OSC, DCS and APC strings are consumed and the parser recovers":
    check parse("\x1b]0;title\x07a") == @[ch('a')]
    check parse("\x1b]0;title\x1b\\a") == @[ch('a')]
    check parse("\x1bPqpayload\x1b\\a") == @[ch('a')]
    check parse("\x1b_Gi=1;OK\x1b\\a") == @[ch('a')]

  test "bare Escape: tick() resolves it exactly at the escape delay":
    var p = initParser()
    p.feed([0x1B'u8])
    let t0 = p.escapeStartedAt
    p.tick(t0 + initDuration(milliseconds = escapeDelayMs - 1))
    check p.pending() == 0
    p.tick(t0 + initDuration(milliseconds = escapeDelayMs))
    check p.pending() == 1
    check p.pop() == some(key(kcEsc))
    # The parser is back in ground state: the next byte is a plain key,
    # not Alt+<key>.
    p.feed([byte('a')])
    check p.pop() == some(ch('a'))

  test "bare Escape: flush() returns the parser to ground state":
    var p = initParser()
    p.feed([0x1B'u8])
    p.flush()
    p.feed([byte('a')])
    check p.pop() == some(key(kcEsc))
    check p.pop() == some(ch('a'))
    check p.pop().isNone
