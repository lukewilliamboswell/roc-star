app [main] {
	layout: "https://github.com/lukewilliamboswell/roc-graph-layout/releases/download/0.5.0/layout-GYNv1c9YMtJtqRVUBmERrZYvpVWWdydRWc3yjamdtW64.tar.zst",
	pf: platform "https://github.com/lukewilliamboswell/roc-signals/releases/download/0.10.1/J6Dq7kXvGEmY7EeG4fTz5A2Zz5PNmZn2yk6qaTrqUtVY.tar.zst",
}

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
import ChartFrame
import Route
import Decode
import Outcome
import CheckPage
import SuiteView
import ReportTable
import SqlView
import Api
import SliceUi
import ModelView
import MutantsView
import DrawModel
import DrawStateGraph
import FuzzView
import DrawFuzz
import WitnessView
import SolveView
import ProfileView
import SourcePane
import Outcome
import DrawFlame
import BenchSuiteView
import SuiteApp
import ProbeView

main : Engine.Program
main = ReportApp.program
