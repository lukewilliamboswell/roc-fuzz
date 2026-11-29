app [main] { pf: platform "../../../roc-signals/platform/main.roc" }

import pf.Engine
import ReportApp

## The roc-star report (profiles and bench runs): `roc build --target=wasm32` gives the
## browser module; a native build gives its `.scm` spec runner.
import Profile
import Flame
import Scan
import Stats
import Fmt
import Draw
import Detail
import Bench
import BenchView
import BenchDraw
import Live

main : Engine.Program
main = ReportApp.program
