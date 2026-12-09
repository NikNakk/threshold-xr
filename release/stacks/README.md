Reviewed stack files published by the "Publish a stack release" workflow.
Create one with make-stack.py (--id stack-<channel>-<yyyymmdd>), commit it, then run the workflow.

`stack-experimental-foveation-20261209.json` is a separate stack for trying foveated
rendering. Its Monado, DXMT and KosmicKrisp are built with threshold-foveation 0.6.0,
and its threshold-wine-xr bridge carries the Monado rate-map provider. Its ID is outside
the `stack-<channel>-<yyyymmdd>` pattern on purpose: the app's update check never offers
it in place of the experimental stack. Import it with Components → Developer → Install
Stack from File…, then turn on Foveated rendering for a game in NotProton.
