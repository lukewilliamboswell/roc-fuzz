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
import Chart
import Route
import Decode
import SuiteView
import ReportTable
import SqlView
import Api
import SliceUi
import ModelView
import MutantsView
import DrawModel
import FuzzView
import DrawFuzz
import WitnessView
import SolveView
import ProfileView
import SourceView
import DrawFlame
import BenchSuiteView
import SuiteApp
import ProbeView

main : Engine.Program
main = ReportApp.program
