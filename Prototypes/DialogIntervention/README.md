# Blocking-dialog intervention prototype (v0.2)

Standalone SwiftUI card shown when another app's dialog blocks Clanker, plus its pure state model.
No provider, driver or input effects: the model only returns requests (`verifyDismissal`, `resumeTask`, `stopTask`, `cancelVerification`) for an integrator.

- `Sources/DialogInterventionModel.swift` — state model and `InterventionPlacement` (card beside the dialog, inside the visible screen).
- `Sources/DialogInterventionView.swift` — card, working pill, stopped pill.
- `Tests/main.swift` — 41 model checks.
- `Demo/main.swift` — hidden demonstrator: own borderless window below the desktop and off screen, scripted verifier, Return/Escape, PNG frames.
- `verify.zsh` — fresh build, tests, three mutations that must fail the tests, demonstrator. Isolated HOME.
- `frames/` — output of the last verify run.

Rules the model enforces: Check again only asks for verification; only a `.dismissed` result for the current ticket resumes. Still-open and inconclusive results go back to the card with a note. After Stop, every late result, block or settle for that task is ignored; a new task epoch is needed.

Limitations: frames come from `cacheDisplay`, so mid-animation frames are not captured (transition motion itself is unverified on screen). The default button renders grey because the hidden window is inactive; an overlay panel that never becomes key would also lose Return/Escape. VoiceOver announcements are wired but not heard. Not integrated with ClankerUI tokens or Liquid Glass.
