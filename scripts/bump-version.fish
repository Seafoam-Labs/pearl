#!/usr/bin/env fish
# bump-version.fish — one-shot release version bump for Pearl.
#
# Sets Pearl's release version in the release metadata, the Pearl packaging
# recipes and their checked-in .SRCINFO files:
#
#   * .version in the root build.zig.zon
#   * version and arch_pkgver in packaging/release.json
#   * pkgver in the Pearl recipes under packaging:
#       packaging/arch/PKGBUILD
#       packaging/arch-git/PKGBUILD
#       packaging/Devario/pearl/PKGBUILD
#       packaging/Devario/pearl-git/PKGBUILD
#       packaging/Devario/pearl-bleedingedge/PKGBUILD
#     (pkgrel resets to 1; the header comment naming the previous tag in
#     packaging/arch and packaging/Devario/pearl is updated too)
#   * pkgver, pkgrel, stable source filenames/tags and the Devario
#     provides = pearl=EPOCH:VERSION-REL line in each sibling .SRCINFO
#
# Component manifests (bindings/c, spikes, translations, plugin examples and
# bundled apps) are versioned independently and are not changed. Independent
# recipes (translations, Darkly styles, assistant runtime) are not changed.
# epoch and source_date_epoch are preserved. Prose documentation is not edited.
#
# Usage:
#   scripts/bump-version.fish <new-version> [options]
#
# Options:
#   -n, --dry-run       Show what would change without editing anything
#       --keep-pkgrel   Do not reset pkgrel to 1
#       --skip <glob>   Skip files whose path matches <glob> (repeatable)
#       --only <glob>   Only touch files whose path matches <glob> (repeatable)
#   -h, --help          Show this help
#
# Examples:
#   scripts/bump-version.fish 1.2.0
#   scripts/bump-version.fish 1.2.0 --dry-run
#   scripts/bump-version.fish 1.2.0 --keep-pkgrel

function usage
    printf '%s\n' \
        'Usage: scripts/bump-version.fish <new-version> [options]' \
        '' \
        'Bumps Pearl in the root build.zig.zon, packaging/release.json, the Pearl' \
        'packaging recipes and their sibling .SRCINFO files.' \
        '' \
        'Component manifests and independent recipes (translations, Darkly styles,' \
        'assistant runtime) are versioned separately and are not changed. epoch and' \
        'source_date_epoch are preserved. Prose documentation is not edited.' \
        '' \
        'Options:' \
        '  -n, --dry-run       Show what would change without editing anything' \
        '      --keep-pkgrel   Do not reset pkgrel to 1' \
        '      --skip <glob>   Skip files whose path matches <glob> (repeatable)' \
        '      --only <glob>   Only touch files whose path matches <glob> (repeatable)' \
        '  -h, --help          Show this help' \
        '' \
        'Examples:' \
        '  scripts/bump-version.fish 1.2.0' \
        '  scripts/bump-version.fish 1.2.0 --dry-run' \
        '  scripts/bump-version.fish 1.2.0 --keep-pkgrel'
end

function fail --argument-names message
    printf 'error: %s\n' $message >&2
    exit 1
end

function selected --argument-names path
    if test (count $only_patterns) -gt 0
        set -l matched 0
        for pattern in $only_patterns
            if string match -q -- $pattern $path
                set matched 1
                break
            end
        end
        if test $matched -eq 0
            return 1
        end
    end
    for pattern in $skip_patterns
        if string match -q -- $pattern $path
            return 1
        end
    end
    return 0
end

function zon_version --argument-names file
    sed -nE 's/^[[:space:]]*\.version = "([^"]*)".*/\1/p' -- $file | head -n 1
end

function pkgbuild_field --argument-names file field
    sed -nE "s/^$field=//p" -- $file | head -n 1
end

function pkgbuild_header_version --argument-names file
    sed -nE 's/^# .*[Bb]uild the v([^ ]+).*/\1/p' -- $file | head -n 1
end

function srcinfo_field --argument-names file field
    sed -nE "s/^[[:space:]]*$field = //p" -- $file | head -n 1
end

function release_json_field --argument-names file field
    sed -nE "s/^[[:space:]]*\"$field\": \"([^\"]*)\".*/\1/p" -- $file | head -n 1
end

set -g dry_run 0
set -g keep_pkgrel 0
set -g new_version ""
set -g only_patterns
set -g skip_patterns
set -g changed 0
set -g old_versions

while test (count $argv) -gt 0
    switch $argv[1]
        case -n --dry-run
            set -g dry_run 1
            set -e argv[1]
        case --keep-pkgrel
            set -g keep_pkgrel 1
            set -e argv[1]
        case --skip
            if test (count $argv) -lt 2
                printf 'error: --skip needs an argument\n' >&2
                exit 2
            end
            set -g -a skip_patterns "$argv[2]"
            set -e argv[1]
            set -e argv[1]
        case --only
            if test (count $argv) -lt 2
                printf 'error: --only needs an argument\n' >&2
                exit 2
            end
            set -g -a only_patterns "$argv[2]"
            set -e argv[1]
            set -e argv[1]
        case -h --help
            usage
            exit 0
        case '-*'
            printf "error: unknown option '%s'\n" $argv[1] >&2
            usage >&2
            exit 2
        case '*'
            if test -n "$new_version"
                printf "error: unexpected extra argument '%s'\n" $argv[1] >&2
                exit 2
            end
            set -g new_version $argv[1]
            set -e argv[1]
    end
end

if test -z "$new_version"
    printf 'error: missing <new-version>\n' >&2
    printf 'usage: scripts/bump-version.fish <new-version> [--dry-run] [--keep-pkgrel]\n' >&2
    exit 2
end

if string match -q -r -- '^v[0-9]' "$new_version"
    printf "error: omit the leading 'v' from the version (use %s)\n" (string sub -s 2 -- "$new_version") >&2
    exit 2
end

# Pacman pkgver must not contain '-', so pre-release versions are rejected.
if not string match -q -r -- '^[0-9]+\.[0-9]+\.[0-9]+(\+[0-9A-Za-z.]+)?$' "$new_version"
    printf "error: '%s' is not a valid version (expected X.Y.Z or X.Y.Z+build)\n" "$new_version" >&2
    exit 2
end

set -l script_path (status --current-filename)
set -l script_dir (cd -- (dirname -- $script_path); and pwd)
if test -z "$script_dir"
    fail "cannot determine script directory"
end
set -l repo_root (cd -- "$script_dir/.."; and pwd)
cd -- $repo_root; or fail "cannot enter repository root"

if not test -f build.zig.zon; or not test -f packaging/release.json
    fail "not a Pearl checkout: expected build.zig.zon and packaging/release.json"
end
if not test -f packaging/arch/PKGBUILD; or not test -f packaging/Devario/pearl/PKGBUILD
    fail "not a Pearl checkout: missing packaging/arch or packaging/Devario/pearl"
end

set -l zon_file build.zig.zon
set -l release_file packaging/release.json
set -l pkgbuild_files \
    packaging/arch/PKGBUILD \
    packaging/arch-git/PKGBUILD \
    packaging/Devario/pearl/PKGBUILD \
    packaging/Devario/pearl-git/PKGBUILD \
    packaging/Devario/pearl-bleedingedge/PKGBUILD

set -l srcinfo_files
for file in $pkgbuild_files
    set -l info (dirname -- $file)/.SRCINFO
    if test -f $info
        set -a srcinfo_files $info
    else
        printf 'warn  %s: no sibling .SRCINFO found, skipping\n' $info >&2
    end
end

if test $dry_run -eq 1
    printf 'Bumping Pearl to %s (dry run)\n\n' $new_version
else
    printf 'Bumping Pearl to %s\n\n' $new_version
end

printf 'version metadata:\n'
if not selected $zon_file
    printf '  skip  %s\n' $zon_file
else
    set -l old (zon_version $zon_file)
    if test -z "$old"
        printf '  warn  %s: no .version field found, skipping\n' $zon_file >&2
    else
        set -g -a old_versions $old
        if test "$old" = "$new_version"
            printf '  ok    %s (already %s)\n' $zon_file $new_version
        else
            if test $dry_run -eq 0
                sed -i -E "s|^([[:space:]]*\.version = \")[^\"]*(\")|\1$new_version\2|" -- $zon_file
                or fail "failed to update $zon_file"
            end
            printf '  bump  %-44s %s -> %s\n' $zon_file $old $new_version
            set -g changed (math $changed + 1)
        end
    end
end

if not selected $release_file
    printf '  skip  %s\n' $release_file
else
    set -l release_version (release_json_field $release_file version)
    set -l arch_pkgver (release_json_field $release_file arch_pkgver)
    if test -z "$release_version"; and test -z "$arch_pkgver"
        printf '  warn  %s: no version or arch_pkgver found, skipping\n' $release_file >&2
    else
        set -l notes
        if test -n "$release_version"
            set -g -a old_versions $release_version
            if test "$release_version" != "$new_version"
                set -a notes "version $release_version -> $new_version"
            end
        end
        if test -n "$arch_pkgver"
            set -g -a old_versions $arch_pkgver
            if test "$arch_pkgver" != "$new_version"
                set -a notes "arch_pkgver $arch_pkgver -> $new_version"
            end
        end
        if test (count $notes) -eq 0
            printf '  ok    %s (already %s)\n' $release_file $new_version
        else
            if test $dry_run -eq 0
                sed -i -E "s|^([[:space:]]*\"version\": \")[^\"]*(\")|\1$new_version\2|" -- $release_file
                or fail "failed to update $release_file"
                sed -i -E "s|^([[:space:]]*\"arch_pkgver\": \")[^\"]*(\")|\1$new_version\2|" -- $release_file
                or fail "failed to update $release_file"
            end
            printf '  bump  %-44s %s\n' $release_file (string join ', ' -- $notes)
            set -g changed (math $changed + 1)
        end
    end
end
printf '\n'

printf 'pkgbuilds:\n'
for file in $pkgbuild_files
    set -l rel $file
    if not selected $rel
        printf '  skip  %s\n' $rel
        continue
    end
    if not test -f $rel
        printf '  warn  %s: file not found, skipping\n' $rel >&2
        continue
    end
    set -l old (pkgbuild_field $rel pkgver)
    if test -z "$old"
        printf '  warn  %s: no pkgver found, skipping\n' $rel >&2
        continue
    end
    set -g -a old_versions $old
    set -l old_rel (pkgbuild_field $rel pkgrel)
    set -l header_version (pkgbuild_header_version $rel)
    set -l notes

    if test "$old" != "$new_version"
        set -a notes "pkgver $old -> $new_version"
    end
    if test $keep_pkgrel -eq 0; and test -n "$old_rel"; and test "$old_rel" != 1
        set -a notes "pkgrel $old_rel -> 1"
    end
    if test -n "$header_version"; and test "$header_version" != "$new_version"
        set -a notes "header comment v$header_version -> v$new_version"
    end

    if test (count $notes) -eq 0
        printf '  ok    %s (already %s)\n' $rel $new_version
        continue
    end

    if test $dry_run -eq 0
        sed -i -E "s|^pkgver=.*|pkgver=$new_version|" -- $rel
        or fail "failed to update $rel"
        if test $keep_pkgrel -eq 0
            sed -i -E 's|^pkgrel=.*|pkgrel=1|' -- $rel
            or fail "failed to update $rel"
        end
        if test -n "$header_version"; and test "$header_version" != "$new_version"
            set -l header_re (string escape --style=regex -- $header_version)
            sed -i -E "s|([Bb]uild the v)$header_re|\1$new_version|" -- $rel
            or fail "failed to update $rel"
        end
    end
    printf '  bump  %-44s %s\n' $rel (string join ', ' -- $notes)
    set -g changed (math $changed + 1)
end
printf '\n'

printf '.SRCINFO:\n'
for file in $srcinfo_files
    set -l rel $file
    if not selected $rel
        printf '  skip  %s\n' $rel
        continue
    end
    if not test -f $rel
        printf '  warn  %s: file not found, skipping\n' $rel >&2
        continue
    end
    set -l old (srcinfo_field $rel pkgver)
    if test -z "$old"
        printf '  warn  %s: no pkgver found, skipping\n' $rel >&2
        continue
    end
    set -g -a old_versions $old
    set -l old_rel (srcinfo_field $rel pkgrel)
    set -l desired_rel ""
    if test $keep_pkgrel -eq 1
        set -l associated_pkgbuild (dirname -- $rel)/PKGBUILD
        if test -f $associated_pkgbuild
            set -l build_rel (pkgbuild_field $associated_pkgbuild pkgrel)
            if test -n "$build_rel"
                set desired_rel $build_rel
            end
        end
        if test -z "$desired_rel"; and test -n "$old_rel"
            set desired_rel $old_rel
        end
    else
        set desired_rel 1
    end
    set -l notes
    if test "$old" != "$new_version"
        set -a notes "pkgver $old -> $new_version"
    end
    if test -n "$desired_rel"; and test -n "$old_rel"; and test "$old_rel" != "$desired_rel"
        set -a notes "pkgrel $old_rel -> $desired_rel"
    end
    if test (count $notes) -eq 0
        printf '  ok    %s (already %s)\n' $rel $new_version
        continue
    end
    if test $dry_run -eq 0
        set -l old_re (string escape --style=regex -- $old)
        sed -i -E "s|^([[:space:]]*)pkgver = .*|\1pkgver = $new_version|" -- $rel
        or fail "failed to update $rel"
        sed -i -E "s|pearl-$old_re\.tar\.gz|pearl-$new_version.tar.gz|g" -- $rel
        or fail "failed to update $rel"
        sed -i -E "s|/refs/tags/v$old_re\.tar\.gz|/refs/tags/v$new_version.tar.gz|g" -- $rel
        or fail "failed to update $rel"
        if test -n "$desired_rel"
            sed -i -E "s|^([[:space:]]*)pkgrel = .*|\1pkgrel = $desired_rel|" -- $rel
            or fail "failed to update $rel"
            sed -i -E "s|^([[:space:]]*provides = pearl=[0-9]+:).*|\1$new_version-$desired_rel|" -- $rel
            or fail "failed to update $rel"
        end
    end
    printf '  bump  %-44s %s\n' $rel (string join ', ' -- $notes)
    set -g changed (math $changed + 1)
end

if test (count $old_versions) -gt 0
    set -l unique (printf '%s\n' $old_versions | sort -u)
    if test (count $unique) -gt 1
        printf '\nNote: files were at different versions before this bump:\n'
        printf '  %s\n' (string join ' ' -- $unique)
    end
end

if test $dry_run -eq 1
    printf '\nDry run complete: %d file(s) would change, nothing was modified.\n' $changed
else
    printf '\nBumped %d file(s) to %s.\n' $changed $new_version
end

if test $dry_run -eq 0; and test $changed -gt 0
    printf '\nReminders:\n'
    printf '  * Review release prose in README.md and docs/RELEASE.md, and write release notes.\n'
    printf '  * Regenerate translation templates and run the release checks in docs/RELEASE_PROCESS.md.\n'
    printf '  * Publish the v%s tag before building the stable recipes.\n' $new_version
    printf '  * epoch and source_date_epoch were left unchanged.\n'
end
