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
##   * xterm modifyOtherKeys (`CSI 27 ; modifier ; code ~`)
##   * Alt+Ctrl via ESC followed by a C0 byte
##   * SGR mouse buttons 8-11 (bit 7 of the button value)
##
## All events are compared structurally - no mocks, no parsing of the
## byte stream by hand in the test.

import std/[unittest, unicode]
import nim_termctl

proc parse(s: string): seq[Event] =
  ## Run the parser over `s` and return the queued events.
  var er = newEventReader()
  er.feedString(s)
  er.parser.flush()
  result = drain(er)

proc parseOneByteAtATime(s: string): seq[Event] =
  ## Same as `parse`, but each byte is fed in its own `feed` call so a
  ## sequence split across reads still has to decode.
  var er = newEventReader()
  for i in 0 ..< s.len:
    er.feedBytes([byte(s[i])])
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

  test "modifyOtherKeys Ctrl+C matches the plain control byte":
    # CSI 27 ; 5 ; 99 ~  -- the sequence a terminal sends for Ctrl+C
    # after enableKeyReporting(krmModifyOtherKeys).
    let bytes = "\x1b[27;5;99~"
    let want = Event(kind: ekKey, key: charKey('c', {kmCtrl}))
    check parse(bytes) == @[want]
    check parseOneByteAtATime(bytes) == @[want]
    # Plain C0 form of the same key, for the "same event" requirement.
    check parse("\x03") == @[want]

  test "modifyOtherKeys letters, named keys, space, non-ASCII":
    proc checkKey(bytes: string; want: KeyEvent) =
      let wantEv = Event(kind: ekKey, key: want)
      check parse(bytes) == @[wantEv]
      check parseOneByteAtATime(bytes) == @[wantEv]

    # Letters (upper and lower) with the xterm modifier mask.
    checkKey("\x1b[27;5;99~", charKey('c', {kmCtrl}))
    checkKey("\x1b[27;6;67~", charKey('C', {kmCtrl, kmShift}))
    checkKey("\x1b[27;3;97~", charKey('a', {kmAlt}))
    # Enter, Tab, Backspace, Escape.
    checkKey("\x1b[27;5;13~", namedKey(kcEnter, {kmCtrl}))
    checkKey("\x1b[27;5;9~", namedKey(kcTab, {kmCtrl}))
    checkKey("\x1b[27;5;127~", namedKey(kcBackspace, {kmCtrl}))
    checkKey("\x1b[27;5;27~", namedKey(kcEsc, {kmCtrl}))
    checkKey("\x1b[27;2;13~", namedKey(kcEnter, {kmShift}))
    # Space and a non-ASCII code point (U+00E9 LATIN SMALL LETTER E WITH ACUTE).
    checkKey("\x1b[27;5;32~", charKey(' ', {kmCtrl}))
    checkKey("\x1b[27;3;233~",
             KeyEvent(code: kcChar, rune: Rune(0x00E9), mods: {kmAlt},
                      kind: kkPress, state: 0))

  test "modifyOtherKeys missing or out-of-range code emits nothing":
    proc checkSilent(bytes: string) =
      check parse(bytes).len == 0
      check parseOneByteAtATime(bytes).len == 0

    checkSilent("\x1b[27~")
    checkSilent("\x1b[27;5~")
    checkSilent("\x1b[27;5;~")
    checkSilent("\x1b[27;5;0~")
    checkSilent("\x1b[27;5;1~")
    # U+110000 is one past the last Unicode code point.
    checkSilent("\x1b[27;5;1114112~")
    # parseInt overflow is swallowed by the CSI parameter reader; the
    # resulting code is out of range and must not raise.
    checkSilent("\x1b[27;5;99999999999999999999~")

  test "Alt+Ctrl+letter via ESC followed by a C0 byte":
    # Ctrl+A alone is 0x01; ESC 0x01 is Alt+Ctrl+A.
    let bytes = "\x1b\x01"
    let want = Event(kind: ekKey, key: charKey('a', {kmCtrl, kmAlt}))
    check parse(bytes) == @[want]
    check parseOneByteAtATime(bytes) == @[want]
    check parse("\x01") == @[Event(kind: ekKey, key: charKey('a', {kmCtrl}))]

  test "ESC + C0 matches the control byte plus kmAlt":
    proc checkEscCtrl(c0: string; plain: KeyEvent) =
      var want = plain
      want.mods.incl kmAlt
      let bytes = "\x1b" & c0
      let wantEv = Event(kind: ekKey, key: want)
      check parse(bytes) == @[wantEv]
      check parseOneByteAtATime(bytes) == @[wantEv]
      check parse(c0) == @[Event(kind: ekKey, key: plain)]

    checkEscCtrl("\x01", charKey('a', {kmCtrl}))
    checkEscCtrl("\x03", charKey('c', {kmCtrl}))
    checkEscCtrl("\x1a", charKey('z', {kmCtrl}))
    checkEscCtrl("\x00", KeyEvent(code: kcChar, rune: Rune(0), mods: {kmCtrl},
                                  kind: kkPress, state: 0))
    # LF is Enter in the control-byte path; ESC LF is Alt+Enter.
    checkEscCtrl("\x0a", namedKey(kcEnter))
    # Tab / CR / BS already decoded with kmAlt; keep those events unchanged.
    checkEscCtrl("\x09", namedKey(kcTab))
    checkEscCtrl("\x0d", namedKey(kcEnter))
    checkEscCtrl("\x08", namedKey(kcBackspace))

  test "modifyOtherKeys code 8, Shift+Tab through code 9, and ESC DEL":
    proc checkOne(bytes: string; want: KeyEvent) =
      let wantEv = Event(kind: ekKey, key: want)
      check parse(bytes) == @[wantEv]
      check parseOneByteAtATime(bytes) == @[wantEv]
    # Code 8 is Backspace too, like 127 (CSI 27 ; 3 ; 8 ~ is Alt+Backspace).
    checkOne("\x1b[27;3;8~", namedKey(kcBackspace, {kmAlt}))
    checkOne("\x1b[27;5;8~", namedKey(kcBackspace, {kmCtrl}))
    # Code 9 with Shift is the same event as CSI Z.
    checkOne("\x1b[27;2;9~", namedKey(kcBackTab, {kmShift}))
    check parse("\x1b[27;2;9~") == parse("\x1b[Z")
    # ESC followed by DEL is Alt+Backspace.
    checkOne("\x1b\x7f", namedKey(kcBackspace, {kmAlt}))

  test "SGR mouse buttons 8-11 are never reported as left":
    # MouseButton can name only left, middle and right. Buttons 8-11
    # (SGR values 128-131) therefore surface as mbNone, keeping kind,
    # position and modifiers. Dropping the event would hide a press the
    # rest of the type can still describe.
    proc checkExtra(bytes: string; kind: MouseKind) =
      let want = Event(kind: ekMouse, mouse: MouseEvent(
        kind: kind, button: mbNone, col: 10, row: 5, mods: {}))
      check parse(bytes) == @[want]
      check parseOneByteAtATime(bytes) == @[want]
      let whole = parse(bytes)
      check whole.len == 1
      if whole.len == 1:
        check whole[0].mouse.button != mbLeft

    checkExtra("\x1b[<128;10;5M", mkDown)
    checkExtra("\x1b[<129;10;5M", mkDown)
    checkExtra("\x1b[<130;10;5M", mkDown)
    checkExtra("\x1b[<131;10;5M", mkDown)
    checkExtra("\x1b[<128;10;5m", mkUp)
    checkExtra("\x1b[<160;10;5M", mkDrag)  # button 8 + motion bit
    # Left button is unchanged.
    check parse("\x1b[<0;10;5M") == @[Event(kind: ekMouse, mouse: MouseEvent(
      kind: mkDown, button: mbLeft, col: 10, row: 5, mods: {}))]
