#!/bin/zsh
# Fresh build, model tests, two mutations the tests must catch, then the hidden demonstrator.
set -eu
here=${0:A:h}
work=$(mktemp -d /tmp/dialog-intervention-verify.XXXXXX)
home=$work/home; mkdir -p $home
iso=(env -i PATH=/usr/bin:/bin HOME=$home CFFIXED_USER_HOME=$home CODEX_HOME=$home/.codex CLAUDE_CONFIG_DIR=$home/.claude)

xcrun swiftc -j1 $here/Sources/DialogInterventionModel.swift $here/Tests/main.swift -o $work/model-tests
$iso $work/model-tests

mutate() {  # $1 name, $2 sed expression applied to the model; tests must fail
  sed "$2" $here/Sources/DialogInterventionModel.swift > $work/mutant.swift
  cmp -s $work/mutant.swift $here/Sources/DialogInterventionModel.swift && { print "mutation $1 did not apply"; exit 1 }
  xcrun swiftc -j1 -suppress-warnings $work/mutant.swift $here/Tests/main.swift -o $work/mutant
  if $iso $work/mutant >/dev/null; then print "mutation $1 survived"; exit 1; fi
  print "mutation $1 caught"
}
mutate stale-ticket-accepted 's/guard ticket == pendingCheck, ticket.epoch == epoch, stoppedEpoch != epoch,/guard stoppedEpoch != epoch,/'
mutate stop-not-shown "s/            phase = .stopped/            phase = .working(appName: nil)/"
mutate stop-keeps-check 's/guard ticket == pendingCheck, ticket.epoch == epoch, stoppedEpoch != epoch,/guard ticket.epoch == epoch,/; s/            phase = .stopped/            phase = .checking(BlockingDialog(appName: "", instruction: ""))/'

xcrun swiftc -j1 -parse-as-library $here/Sources/*.swift $here/Demo/main.swift -o $work/demo
$iso $work/demo $work/frames
print "frames: $work/frames ($(ls $work/frames | wc -l | tr -d ' ') PNGs)"
