# Release

The release workflow is [`.github/workflows/release.yml`](../.github/workflows/release.yml). It is the authority for the asset set and build commands.

Run the normal CI workflow on the source commit, then dispatch Release from that commit with its `build.zig.zon` version. Leave **Publish a complete release** disabled to build and inspect artifacts only. Enable it to publish; this requires both Apple and Android builds, `NPM_TOKEN`, and a version tag that does not already exist. CI creates the version tag only after every build and consumer check succeeds. The tag points to a generated commit containing the root Swift package manifest and wrapper sources; engine binaries remain release assets. The build commit SHA is recorded in artifacts and passed to npm publishing separately from the generated tag commit.

Inspect the uploaded artifacts before tagging:

- checksums cover every uploaded asset;
- desktop archives contain headers, a static library, version, commit, backend, license, and notices;
- Apple XCFramework archives pass the single-package Swift and Objective-C consumer probe; the generated manifest records each archive checksum;
- Android archives contain the expected AAR or Maven repository contents;
- both Harmony HARs pass OHPM prepublish, local installation, and consumer HAP builds;
- the source archive passes `zig build tool -- privacy` and contains no Git metadata.
- the Zig package archive has `build.zig.zon` at its root and passes the external consumer probe for `quickjs` and `quickjs_ng`.

The release includes `jsbay-<version>-source.tar.gz` for source browsing and `jsbay-<version>-zig.tar.gz` for Zig package dependencies. The Zig archive keeps `build.zig.zon` at its root so Zig can load the package build script. Before release, create it with `bash tests/ci/pack-zig-source.sh <source-archive> <zig-package-archive>` and validate it with `bash tests/ci/release-zig-consumer.sh <zig-package-archive>`. That mode requires Zig 0.17.0, Node.js, and curl. After publication, CI runs the same consumer using the public release URL and an empty Zig package cache. Both modes use `zig fetch --save` and run independent consumers with QuickJS and QuickJS-NG.

For a release tagged `v0.1.0`, a downstream project can install the package with `zig fetch --save=jsbay https://github.com/js-bay/jsbay/releases/download/v0.1.0/jsbay-0.1.0-zig.tar.gz`. Its `build.zig` can select a backend and link the package with the same helper used by the repository's consumer:

```zig
const jsbay_build = @import("jsbay");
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

The release version must match `build.zig.zon`. Platform packages depend on their platform SDKs; use the workflow instead of recreating its commands locally. Build-only runs can omit Apple or Android; publication requires both tiers to succeed. The CI workflow never moves an existing tag. Version `0.1.0` already has tag `v0.1.0`, so that version cannot be published again.

For publication, configure the `release` GitHub environment with approved deployment branches, required reviewers, and an environment-scoped `NPM_TOKEN` with permission to publish the `@jsbay` npm packages. Limit the token to that environment rather than repository or organization secrets. The workflow uses the repository's `GITHUB_TOKEN` with `contents: write` to stage the package commit in a run-specific branch, then creates a draft from the verified commit SHA and uploads the verified assets. After Android and npm publication succeed, CI checks the draft target and publishes the release and its version tag using that same SHA. The staging branch is retained so a retry can verify the same package commit. Retry the failed jobs in the same workflow run; an existing asset is reused only when its checksum matches. Android and npm publication upload multiple packages and cannot be atomic, so an interrupted deployment can leave a partial version; inspect the registry before retrying.

To resume an older release run after both Android packages succeeded, dispatch **Release** with the original version, enable **Publish a complete release**, and enter the original run ID and the three original artifact IDs in npm, Swift package metadata, final release assets order. The workflow checks artifact ownership and digests, verifies the staged Swift commit and the original draft, then resumes npm publication and publishes that draft. The original artifacts must still be available. The npm and GitHub Release jobs both use the `release` environment and may require separate approvals. After publication, CI installs the exact SwiftPM version from the public repository and runs a consumer for each engine and language interface.

To repeat the public package checks for an existing version, enable `verify_only`, leave `publish` off, and supply the original version, run ID, and artifact IDs. The workflow checks the public Git tag against the original source and Swift package files before running all four package channels. It builds the downstream consumers in temporary directories using the published packages.

Each published GitHub Release contains the `quickjs` and `quickjs_ng` Harmony HARs and records their checksums in `SHA256SUMS`. After the GitHub Release is published, CI dispatches a separate OHPM submission for each backend. Configure `OHPM_PRIVATE_KEY`, `OHPM_KEY_PASSPHRASE`, and `OHPM_PUBLISH_ID` in the protected `release` environment. OHPM submission and review do not block later release versions.

The `harmony-ohpm-publication` issues track each version and backend independently. A submission recorded as `submitting` or `submit-unknown` may already have reached OHPM. After confirming in the OHPM console that the latest request was not accepted, dispatch **Publish Harmony package to OHPM** with the original release run ID, final release asset artifact ID, and the latest attempt's `run_id:run_attempt` as `confirmed_attempt_id`. A missing package in the public registry does not establish that submission failed or review was rejected. The scheduled **Verify Harmony packages on OHPM** workflow checks pending packages every six hours and supports manual dispatch. It also reports releases with no submission record after one day; retry a failed dispatch or manually dispatch the missing backend with the original run and artifact IDs. After the public package matches the Release HAR, installs successfully, and builds a consumer HAP, the workflow records `install-verified`, adds the `harmony-ohpm-install-verified` label, and closes the issue. An interrupted update or close resumes from the `install-verified` state. Issues that only have the label are verified again before closure. The label does not claim that a device ran the HAP. If an issue has any `reopened` event, a successful fresh proof is still recorded with `install-verified` and `harmony-ohpm-install-verified`, but CI leaves the issue open and adds `harmony-ohpm-manual-review`. Recovery also marks older reopened issues and then excludes them from automatic recovery. Maintainers should review and close these issues manually; removing the label does not restore automatic closure because the issue event history remains authoritative. If event history cannot be read after a fresh proof, the verified state and label are saved, closure is withheld, and the next scheduled run retries recovery. A recovery without a fresh proof never closes an issue when its event history cannot be checked.

If the record says `preflight-failed`, the OHPM publish step did not run. Retry the failed job or dispatch that backend with the original release run and artifact IDs; no confirmation of a previous submission is needed. These original workflow artifacts must still be available for any submission retry.
