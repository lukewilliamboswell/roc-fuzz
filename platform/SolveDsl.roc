## Compile-time checked expression DSL for `Solve.Claim` and `Solve.Uint`.
##
## Uses Roc 0.1.0's `from_quote` and `from_interpolation` hooks so syntax,
## variable scoping, `Uint`/`Claim` sorts, and constant bounds are validated
## during `roc check`, while the parsed AST is compiled once and reused at
## runtime with single-scope `Term.Given` DAG sharing for `let`-bound terms.
import Term

SolveDsl := [].{
	Span : { line : U64, col : U64 }

	TokKind : [
		Ident(Str),
		Int(U64),
		Hole(U64),
		KwLet,
		KwIn,
		KwIf,
		KwThen,
		KwElse,
		KwAnd,
		KwOr,
		KwNot,
		KwTrue,
		KwFalse,
		Iff,
		Implies,
		Eq,
		Neq,
		Lt,
		Lte,
		Gt,
		Gte,
		Plus,
		Minus,
		Star,
		SlashSlash,
		Percent,
		Amp,
		Pipe,
		Caret,
		Tilde,
		Shl,
		Shr,
		Assign,
		LParen,
		RParen,
		LBracket,
		RBracket,
		Comma,
		Eof,
	]

	Token : { kind : TokKind, span : Span }

	ArithOp : [
		Plus,
		Minus,
		Times,
		Div,
		Rem,
		PlusWrap,
		MinusWrap,
		TimesWrap,
		BitAnd,
		BitOr,
		BitXor,
		PlusSigned,
		MinusSigned,
		TimesSigned,
		DivSigned,
		RemSigned,
	]

	OrdOp : [Lt, Lte, Gt, Gte]

	CmpOp : [Eq, Neq, Lt, Lte, Gt, Gte]

	SignedCmpOp : [Lt, Lte, Gt, Gte]

	OverflowOp : [Plus, Minus, Times, PlusSigned, MinusSigned, TimesSigned]

	LogicOp : [And, Or, Implies, Iff]

	ShiftDir : [Left, Right, RotateLeft, RotateRight]

	BitCountOp : [Clz, Ctz, Popcount]

	Sort : [Num, Flag, NumList]

	Expr := [
		Hole(U64, Span),
		NumLit(U64, Span),
		BoolLit(Bool, Span),
		Var(Str, Span),
		Paren(Expr, Span),
		ListLit(List(Expr), Span),
		Let(Str, Expr, Expr, U64, Span),
		If(Expr, Expr, Expr, Span),
		BitNot(Expr, Span),
		LogNot(Expr, Span),
		BinArith(ArithOp, Expr, Expr, Span),
		Shift([Left, Right], Expr, U8, Span),
		ShiftBy(ShiftDir, Expr, Expr, Span),
		Bits(Expr, U8, U8, Span),
		Concat(Expr, Expr, Span),
		BitCount(BitCountOp, Expr, Span),
		Select(List(Expr), Expr, Span),
		SelectOr(List(Expr), Expr, Expr, Span),
		Resize([Checked, Wrap, Signed], Expr, U8, Span),
		Overflows(OverflowOp, Expr, Expr, Span),
		OrdChain(List(Expr), List(OrdOp), Span),
		EqSeq(List(Expr), Span),
		NeqPair(Expr, Expr, Span),
		CmpChain(List(Expr), List(CmpOp), Span),
		SignedCmp(SignedCmpOp, Expr, Expr, Span),
		Logic(LogicOp, Expr, Expr, Span),
		AllMany(List(Expr), Span),
		AnyMany(List(Expr), Span),
	]

	Val : [U(Term), C(Term)]

	EvalOut : { val : Val, defs : List(Term) }

	# -- Public hooks for `Solve.Claim` and `Solve.Uint` ----------------------

	compile_claim : List(Str) -> Try(Expr, Str)
	compile_claim = |parts| compile(parts, Flag)

	compile_uint : List(Str) -> Try(Expr, Str)
	compile_uint = |parts| compile(parts, Num)

	eval_claim : Expr, List(Term) -> Term
	eval_claim = |expr, holes| {
		{ val, defs } = eval(expr, holes, Dict.empty(), [])
		body = as_term(val)
		if defs.is_empty() {
			body
		} else {
			Term.(Given(defs, body))
		}
	}

	eval_uint : Expr, List(Term) -> Term
	eval_uint = |expr, holes| {
		{ val, defs } = eval(expr, holes, Dict.empty(), [])
		body = as_term(val)
		if defs.is_empty() {
			body
		} else {
			Term.(Given(defs, body))
		}
	}

	# -- Compile-time pipeline: lex -> parse -> resolve/typecheck -------------

	compile : List(Str), Sort -> Try(Expr, Str)
	compile = |parts, expected_sort| {
		tokens = tokenize_parts(parts)?
		(raw_ast, next_pos) = parse_expr(tokens, 0, Bool.False)?
		match tokens.get(next_pos) {
			Ok({ kind: Eof, span: _ }) => {}
			Ok({ kind, span }) => return Err(fmt_err(span, "unexpected trailing ${tok_desc(kind)}"))
			Err(_) => {}
		}
		(ast, actual) = resolve(raw_ast, Dict.empty())?
		if actual != expected_sort {
			span = expr_span(ast)
			match (expected_sort, actual) {
				(Flag, Num) => Err(fmt_err(span, "expected a Claim (boolean expression), got a Uint (numeric expression)"))
				(Num, Flag) => Err(fmt_err(span, "expected a Uint (numeric expression), got a Claim (boolean expression)"))
				(_, NumList) => Err(fmt_err(span, "list literal is only allowed as the first argument to 'select' or 'select_or'"))
				_ => Err(fmt_err(span, "unexpected expression type"))
			}
		} else {
			Ok(ast)
		}
	}

	fmt_err : Span, Str -> Str
	fmt_err = |{ line, col }, msg| "line ${line.to_str()} col ${col.to_str()}: ${msg}"

	tok_desc : TokKind -> Str
	tok_desc = |kind| match kind {
		Ident(name) => "identifier '${name}'"
		Int(n) => "integer '${n.to_str()}'"
		Hole(_) => "interpolation '\${...}'"
		KwLet => "'let'"
		KwIn => "'in'"
		KwIf => "'if'"
		KwThen => "'then'"
		KwElse => "'else'"
		KwAnd => "'and'"
		KwOr => "'or'"
		KwNot => "'not'"
		KwTrue => "'true'"
		KwFalse => "'false'"
		Iff => "'<=>'"
		Implies => "'=>'"
		Eq => "'=='"
		Neq => "'!='"
		Lt => "'<'"
		Lte => "'<='"
		Gt => "'>'"
		Gte => "'>='"
		Plus => "'+'"
		Minus => "'-'"
		Star => "'*'"
		SlashSlash => "'//'"
		Percent => "'%'"
		Amp => "'&'"
		Pipe => "'|'"
		Caret => "'^'"
		Tilde => "'~'"
		Shl => "'<<'"
		Shr => "'>>'"
		Assign => "'='"
		LParen => "'('"
		RParen => "')'"
		LBracket => "'['"
		RBracket => "']'"
		Comma => "','"
		Eof => "end of input"
	}

	sort_name : Sort -> Str
	sort_name = |sort| match sort {
		Num => "Uint"
		Flag => "Claim"
		NumList => "list literal"
	}

	expr_span : Expr -> Span
	expr_span = |expr| match expr {
		Hole(_, s) => s
		NumLit(_, s) => s
		BoolLit(_, s) => s
		Var(_, s) => s
		Paren(_, s) => s
		ListLit(_, s) => s
		Let(_, _, _, _, s) => s
		If(_, _, _, s) => s
		BitNot(_, s) => s
		LogNot(_, s) => s
		BinArith(_, _, _, s) => s
		Shift(_, _, _, s) => s
		ShiftBy(_, _, _, s) => s
		Bits(_, _, _, s) => s
		Concat(_, _, s) => s
		BitCount(_, _, s) => s
		Select(_, _, s) => s
		SelectOr(_, _, _, s) => s
		Resize(_, _, _, s) => s
		Overflows(_, _, _, s) => s
		OrdChain(_, _, s) => s
		EqSeq(_, s) => s
		NeqPair(_, _, s) => s
		CmpChain(_, _, s) => s
		SignedCmp(_, _, _, s) => s
		Logic(_, _, _, s) => s
		AllMany(_, s) => s
		AnyMany(_, s) => s
	}

	# -- Lexer ----------------------------------------------------------------

	is_space : U8 -> Bool
	is_space = |b| b == 32 or b == 9 or b == 13 or b == 10

	is_digit : U8 -> Bool
	is_digit = |b| b >= 48 and b <= 57

	is_ident_start : U8 -> Bool
	is_ident_start = |b| (b >= 97 and b <= 122) or (b >= 65 and b <= 90) or b == 95

	is_ident_cont : U8 -> Bool
	is_ident_cont = |b| is_ident_start(b) or is_digit(b)

	hex_digit : U8 -> Try(U64, [NotHex])
	hex_digit = |b| if b >= 48 and b <= 57 {
		Ok((b - 48).to_u64())
	} else if b >= 97 and b <= 102 {
		Ok((b - 97 + 10).to_u64())
	} else if b >= 65 and b <= 70 {
		Ok((b - 65 + 10).to_u64())
	} else {
		Err(NotHex)
	}

	tokenize_parts : List(Str) -> Try(List(Token), Str)
	tokenize_parts = |parts| {
		if parts.is_empty() {
			return Err("empty interpolation list")
		}
		var $tokens = []
		var $line = 1.U64
		var $col = 1.U64
		var $part_idx = 0.U64
		var $in_comment = Bool.False
		for part in parts {
			if $part_idx > 0 {
				if $in_comment {
					return Err(fmt_err({ line: $line, col: $col }, "interpolation inside '#' comment is not allowed"))
				}
				$tokens = $tokens.append({ kind: Hole($part_idx - 1), span: { line: $line, col: $col } })
			}
			bytes = Str.to_utf8(part)
			len = bytes.len()
			var $i = 0.U64
			while $i < len {
				b = bytes.get($i) ?? 0
				if $in_comment {
					if b == 10 {
						$in_comment = Bool.False
						$line = $line + 1
						$col = 1
					} else {
						$col = $col + 1
					}
					$i = $i + 1
				} else if is_space(b) {
					if b == 10 {
						$line = $line + 1
						$col = 1
					} else {
						$col = $col + 1
					}
					$i = $i + 1
				} else if b == 35 {
					# `#` comment to end of line
					$in_comment = Bool.True
					$i = $i + 1
					$col = $col + 1
				} else if is_digit(b) {
					span = { line: $line, col: $col }
					(val, next_i, next_col) = lex_number(bytes, $i, $col, span)?
					$tokens = $tokens.append({ kind: Int(val), span })
					$i = next_i
					$col = next_col
				} else if is_ident_start(b) {
					span = { line: $line, col: $col }
					start = $i
					while $i < len and is_ident_cont(bytes.get($i) ?? 0) {
						$i = $i + 1
						$col = $col + 1
					}
					slice = bytes.sublist({ start, len: $i - start })
					word = Str.from_utf8_lossy(slice)
					kind = match word {
						"let" => KwLet
						"in" => KwIn
						"if" => KwIf
						"then" => KwThen
						"else" => KwElse
						"and" => KwAnd
						"or" => KwOr
						"not" => KwNot
						"true" => KwTrue
						"false" => KwFalse
						_ => Ident(word)
					}
					$tokens = $tokens.append({ kind, span })
				} else {
					span = { line: $line, col: $col }
					b1 = bytes.get($i + 1) ?? 0
					b2 = bytes.get($i + 2) ?? 0
					if b == 60 and b1 == 61 and b2 == 62 {
						# `<=>`
						$tokens = $tokens.append({ kind: Iff, span })
						$i = $i + 3
						$col = $col + 3
					} else if b == 61 and b1 == 62 {
						# `=>`
						$tokens = $tokens.append({ kind: Implies, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 61 and b1 == 61 {
						# `==`
						$tokens = $tokens.append({ kind: Eq, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 33 and b1 == 61 {
						# `!=`
						$tokens = $tokens.append({ kind: Neq, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 60 and b1 == 61 {
						# `<=`
						$tokens = $tokens.append({ kind: Lte, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 62 and b1 == 61 {
						# `>=`
						$tokens = $tokens.append({ kind: Gte, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 60 and b1 == 60 {
						# `<<`
						$tokens = $tokens.append({ kind: Shl, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 62 and b1 == 62 {
						# `>>`
						$tokens = $tokens.append({ kind: Shr, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 47 and b1 == 47 {
						# `//`
						$tokens = $tokens.append({ kind: SlashSlash, span })
						$i = $i + 2
						$col = $col + 2
					} else if b == 43 and b1 == 37 {
						return Err(fmt_err(span, "'+%' is not supported; use 'plus_wrap(a, b)'"))
					} else if b == 45 and b1 == 37 {
						return Err(fmt_err(span, "'-%' is not supported; use 'minus_wrap(a, b)'"))
					} else if b == 42 and b1 == 37 {
						return Err(fmt_err(span, "'*%' is not supported; use 'times_wrap(a, b)'"))
					} else if b == 47 {
						return Err(fmt_err(span, "unexpected '/' — use '//' for integer division"))
					} else if b == 33 {
						return Err(fmt_err(span, "unexpected '!' — use 'not' for logical negation"))
					} else {
						single = match b {
							43 => Ok(Plus)
							45 => Ok(Minus)
							42 => Ok(Star)
							37 => Ok(Percent)
							60 => Ok(Lt)
							62 => Ok(Gt)
							38 => Ok(Amp)
							124 => Ok(Pipe)
							94 => Ok(Caret)
							126 => Ok(Tilde)
							61 => Ok(Assign)
							40 => Ok(LParen)
							41 => Ok(RParen)
							91 => Ok(LBracket)
							93 => Ok(RBracket)
							44 => Ok(Comma)
							_ => Err(fmt_err(span, "unexpected character '${Str.from_utf8_lossy([b])}'"))
						}
						kind = single?
						$tokens = $tokens.append({ kind, span })
						$i = $i + 1
						$col = $col + 1
					}
				}
			}
			$part_idx = $part_idx + 1
		}
		Ok($tokens.append({ kind: Eof, span: { line: $line, col: $col } }))
	}

	lex_number : List(U8), U64, U64, Span -> Try((U64, U64, U64), Str)
	lex_number = |bytes, start_i, start_col, span| {
		len = bytes.len()
		b0 = bytes.get(start_i) ?? 0
		b1 = bytes.get(start_i + 1) ?? 0
		(val, next_i, next_col, last_underscore) = if b0 == 48 and (b1 == 120 or b1 == 88) {
			# hex `0x...`
			var $i = start_i + 2
			var $col = start_col + 2
			var $val = 0.U64
			var $digits = 0.U64
			var $last_u = Bool.False
			while $i < len {
				c = bytes.get($i) ?? 0
				if c == 95 {
					$last_u = Bool.True
					$i = $i + 1
					$col = $col + 1
				} else {
					match hex_digit(c) {
						Ok(d) => {
							if $val > (U64.highest // 16) {
								return Err(fmt_err(span, "integer literal exceeds U64"))
							}
							shifted = $val * 16
							if shifted.plus_overflows(d) {
								return Err(fmt_err(span, "integer literal exceeds U64"))
							}
							$val = shifted + d
							$digits = $digits + 1
							$last_u = Bool.False
							$i = $i + 1
							$col = $col + 1
						}
						Err(_) => break
					}
				}
			}
			if $digits == 0 {
				return Err(fmt_err(span, "expected hex digits after 0x"))
			}
			($val, $i, $col, $last_u)
		} else if b0 == 48 and (b1 == 98 or b1 == 66) {
			# binary `0b...`
			var $i = start_i + 2
			var $col = start_col + 2
			var $val = 0.U64
			var $digits = 0.U64
			var $last_u = Bool.False
			while $i < len {
				c = bytes.get($i) ?? 0
				if c == 95 {
					$last_u = Bool.True
					$i = $i + 1
					$col = $col + 1
				} else if c == 48 or c == 49 {
					d = (c - 48).to_u64()
					if $val > (U64.highest // 2) {
						return Err(fmt_err(span, "integer literal exceeds U64"))
					}
					$val = $val * 2 + d
					$digits = $digits + 1
					$last_u = Bool.False
					$i = $i + 1
					$col = $col + 1
				} else {
					break
				}
			}
			if $digits == 0 {
				return Err(fmt_err(span, "expected binary digits after 0b"))
			}
			($val, $i, $col, $last_u)
		} else {
			# decimal
			var $i = start_i
			var $col = start_col
			var $val = 0.U64
			var $last_u = Bool.False
			while $i < len {
				c = bytes.get($i) ?? 0
				if c == 95 {
					$last_u = Bool.True
					$i = $i + 1
					$col = $col + 1
				} else if is_digit(c) {
					d = (c - 48).to_u64()
					if $val > (U64.highest // 10) {
						return Err(fmt_err(span, "integer literal exceeds U64"))
					}
					scaled = $val * 10
					if scaled.plus_overflows(d) {
						return Err(fmt_err(span, "integer literal exceeds U64"))
					}
					$val = scaled + d
					$last_u = Bool.False
					$i = $i + 1
					$col = $col + 1
				} else {
					break
				}
			}
			($val, $i, $col, $last_u)
		}
		if last_underscore {
			return Err(fmt_err(span, "invalid trailing '_' in integer literal"))
		}
		if next_i < len and is_ident_cont(bytes.get(next_i) ?? 0) {
			return Err(fmt_err(span, "invalid character in integer literal"))
		}
		Ok((val, next_i, next_col))
	}

	# -- Recursive-descent parser ---------------------------------------------

	peek : List(Token), U64 -> Token
	peek = |tokens, pos| tokens.get(pos) ?? { kind: Eof, span: { line: 1, col: 1 } }

	expect_tok : List(Token), U64, TokKind, Str -> Try(U64, Str)
	expect_tok = |tokens, pos, wanted, label| {
		tok = peek(tokens, pos)
		if tok.kind == wanted {
			Ok(pos + 1)
		} else {
			Err(fmt_err(tok.span, "expected ${label}, found ${tok_desc(tok.kind)}"))
		}
	}

	is_continuation_tok : TokKind -> Bool
	is_continuation_tok = |kind| match kind {
		Plus | Minus | Star | SlashSlash | Percent | Shl | Shr | Amp | Caret | Pipe | Lt | Lte | Gt | Gte | Eq | Neq | Tilde | KwNot | KwAnd | KwOr | Implies | Iff | KwThen | KwElse | KwIn | Comma | Assign => Bool.True
		_ => Bool.False
	}

	can_continue : List(Token), U64, Bool -> Bool
	can_continue = |tokens, pos, stop_nl| {
		if !stop_nl or pos == 0 {
			Bool.True
		} else {
			prev = peek(tokens, pos - 1)
			curr = peek(tokens, pos)
			if curr.kind == Eof {
				Bool.False
			} else if curr.span.line == prev.span.line {
				Bool.True
			} else {
				is_continuation_tok(prev.kind)
			}
		}
	}

	starts_if_or_let : List(Token), U64 -> Bool
	starts_if_or_let = |tokens, pos| match peek(tokens, pos).kind {
		KwIf | KwLet => Bool.True
		_ => Bool.False
	}

	parse_expr : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_expr = |tokens, pos, stop_nl| match peek(tokens, pos) {
		{ kind: KwLet, span } => {
			(name, p1) = match peek(tokens, pos + 1) {
				{ kind: Ident(n), span: _ } => (n, pos + 2)
				{ kind: other, span: s } => return Err(fmt_err(s, "expected variable name after 'let', found ${tok_desc(other)}"))
			}
			p2 = expect_tok(tokens, p1, Assign, "'='")?
			(rhs, p3) = parse_expr(tokens, p2, Bool.True)?
			next_tok = peek(tokens, p3)
			prev_tok = peek(tokens, p3 - 1)
			p4 = match next_tok.kind {
				KwIn => p3 + 1
				Eof => return Err(fmt_err(next_tok.span, "expected 'in' or body expression after 'let ${name}'"))
				_ => if next_tok.span.line > prev_tok.span.line {
					p3
				} else {
					return Err(fmt_err(next_tok.span, "expected 'in' or newline after 'let ${name}', found ${tok_desc(next_tok.kind)}"))
				}
			}
			(body, p5) = parse_expr(tokens, p4, stop_nl)?
			Ok((Expr.(Let(name, rhs, body, 0, span)), p5))
		}
		{ kind: KwIf, span } => {
			(cond, p1) = parse_expr(tokens, pos + 1, Bool.False)?
			p2 = expect_tok(tokens, p1, KwThen, "'then'")?
			(then_e, p3) = parse_expr(tokens, p2, Bool.False)?
			p4 = expect_tok(tokens, p3, KwElse, "'else'")?
			(else_e, p5) = parse_expr(tokens, p4, stop_nl)?
			Ok((Expr.(If(cond, then_e, else_e, span)), p5))
		}
		_ => parse_implies(tokens, pos, stop_nl)
	}

	# Level 14: `=>` (right-associative; RHS may be unparenthesized `if` or `let`)
	parse_implies : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_implies = |tokens, pos, stop_nl| {
		(left, p1) = parse_iff(tokens, pos, stop_nl)?
		if can_continue(tokens, p1, stop_nl) and peek(tokens, p1).kind == Implies {
			span = peek(tokens, p1).span
			(right, p2) = parse_expr(tokens, p1 + 1, stop_nl)?
			Ok((Expr.(Logic(Implies, left, right, span)), p2))
		} else {
			Ok((left, p1))
		}
	}

	# Level 13: `<=>` (non-associative, tighter than `=>`)
	parse_iff : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_iff = |tokens, pos, stop_nl| {
		(left, p1) = parse_or(tokens, pos, stop_nl)?
		if can_continue(tokens, p1, stop_nl) and peek(tokens, p1).kind == Iff {
			span = peek(tokens, p1).span
			rhs_pos = p1 + 1
			(right, p2) = if starts_if_or_let(tokens, rhs_pos) {
				parse_expr(tokens, rhs_pos, stop_nl)?
			} else {
				parse_or(tokens, rhs_pos, stop_nl)?
			}
			if can_continue(tokens, p2, stop_nl) and peek(tokens, p2).kind == Iff {
				return Err(fmt_err(peek(tokens, p2).span, "cannot chain '<=>'; use parentheses"))
			}
			Ok((Expr.(Logic(Iff, left, right, span)), p2))
		} else {
			Ok((left, p1))
		}
	}

	# Level 12: `or` (left-associative)
	parse_or : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_or = |tokens, pos, stop_nl| {
		(left, p1) = parse_and(tokens, pos, stop_nl)?
		if !(can_continue(tokens, p1, stop_nl) and peek(tokens, p1).kind == KwOr) {
			return Ok((left, p1))
		}
		first_span = peek(tokens, p1).span
		var $items = [left]
		var $p = p1
		while can_continue(tokens, $p, stop_nl) and peek(tokens, $p).kind == KwOr {
			rhs_pos = $p + 1
			if starts_if_or_let(tokens, rhs_pos) {
				(right, p2) = parse_expr(tokens, rhs_pos, stop_nl)?
				$items = $items.append(right)
				$p = p2
				break
			} else {
				(right, p2) = parse_and(tokens, rhs_pos, stop_nl)?
				$items = $items.append(right)
				$p = p2
			}
		}
		Ok((Expr.(AnyMany($items, first_span)), $p))
	}

	# Level 11: `and` (left-associative)
	parse_and : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_and = |tokens, pos, stop_nl| {
		(left, p1) = parse_not(tokens, pos, stop_nl)?
		if !(can_continue(tokens, p1, stop_nl) and peek(tokens, p1).kind == KwAnd) {
			return Ok((left, p1))
		}
		first_span = peek(tokens, p1).span
		var $items = [left]
		var $p = p1
		while can_continue(tokens, $p, stop_nl) and peek(tokens, $p).kind == KwAnd {
			rhs_pos = $p + 1
			if starts_if_or_let(tokens, rhs_pos) {
				(right, p2) = parse_expr(tokens, rhs_pos, stop_nl)?
				$items = $items.append(right)
				$p = p2
				break
			} else {
				(right, p2) = parse_not(tokens, rhs_pos, stop_nl)?
				$items = $items.append(right)
				$p = p2
			}
		}
		Ok((Expr.(AllMany($items, first_span)), $p))
	}

	# Level 10: `not` (prefix, strictly below comparisons)
	parse_not : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_not = |tokens, pos, stop_nl| match peek(tokens, pos) {
		{ kind: KwNot, span } => {
			rhs_pos = pos + 1
			(inner, p1) = if starts_if_or_let(tokens, rhs_pos) {
				parse_expr(tokens, rhs_pos, stop_nl)?
			} else {
				parse_not(tokens, rhs_pos, stop_nl)?
			}
			Ok((Expr.(LogNot(inner, span)), p1))
		}
		_ => parse_eq(tokens, pos, stop_nl)
	}

	# Level 9b: `==`, `!=` (lower than `<, <=, >, >=`; `!=` never chains; `==` chains on `Uint`)
	parse_eq : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_eq = |tokens, pos, stop_nl| {
		(first, p1) = parse_ord(tokens, pos, stop_nl)?
		next_kind = peek(tokens, p1).kind
		if !(can_continue(tokens, p1, stop_nl) and (next_kind == Eq or next_kind == Neq)) {
			return Ok((first, p1))
		}
		first_span = peek(tokens, p1).span
		var $items = [first]
		var $saw_eq = Bool.False
		var $saw_neq = Bool.False
		var $neq_span = first_span
		var $p = p1
		while can_continue(tokens, $p, stop_nl) {
			tok = peek(tokens, $p)
			if tok.kind == Eq {
				if $saw_neq {
					return Err(fmt_err($neq_span, "cannot chain '!='; write explicit 'and'"))
				}
				$saw_eq = Bool.True
				(next_e, p2) = parse_ord(tokens, $p + 1, stop_nl)?
				$items = $items.append(next_e)
				$p = p2
			} else if tok.kind == Neq {
				if $saw_neq or $saw_eq {
					return Err(fmt_err(tok.span, "cannot chain '!='; write explicit 'and'"))
				}
				$saw_neq = Bool.True
				$neq_span = tok.span
				(next_e, p2) = parse_ord(tokens, $p + 1, stop_nl)?
				$items = $items.append(next_e)
				$p = p2
			} else {
				break
			}
		}
		if $saw_neq {
			lhs = $items.get(0) ?? first
			rhs = $items.get(1) ?? first
			Ok((Expr.(NeqPair(lhs, rhs, $neq_span)), $p))
		} else {
			Ok((Expr.(EqSeq($items, first_span)), $p))
		}
	}

	as_ord_op : TokKind -> Try(OrdOp, [NotOrd])
	as_ord_op = |kind| match kind {
		Lt => Ok(Lt)
		Lte => Ok(Lte)
		Gt => Ok(Gt)
		Gte => Ok(Gte)
		_ => Err(NotOrd)
	}

	# Level 9a: `<`, `<=`, `>`, `>=` (chainable)
	parse_ord : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_ord = |tokens, pos, stop_nl| {
		(first, p1) = parse_bitor(tokens, pos, stop_nl)?
		if !can_continue(tokens, p1, stop_nl) {
			return Ok((first, p1))
		}
		match as_ord_op(peek(tokens, p1).kind) {
			Err(_) => Ok((first, p1))
			Ok(op0) => {
				span = peek(tokens, p1).span
				var $exprs = [first]
				var $ops = [op0]
				var $p = p1 + 1
				(second, p2) = parse_bitor(tokens, $p, stop_nl)?
				$exprs = $exprs.append(second)
				$p = p2
				while can_continue(tokens, $p, stop_nl) {
					match as_ord_op(peek(tokens, $p).kind) {
						Ok(op) => {
							$ops = $ops.append(op)
							(next_e, p3) = parse_bitor(tokens, $p + 1, stop_nl)?
							$exprs = $exprs.append(next_e)
							$p = p3
						}
						Err(_) => break
					}
				}
				Ok((Expr.(OrdChain($exprs, $ops, span)), $p))
			}
		}
	}

	# Level 8: `|`
	parse_bitor : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_bitor = |tokens, pos, stop_nl| {
		(left, p1) = parse_bitxor(tokens, pos, stop_nl)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) and peek(tokens, $p).kind == Pipe {
			span = peek(tokens, $p).span
			(right, p2) = parse_bitxor(tokens, $p + 1, stop_nl)?
			$acc = Expr.(BinArith(BitOr, $acc, right, span))
			$p = p2
		}
		Ok(($acc, $p))
	}

	# Level 7: `^`
	parse_bitxor : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_bitxor = |tokens, pos, stop_nl| {
		(left, p1) = parse_bitand(tokens, pos, stop_nl)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) and peek(tokens, $p).kind == Caret {
			span = peek(tokens, $p).span
			(right, p2) = parse_bitand(tokens, $p + 1, stop_nl)?
			$acc = Expr.(BinArith(BitXor, $acc, right, span))
			$p = p2
		}
		Ok(($acc, $p))
	}

	# Level 6: `&`
	parse_bitand : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_bitand = |tokens, pos, stop_nl| {
		(left, p1) = parse_shift(tokens, pos, stop_nl)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) and peek(tokens, $p).kind == Amp {
			span = peek(tokens, $p).span
			(right, p2) = parse_shift(tokens, $p + 1, stop_nl)?
			$acc = Expr.(BinArith(BitAnd, $acc, right, span))
			$p = p2
		}
		Ok(($acc, $p))
	}

	# Level 5: `<< N`, `>> N` (`0 <= N <= 255`)
	parse_shift : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_shift = |tokens, pos, stop_nl| {
		(left, p1) = parse_add(tokens, pos, stop_nl)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) {
			tok = peek(tokens, $p)
			dir = match tok.kind {
				Shl => Ok(Left)
				Shr => Ok(Right)
				_ => Err(None)
			}
			match dir {
				Err(_) => break
				Ok(d) => {
					cnt_tok = peek(tokens, $p + 1)
					fn_hint = match d {
						Left => "shl_by"
						Right => "shr_by"
					}
					match cnt_tok.kind {
						Int(n) => if n > 255 {
							return Err(fmt_err(cnt_tok.span, "shift count must fit in U8 (0..255)"))
						} else {
							$acc = Expr.(Shift(d, $acc, n.to_u8_wrap(), tok.span))
							$p = $p + 2
						}
						_ => return Err(fmt_err(cnt_tok.span, "shift count must be an integer literal 0..255 (use '${fn_hint}(x, count)' for variable shifts)"))
					}
				}
			}
		}
		Ok(($acc, $p))
	}

	# Level 4: `+`, `-` (checked overflow; wrapping uses `plus_wrap`/`minus_wrap`)
	parse_add : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_add = |tokens, pos, stop_nl| {
		(left, p1) = parse_mul(tokens, pos, stop_nl)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) {
			tok = peek(tokens, $p)
			op = match tok.kind {
				Plus => Ok(Plus)
				Minus => Ok(Minus)
				_ => Err(None)
			}
			match op {
				Err(_) => break
				Ok(o) => {
					(right, p2) = parse_mul(tokens, $p + 1, stop_nl)?
					$acc = Expr.(BinArith(o, $acc, right, tok.span))
					$p = p2
				}
			}
		}
		Ok(($acc, $p))
	}

	# Level 3: `*`, `//`, `%`
	parse_mul : List(Token), U64, Bool -> Try((Expr, U64), Str)
	parse_mul = |tokens, pos, stop_nl| {
		(left, p1) = parse_unary(tokens, pos)?
		var $acc = left
		var $p = p1
		while can_continue(tokens, $p, stop_nl) {
			tok = peek(tokens, $p)
			op = match tok.kind {
				Star => Ok(Times)
				SlashSlash => Ok(Div)
				Percent => Ok(Rem)
				_ => Err(None)
			}
			match op {
				Err(_) => break
				Ok(o) => {
					(right, p2) = parse_unary(tokens, $p + 1)?
					$acc = Expr.(BinArith(o, $acc, right, tok.span))
					$p = p2
				}
			}
		}
		Ok(($acc, $p))
	}

	# Level 2: unary `~`
	parse_unary : List(Token), U64 -> Try((Expr, U64), Str)
	parse_unary = |tokens, pos| match peek(tokens, pos) {
		{ kind: Tilde, span } => {
			(inner, p1) = parse_unary(tokens, pos + 1)?
			Ok((Expr.(BitNot(inner, span)), p1))
		}
		{ kind: Minus, span } => Err(fmt_err(span, "unary '-' is not supported; use 'minus_signed(0, x)' for signed negation"))
		_ => parse_primary(tokens, pos)
	}

	# Level 1: atoms, `(...)`, `[...]`, builtin calls
	parse_primary : List(Token), U64 -> Try((Expr, U64), Str)
	parse_primary = |tokens, pos| match peek(tokens, pos) {
		{ kind: Hole(idx), span } => Ok((Expr.(Hole(idx, span)), pos + 1))
		{ kind: Int(n), span } => Ok((Expr.(NumLit(n, span)), pos + 1))
		{ kind: KwTrue, span } => Ok((Expr.(BoolLit(Bool.True, span)), pos + 1))
		{ kind: KwFalse, span } => Ok((Expr.(BoolLit(Bool.False, span)), pos + 1))
		{ kind: LParen, span } => {
			(inner, p1) = parse_expr(tokens, pos + 1, Bool.False)?
			p2 = expect_tok(tokens, p1, RParen, "')'")?
			Ok((Expr.(Paren(inner, span)), p2))
		}
		{ kind: LBracket, span } => {
			(items, p1) = parse_list_items(tokens, pos + 1)?
			Ok((Expr.(ListLit(items, span)), p1))
		}
		{ kind: Ident(name), span } => {
			next = peek(tokens, pos + 1)
			if next.kind == LParen and next.span.line == span.line {
				parse_call(tokens, pos + 2, name, span)
			} else {
				Ok((Expr.(Var(name, span)), pos + 1))
			}
		}
		{ kind, span } => Err(fmt_err(span, "expected expression, found ${tok_desc(kind)}"))
	}

	parse_delimited : List(Token), U64, TokKind, Str -> Try((List(Expr), U64), Str)
	parse_delimited = |tokens, pos, closer, closer_label| {
		if peek(tokens, pos).kind == closer {
			return Ok(([], pos + 1))
		}
		var $items = []
		var $p = pos
		var $done = Bool.False
		while !$done {
			(item, p1) = parse_expr(tokens, $p, Bool.False)?
			$items = $items.append(item)
			next = peek(tokens, p1)
			if next.kind == Comma {
				if peek(tokens, p1 + 1).kind == closer {
					$p = p1 + 2
					$done = Bool.True
				} else {
					$p = p1 + 1
				}
			} else if next.kind == closer {
				$p = p1 + 1
				$done = Bool.True
			} else {
				return Err(fmt_err(next.span, "expected ',' or ${closer_label}, found ${tok_desc(next.kind)}"))
			}
		}
		Ok(($items, $p))
	}

	parse_args : List(Token), U64 -> Try((List(Expr), U64), Str)
	parse_args = |tokens, pos| parse_delimited(tokens, pos, RParen, "')'")

	parse_list_items : List(Token), U64 -> Try((List(Expr), U64), Str)
	parse_list_items = |tokens, pos| parse_delimited(tokens, pos, RBracket, "']'")

	parse_call : List(Token), U64, Str, Span -> Try((Expr, U64), Str)
	parse_call = |tokens, pos, name, span| {
		(args, p1) = parse_args(tokens, pos)?
		check1 = |make| match args {
			[a] => Ok((make(a), p1))
			_ => Err(fmt_err(span, "'${name}' expects 1 argument, got ${args.len().to_str()}"))
		}
		check2 = |make| match args {
			[a, b] => Ok((make(a, b), p1))
			_ => Err(fmt_err(span, "'${name}' expects 2 arguments, got ${args.len().to_str()}"))
		}
		check_resize = |mode| match args {
			[a, Expr.(NumLit(w, wspan))] => if w < 1 or w > 64 {
				Err(fmt_err(wspan, "bit width must be between 1 and 64, got ${w.to_str()}"))
			} else {
				Ok((Expr.(Resize(mode, a, w.to_u8_wrap(), span)), p1))
			}
			[_, bad] => Err(fmt_err(expr_span(bad), "'${name}' width argument must be an integer literal (1..64)"))
			_ => Err(fmt_err(span, "'${name}' expects 2 arguments (value, width), got ${args.len().to_str()}"))
		}
		match name {
			"plus_wrap" => check2(|a, b| Expr.(BinArith(PlusWrap, a, b, span)))
			"minus_wrap" => check2(|a, b| Expr.(BinArith(MinusWrap, a, b, span)))
			"times_wrap" => check2(|a, b| Expr.(BinArith(TimesWrap, a, b, span)))
			"plus_signed" => check2(|a, b| Expr.(BinArith(PlusSigned, a, b, span)))
			"minus_signed" => check2(|a, b| Expr.(BinArith(MinusSigned, a, b, span)))
			"times_signed" => check2(|a, b| Expr.(BinArith(TimesSigned, a, b, span)))
			"div_signed" => check2(|a, b| Expr.(BinArith(DivSigned, a, b, span)))
			"rem_signed" => check2(|a, b| Expr.(BinArith(RemSigned, a, b, span)))
			"plus_overflows" => check2(|a, b| Expr.(Overflows(Plus, a, b, span)))
			"minus_overflows" => check2(|a, b| Expr.(Overflows(Minus, a, b, span)))
			"times_overflows" => check2(|a, b| Expr.(Overflows(Times, a, b, span)))
			"plus_overflows_signed" => check2(|a, b| Expr.(Overflows(PlusSigned, a, b, span)))
			"minus_overflows_signed" => check2(|a, b| Expr.(Overflows(MinusSigned, a, b, span)))
			"times_overflows_signed" => check2(|a, b| Expr.(Overflows(TimesSigned, a, b, span)))
			"lt_signed" => check2(|a, b| Expr.(SignedCmp(Lt, a, b, span)))
			"lte_signed" => check2(|a, b| Expr.(SignedCmp(Lte, a, b, span)))
			"gt_signed" => check2(|a, b| Expr.(SignedCmp(Gt, a, b, span)))
			"gte_signed" => check2(|a, b| Expr.(SignedCmp(Gte, a, b, span)))
			"to_width" => check_resize(Checked)
			"to_width_wrap" => check_resize(Wrap)
			"to_width_signed" => check_resize(Signed)
			"shl_by" => check2(|a, c| Expr.(ShiftBy(Left, a, c, span)))
			"shr_by" => check2(|a, c| Expr.(ShiftBy(Right, a, c, span)))
			"rotl_by" => check2(|a, c| Expr.(ShiftBy(RotateLeft, a, c, span)))
			"rotr_by" => check2(|a, c| Expr.(ShiftBy(RotateRight, a, c, span)))
			"concat" => check2(|hi, lo| Expr.(Concat(hi, lo, span)))
			"clz" => check1(|a| Expr.(BitCount(Clz, a, span)))
			"ctz" => check1(|a| Expr.(BitCount(Ctz, a, span)))
			"popcount" => check1(|a| Expr.(BitCount(Popcount, a, span)))
			"bits" => match args {
				[a, Expr.(NumLit(lo, lo_span)), Expr.(NumLit(hi, hi_span))] => if hi > 64 {
					Err(fmt_err(hi_span, "'bits' upper bound must be <= 64, got ${hi.to_str()}"))
				} else if lo >= hi {
					Err(fmt_err(lo_span, "'bits' requires lo < hi, got [${lo.to_str()}, ${hi.to_str()})"))
				} else {
					Ok((Expr.(Bits(a, lo.to_u8_wrap(), hi.to_u8_wrap(), span)), p1))
				}
				[_, Expr.(NumLit(_, _)), bad_hi] => Err(fmt_err(expr_span(bad_hi), "'bits' hi bound must be an integer literal (1..64)"))
				[_, bad_lo, _] => Err(fmt_err(expr_span(bad_lo), "'bits' lo bound must be an integer literal (0..63)"))
				_ => Err(fmt_err(span, "'bits' expects 3 arguments (value, lo, hi), got ${args.len().to_str()}"))
			}
			"select" => match args {
				[Expr.(ListLit(items, lspan)), idx] => if items.is_empty() {
					Err(fmt_err(lspan, "'select' requires a non-empty list of items (use 'select_or' for an empty-list fallback)"))
				} else {
					Ok((Expr.(Select(items, idx, span)), p1))
				}
				[bad, _] => Err(fmt_err(expr_span(bad), "'select' first argument must be a list literal '[...]'"))
				_ => Err(fmt_err(span, "'select' expects 2 arguments ([items...], idx), got ${args.len().to_str()}"))
			}
			"select_or" => match args {
				[Expr.(ListLit(items, _)), idx, fb] => Ok((Expr.(SelectOr(items, idx, fb, span)), p1))
				[bad, _, _] => Err(fmt_err(expr_span(bad), "'select_or' first argument must be a list literal '[...]'"))
				_ => Err(fmt_err(span, "'select_or' expects 3 arguments ([items...], idx, fallback), got ${args.len().to_str()}"))
			}
			_ => Err(fmt_err(span, "unknown function '${name}'"))
		}
	}

	# -- Compile-time resolution, sort checking & unused-binding check --------

	expect_resolved : Expr, Dict(Str, Sort), Sort, Str -> Try(Expr, Str)
	expect_resolved = |expr, env, wanted, ctx| {
		(out, got) = resolve(expr, env)?
		if got == wanted {
			Ok(out)
		} else {
			Err(fmt_err(expr_span(expr), "${ctx}: expected ${sort_name(wanted)}, got ${sort_name(got)}"))
		}
	}

	ord_to_cmp : OrdOp -> CmpOp
	ord_to_cmp = |op| match op {
		Lt => Lt
		Lte => Lte
		Gt => Gt
		Gte => Gte
	}

	is_unparen_ord_chain : Expr -> Try({ exprs : List(Expr), ops : List(OrdOp) }, [NotChain])
	is_unparen_ord_chain = |expr| match expr {
		OrdChain(exprs, ops, _) => Ok({ exprs, ops })
		_ => Err(NotChain)
	}

	resolve : Expr, Dict(Str, Sort) -> Try((Expr, Sort), Str)
	resolve = |expr, env| match expr {
		Hole(idx, s) => Ok((Expr.(Hole(idx, s)), Num))
		NumLit(n, s) => Ok((Expr.(NumLit(n, s)), Num))
		BoolLit(b, s) => Ok((Expr.(BoolLit(b, s)), Flag))
		Var(name, span) => match env.get(name) {
			Ok(sort) => Ok((Expr.(Var(name, span)), sort))
			Err(_) => Err(fmt_err(span, "unbound variable '${name}' (bind Roc values with 'let ${name} = \${...}')"))
		}
		Paren(inner, _) => resolve(inner, env)
		ListLit(items, span) => {
			var $out = List.with_capacity(items.len())
			for item in items {
				r = expect_resolved(item, env, Num, "list element")?
				$out = $out.append(r)
			}
			Ok((Expr.(ListLit($out, span)), NumList))
		}
		Let(name, rhs, body, _, span) => {
			(rhs1, rhs_sort) = resolve(rhs, env)?
			(body1, body_sort) = resolve(body, env.insert(name, rhs_sort))?
			uses = count_uses(body1, name)
			if uses == 0 {
				return Err(fmt_err(span, "unused binding '${name}'"))
			}
			Ok((Expr.(Let(name, rhs1, body1, uses, span)), body_sort))
		}
		If(cond, t, e, span) => {
			cond1 = expect_resolved(cond, env, Flag, "if condition")?
			(t1, ts) = resolve(t, env)?
			(e1, es) = resolve(e, env)?
			if ts != es or ts == NumList {
				Err(fmt_err(span, "if branches must have the same type (both Uint or both Claim), got ${sort_name(ts)} and ${sort_name(es)}"))
			} else {
				Ok((Expr.(If(cond1, t1, e1, span)), ts))
			}
		}
		BitNot(a, s) => {
			a1 = expect_resolved(a, env, Num, "bitwise '~'")?
			Ok((Expr.(BitNot(a1, s)), Num))
		}
		LogNot(a, s) => {
			a1 = expect_resolved(a, env, Flag, "logical 'not'")?
			Ok((Expr.(LogNot(a1, s)), Flag))
		}
		BinArith(op, a, b, s) => {
			a1 = expect_resolved(a, env, Num, "arithmetic operand")?
			b1 = expect_resolved(b, env, Num, "arithmetic operand")?
			Ok((Expr.(BinArith(op, a1, b1, s)), Num))
		}
		Shift(dir, a, cnt, s) => {
			a1 = expect_resolved(a, env, Num, "shift operand")?
			Ok((Expr.(Shift(dir, a1, cnt, s)), Num))
		}
		ShiftBy(dir, a, c, s) => {
			a1 = expect_resolved(a, env, Num, "shift value")?
			c1 = expect_resolved(c, env, Num, "shift count")?
			Ok((Expr.(ShiftBy(dir, a1, c1, s)), Num))
		}
		Bits(a, lo, hi, s) => {
			a1 = expect_resolved(a, env, Num, "'bits' operand")?
			Ok((Expr.(Bits(a1, lo, hi, s)), Num))
		}
		Concat(hi, lo, s) => {
			hi1 = expect_resolved(hi, env, Num, "'concat' high operand")?
			lo1 = expect_resolved(lo, env, Num, "'concat' low operand")?
			Ok((Expr.(Concat(hi1, lo1, s)), Num))
		}
		BitCount(op, a, s) => {
			a1 = expect_resolved(a, env, Num, "bit-count operand")?
			Ok((Expr.(BitCount(op, a1, s)), Num))
		}
		Select(items, idx, s) => {
			var $out = List.with_capacity(items.len())
			for item in items {
				r = expect_resolved(item, env, Num, "'select' element")?
				$out = $out.append(r)
			}
			idx1 = expect_resolved(idx, env, Num, "'select' index")?
			Ok((Expr.(Select($out, idx1, s)), Num))
		}
		SelectOr(items, idx, fb, s) => {
			var $out = List.with_capacity(items.len())
			for item in items {
				r = expect_resolved(item, env, Num, "'select_or' element")?
				$out = $out.append(r)
			}
			idx1 = expect_resolved(idx, env, Num, "'select_or' index")?
			fb1 = expect_resolved(fb, env, Num, "'select_or' fallback")?
			Ok((Expr.(SelectOr($out, idx1, fb1, s)), Num))
		}
		Resize(mode, a, w, s) => {
			a1 = expect_resolved(a, env, Num, "resize operand")?
			Ok((Expr.(Resize(mode, a1, w, s)), Num))
		}
		Overflows(op, a, b, s) => {
			a1 = expect_resolved(a, env, Num, "overflow check operand")?
			b1 = expect_resolved(b, env, Num, "overflow check operand")?
			Ok((Expr.(Overflows(op, a1, b1, s)), Flag))
		}
		OrdChain(exprs, ops, s) => {
			var $out = List.with_capacity(exprs.len())
			for e in exprs {
				r = expect_resolved(e, env, Num, "comparison operand")?
				$out = $out.append(r)
			}
			Ok((Expr.(CmpChain($out, ops.map(ord_to_cmp), s)), Flag))
		}
		NeqPair(a, b, span) => {
			(a1, sa) = resolve(a, env)?
			(b1, sb) = resolve(b, env)?
			if sa == NumList or sb == NumList {
				return Err(fmt_err(span, "list literal is not valid in '!='"))
			}
			if sa != sb {
				Err(fmt_err(span, "cannot compare ${sort_name(sa)} and ${sort_name(sb)} with '!='"))
			} else if sa == Num {
				Ok((Expr.(CmpChain([a1, b1], [Neq], span)), Flag))
			} else {
				Ok((Expr.(LogNot(Expr.(Logic(Iff, a1, b1, span)), span)), Flag))
			}
		}
		EqSeq(items, span) => {
			if items.len() == 2 {
				raw_a = items.get(0) ?? Expr.(BoolLit(Bool.True, span))
				raw_b = items.get(1) ?? Expr.(BoolLit(Bool.True, span))
				(a1, sa) = resolve(raw_a, env)?
				(b1, sb) = resolve(raw_b, env)?
				if sa == NumList or sb == NumList {
					return Err(fmt_err(span, "list literal is not valid in '=='"))
				}
				if sa == Flag and sb == Flag {
					Ok((Expr.(Logic(Iff, a1, b1, span)), Flag))
				} else if sa == Num and sb == Num {
					Ok((Expr.(CmpChain([a1, b1], [Eq], span)), Flag))
				} else {
					# Allow unparenthesized `a == b <= c` and `a <= b == c` chains over `Uint`s.
					match (sa, is_unparen_ord_chain(raw_a), a1, sb, is_unparen_ord_chain(raw_b), b1) {
						(Num, _, _, Flag, Ok(_), CmpChain(sub_e, sub_ops, _)) =>
							Ok((Expr.(CmpChain([a1].concat(sub_e), [Eq].concat(sub_ops), span)), Flag))
						(Flag, Ok(_), CmpChain(sub_e, sub_ops, _), Num, _, _) =>
							Ok((Expr.(CmpChain(sub_e.append(b1), sub_ops.append(Eq), span)), Flag))
						_ => Err(fmt_err(span, "cannot compare ${sort_name(sa)} and ${sort_name(sb)} with '=='"))
					}
				}
			} else {
				# `items.len() >= 3`: chain of `==` (possibly mixed with unparenthesized `OrdChain`s on `Uint`).
				var $flat_exprs = []
				var $flat_ops = []
				var $idx = 0.U64
				for raw_item in items {
					(r, s) = resolve(raw_item, env)?
					if s == NumList {
						return Err(fmt_err(span, "list literal is not valid in '=='"))
					}
					if $idx > 0 {
						$flat_ops = $flat_ops.append(Eq)
					}
					if s == Num {
						$flat_exprs = $flat_exprs.append(r)
					} else {
						match (is_unparen_ord_chain(raw_item), r) {
							(Ok(_), CmpChain(sub_e, sub_ops, _)) => {
								$flat_exprs = $flat_exprs.concat(sub_e)
								$flat_ops = $flat_ops.concat(sub_ops)
							}
							_ => return Err(fmt_err(span, "cannot chain '==' on Claim; use parentheses or 'and'"))
						}
					}
					$idx = $idx + 1
				}
				Ok((Expr.(CmpChain($flat_exprs, $flat_ops, span)), Flag))
			}
		}
		CmpChain(exprs, ops, s) => {
			var $out = List.with_capacity(exprs.len())
			for e in exprs {
				r = expect_resolved(e, env, Num, "comparison operand")?
				$out = $out.append(r)
			}
			Ok((Expr.(CmpChain($out, ops, s)), Flag))
		}
		SignedCmp(op, a, b, s) => {
			a1 = expect_resolved(a, env, Num, "signed comparison operand")?
			b1 = expect_resolved(b, env, Num, "signed comparison operand")?
			Ok((Expr.(SignedCmp(op, a1, b1, s)), Flag))
		}
		Logic(op, a, b, s) => {
			a1 = expect_resolved(a, env, Flag, "logical operand")?
			b1 = expect_resolved(b, env, Flag, "logical operand")?
			Ok((Expr.(Logic(op, a1, b1, s)), Flag))
		}
		AllMany(items, s) => {
			var $out = List.with_capacity(items.len())
			for item in items {
				r = expect_resolved(item, env, Flag, "'and' operand")?
				$out = $out.append(r)
			}
			Ok((Expr.(AllMany($out, s)), Flag))
		}
		AnyMany(items, s) => {
			var $out = List.with_capacity(items.len())
			for item in items {
				r = expect_resolved(item, env, Flag, "'or' operand")?
				$out = $out.append(r)
			}
			Ok((Expr.(AnyMany($out, s)), Flag))
		}
	}

	count_uses : Expr, Str -> U64
	count_uses = |expr, target| match expr {
		Hole(_, _) | NumLit(_, _) | BoolLit(_, _) => 0
		Var(n, _) => if n == target {
			1
		} else {
			0
		}
		Paren(a, _) | BitNot(a, _) | LogNot(a, _) | Shift(_, a, _, _) | BitCount(_, a, _) | Resize(_, a, _, _) | Bits(a, _, _, _) =>
			count_uses(a, target)
		Let(n, rhs, body, _, _) => {
			in_rhs = count_uses(rhs, target)
			in_body = if n == target {
				0
			} else {
				count_uses(body, target)
			}
			in_rhs + in_body
		}
		If(cond, th, el, _) => count_uses(cond, target) + count_uses(th, target) + count_uses(el, target)
		SelectOr(items, idx, fb, _) => count_uses_list(items, target) + count_uses(idx, target) + count_uses(fb, target)
		BinArith(_, a, b, _) | ShiftBy(_, a, b, _) | Concat(a, b, _) | Overflows(_, a, b, _) | SignedCmp(_, a, b, _) | Logic(_, a, b, _) | NeqPair(a, b, _) =>
			count_uses(a, target) + count_uses(b, target)
		Select(items, idx, _) => count_uses_list(items, target) + count_uses(idx, target)
		ListLit(items, _) | OrdChain(items, _, _) | EqSeq(items, _) | CmpChain(items, _, _) | AllMany(items, _) | AnyMany(items, _) =>
			count_uses_list(items, target)
	}

	count_uses_list : List(Expr), Str -> U64
	count_uses_list = |items, target| {
		var $sum = 0.U64
		for e in items {
			$sum = $sum + count_uses(e, target)
		}
		$sum
	}

	# -- Runtime lowering to `Term` with `Term.Given` sharing -----------------

	as_term : Val -> Term
	as_term = |v| match v {
		U(t) => t
		C(t) => t
	}

	is_trivial_term : Term -> Bool
	is_trivial_term = |term| match term {
		Lit(_) | Const(_, _) | Var(_, _) | Flag(_) | Truth(_) | Ref(_) => Bool.True
		_ => Bool.False
	}

	eval : Expr, List(Term), Dict(Str, Val), List(Term) -> EvalOut
	eval = |expr, holes, env, defs0| match expr {
		Hole(idx, _) => { val: U(holes.get(idx) ?? Lit(0)), defs: defs0 }
		NumLit(n, _) => { val: U(Lit(n)), defs: defs0 }
		BoolLit(b, _) => { val: C(Truth(b)), defs: defs0 }
		Var(name, _) => match env.get(name) {
			Ok(v) => { val: v, defs: defs0 }
			Err(_) => crash "SolveDsl internal error: unbound variable after compile-time check"
		}
		Paren(inner, _) => eval(inner, holes, env, defs0)
		ListLit(_, _) => crash "SolveDsl internal error: bare list literal reached eval"
		Let(name, rhs, body, uses, _) => {
			r_out = eval(rhs, holes, env, defs0)
			rhs_term = as_term(r_out.val)
			if uses >= 2 and !is_trivial_term(rhs_term) and !Term.literal_only(rhs_term) {
				idx = r_out.defs.len()
				defs1 = r_out.defs.append(rhs_term)
				ref_val = match r_out.val {
					U(_) => U(Ref(idx))
					C(_) => C(Ref(idx))
				}
				eval(body, holes, env.insert(name, ref_val), defs1)
			} else {
				eval(body, holes, env.insert(name, r_out.val), r_out.defs)
			}
		}
		If(cond, t, e, _) => {
			c_out = eval(cond, holes, env, defs0)
			t_out = eval(t, holes, env, c_out.defs)
			e_out = eval(e, holes, env, t_out.defs)
			c_term = as_term(c_out.val)
			t_term = as_term(t_out.val)
			e_term = as_term(e_out.val)
			res = match (t_out.val, e_out.val) {
				(U(_), U(_)) => U(Choose(c_term, t_term, e_term))
				(C(_), C(_)) => C(Choose(c_term, t_term, e_term))
				_ => crash "SolveDsl internal error: mismatched if branches"
			}
			{ val: res, defs: e_out.defs }
		}
		BitNot(a, _) => {
			a_out = eval(a, holes, env, defs0)
			{ val: U(BitNot(as_term(a_out.val))), defs: a_out.defs }
		}
		LogNot(a, _) => {
			a_out = eval(a, holes, env, defs0)
			{ val: C(Not(as_term(a_out.val))), defs: a_out.defs }
		}
		BinArith(op, a, b, _) => {
			a_out = eval(a, holes, env, defs0)
			b_out = eval(b, holes, env, a_out.defs)
			x = as_term(a_out.val)
			y = as_term(b_out.val)
			term = match op {
				Plus => Arith(Plus, x, y)
				Minus => Arith(Minus, x, y)
				Times => Arith(Times, x, y)
				Div => Arith(Div, x, y)
				Rem => Arith(Rem, x, y)
				PlusWrap => Arith(PlusWrap, x, y)
				MinusWrap => Arith(MinusWrap, x, y)
				TimesWrap => Arith(TimesWrap, x, y)
				BitAnd => Arith(BitAnd, x, y)
				BitOr => Arith(BitOr, x, y)
				BitXor => Arith(BitXor, x, y)
				PlusSigned => Signed(Plus, x, y)
				MinusSigned => Signed(Minus, x, y)
				TimesSigned => Signed(Times, x, y)
				DivSigned => SignedDiv(Div, x, y)
				RemSigned => SignedDiv(Rem, x, y)
			}
			{ val: U(term), defs: b_out.defs }
		}
		Shift(dir, a, count, _) => {
			a_out = eval(a, holes, env, defs0)
			{ val: U(Shift(dir, as_term(a_out.val), count)), defs: a_out.defs }
		}
		ShiftBy(dir, a, count, _) => {
			a_out = eval(a, holes, env, defs0)
			c_out = eval(count, holes, env, a_out.defs)
			{ val: U(ShiftBy(dir, as_term(a_out.val), as_term(c_out.val))), defs: c_out.defs }
		}
		Bits(a, lo, hi, _) => {
			a_out = eval(a, holes, env, defs0)
			{ val: U(Bits(as_term(a_out.val), lo, hi)), defs: a_out.defs }
		}
		Concat(hi, lo, _) => {
			hi_out = eval(hi, holes, env, defs0)
			lo_out = eval(lo, holes, env, hi_out.defs)
			{ val: U(Concat(as_term(hi_out.val), as_term(lo_out.val))), defs: lo_out.defs }
		}
		BitCount(op, a, _) => {
			a_out = eval(a, holes, env, defs0)
			{ val: U(BitCount(op, as_term(a_out.val))), defs: a_out.defs }
		}
		Select(items, idx, _) => {
			(item_terms, defs1) = eval_list(items, holes, env, defs0)
			idx_out = eval(idx, holes, env, defs1)
			{ val: U(Select(item_terms, as_term(idx_out.val))), defs: idx_out.defs }
		}
		SelectOr(items, idx, fb, _) => {
			(item_terms, defs1) = eval_list(items, holes, env, defs0)
			idx_out = eval(idx, holes, env, defs1)
			fb_out = eval(fb, holes, env, idx_out.defs)
			{ val: U(SelectOr(item_terms, as_term(idx_out.val), as_term(fb_out.val))), defs: fb_out.defs }
		}
		Resize(mode, a, width, _) => {
			a_out = eval(a, holes, env, defs0)
			x = as_term(a_out.val)
			term = match mode {
				Checked => Resize(Checked, x, width)
				Wrap => Resize(Wrap, x, width)
				Signed => SignedResize(x, width)
			}
			{ val: U(term), defs: a_out.defs }
		}
		Overflows(op, a, b, _) => {
			a_out = eval(a, holes, env, defs0)
			b_out = eval(b, holes, env, a_out.defs)
			x = as_term(a_out.val)
			y = as_term(b_out.val)
			term = match op {
				Plus => Overflows(Plus, x, y)
				Minus => Overflows(Minus, x, y)
				Times => Overflows(Times, x, y)
				PlusSigned => SignedOverflows(Plus, x, y)
				MinusSigned => SignedOverflows(Minus, x, y)
				TimesSigned => SignedOverflows(Times, x, y)
			}
			{ val: C(term), defs: b_out.defs }
		}
		OrdChain(_, _, _) | EqSeq(_, _) | NeqPair(_, _, _) =>
			crash "SolveDsl internal error: unresolved comparison reached eval"
		CmpChain(exprs, ops, _) => {
			var $defs = defs0
			var $terms = List.with_capacity(exprs.len())
			var $idx = 0.U64
			last_idx = exprs.len() - 1
			for e in exprs {
				e_out = eval(e, holes, env, $defs)
				u = as_term(e_out.val)
				if $idx > 0 and $idx < last_idx and !is_trivial_term(u) and !Term.literal_only(u) {
					def_idx = e_out.defs.len()
					$defs = e_out.defs.append(u)
					$terms = $terms.append(Ref(def_idx))
				} else {
					$defs = e_out.defs
					$terms = $terms.append(u)
				}
				$idx = $idx + 1
			}
			var $claims = List.with_capacity(ops.len())
			var $j = 0.U64
			for op in ops {
				lhs = $terms.get($j) ?? Lit(0)
				rhs = $terms.get($j + 1) ?? Lit(0)
				claim = match op {
					Eq => Compare(Eq, lhs, rhs)
					Neq => Not(Compare(Eq, lhs, rhs))
					Lt => Compare(Lt, lhs, rhs)
					Lte => Compare(Lte, lhs, rhs)
					Gt => Compare(Lt, rhs, lhs)
					Gte => Compare(Lte, rhs, lhs)
				}
				$claims = $claims.append(claim)
				$j = $j + 1
			}
			res = if $claims.len() == 1 {
				$claims.first() ?? Truth(Bool.True)
			} else {
				All($claims)
			}
			{ val: C(res), defs: $defs }
		}
		SignedCmp(op, a, b, _) => {
			a_out = eval(a, holes, env, defs0)
			b_out = eval(b, holes, env, a_out.defs)
			x = as_term(a_out.val)
			y = as_term(b_out.val)
			term = match op {
				Lt => SignedCompare(Lt, x, y)
				Lte => SignedCompare(Lte, x, y)
				Gt => SignedCompare(Lt, y, x)
				Gte => SignedCompare(Lte, y, x)
			}
			{ val: C(term), defs: b_out.defs }
		}
		Logic(op, a, b, _) => {
			a_out = eval(a, holes, env, defs0)
			b_out = eval(b, holes, env, a_out.defs)
			x = as_term(a_out.val)
			y = as_term(b_out.val)
			term = match op {
				And => All([x, y])
				Or => Any([x, y])
				Implies => Implies(x, y)
				Iff => Same(x, y)
			}
			{ val: C(term), defs: b_out.defs }
		}
		AllMany(items, _) => {
			(terms, defs1) = eval_list(items, holes, env, defs0)
			{ val: C(All(terms)), defs: defs1 }
		}
		AnyMany(items, _) => {
			(terms, defs1) = eval_list(items, holes, env, defs0)
			{ val: C(Any(terms)), defs: defs1 }
		}
	}

	eval_list : List(Expr), List(Term), Dict(Str, Val), List(Term) -> (List(Term), List(Term))
	eval_list = |items, holes, env, defs0| {
		var $defs = defs0
		var $out = List.with_capacity(items.len())
		for item in items {
			out = eval(item, holes, env, $defs)
			$defs = out.defs
			$out = $out.append(as_term(out.val))
		}
		($out, $defs)
	}
}

# -- Internal `SolveDsl` AST / precedence / `Given` / `literal_only` tests ----

# Precedence: `not a < b` parses as `not (a < b)`, `H => A <=> B` as `H => (A <=> B)`,
# `a < b == true` as `(a < b) == true`, and `=>` is right-associative.
expect {
	x = Term.Var(0, 8)
	y = Term.Var(1, 8)
	z = Term.Var(2, 8)
	c1 = SolveDsl.compile_claim(["not ", " < ", ""]).map_ok(|ast| SolveDsl.eval_claim(ast, [x, y]))
	c2 = SolveDsl.compile_claim(["", " < ", " => ", " < ", " <=> ", " < ", ""]).map_ok(|ast| SolveDsl.eval_claim(ast, [x, y, y, z, x, z]))
	c3 = SolveDsl.compile_claim(["", " < ", " == true"]).map_ok(|ast| SolveDsl.eval_claim(ast, [x, y]))
	c4 = SolveDsl.compile_claim(["", " < ", " => ", " < ", " => ", " == 0"]).map_ok(|ast| SolveDsl.eval_claim(ast, [x, y, y, z, z]))
	c1 == Ok(Not(Compare(Lt, x, y)))
		and c2 == Ok(Implies(Compare(Lt, x, y), Same(Compare(Lt, y, z), Compare(Lt, x, z))))
		and c3 == Ok(Same(Compare(Lt, x, y), Truth(Bool.True)))
		and c4 == Ok(Implies(Compare(Lt, x, y), Implies(Compare(Lt, y, z), Compare(Eq, z, Lit(0)))))
}

# `let` with `Term.literal_only` stays inlined across distinct widths;
# non-literal `let` used >= 2 times lowers to `Term.Given` + `Term.Ref`.
expect {
	u8 = Term.Var(0, 8)
	u16 = Term.Var(1, 16)
	flex_ok = match SolveDsl.compile_claim(["let c = 1 + 2\n", " == c and ", " == c"]) {
		Ok(ast) => {
			term = SolveDsl.eval_claim(ast, [u8, u16])
			term == All([Compare(Eq, u8, Arith(Plus, Lit(1), Lit(2))), Compare(Eq, u16, Arith(Plus, Lit(1), Lit(2)))])
				and Term.elaborate(term) == Ok(All([Compare(Eq, u8, Arith(Plus, Const(1, 8), Const(2, 8))), Compare(Eq, u16, Arith(Plus, Const(1, 16), Const(2, 16)))]))
		}
		Err(_) => Bool.False
	}
	given_ok = match SolveDsl.compile_claim(["let s = plus_wrap(", ", 1)\nlet t = s + s\nt == 0"]) {
		Ok(ast) => {
			term = SolveDsl.eval_claim(ast, [u8])
			term == Given([Arith(PlusWrap, u8, Lit(1))], Compare(Eq, Arith(Plus, Ref(0), Ref(0)), Lit(0)))
		}
		Err(_) => Bool.False
	}
	flex_ok and given_ok
}

# `a == b <= c` and `a <= b == c` chain into `All` with shared middle operand.
expect {
	x = Term.Var(0, 8)
	y = Term.Var(1, 8)
	mid = SolveDsl.compile_claim(["", " == ", " + 1 <= ", ""]).map_ok(|ast| SolveDsl.eval_claim(ast, [x, x, y]))
	mid == Ok(Given([Arith(Plus, x, Lit(1))], All([Compare(Eq, x, Ref(0)), Compare(Lte, Ref(0), y)])))
}

# Compile-time rejections for Round-3 rules.
expect {
	is_err = |res| match res {
		Err(_) => Bool.True
		Ok(_) => Bool.False
	}
	is_err(SolveDsl.compile_claim([]))
		and is_err(SolveDsl.compile_claim(["# comment ", "\ntrue"]))
		and is_err(SolveDsl.compile_claim(["let a = 1 in let b = 2 in let c = 3 in a != b != c"]))
		and is_err(SolveDsl.compile_claim(["!true"]))
		and is_err(SolveDsl.compile_claim(["1 +% 2 == 3"]))
		and is_err(SolveDsl.compile_claim(["true <=> false <=> true"]))
		and is_err(SolveDsl.compile_claim(["let unused = 1\ntrue"]))
		and is_err(SolveDsl.compile_claim(["select([], 0) == 0"]))
		and is_err(SolveDsl.compile_claim(["bits(1, 5, 5) == 0"]))
		and is_err(SolveDsl.compile_claim(["true == false == true"]))
}
