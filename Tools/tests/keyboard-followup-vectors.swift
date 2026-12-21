
// Follow-up review: Clear reports a modifier change only when one occurred.
settings()
do {
 var messages: [String] = []
 TurnOverCore.Keypad.toggleWindows { messages.append($0) }
 check(messages == ["keypad numbers"], "F1 unproven hardware leaves fallback unchanged without redundant speech: \(messages)")
 TurnOverCore.Keypad.toggleWindows { messages.append($0) }
 check(messages.last == "keypad commands", "F1 commands mode still has unchanged fallback")
 var hardware = InsertAvailability(); hardware.connect(1); hardware.observePress(connection:1,code:114)
 InsertAvailability.current.value = hardware
 TurnOverCore.Keypad.toggleWindows { messages.append($0) }
 check(messages.last == "keypad numbers", "F1 separate Insert remains available without redundant speech")
}

// A direct application receives native Caps flags, but the reader still observes state.
settings()
do {
 let h = KeyboardHandler(); h.auditPrepare()
 var hardware = InsertAvailability(); hardware.connect(1); hardware.observePress(connection:1,code:114)
 InsertAvailability.current.value = hardware
 InputManager.direct.value = 123
 let flags = event(.flagsChanged,57,flags:.maskAlphaShift); flags.timestamp = 10
 _ = h.tapEvent(.flagsChanged,flags)
 InputManager.direct.value = nil
 hardware.disconnect(1); InsertAvailability.current.value = hardware
 h.capsChanged(pressed:true,timestamp:30)
 check(Audit.lockStates.value.last == true, "F2 direct-app native Caps on is retained by fallback")
 h.capsChanged(pressed:false,timestamp:40)
}

// The real lock sample precedes fallback publication, never an owned Caps toggle.
for primary in [false,true] {
 for on in [false,true] {
  settings()
  let h = KeyboardHandler(); h.auditPrepare()
  let w = WindowsKeyLayer(); w.auditPrepare()
  CapsLockRecovery.current.value = .init(timestamp:20,on:on)
  if primary { h.capsChanged(pressed:true,timestamp:30) }
  else { w.capsChanged(pressed:true,timestamp:30) }
  check(Audit.lockStates.value.last == on, "F3 fallback adopts actual lock sample on both layers")
  // A held press must retain its lock state even if hardware availability changes again.
  CapsLockRecovery.current.value = .init(timestamp:35,on:!on)
  if primary { h.capsChanged(pressed:false,timestamp:40) }
  else { w.capsChanged(pressed:false,timestamp:40) }
  check(Audit.lockStates.value.last == on, "F3 release cannot adopt a later sample mid-episode")
 }
}
settings()
do {
 var hw = InsertAvailability(); hw.connect(1); hw.observePress(connection:1,code:82)
 InsertAvailability.current.value = hw
 var words: [String] = []
 TurnOverCore.Keypad.toggleWindows { words.append($0) }
 check(words.last == "keypad numbers. Caps Lock is now the TurnOver key", "F4 actual Clear fallback change has one complete message: \(words)")
 TurnOverCore.Keypad.toggleWindows { words.append($0) }
 check(words.last == "keypad commands. Insert is available. Caps Lock is now a lock key", "F4 actual Clear recovery has one complete message")
}

settings()
do {
 CapsLockRecovery.publish(.init(timestamp:20,on:true))
 CapsLockRecovery.publish(.init(timestamp:10,on:false))
 check(CapsLockRecovery.current.value?.on == true, "F5 older concurrent capture cannot overwrite newer sample")
 let h = KeyboardHandler(); h.auditPrepare()
 h.realCapsOn = false; h.capsStateTimestamp = 25
 h.capsChanged(pressed:true,timestamp:30)
 check(Audit.lockStates.value.last == false, "F5 startup read newer than global snapshot wins")
}
for primary in [false,true] {
 settings()
 let h = KeyboardHandler(); h.auditPrepare()
 let w = WindowsKeyLayer(); w.auditPrepare()
 var hw = InsertAvailability(); hw.connect(1); hw.observePress(connection:1,code:114)
 InsertAvailability.current.value = hw
 CapsLockRecovery.current.value = .init(timestamp:10,on:false)
 let flags = event(.flagsChanged,57,flags:.maskAlphaShift); flags.timestamp = 20
 _ = primary ? h.tapEvent(.flagsChanged,flags) : w.handle(.flagsChanged,flags)
 hw.disconnect(1); InsertAvailability.current.value = hw
 if primary { h.capsChanged(pressed:true,timestamp:30) }
 else { w.capsChanged(pressed:true,timestamp:30) }
 check(Audit.lockStates.value.last == true, "F5 newer native flags supersede earlier recovery sample")
}

settings()
do {
 let done = DispatchGroup()
 for worker in 0..<4 {
  done.enter()
  DispatchQueue.global().async {
   defer { done.leave() }
   for i in 1...500 {
    CapsLockRecovery.publish(.init(timestamp:UInt64(i*4+worker),on:worker == 3))
   }
  }
 }
 done.wait()
 check(CapsLockRecovery.current.value?.timestamp == 2003, "F6 concurrent samples retain newest timestamp")
 check(CapsLockRecovery.current.value?.on == true, "F6 newest sample retains matching lock value")
}

// Feed both live timestamp representations through the actual Caps and Insert callbacks.
for primary in [false,true] {
 for useTicks in [false,true] {
  settings()
  let h = KeyboardHandler(); h.auditPrepare()
  let w = WindowsKeyLayer(); w.auditPrepare()
  let tick = mach_absolute_time()
  let ns = KeyboardEventTime.nanoseconds(tick)
  Audit.eventUptime.value = ns + 1_000_000
  var hw = InsertAvailability(); hw.connect(1); hw.observePress(connection:1,code:114)
  InsertAvailability.current.value = hw
  CapsLockRecovery.current.value = .init(timestamp:ns-1,on:false)
  let flags = event(.flagsChanged,57,flags:.maskAlphaShift)
  flags.timestamp = useTicks ? tick : ns
  let passed = primary ? h.tapEvent(.flagsChanged,flags) : w.handle(.flagsChanged,flags)
  check(passed != nil, "F7 ordinary Caps flags pass with either Quartz timestamp domain")
  hw.disconnect(1); InsertAvailability.current.value = hw
  if primary { h.capsChanged(pressed:true,timestamp:ns+1) }
  else { w.capsChanged(pressed:true,timestamp:ns+1) }
  check(Audit.lockStates.value.last == true, "F7 recent Caps flags outrank a stale recovery sample")
 }
}
for useTicks in [false,true] {
 settings()
 let h = KeyboardHandler(); h.auditPrepare()
 let w = WindowsKeyLayer(); w.auditPrepare()
 let tick = mach_absolute_time()
 let ns = KeyboardEventTime.nanoseconds(tick)
 Audit.eventUptime.value = ns + 1_000_000
 var history = InsertHardwareHistory(); history.connect(1)
 let down = event(.keyDown,114)
 down.timestamp = useTicks ? tick-30 : KeyboardEventTime.nanoseconds(tick-30)
 _ = h.tapEvent(.keyDown,down)
 history.record(connection:1,code:114,down:true,timestamp:KeyboardEventTime.nanoseconds(tick-30))
 history.record(connection:1,code:114,down:false,timestamp:KeyboardEventTime.nanoseconds(tick+30))
 Audit.physicalHistory.value = history; Audit.hardwareDown.value = []
 let chord = event(.keyDown,91)
 chord.timestamp = useTicks ? tick : ns
 _ = w.handle(.keyDown,chord)
 check(Audit.posts.value == [37], "F8 held Insert survives handover for either Quartz timestamp domain")
}

// Observe real handler output against the host Mach clock for both event stamp representations.
for useTicks in [false, true] {
 settings()
 let h = KeyboardHandler(); h.auditPrepare()
 let key = event(.keyDown, 0)
 let before = mach_absolute_time()
 let stamp = mach_absolute_time()
 key.timestamp = useTicks ? stamp : KeyboardEventTime.nanoseconds(stamp)
 Audit.eventUptime.value = DispatchTime.now().uptimeNanoseconds
 _ = h.tapEvent(.keyDown, key)
 let after = mach_absolute_time()
 let times = Audit.gestureTimes.value
 check(times.count == 1, "F9 the real keyboard callback dispatches one gesture")
 check(times.allSatisfy { $0 >= before - 1 && $0 <= after }, "F9 its timestamp is on the host Mach clock")
}

// Upstream prompt rewrite and keypad ownership must never both track numpad Enter.
for code in [Int64(36), 76] {
 for transition in ["active", "bypass", "retired"] {
  settings(numbers: true)
  let handler = KeyboardHandler()
  let replacement = WindowsKeyLayer()
  handler.auditPrepare()
  replacement.auditPrepare()
  Audit.promptSpaceKey.value = code
  let padFlags: CGEventFlags = code == 76 ? .maskNumericPad : []
  let down = event(.keyDown, code, flags: padFlags)
  let sentDown = handler.tapEvent(.keyDown, down)?.takeUnretainedValue()
  check(sentDown?.getIntegerValueField(.keyboardEventKeycode) == 49, "F10 the prompt receives Space down")
  check(sentDown?.flags.contains(.maskNumericPad) == false, "F10 rewritten Space clears the keypad flag")
  if transition == "bypass" { KeyboardHandler.bypass = true }
  if transition == "retired" { handler.auditTearDown() }
  func finish(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
   transition == "retired" ? replacement.handle(type, event) : handler.tapEvent(type, event)
  }
  let repeated = event(.keyDown, code, repeatKey: true, flags: padFlags)
  check(finish(.keyDown, repeated) == nil, "F10 an owned prompt press does not repeat after " + transition)
  let up = event(.keyUp, code, flags: padFlags)
  let sentUp = finish(.keyUp, up)?.takeUnretainedValue()
  check(sentUp?.getIntegerValueField(.keyboardEventKeycode) == 49, "F10 the prompt receives the matching Space release after " + transition)
  check(KeypadApplicationDelivery.state.value.promptKeys.isEmpty, "F10 the release retires prompt ownership")
 }
}

// A missed physical release cannot make its compensating Space up overtake a deferred down.
for target in [nil, Int32(227)] {
 settings(numbers: true)
 Audit.asynchronousOutput.value = false
 let handler = KeyboardHandler()
 handler.auditPrepare()
 Audit.promptSpaceKey.value = 76
 KeyboardHandler.redirectPid = target
 KeypadApplicationDelivery.state.lock.lock()
 KeypadApplicationDelivery.enqueueSessionLocked(event(.keyDown, 7))
 KeypadApplicationDelivery.state.lock.unlock()
 check(handler.tapEvent(.keyDown, event(.keyDown, 76, flags: .maskNumericPad)) == nil, "F11 prompt down joins the existing queue")
 Audit.promptSpaceKey.value = nil
 KeyboardHandler.redirectPid = nil
 _ = handler.tapEvent(.keyDown, event(.keyDown, 76, flags: .maskNumericPad))
 check(Audit.deliveries.value.isEmpty, "F11 compensating release never bypasses a queued down")
 while KeypadApplicationDelivery.hasPendingOutput { KeypadApplicationDelivery.auditDrainBatch() }
 let space = Audit.deliveries.value.filter { $0.code == 49 }
 check(space.map { $0.type } == [.keyDown, .keyUp], "F11 the prompt receives one ordered Space pair")
 check(space.map { $0.pid } == [target ?? 0, target ?? 0], "F11 both events keep the down-time destination")
}

settings(numbers: true)
do {
 let handler = KeyboardHandler()
 handler.auditPrepare()
 WindowsRemap.frontApp = WindowsRemap.FrontApp(bundle: "com.apple.SecurityAgent", pid: 123)
 let down = event(.keyDown, 76, flags: .maskNumericPad)
 check(handler.tapEvent(.keyDown, down) != nil, "F12 the default prompt receives native numpad Enter")
 let repeated = event(.keyDown, 76, repeatKey: true, flags: .maskNumericPad)
 check(handler.tapEvent(.keyDown, repeated) == nil, "F12 prompt suppression takes priority over the keypad stream")
 let up = event(.keyUp, 76, flags: .maskNumericPad)
 let sentUp = handler.tapEvent(.keyUp, up)?.takeUnretainedValue()
 check(sentUp?.getIntegerValueField(.keyboardEventKeycode) == 76, "F12 the default prompt still receives the Enter release")
}

for primary in [false, true] {
 for fallback in [false, true] {
  settings()
  config.general.keyboardStyle = KeyboardStyle.nvda.rawValue
  config.general.turnOverKey = fallback ? "insert" : "caps"
  KeySettings.refresh()
  Audit.messages.value = []
  let handler = KeyboardHandler()
  let windows = WindowsKeyLayer()
  handler.auditPrepare()
  windows.auditPrepare()
  handler.onCapsLockToggled = { on in Audit.messages.value.append(on ? "caps lock on" : "caps lock off") }
  func caps(_ pressed: Bool, _ milliseconds: UInt64, standalone: Bool = true) {
   let timestamp = milliseconds * 1_000_000
   if primary { handler.capsChanged(pressed: pressed, timestamp: timestamp, standalone: standalone) }
   else { windows.capsChanged(pressed: pressed, timestamp: timestamp, standalone: standalone) }
  }
  func tap(_ down: UInt64, _ up: UInt64) {
   caps(true, down)
   caps(false, up)
  }
  func send(_ type: CGEventType, _ key: Int64, flags: CGEventFlags = []) {
   let input = event(type, key, flags: flags)
   _ = primary ? handler.tapEvent(type, input) : windows.handle(type, input)
  }
  func capsMessages() -> [String] {
   Audit.messages.value.filter { $0 == "caps lock on" || $0 == "caps lock off" }
  }

  tap(100, 125)
  check(Audit.lockStates.value == [false, false] && capsMessages().isEmpty, "F13 one Caps tap is silent")
  tap(450, 475)
  check(Audit.lockStates.value.last == true && capsMessages() == ["caps lock on"], "F13 two taps within 350 ms turn Caps Lock on once")
  tap(495, 520)
  check(Audit.lockStates.value.last == true && capsMessages() == ["caps lock on"], "F13 a third tap does not reuse the second")

  tap(900, 925)
  check(Audit.lockStates.value.last == true, "F13 an expired pair leaves Caps Lock on")
  caps(true, 950)
  send(.keyDown, 17, flags: .maskAlphaShift)
  send(.keyUp, 17, flags: .maskAlphaShift)
  caps(false, 975)
  tap(1000, 1025)
  check(Audit.lockStates.value.suffix(6).allSatisfy { $0 } && capsMessages() == ["caps lock on"],
        "F13 NVDA+T keeps real Caps Lock on and breaks the tap pair in both directions")

  tap(1400, 1425)
  caps(true, 1450, standalone: false)
  caps(false, 1475, standalone: false)
  tap(1500, 1525)
  check(Audit.lockStates.value.last == true && capsMessages() == ["caps lock on"], "F13 a modifier held across Caps breaks the pair")
  tap(1550, 1575)
  check(Audit.lockStates.value.last == false && capsMessages() == ["caps lock on", "caps lock off"],
        "F13 another standalone pair turns Caps Lock off once")
  tap(2000, 2090)
  tap(2400, 2510)
  check(Audit.lockStates.value.last == true, "F13 the second tap began within the gap even though it finished later")
  tap(3000, 3090)
  tap(3400, 3510)
  check(Audit.lockStates.value.last == false, "F13 the same two slower taps release Caps Lock")
  tap(4000, 4050)
  tap(4300, 4700)
  check(Audit.lockStates.value.last == false, "F13 a long hold is still not a tap")
  // The four physical pairs from 13 Dec. Include an unkeyed lock-state
  // notification on each tap, then a real key with the same numeric code.
  for (down, up, second, end, on): (UInt64, UInt64, UInt64, UInt64, Bool) in [
     (77411,77483,77719,77815,true), (78411,78483,78550,78654,false),
     (79713,79797,79878,79986,true), (81107,81203,81278,81390,false)] {
   caps(true, down)
   send(.flagsChanged, 0, flags: .maskAlphaShift)
   caps(false, up)
   send(.flagsChanged, 0)
   tap(second, end)
   check(Audit.lockStates.value.last == on, "F13 lock state reports do not cancel a physical pair")
  }
  // The first and last pairs of releases in the 13 Dec log were 171
  // and 172 ms apart. A late key-up or lock-only report is not a chord.
  for (first, second, on): (UInt64, UInt64, Bool) in [(478261,478432,true), (491345,491517,false)] {
   tap(first - 72, first)
   send(.flagsChanged, 255, flags: .maskAlphaShift)
   send(.keyUp, 17)
   tap(second - 78, second)
   check(Audit.lockStates.value.last == on, "F13 release notifications between real taps do not eat a toggle")
  }
  tap(492000, 492060)
  send(.flagsChanged, 59, flags: .maskControl)
  send(.flagsChanged, 59)
  tap(492130, 492200)
  check(Audit.lockStates.value.last == false, "F13 an actual Control press still interrupts a tap pair")
  tap(493000, 493080)
  send(.keyDown, 0)
  send(.keyUp, 0)
  tap(493120, 493200)
  check(Audit.lockStates.value.last == false, "F13 a real letter A between taps cancels the pair")
 }
}


for (hardware, session, keepOn) in [(CGEventFlags(), CGEventFlags(), false), (.maskAlphaShift, [], true),
                                     ([], .maskAlphaShift, true), (.maskAlphaShift, .maskAlphaShift, true)] {
 check(CapsInitialState.resolve(systemOn: true, hardware: hardware, session: session) == keepOn,
       "F13 stale Caps service on is ignored only if both keyboard readings are off")
 check(!CapsInitialState.resolve(systemOn: false, hardware: hardware, session: session),
       "F13 do not enable Caps at startup from a transient flag")
}
for (owns, wantsOn, remove) in [(true, false, true), (true, true, false), (false, false, false)] {
 for type: CGEventType in [.keyDown, .keyUp] {
  let key = event(type, 12, flags: [.maskAlphaShift, .maskShift, .maskAlternate])
  check(CapsTypingState.removeUnexpectedLock(type, event: key, ownsCaps: owns, wantsOn: wantsOn)
        == (remove && type == .keyDown), "F13 repair the physical lock only on key down")
  check(key.flags.contains(.maskAlphaShift) == !remove && key.flags.contains([.maskShift, .maskAlternate]),
        "F13 late lock recovery respects a chosen lock, native Caps, Shift and Option")
 }
}
for (flags, hardware, session, released) in [(CGEventFlags(), CGEventFlags(), CGEventFlags(), true),
    (.maskAlphaShift, [], [], false), ([], .maskAlphaShift, [], false), ([], [], .maskAlphaShift, false)] {
 check(CapsTypingState.released(at: 600_000_000, after: 1, flags: flags, hardware: hardware, session: session) == released,
       "F13 an external release overrides cached Caps only once typing agrees")
}
for stamp: UInt64 in [1, 100, 499_999_999] {
 check(!CapsTypingState.released(at: stamp, after: 100, flags: [], hardware: [], session: []),
       "F13 queued keys and a pending Caps toggle do not reset lock intent")
}
check(CapsRelease.needsRetry(request: 4, latest: 4, held: false, wantsOn: false, systemOn: true, hardware: [], session: []),
      "F13 recover if the system restored Caps after a completed off request")
for (stamp, held, on, system) in [(UInt64(5), false, false, true), (4, true, false, true),
                                  (4, false, true, true), (4, false, false, false)] {
 check(!CapsRelease.needsRetry(request: 4, latest: stamp, held: held, wantsOn: on, systemOn: system, hardware: on ? .maskAlphaShift : [], session: on ? .maskAlphaShift : []),
       "F13 do not retry across intervening presses, a new state, or a successful release")
}

// 13 Dec, virtual keyboard. Two of six pairs settled at 000 after an on
// request and two stayed at 111 after off. The service also drifted to 100.
for wantsOn in [true, false] {
 for system in [true, false] {
  for hid in [true, false] {
   for typing in [true, false] {
    let retry = CapsRelease.needsRetry(request: 10, latest: 10, held: false, wantsOn: wantsOn,
        systemOn: system, hardware: hid ? .maskAlphaShift : [], session: typing ? .maskAlphaShift : [])
    check(retry == ([system, hid, typing].contains(!wantsOn)), "F13 verify both directions after a late virtual keyboard event")
   }
  }
 }
 for (latest, held, system) in [(UInt64(11), false, !wantsOn as Bool?), (10, true, !wantsOn), (10, false, nil)] {
  check(!CapsRelease.needsRetry(request: 10, latest: latest, held: held, wantsOn: wantsOn,
      systemOn: system, hardware: [], session: []), "F13 never repair across a newer press, hold or failed read")
 }
 check(CapsRelease.delays(wantsOn: wantsOn).first! < 0.1, "F13 check after trailing reports before the next typical key")
}
check(CapsRelease.delays(wantsOn: true).last! < 0.5, "F13 later external releases must remain possible")
