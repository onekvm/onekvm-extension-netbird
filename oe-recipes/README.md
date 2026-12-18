# OpenEmbedded layer

This layer packages the NetBird extension for OneKVM on `wrynose`. The distro
sets `ONEKVM_COMPONENT_SRCREV` for the extension, and `SRCREV_upstream` pins
the NetBird client source. The layer depends on `onekvm`
and uses the distro's private Go compiler.

The recipe filename supplies the version for both IPKs, the extension
manifest, the client binary and the QEMU test server. Keep `PE = "1"` on
future releases so opkg upgrades installations from package version
`1.0.0` (epoch 0). The extension depends on the exact `netbird` runtime
build, including its revision.

Run `python3 scripts/check-netbird-version.py --pinned` to verify the source
commit against the upstream release tag. Use `--update` to advance the
recipe to the latest release. After a local update, run the OE
`update_modules` task for `onekvm-extension-netbird`. The daily workflow
runs this task before opening a PR and leaves open update PRs untouched.
Review the generated Go module and license changes before merging.
