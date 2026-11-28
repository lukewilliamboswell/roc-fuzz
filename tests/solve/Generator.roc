## A generator that asks one claim again and again: the claim is built and
## loaded once, and each call only steers and solves.
import fuzz.Solve

Generator := [].{
	Progress(n) : { acked : n, got : n, sent : n }

	free_variables : Solve.Vars(Progress(Solve.Uint))
	free_variables = { acked: Solve.u64_in(0, 999_999), got: Solve.u64_in(0, 999_999), sent: Solve.u64_in(0, 999_999) }.Solve

	## What every state must satisfy: at most eight messages are sent and
	## not yet acknowledged, and what was received lies between the two.
	in_flight : Progress(Solve.Uint) -> Solve.Claim
	in_flight = |v| Solve.all([v.acked.lte(v.got), v.got.lte(v.sent), v.sent.lte(v.acked + 8)])

	## What a caller may ask for on top, by position: the open window crosses
	## a wrap of the 16-bit sequence numbers, everything sent was received,
	## something received is still to be acknowledged, and nothing at all is
	## outstanding.
	extras : Progress(Solve.Uint) -> List(Solve.Claim)
	extras = |v| [
		(v.sent % 65_536).lt(v.acked % 65_536),
		v.got.eq(v.sent),
		v.acked.lt(v.got),
		v.acked.eq(v.sent),
	]

	crossing : U64
	crossing = 0

	all_received : U64
	all_received = 1

	ack_pending : U64
	ack_pending = 2

	idle : U64
	idle = 3

	## The claim in the solver, worked out once, when this module is compiled.
	## A fuzz target is a pure function, so a constant is where it can keep
	## work between calls. This claim is small; one of 38,000 clauses costs
	## the compiler about a tenth of a second.
	ready : Try(Solve.Prepared(Progress(Solve.Uint)), Solve.Problem)
	ready = Solve.prepare_with(free_variables, in_flight, extras)

	## A state near the proposed numbers in which the chosen extras hold too.
	state : List(U64), List(U64) -> Try([State(Progress(U64)), NoState, GaveUp(Solve.Effort)], Solve.Problem)
	state = |proposed, assuming| {
		formula = ready?
		match Solve.ask(formula, { near: proposed, assuming, within: 10_000 })? {
			Found(v) => Ok(State({ acked: v.acked.value(), got: v.got.value(), sent: v.sent.value() }))
			None => Ok(NoState)
			GaveUp(spent) => Ok(GaveUp(spent))
		}
	}

	## The same rules as ordinary Roc, to check what comes back.
	fits : Progress(U64), List(U64) -> Bool
	fits = |{ acked, got, sent }, assuming| {
		acked <= got and got <= sent and sent <= acked + 8 and assuming.all(
			|extra| match extra {
				0 => sent % 65_536 < acked % 65_536
				1 => got == sent
				2 => acked < got
				_ => acked == sent
			},
		)
	}
}

## The proposal already fits the claim, so it comes back as it is.
expect Generator.state([70_000, 70_003, 70_005], []) == Ok(State({ acked: 70_000, got: 70_003, sent: 70_005 }))

## The same proposal with extras switched on, from the same prepared claim:
## moved to a wrap, then with everything received as well.
expect Generator.state([70_000, 70_003, 70_005], [Generator.crossing]) == Ok(State({ acked: 131_064, got: 131_067, sent: 131_072 }))

expect Generator.state([70_000, 70_003, 70_005], [Generator.crossing, Generator.all_received]) == Ok(State({ acked: 131_064, got: 131_072, sent: 131_072 }))

expect Generator.state([70_000, 70_003, 70_005], [Generator.all_received, Generator.ack_pending]) == Ok(State({ acked: 70_000, got: 70_003, sent: 70_003 }))

## Proposing zeros asks for the smallest state, number by number.
expect Generator.state([0, 0, 0], [Generator.crossing]) == Ok(State({ acked: 65_528, got: 65_528, sent: 65_536 }))

expect Generator.state([0, 0, 0], [Generator.all_received, Generator.ack_pending]) == Ok(State({ acked: 0, got: 1, sent: 1 }))

## Extras that cannot hold together: a window that crosses a wrap is not
## empty. The answer is that there is no such state, not a wrong one.
expect Generator.state([70_000, 70_003, 70_005], [Generator.crossing, Generator.idle]) == Ok(NoState)

## An extra the prepared claim does not have is a mistake in the question.
expect Generator.state([1, 2, 3], [7]) == Err(NoSuchExtra(7))

## Every state, whatever was assumed, passes the same rules as ordinary Roc,
## and asking again gives the same state.
expect {
	questions = [
		([], []),
		([5, 5, 5], [Generator.ack_pending]),
		([999_999, 0, 500_000], [Generator.crossing]),
		([123_456, 654_321, 111_111], [Generator.crossing, Generator.all_received, Generator.ack_pending]),
		([65_536, 65_536, 65_536], [Generator.crossing, Generator.all_received]),
		([65_536, 65_536, 65_536], [Generator.idle]),
	]
	questions.all(
		|(proposed, assuming)| match Generator.state(proposed, assuming) {
			Ok(State(progress)) => Generator.fits(progress, assuming) and Generator.state(proposed, assuming) == Ok(State(progress))
			_ => Bool.False
		},
	)
}
