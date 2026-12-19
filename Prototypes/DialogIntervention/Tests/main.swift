import CoreGraphics

var failures = 0
var passed = 0
func check(_ ok: Bool, _ name: String, line: Int = #line) {
    if ok { passed += 1 } else { failures += 1; print("FAIL line \(line): \(name)") }
}

let dialog = BlockingDialog(appName: "TextEdit", dialogTitle: "Save changes?", instruction: "Choose Save or Don’t Save.")

func blockedModel(epoch: UInt64 = 1) -> DialogInterventionModel {
    var m = DialogInterventionModel()
    m.send(.taskStarted(epoch: epoch, appName: "TextEdit"))
    m.send(.dialogBlocked(dialog, epoch: epoch))
    return m
}

// Happy path: recheck asks for verification and resumes only on verified dismissal.
do {
    var m = blockedModel()
    check(m.phase == .blocked(dialog, note: nil), "blocked shows card")
    let fx = m.send(.recheckRequested)
    guard case let .verifyDismissal(t)? = fx.first, fx.count == 1 else { check(false, "recheck emits one verify"); fatalError() }
    check(m.phase == .checking(dialog), "checking while verifying")
    check(m.send(.verification(.dismissed, ticket: t)) == [.resumeTask(epoch: 1)], "verified dismissal resumes")
    check(m.phase == .resuming(dialog), "resuming transition state")
    m.send(.resumeSettled(epoch: 1))
    check(m.phase == .working(appName: "TextEdit"), "settles into working")
}

// Recheck never resumes by itself: no effect other than verify, phase is not working.
do {
    var m = blockedModel()
    let fx = m.send(.recheckRequested)
    check(!fx.contains(.resumeTask(epoch: 1)), "recheck alone does not resume")
    check(m.send(.recheckRequested).isEmpty, "double recheck while checking is ignored")
}

// Still open and inconclusive return to the card with a note, never resume.
for (result, note) in [(VerificationResult.stillOpen, InterventionNote.stillOpen), (.inconclusive, .inconclusive)] {
    var m = blockedModel()
    guard case let .verifyDismissal(t)? = m.send(.recheckRequested).first else { fatalError() }
    check(m.send(.verification(result, ticket: t)).isEmpty, "\(result) emits nothing")
    check(m.phase == .blocked(dialog, note: note), "\(result) shows note")
    check(m.send(.verification(.dismissed, ticket: t)).isEmpty, "consumed ticket cannot resume later")
}

// Stale ticket from an earlier check is ignored.
do {
    var m = blockedModel()
    guard case let .verifyDismissal(t1)? = m.send(.recheckRequested).first else { fatalError() }
    m.send(.verification(.stillOpen, ticket: t1))
    guard case let .verifyDismissal(t2)? = m.send(.recheckRequested).first else { fatalError() }
    check(t1 != t2, "tickets differ")
    check(m.send(.verification(.dismissed, ticket: t1)).isEmpty, "old ticket ignored")
    check(m.phase == .checking(dialog), "still checking after stale result")
    check(m.send(.verification(.dismissed, ticket: t2)) == [.resumeTask(epoch: 1)], "current ticket resumes")
}

// Stop: cancels pending check; late dismissal never resumes.
do {
    var m = blockedModel()
    guard case let .verifyDismissal(t)? = m.send(.recheckRequested).first else { fatalError() }
    check(m.send(.stopRequested) == [.cancelVerification(t), .stopTask(epoch: 1)], "stop cancels and stops")
    check(m.phase == .stopped && m.isStopped, "stopped")
    check(m.send(.verification(.dismissed, ticket: t)).isEmpty, "late dismissal after stop ignored")
    check(m.send(.dialogBlocked(dialog, epoch: 1)).isEmpty && m.phase == .stopped, "late block after stop ignored")
    check(m.send(.recheckRequested).isEmpty, "recheck after stop ignored")
    check(m.send(.resumeSettled(epoch: 1)).isEmpty && m.phase == .stopped, "late settle after stop ignored")
    check(m.send(.stopRequested).isEmpty, "second stop is a no-op")
}

// Stop during resuming: the settle that arrives afterwards does not bring the pill back.
do {
    var m = blockedModel()
    guard case let .verifyDismissal(t)? = m.send(.recheckRequested).first else { fatalError() }
    m.send(.verification(.dismissed, ticket: t))
    check(m.send(.stopRequested) == [.stopTask(epoch: 1)], "stop while resuming")
    m.send(.resumeSettled(epoch: 1))
    check(m.phase == .stopped, "settle after stop stays stopped")
}

// A new task epoch clears stop; events from the old epoch stay dead.
do {
    var m = blockedModel(epoch: 1)
    guard case let .verifyDismissal(t)? = m.send(.recheckRequested).first else { fatalError() }
    m.send(.stopRequested)
    m.send(.taskStarted(epoch: 2, appName: "Pages"))
    check(m.phase == .working(appName: "Pages"), "new task works")
    check(m.send(.verification(.dismissed, ticket: t)).isEmpty, "old ticket ignored in new epoch")
    check(m.send(.dialogBlocked(dialog, epoch: 1)).isEmpty && m.phase == .working(appName: "Pages"), "old block ignored")
    check(m.send(.taskStarted(epoch: 1, appName: "X")).isEmpty && m.epoch == 2, "older epoch cannot restart")
}

// Replacing a task mid-check cancels the outstanding check.
do {
    var m = blockedModel(epoch: 1)
    guard case let .verifyDismissal(t)? = m.send(.recheckRequested).first else { fatalError() }
    check(m.send(.taskStarted(epoch: 2, appName: nil)) == [.cancelVerification(t)], "new task cancels check")
}

// A sheet can open another sheet while the first check is still completing.
do {
    var m = blockedModel()
    guard case let .verifyDismissal(first)? = m.send(.recheckRequested).first else { fatalError() }
    let next = BlockingDialog(appName: dialog.appName, dialogTitle: "Save As", instruction: "Choose where to save.")
    check(m.send(.dialogBlocked(next, epoch: 1)) == [.cancelVerification(first)], "new dialog cancels the old check")
    check(m.send(.verification(.dismissed, ticket: first)).isEmpty, "old dialog closing cannot clear a second dialog")
    check(m.phase == .blocked(next, note: nil), "the replacement stays visible")
    if case let .verifyDismissal(second)? = m.send(.recheckRequested).first {
        check(m.send(.verification(.dismissed, ticket: first)).isEmpty, "first result cannot complete second check")
        check(m.send(.verification(.dismissed, ticket: second)) == [.resumeTask(epoch: 1)], "replacement can resume after its own check")
    } else {
        check(false, "new dialog accepts its own check")
    }
}

// Two distinct windows can have the same title, app and instructions.
do {
    var m = blockedModel()
    guard case let .verifyDismissal(first)? = m.send(.recheckRequested).first else { fatalError() }
    check(m.send(.dialogBlocked(dialog, epoch: 0)).isEmpty && m.phase == .checking(dialog), "old task cannot replace an active check")
    check(m.send(.dialogBlocked(dialog, epoch: 1)) == [.cancelVerification(first)], "same-labelled replacement invalidates first check")
    check(m.send(.verification(.dismissed, ticket: first)).isEmpty && m.phase == .blocked(dialog, note: nil),
          "same-labelled replacement still requires verification")
}

// Every effect stream: resumeTask only ever follows a .dismissed verification for the current ticket.
do {
    var m = blockedModel()
    var resumes = 0
    var lastTicket: CheckTicket?
    let script: [(Int)] = Array(0..<200).map { ($0 * 7919) % 6 }
    for step in script {
        let event: InterventionEvent
        switch step {
        case 0: event = .recheckRequested
        case 1: event = .verification(.stillOpen, ticket: lastTicket ?? CheckTicket(epoch: 1, sequence: 99))
        case 2: event = .verification(.inconclusive, ticket: lastTicket ?? CheckTicket(epoch: 1, sequence: 99))
        case 3: event = .dialogBlocked(dialog, epoch: 1)
        case 4: event = .resumeSettled(epoch: 1)
        default: event = .verification(.stillOpen, ticket: CheckTicket(epoch: 0, sequence: 1))
        }
        for fx in m.send(event) {
            if case let .verifyDismissal(t) = fx { lastTicket = t }
            if case .resumeTask = fx { resumes += 1 }
        }
    }
    check(resumes == 0, "no resume without a dismissed result")
}

// Placement: never covers the dialog when there is room, always inside the visible frame.
do {
    let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let card = CGSize(width: 340, height: 120)
    let cases: [CGRect] = [
        CGRect(x: 520, y: 200, width: 400, height: 180),      // centred sheet
        CGRect(x: 520, y: 700, width: 400, height: 190),      // near the bottom edge
        CGRect(x: 0, y: 25, width: 420, height: 160),         // top-left corner
        CGRect(x: 1100, y: 400, width: 340, height: 200),     // right edge
    ]
    for dlg in cases {
        let f = InterventionPlacement.frame(for: card, avoiding: dlg, in: screen)
        check(screen.insetBy(dx: 12, dy: 12).contains(f), "inside screen for \(dlg)")
        check(!f.intersects(dlg), "does not cover dialog \(dlg)")
    }
    let tiny = CGRect(x: 0, y: 0, width: 300, height: 200)
    let f = InterventionPlacement.frame(for: card, avoiding: CGRect(x: 0, y: 0, width: 300, height: 200), in: tiny)
    check(tiny.contains(f) && f.width <= 276, "tiny screen clamps size")
}

print("model tests: \(passed) passed, \(failures) failed")
if failures > 0 { exit(1) }
