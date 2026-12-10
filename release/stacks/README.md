Reviewed stack files published by the "Publish a stack release" workflow.
Create one with make-stack.py (--id stack-<channel>-<yyyymmdd>), commit it, then run the workflow.

An experimental stack may name a variant before the date, as in
`stack-experimental-foveation-20261209`. The app lists variants under Recent while
following Experimental, but its update check never offers one in place of the plain
experimental stack.

`stack-experimental-foveation-20261210.json` is the foveated rendering variant. It replaces `stack-experimental-foveation-20261209`, which was installed under that ID before its pins changed: the app refuses to install a different set of releases under an ID it already has. Its
Monado, DXMT and KosmicKrisp are built with threshold-foveation 0.6.0, its KosmicKrisp
and Zink come from Mesa's `integration/foveation-20261209` (the November driver plus the
implicit foveation commits), and its threshold-wine-xr bridge carries the Monado rate-map
provider, and its xrizer serves IVRCompositor_013 (from `macos-native-compositor-013`).
It cannot be published until it records a tested CrossOver and NotProton combination.
Until then, import it with Components → Developer → Install Stack from File…; once
published it appears under Components → Recent. Then turn on Foveated rendering for a
game in NotProton.
