# Releasing Azel

GitHub releases are built for Apple Silicon and Intel macOS, plus ARM64 and
x86_64 Linux. The workflow publishes archives only for tags.

1. Update `workspace.package.version` in `codex-rs/Cargo.toml`.
2. Refresh `codex-rs/Cargo.lock` and run `just bazel-lock-update`.
3. Merge the version change into `main`.
4. Create and push a matching tag:

   ```sh
   git tag -a v0.1.0-alpha.1 -m "Azel 0.1.0-alpha.1"
   git push origin v0.1.0-alpha.1
   ```

The release workflow validates the tag against Cargo.toml, builds and smoke
tests all four packages, creates SHA-256 files and build attestations, then
publishes the GitHub release. The final job updates `scripts/latest-release` on
`main` so the installer and `azel update` pick up the new version.
Tags containing a prerelease suffix are marked as prereleases.

If the application and voice builds succeeded and packaging failed, resume from
their retained artifacts before they expire (one day). Use the failed release
run whose workflow commit matches the tagged source:

```sh
gh workflow run release.yml --ref main -f release_tag="$tag" -f build_run_id="$run_id"
```

This rebuilds and smoke tests all four archives using the original binaries.

If all four packages passed their smoke tests and publishing failed, rerun the
current release workflow with the tag and the failed run's numeric ID:

```sh
gh workflow run release.yml --ref main -f release_tag="$tag" -f package_run_id="$run_id"
```

This reuses the retained packages, checks their targets, versions, source
commits, and checksums, and records the original run in the attestation.

Use the workflow's manual dispatch to test the build matrix without publishing.
The optional version input must match Cargo.toml.

The terminal tar archives for macOS use the existing unsigned distribution.

## Native macOS app

After the CLI release has published for a tag containing the desktop client,
dispatch the separate macOS desktop workflow **on that tag**.

```sh
gh workflow run macos-app.yml --ref "$tag"
```

Each architecture uses the CLI archive from that release. The workflow checks
the archive checksum, provenance, and embedded source commit, then compiles the
Swift client and Rust desktop service at the tag. It signs each helper and the
app with Developer ID, notarizes and staples the app and DMG, and exercises the
runtimes from the mounted image. Once both architectures pass, it attests the
DMGs and attaches them and their SHA-256 files to the existing release.

Before the first desktop publication, configure a GitHub Actions environment
named `macos-signing`. Restrict deployments to release tags, restrict who can
create those tags, and keep signing material in that environment. Configure the following environment secrets.

| Secret | Contents |
| --- | --- |
| `DEVELOPER_ID_P12` | Base64 of a PKCS#12 file containing one Developer ID Application certificate and its private key |
| `DEVELOPER_ID_PASSWORD` | Export password for the PKCS#12 file |
| `NOTARY_KEY_P8` | PEM contents of an App Store Connect team API private key with notarization access |
| `NOTARY_KEY_ID` | App Store Connect key ID |
| `NOTARY_ISSUER_ID` | Team issuer UUID |

The signing job uses a temporary keychain on a fresh macOS runner. Missing
secrets or failed Gatekeeper checks stop publication. The local build command
in [the installation guide](docs/install.md#native-macos-app) works without
signing credentials.
