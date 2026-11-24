# Package backend

Threshold XR owns this helper. Both the Swift actor and `bin/threshold-packages`
call `threshold_packages.py`; threshold-runtime only uses its read-only resolver
and package usage lease. Do not add package writers to the runtime.

Local snapshots and downloaded native releases converge on the content-addressed
LocalPackages store. Package references are immutable; the selected launch-stack
is an atomic pointer/document. App exceptions are resolved by this backend.
Metadata is retained after payload expiry. Holds cover active native selections,
recent stacks, named pins, app overrides and running launches.

The `threshold-xr/launch-stack-1` document supports common components and
`native.guest_components.android/linux`. Package references, source provenance,
service hashes and routing extensions must survive decoding and re-encoding by
other integrations. A resolved per-app document is marked `resolved_profile` so
later preference changes cannot silently alter it.

Monado service activation remains explicit. Selecting a native stack checks the
installed service version and exact hash; it never restarts a live service.
