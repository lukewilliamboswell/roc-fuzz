## Internal forward DRUP (RUP + deletion) proof verifier.
## Audits `rocsat`'s `new_with_proof` / `proof_bytes` output against
## flat DIMACS clauses without trusting the SAT solver.
import sat.Rocsat
import Term
import Circuit
import Blast

RupCheck := [].{
	Step : [Add(List(I32)), Del(List(I32))]

	## Parse text DRAT proof bytes (`l1 l2 ... 0\n` or `d l1 l2 ... 0\n`).
	parse_proof : List(U8) -> Try(List(Step), [BadProof(U64)])
	parse_proof = |bytes| {
		var $steps = []
		var $i = 0
		n = bytes.len()
		while $i < n {
			while $i < n and is_ws(bytes.get($i) ?? 0) {
				$i = $i + 1
			}
			if $i < n {
				step_idx = $steps.len()
				b = bytes.get($i) ?? 0
				is_del = b == 'd'
				if is_del {
					if $i + 1 >= n or !is_ws(bytes.get($i + 1) ?? 0) {
						return Err(BadProof(step_idx))
					}
					$i = $i + 1
				}
				var $lits = []
				var $done = Bool.False
				while !$done {
					while $i < n and is_ws(bytes.get($i) ?? 0) {
						$i = $i + 1
					}
					if $i >= n {
						return Err(BadProof(step_idx))
					}
					match read_i32(bytes, $i) {
						Ok((lit, next_i)) => {
							$i = next_i
							if lit == 0 {
								$done = Bool.True
							} else {
								$lits = $lits.append(lit)
							}
						}
						Err(_) => return Err(BadProof(step_idx))
					}
				}
				$steps = $steps.append(
					if is_del {
						Del($lits)
					} else {
						Add($lits)
					},
				)
			}
		}
		Ok($steps)
	}

	is_ws : U8 -> Bool
	is_ws = |b| b == ' ' or b == '\n' or b == '\r' or b == '\t'

	read_i32 : List(U8), U64 -> Try((I32, U64), [BadToken])
	read_i32 = |bytes, start| {
		n = bytes.len()
		var $i = start
		var $neg = Bool.False
		if (bytes.get($i) ?? 0) == '-' {
			$neg = Bool.True
			$i = $i + 1
		}
		var $val = 0.I64
		var $digits = 0
		var $reading = Bool.True
		while $i < n and $reading {
			c = bytes.get($i) ?? 0
			if c >= '0' and c <= '9' {
				$val = $val * 10 + (c - '0').to_i64()
				if $val > 2_147_483_647 {
					return Err(BadToken)
				}
				$digits = $digits + 1
				$i = $i + 1
			} else {
				$reading = Bool.False
			}
		}
		if $digits == 0 or ($neg and $val == 0) {
			Err(BadToken)
		} else {
			signed = if $neg {
				-$val
			} else {
				$val
			}
			Ok((signed.to_i32_wrap(), $i))
		}
	}

	## Convert signed DIMACS literal `±v` (1-based) to `0..2*num_vars-1` (`2*(v-1) + sign`).
	enc : I32 -> U64
	enc = |lit| {
		v = lit.abs().to_u64_wrap() - 1
		if lit > 0 {
			2 * v
		} else {
			2 * v + 1
		}
	}

	## Parse flat 0-terminated clause list into nested encoded clauses + max var.
	decode_flat : List(I32) -> (U64, List(List(U64)))
	decode_flat = |flat| {
		var $clauses = []
		var $cur = []
		var $max_v = 0
		for lit in flat {
			if lit == 0 {
				$clauses = $clauses.append($cur)
				$cur = []
			} else {
				v = lit.abs().to_u64_wrap()
				if v > $max_v {
					$max_v = v
				}
				$cur = $cur.append(enc(lit))
			}
		}
		if !$cur.is_empty() {
			$clauses = $clauses.append($cur)
		}
		($max_v, $clauses)
	}

	## Order-independent 64-bit hash of a clause's literals for O(1) deletion lookup.
	clause_hash : List(U64) -> U64
	clause_hash = |lits| lits.fold(lits.len(), |acc, l| acc.plus_wrap((l + 1).times_wrap(0x9E3779B97F4A7C15)))

	## Verify a DRUP proof and map any failure to `InvalidProof(step_index)`.
	verify : List(I32), List(U8) -> Try(U64, [InvalidProof(U64)])
	verify = |flat_cnf, proof_bytes| match verify_drup_detail(flat_cnf, proof_bytes) {
		Ok(steps) => Ok(steps)
		Err(BadProof(step)) => Err(InvalidProof(step))
		Err(NotRup(step)) => Err(InvalidProof(step))
		Err(NoEmptyClause(steps)) => Err(InvalidProof(steps))
	}

	## Forward DRUP verifier returning detailed failure categories.
	verify_drup : List(I32), List(U8) -> Try(U64, [BadProof, NotRup(U64), NoEmptyClause])
	verify_drup = |flat_cnf, proof_bytes| match verify_drup_detail(flat_cnf, proof_bytes) {
		Ok(steps) => Ok(steps)
		Err(BadProof(_)) => Err(BadProof)
		Err(NotRup(step)) => Err(NotRup(step))
		Err(NoEmptyClause(_)) => Err(NoEmptyClause)
	}

	verify_drup_detail : List(I32), List(U8) -> Try(U64, [BadProof(U64), NotRup(U64), NoEmptyClause(U64)])
	verify_drup_detail = |flat_cnf, proof_bytes| {
		steps = parse_proof(proof_bytes)?
		(max_v0, orig) = decode_flat(flat_cnf)
		var $max_v = max_v0
		for step in steps {
			lits = match step {
				Add(ls) => ls
				Del(ls) => ls
			}
			for l in lits {
				v = l.abs().to_u64_wrap()
				if v > $max_v {
					$max_v = v
				}
			}
		}

		var $db = []
		var $alive = []
		var $units = []
		var $watches = List.repeat([], 2 * $max_v)
		var $index = Dict.empty()
		var $has_empty = Bool.False

		add_to_db = |db, alive, units, watches, index, has_empty, clause| {
			cid = db.len()
			db1 = db.append(clause)
			alive1 = alive.append(Bool.True)
			h = clause_hash(clause)
			index1 = index.insert(h, (index.get(h) ?? []).append(cid))
			if clause.is_empty() {
				(db1, alive1, units, watches, index1, Bool.True)
			} else if clause.len() == 1 {
				(db1, alive1, units.append(cid), watches, index1, has_empty)
			} else {
				l0 = clause.get(0) ?? 0
				l1 = clause.get(1) ?? 0
				rep0 = watches.replace(l0, []) ?? { list: watches, prev: [] }
				w0 = rep0.list.set(l0, rep0.prev.append(cid)) ?? rep0.list
				rep1 = w0.replace(l1, []) ?? { list: w0, prev: [] }
				w1 = rep1.list.set(l1, rep1.prev.append(cid)) ?? rep1.list
				(db1, alive1, units, w1, index1, has_empty)
			}
		}

		for clause in orig {
			(d1, a1, u1, w1, idx1, e1) = add_to_db($db, $alive, $units, $watches, $index, $has_empty, clause)
			$db = d1
			$alive = a1
			$units = u1
			$watches = w1
			$index = idx1
			$has_empty = e1
		}

		# Value array: 0 = unassigned, 1 = true, 2 = false (indexed by encoded lit).
		var $vals = List.repeat(0.U8, 2 * $max_v)

		check_rup = |db_in, alive, units, watches_in, has_empty, vals_in, clause| {
			if has_empty {
				return (db_in, watches_in, vals_in, Bool.True)
			}
			var $cdb = db_in
			var $cwatches = watches_in
			var $cvals = vals_in
			var $trail = []
			var $conflict = Bool.False

			# Enqueue unit clauses from db first.
			for ucid in units {
				if (alive.get(ucid) ?? Bool.False) and !$conflict {
					u = ($cdb.get(ucid) ?? []).get(0) ?? 0
					st = $cvals.get(u) ?? 0
					if st == 2 {
						$conflict = Bool.True
					} else if st == 0 {
						$cvals = $cvals.set(u, 1) ?? $cvals
						$cvals = $cvals.set(u.bitwise_xor(1), 2) ?? $cvals
						$trail = $trail.append(u)
					}
				}
			}

			# Assume negation of every literal in `clause`.
			for lit in clause {
				if !$conflict {
					neg = lit.bitwise_xor(1)
					st = $cvals.get(neg) ?? 0
					if st == 2 {
						$conflict = Bool.True
					} else if st == 0 {
						$cvals = $cvals.set(neg, 1) ?? $cvals
						$cvals = $cvals.set(lit, 2) ?? $cvals
						$trail = $trail.append(neg)
					}
				}
			}

			# Unit propagation using 2-watched literals.
			var $q = 0
			while $q < $trail.len() and !$conflict {
				p = $trail.get($q) ?? 0
				$q = $q + 1
				false_lit = p.bitwise_xor(1)
				rep_w = $cwatches.replace(false_lit, []) ?? { list: $cwatches, prev: [] }
				$cwatches = rep_w.list
				wlist = rep_w.prev
				var $kept = []
				var $i = 0
				while $i < wlist.len() {
					cid = wlist.get($i) ?? 0
					$i = $i + 1
					if (!(alive.get(cid) ?? Bool.False)) {
						# Drop dead clause from watch list.
					} else if $conflict {
						$kept = $kept.append(cid)
					} else {
						cl = $cdb.get(cid) ?? []
						c0 = cl.get(0) ?? 0
						c1 = cl.get(1) ?? 0
						(cl1, other) = if c0 == false_lit {
							swapped = (cl.set(0, c1) ?? cl).set(1, c0) ?? cl
							$cdb = $cdb.set(cid, swapped) ?? $cdb
							(swapped, c1)
						} else {
							(cl, c0)
						}
						if ($cvals.get(other) ?? 0) == 1 {
							$kept = $kept.append(cid)
						} else {
							var $k = 2
							var $found = Bool.False
							while $k < cl1.len() and !$found {
								lk = cl1.get($k) ?? 0
								if ($cvals.get(lk) ?? 0) != 2 {
									cl2 = (cl1.set(1, lk) ?? cl1).set($k, false_lit) ?? cl1
									$cdb = $cdb.set(cid, cl2) ?? $cdb
									rep_lk = $cwatches.replace(lk, []) ?? { list: $cwatches, prev: [] }
									$cwatches = rep_lk.list.set(lk, rep_lk.prev.append(cid)) ?? rep_lk.list
									$found = Bool.True
								}
								$k = $k + 1
							}
							if !$found {
								$kept = $kept.append(cid)
								if ($cvals.get(other) ?? 0) == 2 {
									$conflict = Bool.True
								} else {
									$cvals = $cvals.set(other, 1) ?? $cvals
									$cvals = $cvals.set(other.bitwise_xor(1), 2) ?? $cvals
									$trail = $trail.append(other)
								}
							}
						}
					}
				}
				$cwatches = $cwatches.set(false_lit, $kept) ?? $cwatches
			}

			# Undo trail.
			for p in $trail {
				$cvals = $cvals.set(p, 0) ?? $cvals
				$cvals = $cvals.set(p.bitwise_xor(1), 0) ?? $cvals
			}

			($cdb, $cwatches, $cvals, $conflict)
		}

		var $step_idx = 0
		var $derived_empty = $has_empty
		for step in steps {
			if !$derived_empty {
				match step {
					Add(signed_lits) => {
						encoded = signed_lits.map(enc)
						(d1, w1, v1, ok) = check_rup($db, $alive, $units, $watches, $has_empty, $vals, encoded)
						$db = d1
						$watches = w1
						$vals = v1
						if !ok {
							return Err(NotRup($step_idx))
						}
						if encoded.is_empty() {
							$derived_empty = Bool.True
						} else {
							(d2, a2, u2, w2, idx2, e2) = add_to_db($db, $alive, $units, $watches, $index, $has_empty, encoded)
							$db = d2
							$alive = a2
							$units = u2
							$watches = w2
							$index = idx2
							$has_empty = e2
						}
					}
					Del(signed_lits) => {
						encoded = signed_lits.map(enc)
						h = clause_hash(encoded)
						bucket = $index.get(h) ?? []
						if !bucket.is_empty() {
							target = encoded.sort()
							var $j = bucket.len()
							var $deleted = Bool.False
							while $j > 0 and !$deleted {
								$j = $j - 1
								cid = bucket.get($j) ?? 0
								if $alive.get(cid) ?? Bool.False {
									cl = $db.get(cid) ?? []
									if cl.len() == target.len() and cl.sort() == target {
										$alive = $alive.set(cid, Bool.False) ?? $alive
										$deleted = Bool.True
									}
								}
							}
						}
					}
				}
			}
			$step_idx = $step_idx + 1
		}

		if $derived_empty {
			Ok($step_idx)
		} else {
			Err(NoEmptyClause($step_idx))
		}
	}
}

# 0-conflict level-0 UNSAT `"0\n"` is accepted when propagation derives a conflict,
# and rejected on satisfiable clauses.
expect {
	RupCheck.verify_drup([1, 0, -1, 0], "0\n".to_utf8()) == Ok(1)
		and RupCheck.verify_drup([1, 2, 0, -1, 0, -2, 0], "0\n".to_utf8()) == Ok(1)
		and RupCheck.verify_drup([1, 2, 0], "0\n".to_utf8()) == Err(NotRup(0))
		and RupCheck.verify([1, 2, 0], "0\n".to_utf8()) == Err(InvalidProof(0))
}

# Tampered proofs, missing empty clause, and malformed DRAT text are rejected.
expect {
	sat_cnf = [1, 2, 0, -1, 2, 0]
	unsat_cnf = [1, 2, 0, -1, 2, 0, 1, -2, 0, -1, -2, 0]
	RupCheck.verify_drup(sat_cnf, "1 0\n0\n".to_utf8()) == Err(NotRup(0))
		and RupCheck.verify_drup(sat_cnf, "2 0\n0\n".to_utf8()) == Err(NotRup(1))
		and RupCheck.verify_drup(unsat_cnf, "2 0\n0\n".to_utf8()) == Ok(2)
		and RupCheck.verify_drup(unsat_cnf, "2 0\n".to_utf8()) == Err(NoEmptyClause)
		and RupCheck.verify_drup(unsat_cnf, "d1 0\n".to_utf8()) == Err(BadProof)
		and RupCheck.verify(unsat_cnf, "2 0\n".to_utf8()) == Err(InvalidProof(1))
}

# Real `Rocsat.new_with_proof` round-trip over a bit-blasted `Blast.holds` claim.
expect {
	lo = Var(0, 8)
	hi = Var(1, 8)
	mid = Arith(Plus, lo, Arith(Div, Arith(Minus, hi, lo), Const(2, 8)))
	claim = Implies(Compare(Lte, lo, hi), All([Compare(Lte, lo, mid), Compare(Lte, mid, hi)]))
	net0 = Circuit.new({})
	(net1, w_lo) = Circuit.input(net0, 8)
	(net2, w_hi) = Circuit.input(net1, 8)
	match Term.elaborate(claim) {
		Ok(elab) => match Blast.holds(net2, [w_lo, w_hi], elab) {
			Ok((net3, holds)) => {
				flat = net3.clauses.append(-holds).append(0)
				match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
					Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
						Ok((sat1, Unsat, _)) => match RupCheck.verify(flat, Rocsat.proof_bytes(sat1)) {
							Ok(steps) => steps > 0
							Err(_) => Bool.False
						}
						_ => Bool.False
					}
					Err(_) => Bool.False
				}
			}
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}

# Real `Rocsat.new_with_proof` zero-conflict level-0 UNSAT `"0\n"` and 0-conflict
# bit-blasted UNSAT round-trips.
expect {
	empty_flat = [0]
	empty_ok = match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), empty_flat) {
		Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
			Ok((sat1, Unsat, spent)) => {
				proof = Rocsat.proof_bytes(sat1)
				spent.conflicts == 0 and proof == "0\n".to_utf8() and RupCheck.verify(empty_flat, proof) == Ok(1)
			}
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
	net0 = Circuit.new({})
	(net1, w_x) = Circuit.input(net0, 8)
	claim = Compare(Lt, Var(0, 8), Var(0, 8))
	blast_ok = match Blast.holds(net1, [w_x], claim) {
		Ok((net2, holds)) => {
			flat = net2.clauses.append(holds).append(0)
			match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
				Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
					Ok((sat1, Unsat, spent)) => match RupCheck.verify(flat, Rocsat.proof_bytes(sat1)) {
						Ok(steps) => spent.conflicts == 0 and steps > 0
						Err(_) => Bool.False
					}
					_ => Bool.False
				}
				Err(_) => Bool.False
			}
		}
		Err(_) => Bool.False
	}
	empty_ok and blast_ok
}

# Real multi-hundred-conflict 5-bit `TimesWrap` commutativity DRUP proof (with deletions).
expect {
	net0 = Circuit.new({})
	(net1, wa) = Circuit.input(net0, 5)
	(net2, wb) = Circuit.input(net1, 5)
	a = Var(0, 5)
	b = Var(1, 5)
	claim = Compare(Eq, Arith(TimesWrap, a, b), Arith(TimesWrap, b, a))
	match Blast.holds(net2, [wa, wb], claim) {
		Ok((net3, holds)) => {
			flat = net3.clauses.append(-holds).append(0)
			match Rocsat.add_clauses_flat(Rocsat.new_with_proof({}), flat) {
				Ok(sat0) => match Rocsat.solve_with(sat0, { assumptions: [], preferred: [], max_conflicts: U64.highest }) {
					Ok((sat1, Unsat, spent)) => match RupCheck.verify_drup(flat, Rocsat.proof_bytes(sat1)) {
						Ok(steps) => spent.conflicts > 100 and steps > 100
						Err(_) => Bool.False
					}
					_ => Bool.False
				}
				Err(_) => Bool.False
			}
		}
		Err(_) => Bool.False
	}
}
