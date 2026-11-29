# roc-star

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/lukewilliamboswell/roc-star/badge)](https://scorecard.dev/viewer/?uri=github.com/lukewilliamboswell/roc-star)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/14753/badge)](https://www.bestpractices.dev/projects/14753)

`roc-star` (informally `roc-*`) is correctness and performance tooling for pure
Roc code.

## Goals

roc-star exists to help Roc programmers deliver quality software.

- **Correctness and performance together.** They are two critical quality
  factors and often the foundation of the rest, and they are hard to balance
  without suitable tooling. roc-star treats them as one job: the same file
  holds the properties a piece of code must keep and the workloads that show
  what it costs.
- **Tools that work well together.** Each tool answers a different question
  about the same code, and a result from one feeds another: a failure becomes
  a saved example, a rule checked by search can be fuzzed, and an input that
  breaks a performance budget can be profiled.
- **The toolchain you already have.** roc-star is a Roc platform. `roc build`
  turns a target into one self-contained executable; there is no separate
  fuzzer, model checker, solver or profiler to install and learn.
- **The best experience we can provide.** Results say what was found, where,
  and what to run next, for a person or a coding agent.

## What it provides


- **Fuzz targets** check a property over typed, generated inputs with
  coverage-guided search, and save any failure so it can be shown, replayed,
  minimized and kept as a source regression.
- **Goals, trace rules and allocation measurements**, from the `Star` module
  that every kind of target shares, check what a passing campaign reached and
  how the code behaved, with allocation baselines that act as ratchets: a
  rise fails CI, a fall passes and can be accepted to tighten the baseline.
- **`Model`** describes a stateful component as a state machine, searches a small
  world exhaustively under `roc test`, and fuzzes the same machine over a large
  one.
- **`Solve`** proves a claim about fixed-width integer arithmetic for every
  value, or returns the values that break it.
- **`Bench`** describes performance workloads that `TARGET bench` measures.

The platform supports Linux x86-64 with musl and Apple Silicon macOS 11 or newer.

A target builds directly into a self-contained executable:

```sh
roc build --fuzz my_target_app.roc
./my_target_app check
./my_target_app accept   # explicitly review and accept allocation observations
./my_target_app run --report-dir=.roc-star/evidence
```

For example, the core of this target generates `U64` values and checks that JSON
encoding and decoding always returns the original value.
[`examples/jsonRoundTrip.roc`](examples/jsonRoundTrip.roc) is a complete
application of this kind, and the
[first-target tutorial](docs/getting-started.adoc) builds one from an empty
file:

```roc
import star.Fuzz

test : U64 -> Fuzz.Outcome
test = |value| {
	encoded = Json.to_str(value)
	decoded : Try(U64, _)
	decoded = Json.parse(encoded)

	match decoded {
		Ok(round_tripped) if round_tripped == value => Fuzz.keep
		Ok(_) => crash "JSON round trip changed the value"
		Err(_) => crash "JSON output could not be parsed"
	}
}

target = Fuzz.target_with({
	examples: [Fuzz.example({ name: "zero", revision: "1", make: || 0 })],
	name: "json-u64-round-trip",
	generator: Fuzz.u64,
	test,
	show: |value| Str.inspect(value),
})
```

The [roc-star manual](https://lukewilliamboswell.github.io/roc-star/) starts by
[choosing a technique](docs/overview.adoc) and covers target design, models,
proofs, campaigns, CI evidence, release verification, and platform development.
The site also provides the
[generated API reference](https://lukewilliamboswell.github.io/roc-star/api/)
and a downloadable PDF manual.

Examples under [`examples/`](examples/) demonstrate round trips, parser
robustness, collection invariants, structured inputs, multi-target and
multi-file applications, state-machine models and proofs. Repository examples
use relative paths to the local platform; for a published platform, download
the examples archive attached to that release, whose applications name that
release's platform URL. The focused compiler and builtin regression targets are
tests, not examples, and live under [`tests/targets/`](tests/targets/). The
[trophy case](trophy-case/README.md) records bugs found through fuzzing.

Repository development begins in [the contributor guide](CONTRIBUTING.md).
Security reports follow [the private reporting policy](SECURITY.md).
