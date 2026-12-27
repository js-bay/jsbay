# Release

The release workflow is [`.github/workflows/release.yml`](../.github/workflows/release.yml). It is the authority for the asset set and build commands.

## Pre-release checklist

- For the upcoming 0.2.0 release, bump `build.zig.zon` from its current version, 0.1.5, to 0.2.0 in the release commit before publishing. The `release-version 0.2.0` check rejects a manifest version other than 0.2.0. Confirm the source commit passes CI, review the [C ABI migration guide](migration-0-2.md), and rebuild consumers against the matching headers.
- Check that the version tag is unused. **Do not pre-tag `v0.2.0`.** Release creates the tag during publication.
- Dispatch Release from the source commit with Apple and Android enabled. Leave **Publish a complete release** off for a build-only run. Inspect the artifacts below before enabling publication.
- Confirm the `release` environment and `NPM_TOKEN` are ready. Dispatch publication from the same source commit and version.

The build commit identifies the source used for binaries, artifact metadata, and npm publishing. Release stages a separate commit with the root Swift package manifest and wrapper sources. After the required builds, consumer checks, and package publication succeed, Release publishes the version tag at that generated commit. Engine binaries are release assets.

Check the uploaded artifacts.

- checksums cover every uploaded asset;
- desktop archives contain headers, a static library, version, commit, backend, license, and notices;
- Apple XCFramework archives pass the single-package Swift and Objective-C consumer probe; the generated manifest records each archive checksum;
- Android archives contain the expected AAR or Maven repository contents;
- both Harmony HARs pass OHPM prepublish, local installation, and consumer HAP builds;
- the source archive passes `zig build tool -- privacy` and contains no Git metadata;
- the Zig package archive has `build.zig.zon` at its root and passes the external consumer probe for `quickjs` and `quickjs_ng`.

## Zig package

The release includes `jsbay-<version>-source.tar.gz` for source browsing and `jsbay-<version>-zig.tar.gz` for Zig package dependencies. The Zig archive keeps `build.zig.zon` at its root so Zig can load the package build script. Before release, create it with `bash tests/ci/pack-zig-source.sh <source-archive> <zig-package-archive>` and validate it with `bash tests/ci/release-zig-consumer.sh <zig-package-archive>`. That mode requires Zig 0.17.0, Node.js, and curl. After publication, CI runs the same consumer using the public release URL and an empty Zig package cache. Both modes use `zig fetch --save` and run independent consumers with QuickJS and QuickJS-NG.

Set `version` to the published version without the leading `v`. Run this in the downstream project.

```sh
zig fetch --save=jsbay "https://github.com/js-bay/jsbay/releases/download/v${version}/jsbay-${version}-zig.tar.gz"
```

Declare `Backend` at file scope in `build.zig` and use the following dependency setup inside `build` after defining `target`, `optimize`, and `exe`.

```zig
const jsbay_build = @import("jsbay");
const Backend = enum { quickjs_ng, quickjs, jsc };

const backend = b.option(Backend, "backend", "JS Bay backend") orelse .quickjs_ng;
const sysroot = b.option([]const u8, "apple-sysroot", "Apple SDK path for cross compilation");
const jsbay = if (sysroot) |sdk| b.dependency("jsbay", .{
    .target = target,
    .optimize = optimize,
    .backend = backend,
    .@"apple-sysroot" = sdk,
    .@"apple-package" = true,
}) else b.dependency("jsbay", .{
    .target = target,
    .optimize = optimize,
    .backend = backend,
});
jsbay_build.linkConsumer(exe, jsbay);
```

`linkConsumer` connects the public `jsbay` module and library and forwards framework paths, library paths, and the Zig standard-library directory needed by cross-compiled consumers. The release probe runs native host builds for `quickjs` and `quickjs_ng`; Apple and iOS cross-compilation are not covered by that probe.

Build-only runs can omit Apple or Android. Publication requires both. The workflow never moves an existing tag.

For publication, configure the `release` GitHub environment with approved deployment branches, required reviewers, and an environment-scoped `NPM_TOKEN` with permission to publish the `@jsbay` npm packages. Limit the token to that environment rather than repository or organization secrets. The workflow uses the repository's `GITHUB_TOKEN` with `contents: write` to stage the package commit in a run-specific branch, then creates a draft from the verified commit SHA and uploads the verified assets. After Android and npm publication succeed, CI checks the draft target and publishes the release and its version tag using that same SHA. The staging branch is retained so a retry can verify the same package commit. Retry the failed jobs in the same workflow run; an existing asset is reused only when its checksum matches. Android and npm publication upload multiple packages and cannot be atomic, so an interrupted deployment can leave a partial version; inspect the registry before retrying.

To resume an older release run after both Android packages succeeded, dispatch **Release** with the original version, enable **Publish a complete release**, and enter the original run ID and the three original artifact IDs in npm, Swift package metadata, final release assets order. The workflow checks artifact ownership and digests, verifies the staged Swift commit and the original draft, then resumes npm publication and publishes that draft. The original artifacts must still be available. The npm and GitHub Release jobs both use the `release` environment and may require separate approvals. After publication, CI installs the exact SwiftPM version from the public repository and runs a consumer for each engine and language interface.

To repeat the public package checks for an existing version, enable `verify_only`, leave `publish` off, and supply the original version, run ID, and artifact IDs. The workflow checks the public Git tag against the original source and Swift package files before running all four package channels. It builds the downstream consumers in temporary directories using the published packages.

Each published GitHub Release contains the `quickjs` and `quickjs_ng` Harmony HARs and records their checksums in `SHA256SUMS`. After the GitHub Release is published, CI dispatches a separate OHPM submission for each backend. Configure `OHPM_PRIVATE_KEY`, `OHPM_KEY_PASSPHRASE`, and `OHPM_PUBLISH_ID` in the protected `release` environment. OHPM submission and review do not block later release versions.

The `harmony-ohpm-publication` issues track each version and backend. A `submitting`, `submit-unknown`, or `timeout-unknown` record means the request may have reached OHPM. An absent package in the public registry does not show that submission failed or was rejected; check the request in the OHPM console. After confirming the latest attempt was not accepted, dispatch the **Publish Harmony package to OHPM** workflow with the original release run ID, final release asset artifact ID, and latest `run_id:run_attempt` as `confirmed_attempt_id`.

The scheduled **Verify Harmony packages on OHPM** workflow checks pending packages every six hours and supports manual dispatch. It reports releases with no submission record after one day; retry a failed dispatch or submit the missing backend with the original run and artifact IDs.

After a fresh proof confirms that the public package matches the Release HAR, installs, and builds a consumer HAP, the workflow advances pending issue states to `install-verified` and adds the `harmony-ohpm-install-verified` label. If the issue is already `install-verified`, the workflow leaves its state record unchanged. The status covers package installation and consumer HAP build; it does not mean a device ran the HAP.

The monitor separately recovers open issues whose recorded state is already `install-verified`. It can close one after checking the issue's event history; this recovery does not repeat the registry install or consumer build. A `reopened` event sends the issue to manual review instead of closure, and the manual-review label keeps it out of automatic recovery.

For a reopened issue without a fresh proof, the monitor adds the `harmony-ohpm-install-verified` and `harmony-ohpm-manual-review` labels but leaves the issue state unchanged and open. With a fresh proof, it advances a pending state to `install-verified` when needed, adds the `harmony-ohpm-install-verified` label and the manual-review label, and leaves the issue open. The monitor selects completed issues for automatic closure by the recorded `install-verified` state, not by the label; labels alone do not advance the state. Maintainers must review and close reopened issues manually. Removing the label does not erase the issue's event history.

If the workflow cannot read event history, it leaves the issue open and defers automatic closure. After a fresh proof, it has already saved the verified state and label; a later scheduled run can retry the event-history check.

If the record says `preflight-failed`, the OHPM publish step did not run. Retry the failed job or dispatch that backend with the original release run and artifact IDs; no confirmation of a previous submission is needed. These original workflow artifacts must still be available for any submission retry.
