#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -f "$tmp/Timer.swift" "$tmp/check"; rmdir "$tmp"' EXIT
python3 - "$tmp/Timer.swift" <<'PY'
from pathlib import Path
import sys
store=Path('StockedWatch/StockedWatchStore.swift').read_text()
contract=Path('StockedWatchShared/StockedWatchContract.swift').read_text()
timer=store[store.index('@MainActor @Observable final class StockedWatchTimer'):]
state=contract[contract.index('nonisolated struct KitchenWatchTimerState'):]
Path(sys.argv[1]).write_text('import Foundation\nimport Observation\n'+timer+state)
PY
xcrun swiftc -swift-version 6 -strict-concurrency=complete scripts/StockedWatchAlertRaceChecks.swift "$tmp/Timer.swift" -o "$tmp/check"
"$tmp/check"
