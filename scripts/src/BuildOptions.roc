import cli.Path

## Extra `roc build` arguments for specific targets in `tests/targets.json`,
## such as `--specialize=no` for targets that hit compiler specialization
## blowups under a nightly release.
BuildOptions := [].{
	Option : { name : Str, args : List(Str) }

	load! = |path| {
		source = Path.read_utf8!(path)?
		parsed : Try({ build_options : List(Option) }, _)
		parsed = Json.parse(source)
		match parsed {
			Ok(inventory) => {
				cases : { cases : List({ name : Str }) }
				cases = Json.parse(source)?
				var $names = []
				for entry in inventory.build_options {
					if $names.contains(entry.name) or !cases.cases.any(|item| item.name == entry.name) or entry.args.is_empty() {
						return Err(InvalidBuildOption(entry.name))
					}
					$names = $names.append(entry.name)
				}
				Ok(inventory.build_options)
			}
			# Inventories without extra build options omit the field.
			Err(_) => Ok([])
		}
	}

	extra_args = |options, name| match options.keep_if(|entry| entry.name == name) {
		[entry] => entry.args
		_ => []
	}
}
