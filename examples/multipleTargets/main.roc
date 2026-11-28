app [target] { star: platform "../../platform/main.roc" }
import star.Fuzz
import star.Star
import Collections
import Text

## One build, three independently selectable properties and input types.
target = Star.suite([Collections.split_roundtrip, Collections.concatenate, Text.roundtrip])
