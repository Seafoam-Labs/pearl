# Release process

This guide covers the steps every Pearl release shares: bump the version, verify it, tag it, and publish the GitHub release. Packaging details for the current build are in [RELEASE.md](RELEASE.md).

## Rules

- Release merged work from `main`. Do not release from a feature branch.
- Tag with a lightweight tag named `v<version>` (`git tag v$VERSION`), matching every earlier release. `git cat-file -t "v$VERSION"` prints `commit` for a lightweight tag.
- Never force-push, move, or delete `main` or a pushed tag, and do not delete a published release. Fix forward with a patch release. A moved tag silently changes what the stable package recipes build, because they skip the source checksum.
- Do not add a `Co-authored-by` trailer to commits unless the requester asks for one.
- The version is not kept in source. [build.zig](../build.zig) reads `-Dversion`, then `PEARL_VERSION`, then falls back to `0.0.0-dev`. CI sets `PEARL_VERSION` from the tag name.
- Keep plans, notes, and scratch output outside the repository, in `/tmp`. Stage explicit paths. Never use `git add -A`, which picks up unrelated untracked files.

The shell blocks below use these variables. Set them once per release:

```sh
VERSION=X.Y.Z                       # new version, for example 0.7.0
PREV=A.B.C                          # previous release, for example 0.6.0
NOTES=/tmp/pearl-v$VERSION-notes.md
```

## 1. Prepare

```sh
git switch main
git fetch origin
git merge --ff-only origin/main
git status --short --untracked-files=no     # expect no output
git log --oneline "v$PREV"..HEAD            # this is the release scope
```

Read every change in that range. If new work lands before you publish, redo the scope and update the notes.

Pushes to `main` do not run CI in this repository. [ci.yml](../.github/workflows/ci.yml) runs on pull requests, on `v*` tag pushes, and on manual dispatch. The tag push is therefore the first CI run for the bump commit, so run step 4 locally before pushing.

## 2. Bump the version

Change the version in each place below, then review the diff.

| Files | Change |
| --- | --- |
| `build.zig.zon`, `bindings/c/build.zig.zon`, `spikes/wasm-plugins/build.zig.zon`, `translations/build.zig.zon`, `plugins/examples/counter-zig/build.zig.zon` | `.version = "$VERSION"` |
| [release.json](../packaging/release.json) | `version` and `arch_pkgver` |
| `packaging/arch/PKGBUILD`, `packaging/arch-git/PKGBUILD`, `packaging/Devario/pearl/PKGBUILD`, `packaging/Devario/pearl-git/PKGBUILD` | `pkgver`. In `arch` and `Devario/pearl`, also the header comment that names the previous tag. |
| `subprojects/kelpie/packaging/PKGBUILD`, `packaging/Devario/kelpie/PKGBUILD`, `subprojects/kelpie/tests/packaging/run.py` | `_pearlver` / `PEARL_VERSION` to the new tag containing Kelpie. The separate `kelpie` package has its own `pkgver` (the client version) and passes `-Dapp-version="$pkgver"`; bump the client version in both recipes, `subprojects/kelpie/build.zig.zon`, the build option default, AppStream metadata and packaging tests only when the client changes. |
| The `.SRCINFO` file beside each PKGBUILD | `pkgver`, the stable source filename and tag, and `provides = pearl=1:$VERSION-1` in the Devario recipes (including `packaging/Devario/kelpie/.SRCINFO` for Kelpie's `pkgver`/source) |
| `README.md` | The version paragraph |
| [RELEASE.md](RELEASE.md) | The release summary near the top, which names the version |

Bump a bundled app only when its code changed. For each bumped app, update its `.version` in `build.zig.zon` and its `--version` string. Phyto and Dome print theirs from `src/main.zig`. For Dome, also prepend `<release version="X.Y.Z" date="YYYY-MM-DD"/>` to the `<releases>` element in `subprojects/dome/packaging/org.aqueous.Dome.metainfo.xml`. Leave unchanged apps alone, including their version strings.

Keep each `.SRCINFO` in step with its PKGBUILD. Run `makepkg --printsrcinfo > .SRCINFO` where `makepkg` exists. Otherwise edit by hand and keep the tab indentation.

Keep `epoch` as it is (see Pitfalls). Change `source_date_epoch` only when the archive timestamps need to change, not as part of a routine version bump. It did not change in v0.6.0.

## 3. Regenerate translation templates

```sh
zig build --build-file translations/build.zig extract
git status --short translations/
zig build --build-file translations/build.zig check-templates
```

`extract` rewrites only the `.pot` templates. Commit any changed `.pot` files with the bump. Never hand-edit `.pot` or translator-owned `.po` files. A stale template fails the fast test group, because `test-i18n` is in that group, so CI fails on it.

## 4. Verify before committing

```sh
git grep -n -F "$PREV" -- . ':!artifacts' ':!**/Cargo.lock'     # expect no output
python3 scripts/test.py check-registry
python3 scripts/test.py doctor --group fast
python3 scripts/test.py run --group fast --dry-run --output ".cache/release-$VERSION"
python3 scripts/test.py run --group fast --output ".cache/release-$VERSION"
zig build -Dversion="$VERSION" -Doptimize=safe
./zig-out/bin/pearl --version                                  # Pearl $VERSION (Zig 0.17.1)
```

`--output` must name a new directory. `--dry-run` writes nothing. The `artifacts/` tree and `Cargo.lock` files hold third-party versions, so the sweep excludes them. If you bumped Phyto or Dome, build each one and check its version:

```sh
(cd subprojects/phyto && zig build -Doptimize=safe) && ./subprojects/phyto/zig-out/bin/phyto --version
(cd subprojects/dome && zig build -Doptimize=safe) && ./subprojects/dome/zig-out/bin/dome --version
```

Both need GTK 4 development files. Review `git diff --stat` and the packaging diff before staging.

## 5. Commit the bump

Stage explicit paths only. The list below is the 14 canonical files plus the README and RELEASE.md. Add the bumped bundled-app files and any changed `translations/*.pot` files.

```sh
git add \
  build.zig.zon bindings/c/build.zig.zon spikes/wasm-plugins/build.zig.zon \
  translations/build.zig.zon plugins/examples/counter-zig/build.zig.zon \
  packaging/release.json \
  packaging/arch/PKGBUILD packaging/arch/.SRCINFO \
  packaging/arch-git/PKGBUILD packaging/arch-git/.SRCINFO \
  packaging/Devario/pearl/PKGBUILD packaging/Devario/pearl/.SRCINFO \
  packaging/Devario/pearl-git/PKGBUILD packaging/Devario/pearl-git/.SRCINFO \
  README.md docs/RELEASE.md
git diff --cached --stat
git commit -m "$VERSION version bump"
git log -1 --format='%h %s'
```

The staged list should match the table in step 2, plus any bundled-app or `.pot` files you added.

## 6. Check the packaging from a clean clone

[release-source.py](../scripts/release-source.py) archives every file under its roots, including untracked files, and does not ask git what is tracked. Package from a clean clone so the archive matches the commit. The script finds the release metadata relative to its own location, so the clone's copy packages that clone.

```sh
git clone -q "$(git rev-parse --show-toplevel)" "/tmp/pearl-v$VERSION"
python3 "/tmp/pearl-v$VERSION/scripts/release-source.py" --output "/tmp/pearl-v$VERSION-source"
cat "/tmp/pearl-v$VERSION-source/source.json"
grep '^pkgver=' "/tmp/pearl-v$VERSION-source/PKGBUILD"
```

Expect `source.json` to report `$VERSION`, and the generated PKGBUILD to have `pkgver=$VERSION`. The stable recipes fetch the GitHub tag archive, not this tarball, so this check covers metadata only.

## 7. Tag and push

```sh
git tag "v$VERSION"
git cat-file -t "v$VERSION"                 # expect: commit
git push origin main
git push origin "v$VERSION"
```

The tag push runs the CI unit-test job, which reads `PEARL_VERSION` from the tag. Wait for it to pass before publishing:

```sh
gh run list --workflow ci.yml --event push --limit 5
gh run watch "$RUN_ID" --exit-status       # RUN_ID: the database ID of the tag run from the list
```

The integration job runs only on manual dispatch. Run it when the release needs native integration evidence:

```sh
gh workflow run ci.yml --ref "v$VERSION" -f integrations=true
```

## 8. Write the release notes

Write the notes to `$NOTES`, outside the repository. Follow the structure of the previous releases.

Check the notes before publishing:

```sh
grep -nP '\x{2014}' "$NOTES"                # expect no output
```

## 9. Publish the GitHub release

```sh
gh release create "v$VERSION" --verify-tag --title "v$VERSION" --notes-file "$NOTES"
gh release view "v$VERSION" --json tagName,name,isDraft,isPrerelease,url,assets
```

`--verify-tag` aborts if the tag is not on the remote. Without it, `gh` creates the tag from the default branch. Previous releases attached no assets, so attach none unless the release needs them. Confirm the body renders, the compare link resolves, and `isDraft` is `false`. The release is marked Latest automatically. Pass `--latest=false` to keep it off.

## Rollback

- **Before pushing:** amend the bump commit and recreate the local tag as often as needed.
- **After pushing `main` or the tag:** do not rewrite history. Ship a patch release with the next version.
- **Wrong release body:** `gh release edit "v$VERSION" --notes-file "$NOTES"`.
- **Wrong tag after pushing:** leave the tag and release in place and ship a patch release. Delete a published tag or release only when someone explicitly asks for it.

## Pitfalls

- **Stale versions:** sweep for the previous version (step 4), and also read the README and RELEASE.md by eye for older versions. v0.5.0 shipped with `0.3.6` still in both files, because the sweep covered only the previous version.
- **Epoch:** the PKGBUILDs set `epoch=1`, which keeps `1:$VERSION` ahead of older `1.0.0rc2` packages, since pacman compares the epoch first. Keep the epoch, and keep the Devario `provides` line in step with it.
- **Zig upgrades are not version bumps.** They change `.zigversion`, the version guard in [build.zig](../build.zig), `minimum_zig_version` in `build.zig.zon`, the `zig` field in `packaging/release.json`, the recipe `makedepends`, and several docs. Find every pin with `git grep -n -F "<old zig version>" -- . ':!artifacts'`.
- **Crate versions:** `Cargo.lock` lists third-party crate versions. A match there is not a Pearl version.
- **Release notes:** a release without a Thanks section, or with an em dash in the title or body, does not follow this process.

## Cleanup

```sh
rm -rf "/tmp/pearl-v$VERSION" "/tmp/pearl-v$VERSION-source" "$NOTES"
```

`.cache/` is gitignored. Leave the step 4 outputs there, or delete them with `rm -rf .cache/release-$VERSION`.
