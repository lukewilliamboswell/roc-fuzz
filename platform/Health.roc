import Telemetry

## Store structured context from a fuzz input before the work that could fail.
## The supervisor saves the latest captured snapshot with the original input
## when the worker crashes.
Health := [].{

	## Capture a short description and named values useful for replay.
	##
	## ```roc
	## Health.breadcrumb!("checking queue", [{ key: "length", value: length.to_str() }])
	## ```
	breadcrumb! : Str, List({ key : Str, value : Str }) => {}
	breadcrumb! = |label, fields| Telemetry.row!(
		23,
		[
			("label", Telemetry.string(label)),
			("fields", Telemetry.object(fields.map(|{ key, value }| (key, Telemetry.string(value))))),
		],
	)
}
