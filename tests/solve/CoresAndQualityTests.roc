## Comprehensive tests for `Solve` public APIs (#135, #138, #139, #140, #141,
## and `SymbolicModel` helpers).
import star.Fuzz
import star.Solve
import star.Target

CoresAndQualityTests := [].{
	# -- #135 helpers --------------------------------------------------------

	table_read_over_write : U8 -> Try([Proved, Refuted({ items : List(Solve.Uint), idx : Solve.Uint, other : Solve.Uint, val : Solve.Uint }), Crashes({ items : List(Solve.Uint), idx : Solve.Uint, other : Solve.Uint, val : Solve.Uint })], Solve.Problem)
	table_read_over_write = |len| {
		vars = {
			items: Solve.several(Solve.uint(4), len.to_u64()),
			idx: Solve.uint(3),
			other: Solve.uint(3),
			val: Solve.uint(4),
		}.Solve
		Solve.prove(
			vars,
			|v| {
				updated = Solve.update(v.items, v.idx, v.val)
				Solve.all([
					v.idx.lt(Solve.num(len.to_u64())).implies(Solve.select(updated, v.idx).eq(v.val)),
					v.other.lt(Solve.num(len.to_u64())).both(v.other.neq(v.idx)).implies(Solve.select(updated, v.other).eq(Solve.select(v.items, v.other))),
				])
			},
		)
	}

	# -- #138 protocol / window fixtures -------------------------------------

	ProtoVars : {
		acked : Solve.Uint,
		got : Solve.Uint,
		sent : Solve.Uint,
		window : Solve.Uint,
		mtu : Solve.Uint,
		in_flight_bytes : Solve.Uint,
		rtt_ms : Solve.Uint,
	}

	proto_vars : Solve.Vars(ProtoVars)
	proto_vars = {
		acked: Solve.u64_in(0, 999_999),
		got: Solve.u64_in(0, 999_999),
		sent: Solve.u64_in(0, 999_999),
		window: Solve.u64_in(0, 64),
		mtu: Solve.u64_in(0, 2048),
		in_flight_bytes: Solve.u64_in(0, 1_000_000),
		rtt_ms: Solve.u64_in(0, 10_000),
	}.Solve

	proto_rules : List(Solve.NamedRule(ProtoVars))
	proto_rules = [
		{ name: "acked <= got", rule: |v| v.acked.lte(v.got) },
		{ name: "got <= sent", rule: |v| v.got.lte(v.sent) },
		{ name: "window >= 1", rule: |v| v.window.gte(1) },
		{ name: "window <= 8", rule: |v| v.window.lte(8) },
		{ name: "in-flight fits in window", rule: |v| v.sent.lte(v.acked + v.window) },
		{ name: "mtu >= 64", rule: |v| v.mtu.gte(64) },
		{ name: "mtu <= 1500", rule: |v| v.mtu.lte(1500) },
		{ name: "bytes == packets * 128", rule: |v| v.in_flight_bytes.eq((v.sent.minus_wrap(v.acked)).shl_wrap(7)) },
		{ name: "rtt <= 500ms", rule: |v| v.rtt_ms.lte(500) },
		{ name: "burst needs >= 12 in flight", rule: |v| v.sent.gte(v.acked + 12) },
	]

	LinkVars : { acked : Solve.Uint, got : Solve.Uint, sent : Solve.Uint }
	LinkState : { acked : U64, got : U64, sent : U64 }

	link_vars : Solve.Vars(LinkVars)
	link_vars = {
		acked: Solve.u64_in(0, 999_999),
		got: Solve.u64_in(0, 999_999),
		sent: Solve.u64_in(0, 999_999),
	}.Solve

	link_ready : Try(Solve.Prepared(LinkVars), Solve.Problem)
	link_ready = Solve.prepare_named(
		link_vars,
		|v| Solve.all([v.acked.lte(v.got), v.got.lte(v.sent), v.sent.lte(v.acked + 8)]),
		[
			{ name: "window crosses wrap", rule: |v| (v.sent % 65_536).lt(v.acked % 65_536) },
			{ name: "window full", rule: |v| v.sent.eq(v.acked + 8) },
			{ name: "all received", rule: |v| v.got.eq(v.sent) },
			{ name: "ack pending", rule: |v| v.acked.lt(v.got) },
			{ name: "window idle", rule: |v| v.acked.eq(v.sent) },
		],
	)

	extract_link : LinkVars -> LinkState
	extract_link = |v| { acked: v.acked.value(), got: v.got.value(), sent: v.sent.value() }

	fast_link_generator : Fuzz.Generator(LinkState)
	fast_link_generator = |state0| {
		a = Fuzz.u64_in(0, 999_991)(state0)
		d_got = Fuzz.u64_in(0, 8)(a.state)
		d_sent = Fuzz.u64_in(d_got.value, 8)(d_got.state)
		{
			value: { acked: a.value, got: a.value + d_got.value, sent: a.value + d_sent.value },
			state: d_sent.state,
		}
	}

	# -- #140 helpers --------------------------------------------------------

	careful_mid = |lo, hi| lo + (hi - lo) // 2
	naive_mid = |lo, hi| (lo + hi) // 2
	drifted_mid : U32, U32 -> U32
	drifted_mid = |lo, hi| lo + (hi - lo) // 2 + (if (lo == 10 and hi == 20) 1 else 0)

	u32_gen : Fuzz.Generator(U32)
	u32_gen = Fuzz.u32
}

# ===========================================================================
# #135: select, select_or, update, shifts/rotates, bits/concat/bitcount, signed div/rem, lemmas
# ===========================================================================

expect CoresAndQualityTests.table_read_over_write(4) == Ok(Proved)

# Untaken crashing slot in select/select_or never faults; out-of-bounds select reports OutOfBounds.
expect {
	vars = { idx: Solve.uint(2), x: Solve.u8, y: Solve.u8 }.Solve
	ok_untaken = Solve.prove(
		vars,
		|v| v.idx.lt(2).implies(Solve.select([v.x, v.x // v.y, v.x, v.x], Solve.Uint.of_width(0, 2)).eq(v.x)),
	)
	oob_select = Solve.prove(
		vars,
		|v| Solve.select([v.x, v.x, v.x], v.idx).eq(v.x),
	)
	oob_eval = Solve.evaluate(
		vars,
		|v| Solve.select([v.x, v.y, v.x], v.idx).eq(v.x),
		[3, 0, 0],
	)
	sel_or_fb = Solve.prove(
		vars,
		|v| v.idx.eq(3).implies(Solve.select_or([v.x, v.x // v.y, v.x], v.idx, v.y).eq(v.y)),
	)
	empty_sel_or_crash = Solve.select_or([], Solve.Uint.from_u8(1) // Solve.Uint.from_u8(0), Solve.Uint.from_u8(42)).eval()
	empty_sel = Solve.select([], Solve.Uint.from_u8(0)).eval()
	empty_upd = (Solve.update([], Solve.Uint.from_u8(0), Solve.Uint.from_u8(1)).first() ?? Solve.Uint.from_u8(0)).eval()
	ok_untaken == Ok(Proved)
		and oob_select == Ok(Crashes({ idx: 3, x: 0, y: 0 }))
		and oob_eval == Err(OutOfBounds)
		and sel_or_fb == Ok(Proved)
		and empty_sel_or_crash == Err(DivByZero)
		and empty_sel == Err(Malformed)
		and empty_upd == Err(Malformed)
}

# Out-of-bounds update preserves items and skips checking `val`'s definedness.
expect {
	vars = { a: Solve.u8, b: Solve.u8, idx: Solve.u8 }.Solve
	Solve.prove(
		vars,
		|v| {
			updated = Solve.update([v.a, v.b], v.idx, v.a // 0)
			v.idx.gte(2).implies(
				Solve.all([
					(updated.get(0) ?? v.a).eq(v.a),
					(updated.get(1) ?? v.b).eq(v.b),
				]),
			)
		},
	) == Ok(Proved)
}

# Variable shifts and rotations, including non-power-of-two width.
expect {
	pair = { x: Solve.uint(4), k: Solve.u8 }.Solve
	rot_roundtrip = Solve.prove(pair, |v| v.x.rotl_by(v.k).rotr_by(v.k).eq(v.x))
	non_pow2_shift = Solve.Uint.of_width(0b10110, 5).shl_by(Solve.Uint.from_u8(6)).eval()
	non_pow2_shr = Solve.Uint.of_width(0b10110, 5).shr_by(Solve.Uint.from_u8(6)).eval()
	rot_roundtrip == Ok(Proved) and non_pow2_shift == Ok(0b01100) and non_pow2_shr == Ok(0b01011)
}

# Zero-clause `bits` & `concat` and bit-counting `clz` / `ctz` / `popcount`.
expect {
	roundtrip = Solve.prove(
		Solve.map(Solve.u16, |x| { x: x }),
		|v| v.x.bits(8, 16).concat(v.x.bits(0, 8)).eq(v.x),
	)
	clz_ctz_bound = Solve.prove(
		Solve.map(Solve.u8, |x| { x: x }),
		|v| v.x.neq(0).implies((v.x.clz() + v.x.ctz()).lte(7)),
	)
	pop_bound = Solve.prove(
		Solve.map(Solve.u8, |x| { x: x }),
		|v| v.x.popcount().lte(8),
	)
	bad_slice = Solve.Uint.from_u8(1).bits(4, 4).eval()
	bad_hi = Solve.Uint.from_u8(1).bits(0, 9).eval()
	bad_concat = Solve.Uint.from_u32(1).concat(Solve.Uint.of_width(2, 33)).eval()
	clz_1bit = Solve.Uint.of_width(0, 1).clz().eval()
	roundtrip == Ok(Proved)
		and clz_ctz_bound == Ok(Proved)
		and pop_bound == Ok(Proved)
		and bad_slice == Err(BadWidth(0))
		and bad_hi == Err(BadWidth(9))
		and bad_concat == Err(BadWidth(65))
		and clz_1bit == Ok(1)
}

# Signed division & remainder match Roc I8..I64 truncation & overflow rules.
expect {
	vars = { a: Solve.uint(4), b: Solve.uint(4) }.Solve
	identity = Solve.prove(
		vars,
		|v| {
			guard = v.b.neq(0).both((v.a.eq(8).both(v.b.eq(15))).not())
			q = v.a.div_signed(v.b)
			r = v.a.rem_signed(v.b)
			guard.implies(q.times_signed(v.b).plus_signed(r).eq(v.a))
		},
	)
	neg_div = Solve.Uint.from_i8(-7).div_signed(Solve.Uint.from_i8(2)).eval_signed()
	neg_rem = Solve.Uint.from_i8(-7).rem_signed(Solve.Uint.from_i8(2)).eval_signed()
	pos_neg_rem = Solve.Uint.from_i8(7).rem_signed(Solve.Uint.from_i8(-2)).eval_signed()
	min_div_neg1 = Solve.Uint.from_i8(-128).div_signed(Solve.Uint.from_i8(-1)).eval_signed()
	identity == Ok(Proved)
		and neg_div == Ok(-3)
		and neg_rem == Ok(-1)
		and pos_neg_rem == Ok(1)
		and min_div_neg1 == Err(Overflow)
}

# Staged composite proof (`Solve.lemma`, `Solve.connector`, `Solve.lemmas_target`) across heterogeneous records.
expect {
	staged = Solve.lemmas_target(
		"staged-pipeline",
		[
			Solve.lemma({
				name: "stage-1-header",
				vars: { start: Solve.u16, len: Solve.u16 }.Solve,
				assumes: |v| v.start.plus_overflows(6).not().both((v.start + 6).lte(v.len)),
				proves: |v| (v.start + 6).lte(v.len),
				variable_names: ["start", "len"],
			}),
			Solve.connector({
				name: "header-to-entries",
				vars: { tiff: Solve.u16, len: Solve.u16, count: Solve.u16_in(0, 10) }.Solve,
				from: |v| v.tiff.lte(v.len),
				to: |v| v.tiff.lte(v.len).both(v.count.lte(10)),
			}),
			Solve.lemma({
				name: "stage-2-entries",
				vars: { base: Solve.u16_in(0, 1000), count: Solve.u16_in(0, 10) }.Solve,
				assumes: |_| Solve.truth(Bool.True),
				proves: |v| (v.base + v.count * 12).lte(1120),
			}),
		],
	)
	staged.name() == "staged-pipeline" and staged.kind() == Solve and staged.count() == 1
}

# ===========================================================================
# #139: Opt-in DRUP Certification API
# ===========================================================================

expect {
	safe_mid = Solve.prove_certified({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		claim: |v| {
			mid = v.lo + (v.hi - v.lo) // 2
			v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
		},
	})
	comm5 = Solve.prove_certified({
		vars: { a: Solve.uint(5), b: Solve.uint(5) }.Solve,
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
	})
	refuted = Solve.prove_certified({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		claim: |v| v.x.lt(200),
	})
	crashes = Solve.prove_certified({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		claim: |v| {
			mid = (v.lo + v.hi) // 2
			v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
		},
	})
	gave_up = Solve.prove_certified({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 40,
	})
	ok_mid = match safe_mid {
		Ok(Proved({ proof_steps })) => proof_steps > 0
		_ => Bool.False
	}
	ok_comm5 = match comm5 {
		Ok(Proved({ proof_steps })) => proof_steps > 0
		_ => Bool.False
	}
	ok_mid
		and ok_comm5
		and refuted == Ok(Refuted({ x: 200 }))
		and crashes == Ok(Crashes({ lo: 1, hi: 255 }))
		and (
			match gave_up {
				Ok(GaveUp(eff)) => eff.conflicts == 40
				_ => Bool.False
			}
		)
}

# ===========================================================================
# #138: QuickXplain UNSAT Cores, Crash-Sound Hypothesis Audit, Goal Seeding
# ===========================================================================

expect {
	diagnosis = Solve.find_or_core({
		vars: CoresAndQualityTests.proto_vars,
		base: |_| Solve.truth(Bool.True),
		rules: CoresAndQualityTests.proto_rules,
		budget: 10_000,
	})
	sat_case = Solve.find_or_core({
		vars: CoresAndQualityTests.proto_vars,
		base: |_| Solve.truth(Bool.True),
		rules: CoresAndQualityTests.proto_rules.take_first(9),
		budget: 10_000,
	})
	empty_rules = Solve.find_or_core({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		base: |v| v.x.lt(0),
		rules: [],
		budget: 1_000,
	})
	base_unsat = Solve.find_or_core({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		base: |v| v.x.lt(0),
		rules: [{ name: "x > 5", rule: |v| v.x.gt(5) }],
		budget: 1_000,
	})
	core_ok = match diagnosis {
		Ok(UnsatCore({ core, core_indices, calls, .. })) =>
			core == ["window <= 8", "in-flight fits in window", "burst needs >= 12 in flight"]
				and core_indices == [3, 4, 9]
				and calls == 16
		_ => Bool.False
	}
	sat_ok = match sat_case {
		Ok(Satisfiable(v)) =>
			v.acked.value() <= v.got.value()
				and v.got.value() <= v.sent.value()
				and v.window.value() >= 1
				and v.window.value() <= 8
				and v.sent.value() <= v.acked.value() + v.window.value()
		_ => Bool.False
	}
	empty_ok = match empty_rules {
		Ok(UnsatCore({ core: [], core_indices: [], calls: 1, .. })) => Bool.True
		_ => Bool.False
	}
	base_ok = match base_unsat {
		Ok(UnsatCore({ core: [], core_indices: [], calls: 2, .. })) => Bool.True
		_ => Bool.False
	}
	core_ok and sat_ok and empty_ok and base_ok
}

# Crash-sound `Solve.audit_hypotheses`:
# - Dropping a guard `y != 0` that protects `x // y == 1` causes a crash (`Failing` = SAT),
#   so `y != 0` MUST be retained in `used`!
# - Unused independent hypotheses go into `unused`.
# - Vacuous hypotheses extract exact conflicting core (even with crash guards).
expect {
	mid_audit = Solve.audit_hypotheses({
		vars: { lo: Solve.u16, hi: Solve.u16, stride: Solve.u16 }.Solve,
		hypotheses: [
			{ name: "lo <= hi", rule: |v| v.lo.lte(v.hi) },
			{ name: "hi <= 1000", rule: |v| v.hi.lte(1000) },
			{ name: "lo is even", rule: |v| (v.lo % 2).eq(0) },
			{ name: "stride > 0", rule: |v| v.stride.gt(0) },
		],
		claim: |v| {
			mid = v.lo.plus_wrap(v.hi.minus_wrap(v.lo) // 2)
			Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
		},
		budget: 10_000,
	})
	guard_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8, z: Solve.u8 }.Solve,
		hypotheses: [
			{ name: "y != 0", rule: |v| v.y.neq(0) },
			{ name: "x // y == 1", rule: |v| (v.x // v.y).eq(1) },
			{ name: "z > 0", rule: |v| v.z.gt(0) },
		],
		claim: |v| v.y.lte(v.x),
		budget: 10_000,
	})
	vac_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [
			{ name: "y != 0", rule: |v| v.y.neq(0) },
			{ name: "x // y == 1", rule: |v| (v.x // v.y).eq(1) },
			{ name: "x // y == 2", rule: |v| (v.x // v.y).eq(2) },
		],
		claim: |v| v.x.eq(99),
		budget: 10_000,
	})
	crash_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [{ name: "unguarded div", rule: |v| (v.x // v.y).eq(1) }],
		claim: |v| v.y.lte(v.x),
		budget: 10_000,
	})
	ok_mid = match mid_audit {
		Ok(Proved({ used, unused, witness, .. })) =>
			used == ["lo <= hi"] and unused == ["hi <= 1000", "lo is even", "stride > 0"] and witness.lo.value() <= witness.hi.value()
		_ => Bool.False
	}
	ok_guard = match guard_audit {
		Ok(Proved({ used, unused, witness, .. })) =>
			used == ["y != 0", "x // y == 1"] and unused == ["z > 0"] and witness.y.value() != 0 and witness.y.value() <= witness.x.value()
		_ => Bool.False
	}
	ok_vac = match vac_audit {
		Ok(Vacuous({ conflicting, conflicting_indices, .. })) =>
			conflicting == ["y != 0", "x // y == 1", "x // y == 2"] and conflicting_indices == [0, 1, 2]
		_ => Bool.False
	}
	ok_crash = match crash_audit {
		Ok(Crashes({ witness, .. })) => witness.y.value() == 0
		_ => Bool.False
	}
	ok_mid and ok_guard and ok_vac and ok_crash
}

# Lazy `Solve.mint_examples` + `Solve.prepare_named`:
# - Does not crash eagerly even on `Err(...)`.
# - Mints wrap-boundary seeds lazily when `Target.example` runs.
expect {
	lazy_err = Solve.mint_examples(
		Err(Malformed),
		[{ name: "deferred", revision: "1", assuming: [], extract: |v| v }],
	)
	seeds = Solve.mint_examples(
		CoresAndQualityTests.link_ready,
		[
			{ name: "wrap-first", revision: "1", assuming: [0], near: [0, 0, 0], within: 10_000, extract: CoresAndQualityTests.extract_link },
			{ name: "wrap-full", revision: "1", assuming: [0, 1], near: [500_000, 500_004, 500_008], within: 10_000, extract: CoresAndQualityTests.extract_link },
			{ name: "wrap-pending", revision: "1", assuming: [0, 2, 3], near: [999_999, 999_999, 999_999], within: 10_000, extract: CoresAndQualityTests.extract_link },
		],
	)
	t = Fuzz.target_with({
		name: "sliding-window-minted",
		examples: seeds,
		generator: CoresAndQualityTests.fast_link_generator,
		test: |s| if s.acked <= s.got and s.got <= s.sent and s.sent <= s.acked + 8 {
			Fuzz.keep
		} else {
			Fuzz.reject
		},
		show: Str.inspect,
	})
	e0 = Target.example(t, 0)
	e1 = Target.example(t, 1)
	e2 = Target.example(t, 2)
	lazy_err.len() == 1
		and Target.example_count(t) == 3
		and Target.show(t, e0.bytes) == "{ acked: 65528, got: 65528, sent: 65536 }"
		and Target.show(t, e1.bytes) == "{ acked: 524280, got: 524284, sent: 524288 }"
		and Target.show(t, e2.bytes) == "{ acked: 983039, got: 983047, sent: 983047 }"
}

# `FindTarget` and `AskTarget` expose `expect_mode`, `extra_names`, and `certify`.
expect {
	ft = Solve.find_target({
		name: "find-unsat-certified",
		vars: Solve.u8,
		claim: |x| x.gt(200).both(x.lt(100)),
		expect_mode: Unsatisfiable,
		certify: Bool.True,
	})
	at = Solve.ask_target({
		name: "ask-sat-core",
		vars: Solve.u8,
		claim: |x| x.lt(100),
		extras: |x| [x.eq(5), x.gt(10)],
		query: { near: [], assuming: [0, 1], within: 10_000 },
		expect_mode: Satisfiable,
		extra_names: ["x == 5", "x > 10"],
		certify: Bool.True,
	})
	ft.name() == "find-unsat-certified" and ft.kind() == Solve
		and at.name() == "ask-sat-core" and at.kind() == Solve
}

# ===========================================================================
# #140: Spec Quality Checks (`prove_when`, `cross_check*`, `prove_and_check`)
# ===========================================================================

expect {
	bounds = { lo: Solve.u32, hi: Solve.u32 }.Solve
	in_range = |v, f| {
		mid = f(v.lo, v.hi)
		Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
	}
	proved_ok = match Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.lte(v.hi),
		claim: |v| in_range(v, CoresAndQualityTests.careful_mid),
	}) {
		Ok(Proved({ witness, .. })) => witness.lo.value() <= witness.hi.value()
		_ => Bool.False
	}
	crashes_ok = Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.lte(v.hi),
		claim: |v| in_range(v, CoresAndQualityTests.naive_mid),
	}) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))
	vacuous_ok = match Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.gt(v.hi).both(v.lo.lt(v.hi)),
		claim: |_| Solve.truth(Bool.False),
	}) {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	given_crash_ok = match Solve.prove_when({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		given: |v| (v.lo - v.hi).eq(0),
		claim: |v| v.lo.eq(v.hi),
	}) {
		Ok(Crashes(v)) => v.lo.value() < v.hi.value()
		_ => Bool.False
	}
	gave_up_ok = match Solve.prove_when({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		given: |v| v.a.gt(0).both(v.b.gt(0)),
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 50,
	}) {
		Ok(GaveUp(eff)) => eff.conflicts == 50
		_ => Bool.False
	}
	proved_ok and crashes_ok and vacuous_ok and given_crash_ok and gave_up_ok
}

expect {
	lift_u32 = |{ lo, hi }| { lo: Solve.Uint.from_u32(lo), hi: Solve.Uint.from_u32(hi) }
	samples = [{ lo: 0.U32, hi: 0.U32 }, { lo: 10, hi: 20 }, { lo: 9, hi: 3 }]
	ok_u = Solve.cross_check({
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		lift: lift_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == Agreed({ checked: 2, rejected: 1 })
	disagreed_u = Solve.cross_check({
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		lift: lift_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.drifted_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == Disagreed({ input: { lo: 10, hi: 20 }, symbolic: 15, concrete: 16 })
	all_rej = Solve.cross_check({
		given: |v| v.lo.gt(v.hi).both(v.lo.lt(v.hi)),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		lift: lift_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == AllRejected({ rejected: 3 })
	ok_s = Solve.cross_check_signed({
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_signed(v.b),
		lift: |{ a, b }| { a: Solve.Uint.from_i8(a), b: Solve.Uint.from_i8(b) },
		concrete: |{ a, b }| (a + b).to_i64(),
		inputs: [{ a: 10.I8, b: -3.I8 }, { a: -5.I8, b: -7.I8 }],
	}) == Agreed({ checked: 2, rejected: 0 })
	ok_c = Solve.cross_check_claim({
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.lt_signed(v.b),
		lift: |{ a, b }| { a: Solve.Uint.from_i8(a), b: Solve.Uint.from_i8(b) },
		concrete: |{ a, b }| a < b,
		inputs: [{ a: -10.I8, b: 3.I8 }, { a: 5.I8, b: -2.I8 }],
	}) == Agreed({ checked: 2, rejected: 0 })
	ok_u and disagreed_u and all_rej and ok_s and ok_c
}

expect {
	paired = Solve.prove_and_check({
		name: "midpoint",
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		claim: |v| {
			mid = CoresAndQualityTests.careful_mid(v.lo, v.hi)
			Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
		},
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		generator: { lo: CoresAndQualityTests.u32_gen, hi: CoresAndQualityTests.u32_gen }.Fuzz,
		lift: |{ lo, hi }| { lo: Solve.Uint.from_u32(lo), hi: Solve.Uint.from_u32(hi) },
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		show: Str.inspect,
		seed: Seeded(|v| { lo: v.lo.value().to_u32_wrap(), hi: v.hi.value().to_u32_wrap() }),
	})
	m0 = paired.get(0)
	m1 = paired.get(1)
	match (m0, m1) {
		(Ok(p), Ok(c)) =>
			paired.count() == 2
				and p.name() == "midpoint-proof" and p.kind() == Solve
				and c.name() == "midpoint-check" and c.kind() == Property
				and c.paired_target() == "midpoint-proof"
				and c.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
				and c.example_count() == 1
				and c.example(0).name == "midpoint-witness"
				and c.show(c.example(0).bytes) != ""
		_ => Bool.False
	}
}

# ===========================================================================
# #141 & SymbolicModel helpers: `diagnose_gave_up`, `pure`, `has_bounded_decls`,
# `prove_detailed`, `find_detailed`
# ===========================================================================

expect {
	diag_mul = Solve.diagnose_gave_up(
		{ a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		|v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		Prove,
	)
	diag_bad = Solve.diagnose_gave_up(
		{ a: Solve.u8, b: Solve.u16 }.Solve,
		|v| v.a.eq(v.b),
		Prove,
	)
	ok_mul = match diag_mul {
		Ok(d) =>
			d.kind == NonlinearArithmetic
				and d.nonlinear_share_pct >= 40
				and d.total_clauses > 0
				and (d.hotspots.first().map_ok(|h| h.op_name) == Ok("multiply_wrap"))
				and !d.suggestions.is_empty()
		Err(_) => Bool.False
	}
	ok_mul and diag_bad == Err(WidthMismatch({ left: 8, right: 16 }))
}

expect {
	unbounded_pure = Solve.pure(42)
	unbounded_vars = { x: Solve.u8, y: Solve.u16, b: Solve.bool }.Solve
	bounded_vars = Solve.u64_in(0, 100)
	pd = Solve.prove_detailed(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| {
			s = (v.x.plus_wrap(v.y)).shared()
			s.eq(v.y.plus_wrap(v.x))
		},
		10_000,
	)
	fd = Solve.find_detailed(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| (v.x + v.y).eq(44),
		10_000,
	)
	ok_pd = match pd {
		Ok(r) => r.outcome == Proved and r.bits == 16 and r.vars > 0 and r.clauses > 0 and r.definitions == 1
		Err(_) => Bool.False
	}
	ok_fd = match fd {
		Ok(r) => match r.outcome {
			Found(v) => v.x.value() + v.y.value() == 44 and r.bits == 16 and r.definitions == 0 and r.clauses > 0
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
	!Solve.has_bounded_decls(unbounded_pure)
		and !Solve.has_bounded_decls(unbounded_vars)
		and Solve.has_bounded_decls(bounded_vars)
		and ok_pd
		and ok_fd
}

# Additional coverage: budget exhaustion in find_or_core & audit_hypotheses,
# cross_check crash branches, target constructors, prove_and_check Unseeded/Seeded.
expect {
	hard_core = Solve.find_or_core({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		base: |v| v.a.times_wrap(v.b).neq(v.b.times_wrap(v.a)),
		rules: [{ name: "a > 0", rule: |v| v.a.gt(0) }],
		budget: 20,
	})
	hard_audit = Solve.audit_hypotheses({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		hypotheses: [{ name: "a > 0", rule: |v| v.a.gt(0) }],
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 20,
	})
	refuted_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [{ name: "x < 10", rule: |v| v.x.lt(10) }],
		claim: |v| v.x.lt(5),
		budget: 1_000,
	})
	(
		match hard_core {
			Ok(GaveUp({ calls: 1, effort })) => effort.conflicts == 20
			_ => Bool.False
		}
	)
		and (
			match hard_audit {
				Ok(GaveUp({ calls: 1, effort })) => effort.conflicts == 20
				_ => Bool.False
			}
		)
		and (
			match refuted_audit {
				Ok(Refuted({ witness, .. })) => witness.x.value() >= 5 and witness.x.value() < 10
				_ => Bool.False
			}
		)
}

expect {
	lift_u8 = |{ x, y }| { x: Solve.Uint.from_u8(x), y: Solve.Uint.from_u8(y) }
	given_crash = Solve.cross_check({
		given: |v| (v.x // v.y).eq(1),
		symbolic: |v| v.x + v.y,
		lift: lift_u8,
		concrete: |{ x, y }| (x + y).to_u64(),
		inputs: [{ x: 1.U8, y: 0.U8 }],
	})
	sym_crash = Solve.cross_check({
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.x // v.y,
		lift: lift_u8,
		concrete: |{ x, y }| x.to_u64() + y.to_u64(),
		inputs: [{ x: 1.U8, y: 0.U8 }],
	})
	unsigned_t = Solve.cross_check_target({
		name: "unsigned-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_wrap(v.b),
		generator: { a: Fuzz.u8, b: Fuzz.u8 }.Fuzz,
		lift: |{ a, b }| { a: Solve.Uint.from_u8(a), b: Solve.Uint.from_u8(b) },
		concrete: |{ a, b }| a.plus_wrap(b).to_u64(),
		show: Str.inspect,
		paired_target_name: "unsigned-proof",
	})
	signed_t = Solve.cross_check_signed_target({
		name: "signed-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_signed(v.b),
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		lift: |{ a, b }| { a: Solve.Uint.from_i8(a), b: Solve.Uint.from_i8(b) },
		concrete: |{ a, b }| a.to_i64() + b.to_i64(),
		show: Str.inspect,
		paired_target_name: "signed-proof",
	})
	claim_t = Solve.cross_check_claim_target({
		name: "claim-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.lt_signed(v.b),
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		lift: |{ a, b }| { a: Solve.Uint.from_i8(a), b: Solve.Uint.from_i8(b) },
		concrete: |{ a, b }| a < b,
		show: Str.inspect,
	})
	pt = Solve.prove_target({
		name: "pt-cert-vac",
		vars: Solve.u8,
		claim: |x| x.lt(10).implies(x.lt(20)),
		certify: Bool.True,
		vacuity: Check,
	})
	pwt = Solve.prove_when_target({
		name: "pwt-cert-nec",
		vars: Solve.u8,
		given: |x| x.lt(10),
		claim: |x| x.plus_wrap(1).eq(Solve.Uint.from_u8(1).plus_wrap(x)),
		certify: Bool.True,
		check_necessity: Bool.True,
	})
	suite_t = Solve.suite_target({
		name: "spec-suite",
		claims: [
			Solve.prove_when_spec({
				name: "pws-1",
				vars: Solve.u8,
				given: |x| x.lt(10),
				claim: |x| x.lt(20),
				certify: Bool.True,
				check_necessity: Bool.True,
			}),
		],
	})
	unseeded_pc = Solve.prove_and_check({
		name: "mid-unseeded",
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		claim: |v| {
			mid = CoresAndQualityTests.careful_mid(v.lo, v.hi)
			Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
		},
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		generator: { lo: CoresAndQualityTests.u32_gen, hi: CoresAndQualityTests.u32_gen }.Fuzz,
		lift: |{ lo, hi }| { lo: Solve.Uint.from_u32(lo), hi: Solve.Uint.from_u32(hi) },
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		show: Str.inspect,
	})
	(
		match given_crash {
			GivenCrashed({ problem: DivByZero, .. }) => Bool.True
			_ => Bool.False
		}
	)
		and (
			match sym_crash {
				SymbolicCrashed({ problem: DivByZero, .. }) => Bool.True
				_ => Bool.False
			}
		)
		and unsigned_t.paired_target() == "unsigned-proof"
		and unsigned_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and signed_t.paired_target() == "signed-proof"
		and signed_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and claim_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and pt.name() == "pt-cert-vac"
		and pwt.name() == "pwt-cert-nec"
		and suite_t.name() == "spec-suite"
		and unseeded_pc.count() == 2
		and (unseeded_pc.get(1).map_ok(|t| t.example_count()) == Ok(0))
}

expect {
	diag_search = Solve.diagnose_gave_up(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| v.x.lt(v.y),
		Find,
	)
	match diag_search {
		Ok(d) => d.kind == SearchBudget and d.total_clauses > 0 and !d.suggestions.is_empty()
		Err(_) => Bool.False
	}
}
