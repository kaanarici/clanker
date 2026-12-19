#!/bin/zsh
# Fresh build, model tests, mutations the tests must catch, the hidden demonstrator,
# then view/demo mutations the demonstrator's pixel checks must catch.
set -eu
here=${0:A:h}
work=$(mktemp -d /tmp/dialog-intervention-verify.XXXXXX)
home=$work/home; mkdir -p $home
iso=(env -i PATH=/usr/bin:/bin HOME=$home CFFIXED_USER_HOME=$home CODEX_HOME=$home/.codex CLAUDE_CONFIG_DIR=$home/.claude)

xcrun swiftc -j1 $here/Sources/DialogInterventionModel.swift $here/Tests/main.swift -o $work/model-tests
$iso $work/model-tests

# A crash, missing frame, or unrelated assertion is not evidence that a check caught the fault.
expect_failure() {
  local name=$1 reason=$2 log=$work/$1.log rc=0
  shift 2
  "$@" >"$log" 2>&1 || rc=$?
  if (( rc != 1 )) || ! grep -Eq "$reason" "$log"; then
    cat "$log" >&2
    print -u2 "Expected $name to fail with $reason, got exit $rc"
    exit 1
  fi
  print "mutation $name caught: $(grep -Em1 "$reason" "$log")"
}

mutate() {
  sed "$2" $here/Sources/DialogInterventionModel.swift > $work/mutant.swift
  cmp -s $work/mutant.swift $here/Sources/DialogInterventionModel.swift && { print "mutation $1 did not apply"; exit 1 }
  xcrun swiftc -j1 -suppress-warnings $work/mutant.swift $here/Tests/main.swift -o $work/mutant
  expect_failure "$1" "^FAIL line [0-9]+: $3$" $iso $work/mutant
}
mutate stale-ticket-accepted 's/guard ticket == pendingCheck, ticket.epoch == epoch, stoppedEpoch != epoch,/guard stoppedEpoch != epoch,/' 'old ticket ignored'
mutate stop-not-shown "s/            phase = .stopped/            phase = .working(appName: nil)/" 'stopped'
mutate stop-keeps-check 's/guard ticket == pendingCheck, ticket.epoch == epoch, stoppedEpoch != epoch,/guard ticket.epoch == epoch,/; s/            phase = .stopped/            phase = .checking(BlockingDialog(appName: "", instruction: ""))/' 'late dismissal after stop ignored'

xcrun swiftc -j1 -parse-as-library $here/Sources/*.swift $here/Demo/*.swift -o $work/demo
$iso $work/demo $work/frames
expected=(
  {state,measured}-{blocked,still-open,inconclusive,checking,resuming,working,stopped,long-names,long-working,long-checking,long-resuming,no-title}-{light,dark}
  legibility-{light,dark}
  edge-{centre,bottom,top-left,right,bottom-long,top-left-long,bottom-long-fixed-126}
  filmstrip-resume-{full,reduced}
  flow-{full,reduced}-{1-still-open,3-stopped-after-late-dismissal}
  flow-{full,reduced}-2-resume-{0000,0300,0600,0640,0680,0720,0780,0900,1100}ms
)
for frame in $expected; do
  [[ -s "$work/frames/$frame.png" ]] || { print -u2 "Missing frame $frame"; exit 1; }
done
[[ -s "$work/frames/legibility.txt" ]] || { print -u2 "Missing legibility report"; exit 1; }
print "frames: $work/frames (${#expected} required PNGs)"

mutate_ui() {  # $1 name, $2 file (View or Demo), $3 perl expression; the demonstrator must report the problem
  mkdir -p $work/ui-$1/Sources $work/ui-$1/Demo
  cp $here/Sources/*.swift $work/ui-$1/Sources/; cp $here/Demo/*.swift $work/ui-$1/Demo/
  perl -0pi -e "$3" $work/ui-$1/$2
  cmp -s $work/ui-$1/$2 $here/$2 && { print "ui mutation $1 did not apply"; exit 1 }
  xcrun swiftc -j1 -suppress-warnings -parse-as-library $work/ui-$1/Sources/*.swift $work/ui-$1/Demo/*.swift -o $work/ui-$1/demonstrator
  expect_failure "$1" "^PROBLEM: .*$4" $iso $work/ui-$1/demonstrator $work/ui-$1/frames
}
mutate_ui fixed-card-size Demo/main.swift 's/DialogInterventionView\.cardSize\(for: blocking\)/CGSize(width: 340, height: 126)/' 'card pixels drawn over the dialog'
mutate_ui continuous-pill Sources/DialogInterventionView.swift 's/Capsule\(style: \.circular\)/Capsule(style: .continuous)/g' 'an end column stands taller'
mutate_ui swap-snaps Sources/DialogInterventionView.swift 's/insertion: arrive\.animation\(.*?\.delay\(0\.11\)\)/insertion: arrive/s; s/removal: \.opacity\.animation\(\.easeIn\(duration: 0\.1\)\)/removal: .opacity/' 'no in-between frame'
mutate_ui crossfade-overlaps Sources/DialogInterventionView.swift 's/\.delay\(0\.11\)//; s/removal: \.opacity\.animation\(\.easeIn\(duration: 0\.1\)\)/removal: arrive.animation(.spring(response: 0.38, dampingFraction: 0.86))/' 'card and pill visible together'
mutate_ui faint-status Sources/DialogInterventionView.swift 's/foregroundStyle\(Ink\.success\)/foregroundStyle(Color.green)/' 'legibility: light resuming .* [0-9]+x[0-9]+: ink'
