## Test-only `Term -> SMT-LIB2` (`QF_BV`) serializer and 8/16/32/64-bit
## differential test corpus.
##
## Every numeric term translates to `(val_bv, def_bool)` and every claim to
## `(val_bool, def_bool)` matching `Term.eval` / `Blast.holds` semantics:
## - `Div`, `Rem`, `SignedDiv` gate `def` on `divisor != 0` (and not `I_MIN / -1`).
## - `Shift` reduces fixed shift counts modulo width (`count % W`).
## - `ShiftBy` reduces variable shift counts modulo `W` in `max(W, Wc, 7)` bits.
## - `All`, `Any`, `Implies`, `Choose`, `Select`, `SelectOr`, `Update` preserve
##   exact short-circuiting definedness.
## - Subterms are SSA-bound (`declare-const` + `assert (= ...)`) to keep DAGs
##   linear for Z3 / Bitwuzla.
import solver.Term
import solver.Engine

SmtValidate := [].{
	QueryMode : [Holding, Failing]

	SmtSort : [WordSort(U8), BitSort]

	SmtRef : { val : Str, def : Str, sort : SmtSort }

	EmitState : {
		next_id : U64,
		lines : List(Str),
		decls : List(Engine.Decl),
		frame : List(SmtRef),
	}

	Case : {
		name : Str,
		width : U8,
		decls : List(Engine.Decl),
		term : Term,
		budget : U64,
		allow_gave_up : Bool,
	}

	# -- SMT-LIB2 (QF_BV) Emitter ---------------------------------------------

	bv_const : U64, U8 -> Str
	bv_const = |value, width| "(_ bv${value.to_str()} ${width.to_str()})"

	bv_sort : U8 -> Str
	bv_sort = |width| "(_ BitVec ${width.to_str()})"

	smt_sort_str : SmtSort -> Str
	smt_sort_str = |sort| match sort {
		WordSort(w) => bv_sort(w)
		BitSort => "Bool"
	}

	bits_needed : U64 -> U8
	bits_needed = |n| if n == 0 {
		1
	} else {
		(64 - n.count_leading_zero_bits().to_u64()).to_u8_wrap()
	}

	zext_to : Str, U8, U8 -> Str
	zext_to = |expr, from, to| if to <= from {
		expr
	} else {
		"((_ zero_extend ${(to - from).to_str()}) ${expr})"
	}

	sext_to : Str, U8, U8 -> Str
	sext_to = |expr, from, to| if to <= from {
		expr
	} else {
		"((_ sign_extend ${(to - from).to_str()}) ${expr})"
	}

	bind_temp : EmitState, SmtSort, Str, Str -> (EmitState, SmtRef)
	bind_temp = |state, sort, val_expr, def_expr| {
		id = state.next_id
		val_name = "_t${id.to_str()}_v"
		def_name = "_t${id.to_str()}_d"
		added = [
			"(declare-const ${val_name} ${smt_sort_str(sort)})",
			"(declare-const ${def_name} Bool)",
			"(assert (= ${val_name} ${val_expr}))",
			"(assert (= ${def_name} ${def_expr}))",
		]
		(
			{ ..state, next_id: id + 1, lines: state.lines.concat(added) },
			{ val: val_name, def: def_name, sort },
		)
	}

	bind_bv_expr : EmitState, U8, Str -> (EmitState, Str)
	bind_bv_expr = |state, width, expr| {
		id = state.next_id
		name = "_h${id.to_str()}"
		added = [
			"(declare-const ${name} ${bv_sort(width)})",
			"(assert (= ${name} ${expr}))",
		]
		({ ..state, next_id: id + 1, lines: state.lines.concat(added) }, name)
	}

	and_list : List(Str) -> Str
	and_list = |items| match items {
		[] => "true"
		[single] => single
		_ => "(and ${Str.join_with(items, " ")})"
	}

	or_list : List(Str) -> Str
	or_list = |items| match items {
		[] => "false"
		[single] => single
		_ => "(or ${Str.join_with(items, " ")})"
	}

	in_bounds_expr : Str, U8, U64 -> Str
	in_bounds_expr = |idx_val, wi, len| if len == 0 {
		"false"
	} else if wi < 64 and (1.U64).shl_wrap(wi) <= len {
		"true"
	} else {
		m = if wi > bits_needed(len) {
			wi
		} else {
			bits_needed(len)
		}
		"(bvult ${zext_to(idx_val, wi, m)} ${bv_const(len, m)})"
	}

	## Emit a complete `QF_BV` SMT-LIB2 script ending with `(check-sat)`.
	to_smt2 : List(Engine.Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2 = |decls, raw, mode| emit_query(decls, raw, mode, [], Bool.False)

	## Emit a `QF_BV` query that also appends `(get-value (...))` for all declared vars + `(def, val)`.
	to_smt2_get_values : List(Engine.Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2_get_values = |decls, raw, mode| emit_query(decls, raw, mode, [], Bool.True)

	## Emit a `QF_BV` query pinning all declared variables to concrete values, to verify a model.
	model_check_smt2 : List(Engine.Decl), Term, List(U64), QueryMode -> Try(Str, Term.Fault)
	model_check_smt2 = |decls, raw, concrete, mode| emit_query(decls, raw, mode, concrete, Bool.False)

	emit_query : List(Engine.Decl), Term, QueryMode, List(U64), Bool -> Try(Str, Term.Fault)
	emit_query = |decls, raw, mode, pinned_values, with_get_values| {
		term = Term.elaborate(raw)?
		var $lines = ["(set-logic QF_BV)"]
		var $domain_checks = []
		var $var_names = []
		var $id = 0.U64
		for decl in decls {
			vname = "v${$id.to_str()}"
			$var_names = $var_names.append(vname)
			match decl.sort {
				Flag => {
					$lines = $lines.append("(declare-const ${vname} Bool)")
				}
				Number(width) => {
					Term.good_width(width)?
					if decl.lo > decl.hi or decl.hi > Term.mask(width) {
						return Err(BadRange({ lo: decl.lo, hi: decl.hi, width }))
					}
					$lines = $lines.append("(declare-const ${vname} ${bv_sort(width)})")
					if decl.lo > 0 {
						$domain_checks = $domain_checks.append("(bvule ${bv_const(decl.lo, width)} ${vname})")
					}
					if decl.hi < Term.mask(width) {
						$domain_checks = $domain_checks.append("(bvule ${vname} ${bv_const(decl.hi, width)})")
					}
				}
			}
			$id = $id + 1
		}
		if !pinned_values.is_empty() {
			if pinned_values.len() != decls.len() {
				return Err(Malformed)
			}
			var $pi = 0.U64
			for decl in decls {
				vname = "v${$pi.to_str()}"
				val = pinned_values.get($pi) ?? 0
				match decl.sort {
					Flag => {
						bstr = if val != 0 {
							"true"
						} else {
							"false"
						}
						$lines = $lines.append("(assert (= ${vname} ${bstr}))")
					}
					Number(width) => {
						$lines = $lines.append("(assert (= ${vname} ${bv_const(val.bitwise_and(Term.mask(width)), width)}))")
					}
				}
				$pi = $pi + 1
			}
		}
		init_state : EmitState
		init_state = { next_id: 0, lines: $lines, decls, frame: [] }
		(state1, root) = emit(init_state, term)?
		match root.sort {
			BitSort => {}
			WordSort(_) => return Err(Malformed)
		}
		var $out = state1.lines
		for cond in $domain_checks {
			$out = $out.append("(assert ${cond})")
		}
		$out = match mode {
			Holding => $out.append("(assert (and ${root.def} ${root.val}))")
			Failing => $out.append("(assert (not (and ${root.def} ${root.val})))")
		}
		$out = $out.append("(check-sat)")
		if with_get_values {
			val_names = $var_names.concat([root.def, root.val])
			$out = $out.append("(get-value (${Str.join_with(val_names, " ")}))")
		}
		Ok(Str.join_with($out, "\n"))
	}

	emit_word : EmitState, Term -> Try((EmitState, Str, Str, U8), Term.Fault)
	emit_word = |state, term| {
		(s1, ref) = emit(state, term)?
		match ref.sort {
			WordSort(w) => Ok((s1, ref.val, ref.def, w))
			BitSort => Err(Malformed)
		}
	}

	emit_words : EmitState, Term, Term -> Try((EmitState, Str, Str, Str, Str, U8), Term.Fault)
	emit_words = |state, a, b| {
		(s1, va, da, wa) = emit_word(state, a)?
		(s2, vb, db, wb) = emit_word(s1, b)?
		if wa == wb {
			Ok((s2, va, da, vb, db, wa))
		} else {
			Err(WidthMismatch({ left: wa, right: wb }))
		}
	}

	emit_bit : EmitState, Term -> Try((EmitState, Str, Str), Term.Fault)
	emit_bit = |state, term| {
		(s1, ref) = emit(state, term)?
		match ref.sort {
			BitSort => Ok((s1, ref.val, ref.def))
			WordSort(_) => Err(Malformed)
		}
	}

	emit_uniform_words : EmitState, List(Term) -> Try((EmitState, List((Str, Str)), U8), Term.Fault)
	emit_uniform_words = |state, items| {
		var $s = state
		var $refs = List.with_capacity(items.len())
		var $has_w = Bool.False
		var $w = 0.U8
		for item in items {
			(s1, v, d, w) = emit_word($s, item)?
			$s = s1
			if !$has_w {
				$has_w = Bool.True
				$w = w
			} else if w != $w {
				return Err(WidthMismatch({ left: $w, right: w }))
			}
			$refs = $refs.append((v, d))
		}
		Ok(($s, $refs, $w))
	}

	emit : EmitState, Term -> Try((EmitState, SmtRef), Term.Fault)
	emit = |state, term| match term {
		Lit(_) => Err(Malformed)
		Const(value, width) => {
			Term.good_width(width)?
			Ok((state, { val: bv_const(value.bitwise_and(Term.mask(width)), width), def: "true", sort: WordSort(width) }))
		}
		Var(id, width) => match state.decls.get(id) {
			Ok(decl) => match decl.sort {
				Number(dw) => if dw == width {
					Ok((state, { val: "v${id.to_str()}", def: "true", sort: WordSort(width) }))
				} else {
					Err(Malformed)
				}
				Flag => Err(Malformed)
			}
			Err(_) => Err(Unbound(id))
		}
		Flag(id) => match state.decls.get(id) {
			Ok(decl) => match decl.sort {
				Flag => Ok((state, { val: "v${id.to_str()}", def: "true", sort: BitSort }))
				Number(_) => Err(Malformed)
			}
			Err(_) => Err(Unbound(id))
		}
		Truth(b) => Ok((
			state,
			{
				val: if b {
					"true"
				} else {
					"false"
				},
				def: "true",
				sort: BitSort,
			},
		))
		Arith(op, a, b) => {
			(s1, va, da, vb, db, w) = emit_words(state, a, b)?
			both = "(and ${da} ${db})"
			match op {
				PlusWrap => Ok(bind_temp(s1, WordSort(w), "(bvadd ${va} ${vb})", both))
				MinusWrap => Ok(bind_temp(s1, WordSort(w), "(bvsub ${va} ${vb})", both))
				TimesWrap => Ok(bind_temp(s1, WordSort(w), "(bvmul ${va} ${vb})", both))
				BitAnd => Ok(bind_temp(s1, WordSort(w), "(bvand ${va} ${vb})", both))
				BitOr => Ok(bind_temp(s1, WordSort(w), "(bvor ${va} ${vb})", both))
				BitXor => Ok(bind_temp(s1, WordSort(w), "(bvxor ${va} ${vb})", both))
				Plus => {
					(s2, sum_v) = bind_bv_expr(s1, w, "(bvadd ${va} ${vb})")
					Ok(bind_temp(s2, WordSort(w), sum_v, "(and ${both} (bvuge ${sum_v} ${va}))"))
				}
				Minus => Ok(bind_temp(s1, WordSort(w), "(bvsub ${va} ${vb})", "(and ${both} (bvuge ${va} ${vb}))"))
				Times => {
					w2 = 2 * w
					(s2, prod) = bind_bv_expr(s1, w2, "(bvmul ${zext_to(va, w, w2)} ${zext_to(vb, w, w2)})")
					val_e = "((_ extract ${(w - 1).to_str()} 0) ${prod})"
					hi_e = "((_ extract ${(w2 - 1).to_str()} ${w.to_str()}) ${prod})"
					Ok(bind_temp(s2, WordSort(w), val_e, "(and ${both} (= ${hi_e} ${bv_const(0, w)}))"))
				}
				Div => Ok(bind_temp(s1, WordSort(w), "(bvudiv ${va} ${vb})", "(and ${both} (not (= ${vb} ${bv_const(0, w)})))"))
				Rem => Ok(bind_temp(s1, WordSort(w), "(bvurem ${va} ${vb})", "(and ${both} (not (= ${vb} ${bv_const(0, w)})))"))
			}
		}
		BitNot(a) => {
			(s1, va, da, w) = emit_word(state, a)?
			Ok(bind_temp(s1, WordSort(w), "(bvnot ${va})", da))
		}
		Shift(dir, a, count) => {
			(s1, va, da, w) = emit_word(state, a)?
			by = count.to_u64() % w.to_u64()
			expr = match dir {
				Left => "(bvshl ${va} ${bv_const(by, w)})"
				Right => "(bvlshr ${va} ${bv_const(by, w)})"
			}
			Ok(bind_temp(s1, WordSort(w), expr, da))
		}
		Resize(mode, a, to) => {
			Term.good_width(to)?
			(s1, va, da, wa) = emit_word(state, a)?
			if to == wa {
				Ok((s1, { val: va, def: da, sort: WordSort(to) }))
			} else if to > wa {
				Ok(bind_temp(s1, WordSort(to), zext_to(va, wa, to), da))
			} else {
				kept = "((_ extract ${(to - 1).to_str()} 0) ${va})"
				def_e = match mode {
					Wrap => da
					Checked => "(and ${da} (= ((_ extract ${(wa - 1).to_str()} ${to.to_str()}) ${va}) ${bv_const(0, wa - to)}))"
				}
				Ok(bind_temp(s1, WordSort(to), kept, def_e))
			}
		}
		Overflows(op, a, b) => {
			(s1, va, da, vb, db, w) = emit_words(state, a, b)?
			both = "(and ${da} ${db})"
			val_e = match op {
				Plus => "(not (bvuge (bvadd ${va} ${vb}) ${va}))"
				Minus => "(bvult ${va} ${vb})"
				Times => {
					w2 = 2 * w
					hi = "((_ extract ${(w2 - 1).to_str()} ${w.to_str()}) (bvmul ${zext_to(va, w, w2)} ${zext_to(vb, w, w2)}))"
					"(not (= ${hi} ${bv_const(0, w)}))"
				}
			}
			Ok(bind_temp(s1, BitSort, val_e, both))
		}
		Compare(op, a, b) => {
			(s1, va, da, vb, db, _) = emit_words(state, a, b)?
			both = "(and ${da} ${db})"
			val_e = match op {
				Eq => "(= ${va} ${vb})"
				Lt => "(bvult ${va} ${vb})"
				Lte => "(bvule ${va} ${vb})"
			}
			Ok(bind_temp(s1, BitSort, val_e, both))
		}
		Signed(op, a, b) => {
			(s1, va, da, vb, db, w) = emit_words(state, a, b)?
			(s2, val_v, ov_e) = emit_signed_op(s1, op, va, vb, w)
			Ok(bind_temp(s2, WordSort(w), val_v, "(and ${da} ${db} (not ${ov_e}))"))
		}
		SignedOverflows(op, a, b) => {
			(s1, va, da, vb, db, w) = emit_words(state, a, b)?
			(s2, _, ov_e) = emit_signed_op(s1, op, va, vb, w)
			Ok(bind_temp(s2, BitSort, ov_e, "(and ${da} ${db})"))
		}
		SignedCompare(op, a, b) => {
			(s1, va, da, vb, db, _) = emit_words(state, a, b)?
			both = "(and ${da} ${db})"
			val_e = match op {
				Lt => "(bvslt ${va} ${vb})"
				Lte => "(bvsle ${va} ${vb})"
			}
			Ok(bind_temp(s1, BitSort, val_e, both))
		}
		SignedResize(a, to) => {
			Term.good_width(to)?
			(s1, va, da, wa) = emit_word(state, a)?
			if to == wa {
				Ok((s1, { val: va, def: da, sort: WordSort(to) }))
			} else if to > wa {
				Ok(bind_temp(s1, WordSort(to), sext_to(va, wa, to), da))
			} else {
				(s2, kept) = bind_bv_expr(s1, to, "((_ extract ${(to - 1).to_str()} 0) ${va})")
				fits = "(= ${sext_to(kept, to, wa)} ${va})"
				Ok(bind_temp(s2, WordSort(to), kept, "(and ${da} ${fits})"))
			}
		}
		Not(a) => {
			(s1, va, da) = emit_bit(state, a)?
			Ok(bind_temp(s1, BitSort, "(not ${va})", da))
		}
		All(items) => if items.is_empty() {
			Ok((state, { val: "true", def: "true", sort: BitSort }))
		} else {
			var $s = state
			var $vals = List.with_capacity(items.len())
			var $defs = List.with_capacity(items.len())
			for item in items {
				(next, v, d) = emit_bit($s, item)?
				$s = next
				$vals = $vals.append(v)
				$defs = $defs.append(d)
			}
			var $rest = "true"
			var $i = items.len()
			while $i > 0 {
				$i = $i - 1
				vi = $vals.get($i) ?? "false"
				di = $defs.get($i) ?? "false"
				$rest = if $rest == "true" {
					di
				} else {
					"(and ${di} (or (not ${vi}) ${$rest}))"
				}
			}
			Ok(bind_temp($s, BitSort, and_list($vals), $rest))
		}
		Any(items) => if items.is_empty() {
			Ok((state, { val: "false", def: "true", sort: BitSort }))
		} else {
			var $s = state
			var $vals = List.with_capacity(items.len())
			var $defs = List.with_capacity(items.len())
			for item in items {
				(next, v, d) = emit_bit($s, item)?
				$s = next
				$vals = $vals.append(v)
				$defs = $defs.append(d)
			}
			var $rest = "true"
			var $i = items.len()
			while $i > 0 {
				$i = $i - 1
				vi = $vals.get($i) ?? "false"
				di = $defs.get($i) ?? "false"
				$rest = if $rest == "true" {
					di
				} else {
					"(and ${di} (or ${vi} ${$rest}))"
				}
			}
			Ok(bind_temp($s, BitSort, or_list($vals), $rest))
		}
		Implies(a, b) => {
			(s1, va, da) = emit_bit(state, a)?
			(s2, vb, db) = emit_bit(s1, b)?
			Ok(bind_temp(s2, BitSort, "(=> ${va} ${vb})", "(and ${da} (or (not ${va}) ${db}))"))
		}
		Same(a, b) => {
			(s1, va, da) = emit_bit(state, a)?
			(s2, vb, db) = emit_bit(s1, b)?
			Ok(bind_temp(s2, BitSort, "(= ${va} ${vb})", "(and ${da} ${db})"))
		}
		Choose(c, a, b) => {
			(s1, vc, dc) = emit_bit(state, c)?
			(s2, ra) = emit(s1, a)?
			(s3, rb) = emit(s2, b)?
			if ra.sort != rb.sort {
				return Err(Malformed)
			}
			Ok(bind_temp(s3, ra.sort, "(ite ${vc} ${ra.val} ${rb.val})", "(and ${dc} (ite ${vc} ${ra.def} ${rb.def}))"))
		}
		Select(items, idx) => if items.is_empty() {
			Err(Malformed)
		} else {
			(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
			(s2, pairs, w) = emit_uniform_words(s1, items)?
			in_b = in_bounds_expr(v_idx, wi, items.len())
			(picked_val, picked_def) = mux_table_smt(pairs, v_idx, wi)
			Ok(bind_temp(s2, WordSort(w), picked_val, "(and ${d_idx} ${in_b} ${picked_def})"))
		}
		SelectOr(items, idx, fallback) => {
			(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
			(s2, v_fb, d_fb, wf) = emit_word(s1, fallback)?
			if items.is_empty() {
				Ok(bind_temp(s2, WordSort(wf), v_fb, "(and ${d_idx} ${d_fb})"))
			} else {
				(s3, pairs, w) = emit_uniform_words(s2, items)?
				if w != wf {
					Err(WidthMismatch({ left: w, right: wf }))
				} else {
					in_b = in_bounds_expr(v_idx, wi, items.len())
					(picked_val, picked_def) = mux_table_smt(pairs, v_idx, wi)
					Ok(bind_temp(s3, WordSort(w), "(ite ${in_b} ${picked_val} ${v_fb})", "(and ${d_idx} (ite ${in_b} ${picked_def} ${d_fb}))"))
				}
			}
		}
		Update(items, idx, val_term, slot) => if items.is_empty() or slot >= items.len() {
			Err(Malformed)
		} else {
			(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
			(s2, v_val, d_val, wv) = emit_word(s1, val_term)?
			slot_item = items.get(slot) ?? Lit(0)
			(s3, v_slot, d_slot, ws) = emit_word(s2, slot_item)?
			if ws != wv {
				Err(WidthMismatch({ left: ws, right: wv }))
			} else {
				in_b = in_bounds_expr(v_idx, wi, items.len())
				eq_slot = if wi < 64 and slot >= (1.U64).shl_wrap(wi) {
					"false"
				} else {
					"(and ${in_b} (= ${v_idx} ${bv_const(slot, wi)}))"
				}
				out_val = "(ite ${eq_slot} ${v_val} ${v_slot})"
				out_def = "(and ${d_idx} (or (not ${in_b}) ${d_val}) (or ${eq_slot} ${d_slot}))"
				Ok(bind_temp(s3, WordSort(ws), out_val, out_def))
			}
		}
		ShiftBy(dir, a, count) => {
			(s1, va, da, w) = emit_word(state, a)?
			(s2, vc, dc, wc) = emit_word(s1, count)?
			both = "(and ${da} ${dc})"
			if w == 1 {
				Ok(bind_temp(s2, WordSort(1), va, both))
			} else {
				by_expr = if w.to_u64().bitwise_and(w.to_u64() - 1) == 0 {
					k = w.to_u64().count_trailing_zero_bits().to_u8_wrap()
					low = if wc >= k {
						"((_ extract ${(k - 1).to_str()} 0) ${vc})"
					} else {
						zext_to(vc, wc, k)
					}
					zext_to(low, k, w)
				} else {
					m = U8.max(wc, 7)
					rem_wide = "(bvurem ${zext_to(vc, wc, m)} ${bv_const(w.to_u64(), m)})"
					if w == m {
						rem_wide
					} else if w < m {
						"((_ extract ${(w - 1).to_str()} 0) ${rem_wide})"
					} else {
						zext_to(rem_wide, m, w)
					}
				}
				(s3, by) = bind_bv_expr(s2, w, by_expr)
				val_e = match dir {
					Left => "(bvshl ${va} ${by})"
					Right => "(bvlshr ${va} ${by})"
					RotateLeft => "(ite (= ${by} ${bv_const(0, w)}) ${va} (bvor (bvshl ${va} ${by}) (bvlshr ${va} (bvsub ${bv_const(w.to_u64(), w)} ${by}))))"
					RotateRight => "(ite (= ${by} ${bv_const(0, w)}) ${va} (bvor (bvlshr ${va} ${by}) (bvshl ${va} (bvsub ${bv_const(w.to_u64(), w)} ${by}))))"
				}
				Ok(bind_temp(s3, WordSort(w), val_e, both))
			}
		}
		Bits(a, lo, hi) => if lo >= hi {
			Err(BadWidth(0))
		} else {
			(s1, va, da, wa) = emit_word(state, a)?
			if hi > wa {
				Err(BadWidth(hi))
			} else {
				out_w = hi - lo
				Ok(bind_temp(s1, WordSort(out_w), "((_ extract ${(hi - 1).to_str()} ${lo.to_str()}) ${va})", da))
			}
		}
		Concat(hi, lo) => {
			(s1, vhi, dhi, wh) = emit_word(state, hi)?
			(s2, vlo, dlo, wl) = emit_word(s1, lo)?
			total = wh.to_u16() + wl.to_u16()
			if total > 64 {
				Err(BadWidth(wh.plus_wrap(wl)))
			} else {
				Ok(bind_temp(s2, WordSort(wh + wl), "(concat ${vhi} ${vlo})", "(and ${dhi} ${dlo})"))
			}
		}
		BitCount(op, a) => {
			(s1, va, da, w) = emit_word(state, a)?
			(s2, cnt_e) = emit_bitcount(s1, op, va, w)
			Ok(bind_temp(s2, WordSort(w), cnt_e, da))
		}
		SignedDiv(op, a, b) => {
			(s1, va, da, vb, db, w) = emit_words(state, a, b)?
			i_min = if w == 1 {
				"(_ bv1 1)"
			} else {
				"(bvshl ${bv_const(1, w)} ${bv_const((w - 1).to_u64(), w)})"
			}
			neg_one = "(bvnot ${bv_const(0, w)})"
			zero = bv_const(0, w)
			def_e = "(and ${da} ${db} (not (= ${vb} ${zero})) (not (and (= ${va} ${i_min}) (= ${vb} ${neg_one}))))"
			val_e = match op {
				Div => "(bvsdiv ${va} ${vb})"
				Rem => "(bvsrem ${va} ${vb})"
			}
			Ok(bind_temp(s1, WordSort(w), val_e, def_e))
		}
		Shared(_, inner) => emit(state, inner)
		Given(defs, body) => {
			saved_frame = state.frame
			var $s = { ..state, frame: [] }
			for def in defs {
				(next, ref) = emit($s, def)?
				$s = { ..next, frame: next.frame.append(ref) }
			}
			(after_body, root) = emit($s, body)?
			Ok(({ ..after_body, frame: saved_frame }, root))
		}
		Ref(index) => match state.frame.get(index) {
			Ok(ref) => Ok((state, ref))
			Err(_) => Err(Malformed)
		}
	}

	emit_signed_op : EmitState, [Plus, Minus, Times], Str, Str, U8 -> (EmitState, Str, Str)
	emit_signed_op = |state, op, va, vb, w| match op {
		Plus => {
			(s1, val_v) = bind_bv_expr(state, w, "(bvadd ${va} ${vb})")
			(s2, ext_v) = bind_bv_expr(s1, w + 1, "(bvadd ${sext_to(va, w, w + 1)} ${sext_to(vb, w, w + 1)})")
			(s2, val_v, "(not (= ${ext_v} ${sext_to(val_v, w, w + 1)}))")
		}
		Minus => {
			(s1, val_v) = bind_bv_expr(state, w, "(bvsub ${va} ${vb})")
			(s2, ext_v) = bind_bv_expr(s1, w + 1, "(bvsub ${sext_to(va, w, w + 1)} ${sext_to(vb, w, w + 1)})")
			(s2, val_v, "(not (= ${ext_v} ${sext_to(val_v, w, w + 1)}))")
		}
		Times => {
			w2 = 2 * w
			(s1, wide_p) = bind_bv_expr(state, w2, "(bvmul ${sext_to(va, w, w2)} ${sext_to(vb, w, w2)})")
			(s2, low_v) = bind_bv_expr(s1, w, "((_ extract ${(w - 1).to_str()} 0) ${wide_p})")
			(s2, low_v, "(not (= ${wide_p} ${sext_to(low_v, w, w2)}))")
		}
	}

	mux_table_smt : List((Str, Str)), Str, U8 -> (Str, Str)
	mux_table_smt = |pairs, v_idx, wi| {
		n = pairs.len()
		limit = if wi < 63 and (1.U64).shl_wrap(wi) < n {
			(1.U64).shl_wrap(wi)
		} else {
			n
		}
		(last_v, last_d) = pairs.get(limit - 1) ?? ("", "false")
		var $val = last_v
		var $def = last_d
		var $k = limit - 1
		while $k > 0 {
			$k = $k - 1
			(kv, kd) = pairs.get($k) ?? ("", "false")
			cond = "(= ${v_idx} ${bv_const($k, wi)})"
			$val = "(ite ${cond} ${kv} ${$val})"
			$def = "(ite ${cond} ${kd} ${$def})"
		}
		($val, $def)
	}

	emit_bitcount : EmitState, [Clz, Ctz, Popcount], Str, U8 -> (EmitState, Str)
	emit_bitcount = |state, op, va, w| match op {
		Clz => {
			var $acc = bv_const(w.to_u64(), w)
			var $i = 0.U8
			while $i < w {
				bit_i = "((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})"
				$acc = "(ite (= ${bit_i} #b1) ${bv_const((w - 1 - $i).to_u64(), w)} ${$acc})"
				$i = $i + 1
			}
			(state, $acc)
		}
		Ctz => {
			var $acc = bv_const(w.to_u64(), w)
			var $i = w
			while $i > 0 {
				$i = $i - 1
				bit_i = "((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})"
				$acc = "(ite (= ${bit_i} #b1) ${bv_const($i.to_u64(), w)} ${$acc})"
			}
			(state, $acc)
		}
		Popcount => if w == 1 {
			(state, va)
		} else {
			var $bits = List.with_capacity(w.to_u64())
			var $i = 0.U8
			while $i < w {
				$bits = $bits.append("((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})")
				$i = $i + 1
			}
			(s_end, top_sum, top_w) = popcount_tree_smt(state, $bits)
			(s_end, zext_to(top_sum, top_w, w))
		}
	}

	popcount_tree_smt : EmitState, List(Str) -> (EmitState, Str, U8)
	popcount_tree_smt = |state, bits| {
		n = bits.len()
		if n == 0 {
			(state, bv_const(0, 1), 1)
		} else if n == 1 {
			(state, bits.get(0) ?? bv_const(0, 1), 1)
		} else {
			mid = n // 2
			(s1, l_e, l_w) = popcount_tree_smt(state, bits.take_first(mid))
			(s2, r_e, r_w) = popcount_tree_smt(s1, bits.drop_first(mid))
			need = bits_needed(n)
			(s3, sum_node) = bind_bv_expr(s2, need, "(bvadd ${zext_to(l_e, l_w, need)} ${zext_to(r_e, r_w, need)})")
			(s3, sum_node, need)
		}
	}

	# -- 8 / 16 / 32 / 64-bit Differential Corpus & Generator -----------------

	step_rng : U64 -> U64
	step_rng = |seed| {
		a = seed.bitwise_xor(seed.shl_wrap(13))
		b = a.bitwise_xor(a.shr_wrap(7))
		b.bitwise_xor(b.shl_wrap(17))
	}

	pick_rng : U64, U64 -> U64
	pick_rng = |seed, bound| seed.shr_wrap(24) % bound

	## Targeted differential cases at width `w` (8, 16, 32, 64) covering every
	## `Term` operator, signed edge case, shift/rotate, bit count, slice/concat,
	## table select/update, short-circuiting, and `Given` sharing.
	targeted_cases : U8 -> List(Case)
	targeted_cases = |w| {
		top = Term.mask(w)
		sign_b = (1.U64).shl_wrap(w - 1)
		d1 = [{ sort: Number(w), lo: 0, hi: top }]
		d2 = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		d3 = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		x = Term.Var(0, w)
		y = Term.Var(1, w)
		z = Term.Var(2, w)
		half_w = w // 2
		narrow_idx_w = 2.U8
		narrow_decls = [
			{ sort: Number(narrow_idx_w), lo: 0, hi: Term.mask(narrow_idx_w) },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		wide_idx_decls = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		range_decls = [
			{ sort: Number(w), lo: 3, hi: U64.min(top, 250) },
			{ sort: Number(w), lo: 1, hi: U64.min(top, 100) },
			{ sort: Flag, lo: 0, hi: 1 },
		]
		w8 = 8.U8
		[
			# 1. Checked midpoint (Proved) & naive midpoint (Crashes)
			{
				name: "safe_midpoint",
				width: w,
				decls: d2,
				term: Implies(
					Compare(Lte, x, y),
					{
						mid = Term.shared(Arith(Plus, x, Arith(Div, Arith(Minus, y, x), Const(2, w))))
						All([Compare(Lte, x, mid), Compare(Lte, mid, y)])
					},
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "naive_midpoint_crashes",
				width: w,
				decls: d2,
				term: Implies(
					Compare(Lte, x, y),
					{
						mid = Arith(Div, Arith(Plus, x, y), Const(2, w))
						All([Compare(Lte, x, mid), Compare(Lte, mid, y)])
					},
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 2. Unsigned checked vs wrap & overflows identities
			{
				name: "unsigned_overflow_identities",
				width: w,
				decls: d2,
				term: All([
					Same(Overflows(Plus, x, y), Compare(Lt, Arith(PlusWrap, x, y), x)),
					Same(Overflows(Minus, x, y), Compare(Lt, x, y)),
					Implies(Not(Overflows(Plus, x, y)), Compare(Eq, Arith(Plus, x, y), Arith(PlusWrap, x, y))),
					Implies(Not(Overflows(Minus, x, y)), Compare(Eq, Arith(Minus, x, y), Arith(MinusWrap, x, y))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 3. Signed add/sub overflow & compare identities
			{
				name: "signed_add_sub_identities",
				width: w,
				decls: d2,
				term: All([
					Implies(Not(SignedOverflows(Plus, x, y)), Compare(Eq, Signed(Plus, x, y), Arith(PlusWrap, x, y))),
					Implies(Not(SignedOverflows(Minus, x, y)), Compare(Eq, Signed(Minus, x, y), Arith(MinusWrap, x, y))),
					Same(SignedCompare(Lt, x, y), Not(SignedCompare(Lte, y, x))),
					Same(SignedOverflows(Minus, Const(0, w), x), Compare(Eq, x, Const(sign_b, w))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 4. Signed multiplication: exact on small ranges at all widths 8..64, refutable counterexample
			{
				name: "signed_mul_bounded",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: U64.min(top, 15) }, { sort: Number(w), lo: 0, hi: U64.min(top, 15) }],
				term: Implies(
					Not(SignedOverflows(Times, x, y)),
					Compare(Eq, Signed(Times, x, y), Arith(TimesWrap, x, y)),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 5. Unsigned & signed resize roundtrips
			{
				name: "resize_roundtrip",
				width: w,
				decls: d1,
				term: {
					wide_w = if w < 64 {
						w + 1
					} else {
						64
					}
					All([
						Compare(Eq, Resize(Checked, Resize(Checked, x, wide_w), w), x),
						Compare(Eq, SignedResize(SignedResize(x, wide_w), w), x),
						Compare(Eq, Resize(Wrap, Resize(Checked, x, wide_w), w), x),
						Compare(Eq, Resize(Wrap, x, half_w), Bits(x, 0, half_w)),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 6. Narrowing checked resize crashes outside bounds
			{
				name: "narrow_checked_crashes",
				width: w,
				decls: d1,
				term: Compare(Lte, Resize(Checked, x, half_w), Const(Term.mask(half_w), half_w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 7. Narrowing signed resize crashes outside signed range
			{
				name: "narrow_signed_crashes",
				width: w,
				decls: d1,
				term: SignedCompare(Lte, SignedResize(x, half_w), Const(Term.mask(half_w - 1), half_w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 8. Fixed shifts (including count >= w) and bit tricks
			{
				name: "bit_tricks_and_fixed_shift",
				width: w,
				decls: d2,
				term: All([
					Compare(Eq, Arith(PlusWrap, x, BitNot(x)), Const(top, w)),
					Compare(Eq, Arith(PlusWrap, Arith(BitAnd, x, y), Arith(BitXor, x, y)), Arith(BitOr, x, y)),
					Compare(Eq, Shift(Left, x, w + 3), Shift(Left, x, 3)),
					Compare(Eq, Shift(Right, x, w + 1), Shift(Right, x, 1)),
					Implies(Not(Compare(Eq, x, Const(0, w))), Compare(Lte, Arith(BitAnd, x, Arith(Minus, x, Const(1, w))), x)),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 9. Variable shifts & rotations (`ShiftBy`) with independent count width (8-bit count on W-bit word)
			{
				name: "shift_by_rotates",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: top }, { sort: Number(w8), lo: 0, hi: 255 }],
				term: All([
					Compare(Eq, ShiftBy(RotateLeft, ShiftBy(RotateRight, x, Var(1, w8)), Var(1, w8)), x),
					Implies(
						Compare(Eq, Arith(Rem, Var(1, w8), Const(w.to_u64(), w8)), Const(2, w8)),
						All([
							Compare(Eq, ShiftBy(Left, x, Var(1, w8)), Shift(Left, x, 2)),
							Compare(Eq, ShiftBy(Right, x, Var(1, w8)), Shift(Right, x, 2)),
						]),
					),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 10. Non-power-of-two ShiftBy (`w - 1`, e.g. 7/15/31/63 bits)
			{
				name: "shift_by_non_pow2",
				width: w,
				decls: [{ sort: Number(w - 1), lo: 0, hi: Term.mask(w - 1) }, { sort: Number(w8), lo: 0, hi: 255 }],
				term: {
					xw = Term.Var(0, w - 1)
					cw = Term.Var(1, w8)
					Compare(Eq, ShiftBy(RotateRight, ShiftBy(RotateLeft, xw, cw), cw), xw)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 11. `Bits` & `Concat` roundtrip
			{
				name: "bits_concat_roundtrip",
				width: w,
				decls: d1,
				term: Compare(Eq, Concat(Bits(x, half_w, w), Bits(x, 0, half_w)), x),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 12. `BitCount` (`Clz`, `Ctz`, `Popcount`) identities
			{
				name: "bit_counts",
				width: w,
				decls: d1,
				term: All([
					Compare(Lte, BitCount(Popcount, x), Const(w.to_u64(), w)),
					Compare(Eq, Arith(Plus, BitCount(Popcount, x), BitCount(Popcount, BitNot(x))), Const(w.to_u64(), w)),
					Same(Compare(Eq, x, Const(0, w)), Compare(Eq, BitCount(Clz, x), Const(w.to_u64(), w))),
					Same(Compare(Eq, x, Const(0, w)), Compare(Eq, BitCount(Ctz, x), Const(w.to_u64(), w))),
					Implies(Not(Compare(Eq, Arith(BitAnd, x, Const(1, w)), Const(0, w))), Compare(Eq, BitCount(Ctz, x), Const(0, w))),
					Implies(Not(Compare(Eq, Arith(BitAnd, x, Const(sign_b, w)), Const(0, w))), Compare(Eq, BitCount(Clz, x), Const(0, w))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 13. `Div` / `Rem` by power-of-two (full width) & bounded general `Div`/`Rem` + guard
			{
				name: "div_rem_pow2_and_guard",
				width: w,
				decls: d2,
				term: All([
					Implies(
						Not(Compare(Eq, y, Const(0, w))),
						Compare(Lte, Arith(Div, x, Const(4, w)), x),
					),
					Compare(Eq, Arith(Plus, Arith(Times, Arith(Div, x, Const(4, w)), Const(4, w)), Arith(Rem, x, Const(4, w))), x),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "div_rem_bounded_general",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: U64.min(top, 31) }, { sort: Number(w), lo: 0, hi: U64.min(top, 15) }],
				term: All([
					Compare(Eq, Arith(Plus, Arith(Times, Arith(Div, x, Const(5, w)), Const(5, w)), Arith(Rem, x, Const(5, w))), x),
					Any([Compare(Eq, y, Const(0, w)), Compare(Lte, Arith(Div, x, y), x)]),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 14. `SignedDiv` (`Div`, `Rem`): power-of-2 & `-1` (`I_MIN / -1` crashes) + 4-sign bounded identity
			{
				name: "signed_div_rem_pow2_and_neg1",
				width: w,
				decls: d1,
				term: All([
					Compare(
						Eq,
						Arith(PlusWrap, Arith(TimesWrap, SignedDiv(Div, x, Const(4, w)), Const(4, w)), SignedDiv(Rem, x, Const(4, w))),
						x,
					),
					Implies(
						Not(Compare(Eq, x, Const(sign_b, w))),
						Compare(Eq, SignedDiv(Div, x, Const(top, w)), Signed(Minus, Const(0, w), x)),
					),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_div_min_neg1_crashes",
				width: w,
				decls: d1,
				term: Compare(Eq, SignedDiv(Div, x, Const(top, w)), Arith(PlusWrap, x, Const(0, w))),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_div_four_signs_bounded",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: U64.min(top, 31) },
					{ sort: Number(w), lo: 1, hi: U64.min(top, 7) },
					{ sort: Flag, lo: 0, hi: 1 },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: {
					sx = Term.shared(Choose(Flag(2), Signed(Minus, Const(0, w), x), x))
					sy = Term.shared(Choose(Flag(3), Signed(Minus, Const(0, w), y), y))
					Compare(
						Eq,
						Arith(PlusWrap, Arith(TimesWrap, SignedDiv(Div, sx, sy), sy), SignedDiv(Rem, sx, sy)),
						sx,
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 15. `Select`, `SelectOr`, `Update` (narrow & wide index, OOB, short-circuiting, sequential updates)
			{
				name: "select_narrow_short_circuit",
				width: w,
				decls: narrow_decls,
				term: {
					idx2 = Term.Var(0, narrow_idx_w)
					a1 = Term.Var(1, w)
					a2 = Term.Var(2, w)
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					tbl = [a1, a2, crash_div, Const(7, w)]
					picked = Select(tbl, idx2)
					Implies(
						Not(Compare(Eq, idx2, Const(2, narrow_idx_w))),
						All([
							Implies(Compare(Eq, idx2, Const(0, narrow_idx_w)), Compare(Eq, picked, a1)),
							Implies(Compare(Eq, idx2, Const(1, narrow_idx_w)), Compare(Eq, picked, a2)),
							Implies(Compare(Eq, idx2, Const(3, narrow_idx_w)), Compare(Eq, picked, Const(7, w))),
						]),
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "select_oob_crashes",
				width: w,
				decls: wide_idx_decls,
				term: Compare(Lte, Select([y, z, Const(5, w)], x), Const(top, w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "select_or_and_empty",
				width: w,
				decls: wide_idx_decls,
				term: {
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					s1 = SelectOr([y, crash_div, z], x, Const(42, w))
					s2 = SelectOr([], Arith(PlusWrap, x, Const(1, w)), y)
					All([
						Implies(Compare(Eq, x, Const(0, w)), Compare(Eq, s1, y)),
						Implies(Compare(Lte, Const(3, w), x), Compare(Eq, s1, Const(42, w))),
						Compare(Eq, s2, y),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "update_read_over_write",
				width: w,
				decls: d3,
				term: {
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					tbl0 = [Const(10, w), crash_div, y, Const(30, w)]
					tbl1 = Term.update(tbl0, x, z)
					Implies(
						All([Compare(Lt, x, Const(4, w)), Not(Compare(Eq, x, Const(1, w)))]),
						Compare(Eq, Select(tbl1, x), z),
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 16. Range bounds + Flag + nested/sibling `Given` + `Choose`
			{
				name: "range_flag_given_choose",
				width: w,
				decls: range_decls,
				term: {
					f = Term.Flag(2)
					g1 = Given([Arith(PlusWrap, x, Const(1, w))], Term.shared(Arith(PlusWrap, Ref(0), Const(2, w))))
					g2 = Given([Arith(PlusWrap, y, Const(4, w))], Term.shared(Arith(PlusWrap, Ref(0), Const(2, w))))
					chosen = Choose(f, g1, g2)
					All([
						Compare(Lte, Const(3, w), x),
						Compare(Lte, y, Const(U64.min(top, 100), w)),
						Implies(f, Compare(Eq, chosen, Arith(PlusWrap, x, Const(3, w)))),
						Implies(Not(f), Compare(Eq, chosen, Arith(PlusWrap, y, Const(6, w)))),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 17. Refutable claim (Finding mode SAT, Proving mode Refuted)
			{
				name: "refutable_inequality",
				width: w,
				decls: d2,
				term: Implies(Compare(Lt, x, y), Compare(Lt, Arith(PlusWrap, x, Const(1, w)), y)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 18. Unsatisfiable claim (Finding mode None, Proving mode Refuted)
			{
				name: "unsatisfiable_lt_cycle",
				width: w,
				decls: d2,
				term: All([Compare(Lt, x, y), Compare(Lt, y, x)]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
		]
	}

	## Seeded random `Term` generator at width `w` (8, 16, 32, 64), avoiding
	## nonlinear `Times`/`Div`/`Rem` blowup at 32/64 bits so solver & Z3 stay fast.
	rand_num : U64, U64, U8 -> (Term, U64)
	rand_num = |seed0, depth, w| {
		seed = step_rng(seed0)
		limit = if depth == 0 {
			4
		} else {
			19
		}
		choice = pick_rng(seed, limit)
		x0 = Term.Var(0, w)
		x1 = Term.Var(1, w)
		top = Term.mask(w)
		if choice == 0 {
			(x0, seed)
		} else if choice == 1 {
			(x1, seed)
		} else if choice == 2 {
			s1 = step_rng(seed)
			(Const(pick_rng(s1, U64.min(top, 255) + 1), w), s1)
		} else if choice == 3 {
			s1 = step_rng(seed)
			(Lit(pick_rng(s1, 16)), s1)
		} else if choice < 10 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			op = match choice {
				4 => Plus
				5 => Minus
				6 => PlusWrap
				7 => MinusWrap
				8 => BitAnd
				_ => BitXor
			}
			(Arith(op, a, b), s2)
		} else if choice == 10 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			(Arith(BitOr, a, b), s2)
		} else if choice == 11 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(BitNot(a), s1)
		} else if choice == 12 {
			(a, s1) = rand_num(seed, depth - 1, w)
			s2 = step_rng(s1)
			cnt = pick_rng(s2, w.to_u64() + 3).to_u8_wrap()
			dir = if pick_rng(step_rng(s2), 2) == 0 {
				Left
			} else {
				Right
			}
			(Shift(dir, a, cnt), s2)
		} else if choice == 13 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			op = match pick_rng(step_rng(s2), 2) {
				0 => Plus
				_ => Minus
			}
			(Signed(op, a, b), s2)
		} else if choice == 14 {
			(a, s1) = rand_num(seed, depth - 1, w)
			dir = match pick_rng(step_rng(s1), 4) {
				0 => Left
				1 => Right
				2 => RotateLeft
				_ => RotateRight
			}
			(ShiftBy(dir, a, Term.Var(2, 8)), s1)
		} else if choice == 15 {
			(a, s1) = rand_num(seed, depth - 1, w)
			op = match pick_rng(step_rng(s1), 3) {
				0 => Clz
				1 => Ctz
				_ => Popcount
			}
			(BitCount(op, a), s1)
		} else if choice == 16 {
			(a, s1) = rand_num(seed, depth - 1, w)
			half = w // 2
			(Concat(Bits(a, 0, half), Bits(a, half, w)), s1)
		} else if choice == 17 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			if pick_rng(step_rng(s2), 2) == 0 {
				(Select([a, b, Const(5, w)], Term.Var(2, 8)), s2)
			} else {
				(SelectOr([a, b], Term.Var(2, 8), Const(9, w)), s2)
			}
		} else {
			(c, s1) = rand_claim(seed, depth - 1, w)
			(a, s2) = rand_num(s1, depth - 1, w)
			(b, s3) = rand_num(s2, depth - 1, w)
			(Choose(c, a, b), s3)
		}
	}

	rand_claim : U64, U64, U8 -> (Term, U64)
	rand_claim = |seed0, depth, w| {
		seed = step_rng(seed0)
		limit = if depth == 0 {
			6
		} else {
			14
		}
		choice = pick_rng(seed, limit)
		below = if depth == 0 {
			0
		} else {
			depth - 1
		}
		if choice == 0 {
			(Flag(3), seed)
		} else if choice == 1 {
			(Truth(pick_rng(step_rng(seed), 2) == 0), step_rng(seed))
		} else if choice < 4 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = match pick_rng(step_rng(s2), 3) {
				0 => Eq
				1 => Lt
				_ => Lte
			}
			(Compare(op, a, b), s2)
		} else if choice == 4 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = if pick_rng(step_rng(s2), 2) == 0 {
				Lt
			} else {
				Lte
			}
			(SignedCompare(op, a, b), s2)
		} else if choice == 5 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = if pick_rng(step_rng(s2), 2) == 0 {
				Plus
			} else {
				Minus
			}
			if pick_rng(step_rng(s1), 2) == 0 {
				(Overflows(op, a, b), s2)
			} else {
				(SignedOverflows(op, a, b), s2)
			}
		} else if choice == 6 {
			(a, s1) = rand_claim(seed, below, w)
			(Not(a), s1)
		} else if choice < 9 {
			(a, s1) = rand_claim(seed, below, w)
			(b, s2) = rand_claim(s1, below, w)
			if choice == 7 {
				(All([a, b]), s2)
			} else {
				(Any([a, b]), s2)
			}
		} else if choice < 11 {
			(a, s1) = rand_claim(seed, below, w)
			(b, s2) = rand_claim(s1, below, w)
			if choice == 9 {
				(Implies(a, b), s2)
			} else {
				(Same(a, b), s2)
			}
		} else if choice == 11 {
			(c, s1) = rand_claim(seed, below, w)
			(a, s2) = rand_claim(s1, below, w)
			(b, s3) = rand_claim(s2, below, w)
			(Choose(c, a, b), s3)
		} else {
			# Wrap in a `Given` + `Term.shared` subterm (ensure def has known width `w`)
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			s_a = Term.shared(a)
			b_sized = Arith(BitOr, b, Const(0, w))
			(Given([b_sized], Compare(Lte, Arith(BitAnd, s_a, Ref(0)), Arith(BitOr, s_a, Ref(0)))), s2)
		}
	}

	random_cases : U8, U64 -> List(Case)
	random_cases = |w, count| {
		top = Term.mask(w)
		decls = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(8), lo: 0, hi: 255 },
			{ sort: Flag, lo: 0, hi: 1 },
		]
		var $cases = List.with_capacity(count)
		var $i = 0.U64
		while $i < count {
			seed = ($i + 1).times_wrap(0x9E3779B97F4A7C15).bitwise_xor(w.to_u64().times_wrap(0xBF58476D1CE4E5B9))
			(term, _) = rand_claim(seed, 3, w)
			$cases = $cases.append({
				name: "rand_${w.to_str()}_${$i.to_str()}",
				width: w,
				decls,
				term,
				budget: 25_000,
				allow_gave_up: Bool.True,
			})
			$i = $i + 1
		}
		$cases
	}

	## Full 8, 16, 32, and 64-bit corpus: all targeted cases + `per_width` random cases per width.
	full_corpus : U64 -> List(Case)
	full_corpus = |per_width| {
		var $out = []
		for w in [8.U8, 16.U8, 32.U8, 64.U8] {
			$out = $out.concat(targeted_cases(w))
			$out = $out.concat(random_cases(w, per_width))
		}
		$out
	}
}

# -- Unit tests for SMT-LIB2 emission & corpus compilation --------------------

expect {
	decls = [
		{ sort: Number(8), lo: 0, hi: 255 },
		{ sort: Number(8), lo: 0, hi: 255 },
	]
	div_term = Implies(Not(Compare(Eq, Var(1, 8), Const(0, 8))), Compare(Lte, Arith(Div, Var(0, 8), Var(1, 8)), Var(0, 8)))
	match (SmtValidate.to_smt2(decls, div_term, Failing), SmtValidate.to_smt2(decls, Shift(Left, Var(0, 8), 11), Holding)) {
		(Ok(s1), Err(Malformed)) =>
			s1.contains("(set-logic QF_BV)")
				and s1.contains("bvudiv")
				and s1.contains("(not (= v1 (_ bv0 8)))")
				and s1.contains("(assert (not (and")
		_ => Bool.False
	}
}

expect {
	decls = [{ sort: Number(64), lo: 1, hi: 1000 }]
	sh = Compare(Eq, Shift(Left, Var(0, 64), 67), Const(8, 64))
	match SmtValidate.to_smt2(decls, sh, Holding) {
		Ok(s) => s.contains("(_ bv3 64)") and s.contains("(bvule (_ bv1 64) v0)") and s.contains("(bvule v0 (_ bv1000 64))")
		Err(_) => Bool.False
	}
}

# Every targeted case across 8, 16, 32, and 64 bits compiles cleanly in both
# `Engine` and `SmtValidate.to_smt2`.
expect {
	cases = SmtValidate.full_corpus(5)
	cases.all(
		|c| match (Engine.compile(c.decls, c.term), SmtValidate.to_smt2(c.decls, c.term, Failing), SmtValidate.to_smt2(c.decls, c.term, Holding)) {
			(Ok(_), Ok(f_smt), Ok(h_smt)) => f_smt.contains("(check-sat)") and h_smt.contains("(check-sat)")
			_ => Bool.False
		},
	)
}
