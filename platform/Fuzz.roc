import Arbitrary
import Binary
import Star
import Target

decode_input : Fuzz.Generator(a), List(U8) -> Try(a, Binary.DecodeError)
	where [a.Fuzz.Parseable(errs)]
decode_input = |generator, input|
	match Binary.form(input) {
		Ok(Entropy(bytes)) => Ok(generator(Arbitrary.new(bytes)).value)
		Ok(Encoded) => Binary.decode(input)
		Err(UnsupportedVersion(version)) => Err(UnsupportedVersion(version))
		Err(MalformedInput) => Err(MalformedInput)
	}

# Sequence decoder ownership cleanup before the first scope effect. A pure
# decoder's cursor drops may otherwise move past scope_start! into the region.
prepare_input! : Fuzz.Generator(a), List(U8) => Try(a, Binary.DecodeError)
	where [a.Fuzz.Parseable(errs)]
prepare_input! = |generator, input| decode_input(generator, input)

## Define typed, deterministic inputs and the pure property that roc-star tests.
##
## Most targets use [`target`](#Fuzz.target), return [`keep`](#Fuzz.keep) for useful
## inputs, and build their input generator from `u8`, `u64`, `str`, `bytes`,
## and `list`. Generators for record fields compose with Roc's `.Fuzz` record
## builder.
##
## ```roc
## Input := { bytes : List(U8), radix : U8 }.{
## 	parser_for : _
## 	encoder_for : _
##
## 	generator_for = |_| {
## 		{ bytes: Fuzz.bytes, radix: Fuzz.u8_in(2, 36) }.Fuzz
## 	}
## }
##
## target = Fuzz.target({
## 	examples: [],
## 	name: "decode",
## 	test: |input| if input.bytes.is_empty() Fuzz.reject else Fuzz.keep,
## 	show: Str.inspect,
## })
## ```
##
## Start with these typed combinators. [`target_with`](#Fuzz.target_with),
## [`from_bytes`](#Fuzz.from_bytes), and the `Arbitrary` module support advanced or
## migration use cases.
Fuzz := [].{

	## Whether a generated value belongs to the useful input domain.
	##
	## Return `Keep` after the property holds. Return `Reject` when a generated
	## value does not satisfy a precondition. A `crash` or failed `expect` is a
	## fuzz failure; `Reject` is not.
	Outcome := [Keep, Reject]

	## Mark a generated value as useful after the property has held.
	keep : Outcome
	keep = Keep

	## Discard a generated value that is outside the property's valid domain.
	##
	## Prefer generators that produce valid inputs directly. Use `reject` for
	## preconditions that are awkward or expensive to encode in a generator.
	reject : Outcome
	reject = Reject

	## A deterministic decoder from fuzzer bytes to a typed Roc value.
	##
	## Each generator returns the generated `value` and the unconsumed `state`, so
	## combinators can decode several values from one input. Most applications do
	## not need to inspect `Arbitrary` directly.
	Generator(a) : Arbitrary -> { value : a, state : Arbitrary }

	## Type-only name for the platform's binary codec marker. Roc resolves this
	## through encoder_for/parser_for derivation; applications need no codec value.
	InputFormat : Binary.Format

	## Type-only name for the bounded binary parser cursor. Normal inputs opt
	## in with parser_for : _ rather than constructing or manipulating a cursor.
	InputState : Binary.State

	## Requirement for types that can become source-authored corpus seeds.
	a.Encodable : where [a.encoder_for : Binary.Format -> (a, List(U8) -> Try(List(U8), []))]

	## Requirement for types that can decode mutated source-authored seeds.
	a.Parseable(errs) : where [a.parser_for : Binary.Format -> (Binary.State -> Try({ value : a, rest : Binary.State }, [MalformedInput, BudgetExceeded, ..errs]))]

	## Selects the generator used by a nominal type's `generator_for` method.
	##
	## `Default` is currently the only encoding. The marker gives static dispatch
	## the same shape as APIs such as `Json.parser_for` and leaves room for future
	## generation policies.
	FuzzEncoding := [Default]

	## A named input that always runs during checking, regardless of coverage.
	## Makers are called only while preparing corpus bytes; temporary typed
	## values are released before the property executes in a fresh process.
	Example(a) := [Typed({ name : Str, revision : Str, make : () -> a }), Saved({ name : Str, revision : Str, bytes : List(U8), shown_sha256 : Str })]

	## Declare a source-authored typed example. Use a zero-argument maker such
	## as `make: || Input.{ bytes: [], radix: 10 }` to avoid retaining fixtures.
	example : { name : Str, revision : Str, make : () -> a } -> Example(a)
	example = |config| Typed(config)

	## Configuration for [`saved`](#Fuzz.saved).
	SavedExample := { name : Str, revision : Str, bytes : List(U8), shown_sha256 : Str ?? "" }

	## Declare a retained witness using its original bytes, recorded form, and
	## optional SHA-256 hex digest of its rendered output for drift checking.
	## Logical rendering never replaces entropy or storage-sensitive artifacts.
	saved : SavedExample -> Example(a)
	saved = |config| Saved({ name: config.name, revision: config.revision, bytes: config.bytes, shown_sha256: config.shown_sha256 })

	## Encode a logical value as a mutable corpus seed using platform format v1.
	## Float encoding preserves signed zero, infinities and NaN equivalence; Roc
	## canonicalizes NaN payloads. Use integer bit inputs for payload assertions.
	## On nightly-2026-10-27-de79a0f, derived Dict keys containing records or
	## tuples require `--specialize=no` because the default compiler backend
	## crashes while specializing those codecs. Scalar and tag keys work with
	## the default backend.
	encode : a -> List(U8) where [a.Fuzz.Encodable]
	encode = |value| Binary.encode(value)

	## Frame generator entropy while preserving its storage-shape decisions.
	entropy : List(U8) -> List(U8)
	entropy = |input| Binary.entropy(input)

	## Configuration for [`target`](#Fuzz.target).
	TargetSpec(a) := { name : Str, examples : List(Example(a)), test : a -> Outcome, show : a -> Str, paired_target_name : Str ?? "" }

	## Configuration for [`target_with`](#Fuzz.target_with).
	TargetWithSpec(a) := { name : Str, examples : List(Example(a)), generator : Generator(a), test : a -> Outcome, show : a -> Str, paired_target_name : Str ?? "" }

	## Configuration for [`target_with!`](#Fuzz.target_with!).
	TargetWithEffectSpec(a) := { name : Str, examples : List(Example(a)), generator : Generator(a), test! : a => Outcome, show : a -> Str, paired_target_name : Str ?? "" }

	## Configuration for [`from_bytes!`](#Fuzz.from_bytes!).
	FromBytesEffectSpec := { name : Str, examples : List(Example(List(U8))), test! : List(U8) => U8, paired_target_name : Str ?? "" }

	## Configuration for [`from_bytes`](#Fuzz.from_bytes).
	FromBytesSpec := { name : Str, examples : List(Example(List(U8))), test : List(U8) -> U8, paired_target_name : Str ?? "" }

	## Configuration for [`mutants_target`](#Fuzz.mutants_target).
	MutantsTargetSpec := {
		name : Str,
		baseline : Target,
		mutants : List({ name : Str, target : Target }),
		seconds_per_mutant : U64 ?? 5,
		paired_target_name : Str ?? "",
	}

	## Build a fuzz target using the input type's statically dispatched generator.
	##
	## The input type must define `generator_for : FuzzEncoding -> Generator(a)`.
	## For each fuzzer input, `target` generates one value, calls `test`, and uses
	## `show` when a person asks the runner to render that saved input.
	target : TargetSpec(a) -> Target
		where [a.generator_for : FuzzEncoding -> Generator(a), a.Fuzz.Encodable, a.Fuzz.Parseable(errs)]
	target = |config| {
		Shape : a
		generator = Shape.generator_for(Default)
		Fuzz.target_with({
			name: config.name,
			examples: config.examples,
			generator,
			test: config.test,
			show: config.show,
			paired_target_name: config.paired_target_name,
		})
	}

	## Build a target from an explicit generator.
	##
	## This is useful for a one-off structural input that does not need a nominal
	## `generator_for` method. Prefer [`target`](#Fuzz.target) when the input type owns
	## its generation policy.
	target_with : TargetWithSpec(a) -> Target
		where [a.Fuzz.Encodable, a.Fuzz.Parseable(errs)]
	target_with = |config| {
		property = config.test
		Fuzz.target_with!({
			name: config.name,
			examples: config.examples,
			generator: config.generator,
			test!: |value| property(value),
			show: config.show,
			paired_target_name: config.paired_target_name,
		})
	}

	## Effectful sibling of [`target_with`](#Fuzz.target_with).
	##
	## Use this when the property itself needs effects from `Star`, such as the
	## allocation counters, for example to assert that a builtin mutates a
	## uniquely owned value in place instead of reallocating.
	target_with! : TargetWithEffectSpec(a) -> Target
		where [a.Fuzz.Encodable, a.Fuzz.Parseable(errs)]
	target_with! = |config| {
		# Capture only the values each callback needs. Capturing config itself
		# would retain saved fixture bytes in the property closure after decode.
		declared_examples = config.examples
		generator = config.generator
		property! = config.test!
		show_value = config.show
		built = Target.new({
			name: config.name,
			example_count: || declared_examples.len(),
			example: |index| match declared_examples.get(index) {
				Ok(Typed(declared)) => { name: declared.name, revision: declared.revision, bytes: Binary.encode((declared.make)()), shown_sha256: "" }
				Ok(Saved(declared)) => declared
				Err(_) => crash "example index is outside the declared inventory"
			},
			run!: |input| {
				match prepare_input!(generator, input) {
					Ok(value) => {
						measured = Star.measure!("$property", || property!(value))
						match measured.value {
							Keep => 0
							Reject => 2
						}
					}
					Err(MalformedInput) => 1
					Err(BudgetExceeded) => 3
					Err(UnsupportedVersion(_)) => 4
				}
			},
			show: |input| {
				match decode_input(generator, input) {
					Ok(value) => show_value(value)
					Err(_) => "<rejected: malformed input or decoding budget exceeded>"
				}
			},
		})
		if Str.is_empty(config.paired_target_name) {
			built
		} else {
			built.with_paired_target(config.paired_target_name)
		}
	}

	## Effectful sibling of [`from_bytes`](#Fuzz.from_bytes).
	from_bytes! : FromBytesEffectSpec -> Target
	from_bytes! = |config| {
		property! = config.test!
		Fuzz.target_with!({
			name: config.name,
			examples: config.examples,
			generator: Fuzz.raw_bytes,
			test!: |input| {
				if (property!(input) == 0) Keep else Reject
			},
			show: |input| Str.inspect(input),
			paired_target_name: config.paired_target_name,
		})
	}

	## Adapt an existing `List(U8) -> U8` quality target.
	##
	## Zero keeps the input; a nonzero byte rejects it. A crash or failed expect
	## remains a failure. New targets usually prefer typed inputs and examples.
	from_bytes : FromBytesSpec -> Target
	from_bytes = |config| {
		property = config.test
		Fuzz.target_with({
			name: config.name,
			examples: config.examples,
			generator: Fuzz.raw_bytes,
			test: |input| {
				if (property(input) == 0) Keep else Reject
			},
			show: |input| Str.inspect(input),
			paired_target_name: config.paired_target_name,
		})
	}

	## Build a suite mutant oracle check target for fuzz properties.
	mutants_target : MutantsTargetSpec -> Target
	mutants_target = |config| {
		if config.baseline.count() != 1 or config.baseline.kind() != Property {
			crash "Fuzz.mutants_target baseline must be a single Fuzz property target"
		}
		var $seen = Set.empty()
		for entry in config.mutants {
			if Str.is_empty(entry.name) {
				crash "Fuzz.mutants_target mutant names must be non-empty"
			}
			if $seen.contains(entry.name) {
				crash "Fuzz.mutants_target mutant names must be unique"
			}
			$seen = $seen.insert(entry.name)
			if entry.target.count() != 1 or entry.target.kind() != Property {
				crash "Fuzz.mutants_target mutants must each be a single Fuzz property target"
			}
		}
		base = config.baseline
		wrapped = config.mutants.map(
			|entry| {
				mutant = entry.target
				{ name: entry.name, target: || mutant }
			},
		)
		Target.new_mutants({
			name: config.name,
			kind: FuzzMutants,
			baseline: || base,
			mutants: wrapped,
			seconds_per_mutant: config.seconds_per_mutant,
			paired_target_name: config.paired_target_name,
		})
	}

	## Generate the same value without consuming any input bytes.
	constant : a -> Generator(a)
	constant = |value| |state| { value, state }

	## Transform the value produced by a generator while preserving its state.
	map : Generator(a), (a -> b) -> Generator(b)
	map = |generator, transform| |state| {
		generated = generator(state)
		{ value: transform(generated.value), state: generated.state }
	}

	## Generate two values in sequence and combine them.
	##
	## Roc's `{ first: gen_a, second: gen_b }.Fuzz` record-builder syntax lowers
	## to this combinator and chains it for larger records. Calling `map2`
	## directly is useful for tuples and custom constructors.
	map2 : Generator(a), Generator(b), (a, b -> c) -> Generator(c)
	map2 = |first, second, combine| |state| {
		left = first(state)
		right = second(left.state)
		{ value: combine(left.value, right.value), state: right.state }
	}

	## Generate any `U8` value.
	u8 : Generator(U8)
	u8 = |state| {
		generated = state.u64_in_inclusive_range(0, 255)
		{ value: U64.to_u8_wrap(generated.value), state: generated.state }
	}

	## Generate a `U8` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	u8_in : U8, U8 -> Generator(U8)
	u8_in = |low, high| |state| {
		generated = state.u64_in_inclusive_range(U8.to_u64(low), U8.to_u64(high))
		{ value: U64.to_u8_wrap(generated.value), state: generated.state }
	}

	## Generate any `U16` value.
	u16 : Generator(U16)
	u16 = |state| {
		generated = state.u64_in_inclusive_range(0, 65535)
		{ value: U64.to_u16_wrap(generated.value), state: generated.state }
	}

	## Generate a `U16` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	u16_in : U16, U16 -> Generator(U16)
	u16_in = |low, high| |state| {
		generated = state.u64_in_inclusive_range(U16.to_u64(low), U16.to_u64(high))
		{ value: U64.to_u16_wrap(generated.value), state: generated.state }
	}

	## Generate any `U32` value.
	u32 : Generator(U32)
	u32 = |state| {
		generated = state.u64_in_inclusive_range(0, 4294967295)
		{ value: U64.to_u32_wrap(generated.value), state: generated.state }
	}

	## Generate a `U32` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	u32_in : U32, U32 -> Generator(U32)
	u32_in = |low, high| |state| {
		generated = state.u64_in_inclusive_range(U32.to_u64(low), U32.to_u64(high))
		{ value: U64.to_u32_wrap(generated.value), state: generated.state }
	}

	## Generate any `U64` value.
	u64 : Generator(U64)
	u64 = |state| state.u64_in_inclusive_range(0, U64.highest)

	## Generate a `U64` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	u64_in : U64, U64 -> Generator(U64)
	u64_in = |low, high| |state| state.u64_in_inclusive_range(low, high)

	## Generate any `I8` value.
	i8 : Generator(I8)
	i8 = i8_in(I8.lowest, I8.highest)

	## Generate an `I8` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	i8_in : I8, I8 -> Generator(I8)
	i8_in = |low, high| {
		if low > high {
			crash "i8_in requires low to be less than or equal to high"
		}
		|state| {
			u_low = U8.bitwise_xor(I8.to_u8_wrap(low), 0x80).to_u64()
			u_high = U8.bitwise_xor(I8.to_u8_wrap(high), 0x80).to_u64()
			generated = state.u64_in_inclusive_range(u_low, u_high)
			{ value: U8.to_i8_wrap(U8.bitwise_xor(U64.to_u8_wrap(generated.value), 0x80)), state: generated.state }
		}
	}

	## Generate any `I16` value.
	i16 : Generator(I16)
	i16 = i16_in(I16.lowest, I16.highest)

	## Generate an `I16` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	i16_in : I16, I16 -> Generator(I16)
	i16_in = |low, high| {
		if low > high {
			crash "i16_in requires low to be less than or equal to high"
		}
		|state| {
			u_low = U16.bitwise_xor(I16.to_u16_wrap(low), 0x8000).to_u64()
			u_high = U16.bitwise_xor(I16.to_u16_wrap(high), 0x8000).to_u64()
			generated = state.u64_in_inclusive_range(u_low, u_high)
			{ value: U16.to_i16_wrap(U16.bitwise_xor(U64.to_u16_wrap(generated.value), 0x8000)), state: generated.state }
		}
	}

	## Generate any `I32` value.
	i32 : Generator(I32)
	i32 = i32_in(I32.lowest, I32.highest)

	## Generate an `I32` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	i32_in : I32, I32 -> Generator(I32)
	i32_in = |low, high| {
		if low > high {
			crash "i32_in requires low to be less than or equal to high"
		}
		|state| {
			u_low = U32.bitwise_xor(I32.to_u32_wrap(low), 0x8000_0000).to_u64()
			u_high = U32.bitwise_xor(I32.to_u32_wrap(high), 0x8000_0000).to_u64()
			generated = state.u64_in_inclusive_range(u_low, u_high)
			{ value: U32.to_i32_wrap(U32.bitwise_xor(U64.to_u32_wrap(generated.value), 0x8000_0000)), state: generated.state }
		}
	}

	## Generate any `I64` value.
	i64 : Generator(I64)
	i64 = i64_in(I64.lowest, I64.highest)

	## Generate an `I64` in the inclusive range from `low` through `high`.
	##
	## The generator crashes if `low` is greater than `high`.
	i64_in : I64, I64 -> Generator(I64)
	i64_in = |low, high| {
		if low > high {
			crash "i64_in requires low to be less than or equal to high"
		}
		|state| {
			u_low = U64.bitwise_xor(I64.to_u64_wrap(low), 0x8000_0000_0000_0000)
			u_high = U64.bitwise_xor(I64.to_u64_wrap(high), 0x8000_0000_0000_0000)
			generated = state.u64_in_inclusive_range(u_low, u_high)
			{ value: U64.to_i64_wrap(U64.bitwise_xor(generated.value, 0x8000_0000_0000_0000)), state: generated.state }
		}
	}

	## Generate an `F32`, biased toward the values that break float code.
	##
	## About half of all generated values come from a fixed table of boundary
	## values: quiet, negative, and signalling `NaN`; positive and negative
	## infinity; positive and negative zero; the smallest and largest subnormals;
	## the smallest normal; `1.0` and `-1.0`; the machine epsilon; `F32.highest`
	## and `F32.lowest`; and `2^24`, the first magnitude at which consecutive
	## integers stop being representable. The other half are arbitrary IEEE 754
	## bit patterns, which are almost always huge or tiny magnitudes.
	##
	## The generator always consumes five bytes, so composing it into a record
	## does not shift the input bytes that later fields decode. Exhausted input
	## produces `0.0`. Use [`f32_in`](#Fuzz.f32_in) when the target needs a finite
	## value within known bounds.
	f32 : Generator(F32)
	f32 = |state| {
		pattern = state.u64_in_inclusive_range(0, 4294967295)
		selection = pattern.state.u64_in_inclusive_range(0, 31)
		value = match selection.value {
			0 => F32.from_bits(0x00000000) # positive zero
			1 => F32.from_bits(0x80000000) # negative zero
			2 => F32.from_bits(0x7FC00000) # quiet NaN
			3 => F32.from_bits(0xFFC00000) # negative quiet NaN
			4 => F32.from_bits(0x7F800001) # signalling NaN
			5 => F32.from_bits(0x7F800000) # positive infinity
			6 => F32.from_bits(0xFF800000) # negative infinity
			7 => F32.from_bits(0x00000001) # smallest positive subnormal
			8 => F32.from_bits(0x007FFFFF) # largest subnormal
			9 => F32.from_bits(0x00800000) # smallest positive normal
			10 => F32.from_bits(0x3F800000) # 1.0
			11 => F32.from_bits(0xBF800000) # -1.0
			12 => F32.from_bits(0x34000000) # machine epsilon
			13 => F32.from_bits(0x7F7FFFFF) # F32.highest
			14 => F32.from_bits(0xFF7FFFFF) # F32.lowest
			15 => F32.from_bits(0x4B800000) # 2^24
			_ => F32.from_bits(U64.to_u32_wrap(pattern.value))
		}

		{ value, state: selection.state }
	}

	## Generate a finite `F32` in the inclusive range from `low` through `high`.
	##
	## Both endpoints are reachable. Unlike [`f32`](#Fuzz.f32), this generator
	## never produces `NaN` or an infinity. It crashes if either bound is not
	## finite or if `low` is greater than `high`.
	f32_in : F32, F32 -> Generator(F32)
	f32_in = |low, high| |state| {
		if !F32.is_finite(low) or !F32.is_finite(high) {
			crash "f32_in requires finite bounds"
		}

		if low > high {
			crash "f32_in requires low to be less than or equal to high"
		}

		# 2^24 - 1 is the largest integer whose successor an F32 can still
		# represent, so this fraction covers [0, 1] without repeating a value.
		choice = state.u64_in_inclusive_range(0, 16777215)
		fraction = U64.to_f32(choice.value) / 16777215.0

		# Interpolating as a weighted average keeps every intermediate product
		# finite even when the bounds span the whole F32 range.
		blended = low * (1.0 - fraction) + high * fraction
		{ value: F32.max(low, F32.min(high, blended)), state: choice.state }
	}

	## Generate an `F64`, biased toward the values that break float code.
	##
	## About half of all generated values come from a fixed table of boundary
	## values: quiet, negative, and signalling `NaN`; positive and negative
	## infinity; positive and negative zero; the smallest and largest subnormals;
	## the smallest normal; `1.0` and `-1.0`; the machine epsilon; `F64.highest`
	## and `F64.lowest`; and `2^53`, the first magnitude at which consecutive
	## integers stop being representable. The other half are arbitrary IEEE 754
	## bit patterns, which are almost always huge or tiny magnitudes.
	##
	## The generator always consumes nine bytes, so composing it into a record
	## does not shift the input bytes that later fields decode. Exhausted input
	## produces `0.0`. Use [`f64_in`](#Fuzz.f64_in) when the target needs a finite
	## value within known bounds.
	f64 : Generator(F64)
	f64 = |state| {
		pattern = state.u64_in_inclusive_range(0, U64.highest)
		selection = pattern.state.u64_in_inclusive_range(0, 31)
		value = match selection.value {
			0 => F64.from_bits(0x0000000000000000) # positive zero
			1 => F64.from_bits(0x8000000000000000) # negative zero
			2 => F64.from_bits(0x7FF8000000000000) # quiet NaN
			3 => F64.from_bits(0xFFF8000000000000) # negative quiet NaN
			4 => F64.from_bits(0x7FF0000000000001) # signalling NaN
			5 => F64.from_bits(0x7FF0000000000000) # positive infinity
			6 => F64.from_bits(0xFFF0000000000000) # negative infinity
			7 => F64.from_bits(0x0000000000000001) # smallest positive subnormal
			8 => F64.from_bits(0x000FFFFFFFFFFFFF) # largest subnormal
			9 => F64.from_bits(0x0010000000000000) # smallest positive normal
			10 => F64.from_bits(0x3FF0000000000000) # 1.0
			11 => F64.from_bits(0xBFF0000000000000) # -1.0
			12 => F64.from_bits(0x3CB0000000000000) # machine epsilon
			13 => F64.from_bits(0x7FEFFFFFFFFFFFFF) # F64.highest
			14 => F64.from_bits(0xFFEFFFFFFFFFFFFF) # F64.lowest
			15 => F64.from_bits(0x4340000000000000) # 2^53
			_ => F64.from_bits(pattern.value)
		}

		{ value, state: selection.state }
	}

	## Generate a finite `F64` in the inclusive range from `low` through `high`.
	##
	## Both endpoints are reachable. Unlike [`f64`](#Fuzz.f64), this generator
	## never produces `NaN` or an infinity. It crashes if either bound is not
	## finite or if `low` is greater than `high`.
	f64_in : F64, F64 -> Generator(F64)
	f64_in = |low, high| |state| {
		if !F64.is_finite(low) or !F64.is_finite(high) {
			crash "f64_in requires finite bounds"
		}

		if low > high {
			crash "f64_in requires low to be less than or equal to high"
		}

		choice = state.u64_in_inclusive_range(0, U64.highest)
		fraction = U64.to_f64(choice.value) / U64.to_f64(U64.highest)

		# Interpolating as a weighted average keeps every intermediate product
		# finite even when the bounds span the whole F64 range.
		blended = low * (1.0 - fraction) + high * fraction
		{ value: F64.max(low, F64.min(high, blended)), state: choice.state }
	}

	## Generate a byte list with a length and allocation shape chosen from input.
	##
	## Use [`raw_bytes`](#Fuzz.raw_bytes) when the target must receive every fuzzer
	## byte unchanged.
	bytes : Generator(List(U8))
	bytes = |state| state.arbitrary_list_u8()

	## Generate the complete fuzzer input as one byte list without decoding it.
	##
	## This is mainly useful for migration and byte-format targets. Typed targets
	## usually get better mutations and clearer properties from smaller
	## generators composed into their real input shape.
	raw_bytes : Generator(List(U8))
	raw_bytes = |state| {
		value: state.remaining(),
		state: Arbitrary.new([]),
	}

	## Generate a valid UTF-8 `Str` with varied length and allocation shape.
	str : Generator(Str)
	str = |state| state.arbitrary_str()

	## Generate a list containing at most `max_len` values.
	##
	## Lengths range from zero through `max_len`, inclusive. `max_len` limits the
	## decoded list length; the runner's maximum raw input size is configured
	## separately.
	list : Generator(a), U64 -> Generator(List(a))
	list = |item_generator, max_len| |initial_state| {
		length_choice = initial_state.u64_in_inclusive_range(0, max_len)
		var $state = length_choice.state
		var $items = []
		var $index = 0

		while $index < length_choice.value {
			generated = item_generator($state)
			$items = List.append($items, generated.value)
			$state = generated.state
			$index = $index + 1
		}

		{ value: $items, state: $state }
	}
}

# Float generator layout: `u64_in_inclusive_range` consumes entropy from the
# end of the input, most significant byte last. A nine-byte input for `f64` is
# therefore `[selector, b0, b1, b2, b3, b4, b5, b6, b7]`, and a five-byte input
# for `f32` is `[selector, b0, b1, b2, b3]`.

# Exhausted input produces positive zero rather than a NaN.
expect F64.to_bits(Fuzz.f64(Arbitrary.new([])).value) == 0
expect F32.to_bits(Fuzz.f32(Arbitrary.new([])).value) == 0

# Consumption is constant, so later fields of a record decode the same bytes
# whichever branch the float generator takes.
expect Fuzz.f64(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])).state.len() == 3
expect Fuzz.f32(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8])).state.len() == 3

# Every entry of the F64 boundary table lands in the class it was chosen for.
expect F64.to_bits(Fuzz.f64(Arbitrary.new([0, 0, 0, 0, 0, 0, 0, 0, 0])).value) == 0
expect F64.to_bits(Fuzz.f64(Arbitrary.new([1, 0, 0, 0, 0, 0, 0, 0, 0])).value) == 0x8000000000000000
expect F64.is_nan(Fuzz.f64(Arbitrary.new([2, 0, 0, 0, 0, 0, 0, 0, 0])).value)
expect F64.is_nan(Fuzz.f64(Arbitrary.new([3, 0, 0, 0, 0, 0, 0, 0, 0])).value)
expect F64.is_nan(Fuzz.f64(Arbitrary.new([4, 0, 0, 0, 0, 0, 0, 0, 0])).value)
expect Fuzz.f64(Arbitrary.new([5, 0, 0, 0, 0, 0, 0, 0, 0])).value == F64.infinity
expect Fuzz.f64(Arbitrary.new([6, 0, 0, 0, 0, 0, 0, 0, 0])).value == F64.infinity.negate()
expect F64.to_bits(Fuzz.f64(Arbitrary.new([7, 0, 0, 0, 0, 0, 0, 0, 0])).value) == 1
expect F64.to_bits(Fuzz.f64(Arbitrary.new([8, 0, 0, 0, 0, 0, 0, 0, 0])).value) == 0x000FFFFFFFFFFFFF
expect F64.to_bits(Fuzz.f64(Arbitrary.new([9, 0, 0, 0, 0, 0, 0, 0, 0])).value) == 0x0010000000000000
expect Fuzz.f64(Arbitrary.new([10, 0, 0, 0, 0, 0, 0, 0, 0])).value == 1.0
expect Fuzz.f64(Arbitrary.new([11, 0, 0, 0, 0, 0, 0, 0, 0])).value == -1.0
expect Fuzz.f64(Arbitrary.new([13, 0, 0, 0, 0, 0, 0, 0, 0])).value == F64.highest
expect Fuzz.f64(Arbitrary.new([14, 0, 0, 0, 0, 0, 0, 0, 0])).value == F64.lowest
expect Fuzz.f64(Arbitrary.new([15, 0, 0, 0, 0, 0, 0, 0, 0])).value == 9007199254740992.0

# Every entry of the F32 boundary table lands in the class it was chosen for.
expect F32.to_bits(Fuzz.f32(Arbitrary.new([0, 0, 0, 0, 0])).value) == 0
expect F32.to_bits(Fuzz.f32(Arbitrary.new([1, 0, 0, 0, 0])).value) == 0x80000000
expect F32.is_nan(Fuzz.f32(Arbitrary.new([2, 0, 0, 0, 0])).value)
expect F32.is_nan(Fuzz.f32(Arbitrary.new([3, 0, 0, 0, 0])).value)
expect F32.is_nan(Fuzz.f32(Arbitrary.new([4, 0, 0, 0, 0])).value)
expect Fuzz.f32(Arbitrary.new([5, 0, 0, 0, 0])).value == F32.infinity
expect Fuzz.f32(Arbitrary.new([6, 0, 0, 0, 0])).value == F32.infinity.negate()
expect F32.to_bits(Fuzz.f32(Arbitrary.new([7, 0, 0, 0, 0])).value) == 1
expect F32.to_bits(Fuzz.f32(Arbitrary.new([8, 0, 0, 0, 0])).value) == 0x007FFFFF
expect F32.to_bits(Fuzz.f32(Arbitrary.new([9, 0, 0, 0, 0])).value) == 0x00800000
expect Fuzz.f32(Arbitrary.new([10, 0, 0, 0, 0])).value == 1.0
expect Fuzz.f32(Arbitrary.new([11, 0, 0, 0, 0])).value == -1.0
expect Fuzz.f32(Arbitrary.new([13, 0, 0, 0, 0])).value == F32.highest
expect Fuzz.f32(Arbitrary.new([14, 0, 0, 0, 0])).value == F32.lowest
expect Fuzz.f32(Arbitrary.new([15, 0, 0, 0, 0])).value == 16777216.0

# Selectors past the table reinterpret the drawn bits directly.
expect Fuzz.f64(Arbitrary.new([16, 0, 0, 0, 0, 0, 0, 240, 63])).value == 1.0
expect Fuzz.f32(Arbitrary.new([16, 0, 0, 128, 63])).value == 1.0

# Both endpoints of a bounded range are reachable, and a degenerate range
# returns its single value without needing input.
expect Fuzz.f64_in(-5.0, 5.0)(Arbitrary.new([0, 0, 0, 0, 0, 0, 0, 0])).value == -5.0
expect Fuzz.f64_in(-5.0, 5.0)(Arbitrary.new([255, 255, 255, 255, 255, 255, 255, 255])).value == 5.0
expect Fuzz.f64_in(1.5, 1.5)(Arbitrary.new([])).value == 1.5
expect Fuzz.f32_in(-5.0, 5.0)(Arbitrary.new([0, 0, 0])).value == -5.0
expect Fuzz.f32_in(-5.0, 5.0)(Arbitrary.new([255, 255, 255])).value == 5.0
expect Fuzz.f32_in(1.5, 1.5)(Arbitrary.new([])).value == 1.5

# Bounded generation stays inside its bounds and stays finite even when the
# range spans every representable value.
expect Fuzz.f64_in(-5.0, 5.0)(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8])).value >= -5.0
expect Fuzz.f64_in(-5.0, 5.0)(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8])).value <= 5.0
expect F64.is_finite(Fuzz.f64_in(F64.lowest, F64.highest)(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8])).value)
expect F64.is_finite(Fuzz.f64_in(F64.lowest, F64.highest)(Arbitrary.new([255, 255, 255, 255, 255, 255, 255, 255])).value)
expect F32.is_finite(Fuzz.f32_in(F32.lowest, F32.highest)(Arbitrary.new([1, 2, 3])).value)
expect F32.is_finite(Fuzz.f32_in(F32.lowest, F32.highest)(Arbitrary.new([255, 255, 255])).value)

# Bounded generation consumes a constant number of bytes.
expect Fuzz.f64_in(0.0, 1.0)(Arbitrary.new([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])).state.len() == 2
expect Fuzz.f32_in(0.0, 1.0)(Arbitrary.new([1, 2, 3, 4, 5])).state.len() == 2

# Integer generators cover full bit-widths and negative/positive endpoints cleanly.
expect Fuzz.u16_in(10, 20)(Arbitrary.new([])).value == 10
expect Fuzz.u16_in(10, 20)(Arbitrary.new([255])).value <= 20
expect Fuzz.u32_in(100, 200)(Arbitrary.new([0])).value == 100
expect Fuzz.u32(Arbitrary.new([0xff, 0xff, 0xff, 0xff])).value == U32.highest
expect Fuzz.i8(Arbitrary.new([0])).value == I8.lowest
expect Fuzz.i8_in(-5, 5)(Arbitrary.new([0])).value == -5
expect Fuzz.i8_in(-5, 5)(Arbitrary.new([10])).value == 5
expect Fuzz.i16_in(-1000, 1000)(Arbitrary.new([0, 0])).value == -1000
expect Fuzz.i32_in(-100_000, 100_000)(Arbitrary.new([0, 0, 0])).value == -100_000
expect Fuzz.i64_in(I64.lowest, I64.highest)(Arbitrary.new([])).value == I64.lowest
expect Fuzz.i64_in(I64.lowest, I64.highest)(Arbitrary.new([0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])).value == I64.highest

# Versioned decode errors preserve malformed vs budget vs unsupported version.
expect decode_input(Fuzz.u8, [82, 70, 90, 2, 1]) == Err(UnsupportedVersion(2))
expect decode_input(Fuzz.u8, [82, 70, 90, 1, 2]) == Err(MalformedInput)
expect decode_input(Fuzz.bytes, [82, 70, 90, 1, 1, 20, 255, 255, 255, 255, 255, 255, 255, 255]) == Err(BudgetExceeded)

# Fuzz.saved defaults shown_sha256 to empty and preserves explicit digests.
expect {
	t = Fuzz.target_with({
		name: "saved-sha",
		examples: [
			Fuzz.saved({ name: "a", revision: "1", bytes: [1, 2] }),
			Fuzz.saved({ name: "b", revision: "1", bytes: [3, 4], shown_sha256: "abc123" }),
		],
		generator: Fuzz.u8,
		test: |_| Fuzz.keep,
		show: Str.inspect,
		paired_target_name: "spec-a",
	})
	t.example(0).shown_sha256 == "" and t.example(1).shown_sha256 == "abc123" and t.paired_target() == "spec-a"
}

# Fuzz.mutants_target exposes baseline slot 0 and indexed mutant slots.
expect {
	base = Fuzz.from_bytes({ name: "base", examples: [], test: |_| 0 })
	m1 = Fuzz.from_bytes({ name: "off-by-one", examples: [], test: |_| 1 })
	mt = Fuzz.mutants_target({
		name: "oracle",
		baseline: base,
		mutants: [{ name: "m1", target: m1 }],
		seconds_per_mutant: 3,
		paired_target_name: "base",
	})
	mt.kind() == FuzzMutants and mt.mutant_count() == 1 and mt.mutant_name(0) == "baseline" and mt.mutant_name(1) == "m1" and mt.mutant_seconds() == 3 and mt.paired_target() == "base" and mt.mutant_target(1).name() == "off-by-one"
}
