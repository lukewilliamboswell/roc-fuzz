## Structured records sent from suite verification workers to the native host.
Telemetry := [].{
	emit! : U32, List(U8) => {}

	diagnostic_mode! : () => Bool

	row! : U32, List((Str, Str)) => {}
	row! = |tag, columns| emit!(tag, object(columns).to_utf8())

	object : List((Str, Str)) -> Str
	object = |fields| {
		body = Str.join_with(fields.map(|(key, value)| "${string(key)}:${value}"), ",")
		"{${body}}"
	}

	array : List(Str) -> Str
	array = |items| "[${Str.join_with(items, ",")}]"

	boolean : Bool -> Str
	boolean = |value| if (value) "true" else "false"

	## SQLite's INTEGER is signed. Preserve full unsigned ranges as exact decimal
	## strings when SQLite cannot represent them as integers.
	unsigned : U64 -> Str
	unsigned = |value| if value > 9_223_372_036_854_775_807 {
		string(value.to_str())
	} else {
		value.to_str()
	}

	string : Str -> Str
	string = |value| {
		var $encoded = List.with_capacity(Str.count_utf8_bytes(value) + 2).append(34)
		for byte in value.to_utf8() {
			$encoded = if byte == 34 or byte == 92 {
				$encoded.append(92).append(byte)
			} else if byte < 32 {
				$encoded.concat([92, 117, 48, 48, hex(byte // 16), hex(byte % 16)])
			} else {
				$encoded.append(byte)
			}
		}
		Str.from_utf8_lossy($encoded.append(34))
	}
}

hex : U8 -> U8
hex = |digit| if digit < 10 {
	digit + 48
} else {
	digit + 87
}

expect Telemetry.string("a\n\"\\é") == "\"a\\u000a\\\"\\\\é\""
