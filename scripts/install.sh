#!/bin/sh

set -eu
# A relative directory must resolve against the working directory alone.
unset CDPATH

repository="looooonk/azel"
daemon_only=${CODEX_INSTALL_DAEMON_ONLY:-0}
# Only the daemon's updater sets CODEX_RELEASE. A standalone install must not
# pick up a version that was exported for the separate Codex installer.
if [ "$daemon_only" = 1 ]; then
    version=${CODEX_RELEASE:-${AZEL_RELEASE:-}}
else
    version=${AZEL_RELEASE:-}
fi
defer_selection=${CODEX_INSTALL_DEFER_SELECTION:-0}
guard_latest=${CODEX_INSTALL_IF_LATEST:-0}
guard_current=${CODEX_INSTALL_IF_CURRENT:-0}
archive_path=${AZEL_ARCHIVE_PATH:-}
release_index_url="https://raw.githubusercontent.com/$repository/main/scripts/latest-release"
github_releases_url="https://api.github.com/repos/$repository/releases?per_page=1"

usage() {
    cat <<'EOF'
Install Azel from a GitHub release.

Usage: install.sh [--version VERSION]

Environment:
  AZEL_INSTALL_ROOT  Release storage directory
  AZEL_BIN_DIR       Directory for the azel launcher
  AZEL_RELEASE       Release version, equivalent to --version
  AZEL_ARCHIVE_PATH  Local archive for package testing
  GH_TOKEN/GITHUB_TOKEN      GitHub token for fallback release discovery
EOF
}

fail() {
    printf 'azel installer: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || fail "--version requires a value"
            version=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "unknown argument: $1"
            ;;
    esac
done

if [ "$daemon_only" != 1 ] && { [ "$guard_latest" = 1 ] || [ "$guard_current" = 1 ]; }; then
    fail "migrate the daemon with azel app-server daemon update --from-cli --yes before updating"
fi

command -v tar >/dev/null 2>&1 || fail "tar is required"

case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target=aarch64-apple-darwin ;;
    Darwin-x86_64) target=x86_64-apple-darwin ;;
    Linux-aarch64|Linux-arm64) target=aarch64-unknown-linux-musl ;;
    Linux-x86_64|Linux-amd64) target=x86_64-unknown-linux-musl ;;
    *) fail "unsupported platform: $(uname -s) $(uname -m)" ;;
esac

download() {
    url=$1
    destination=$2
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --connect-timeout 15 -o "$destination" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$destination" "$url"
    else
        fail "curl or wget is required"
    fi
}

download_github_release_metadata() {
    destination=$1
    headers=$2
    github_token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
    status=

    if command -v curl >/dev/null 2>&1; then
        if [ -n "$github_token" ]; then
            status=$(curl -sSL --connect-timeout 15 \
                -D "$headers" \
                -H "Accept: application/vnd.github+json" \
                -H "Authorization: Bearer $github_token" \
                -H "X-GitHub-Api-Version: 2022-11-28" \
                -o "$destination" \
                -w '%{http_code}' \
                "$github_releases_url") || return 1
        else
            status=$(curl -sSL --connect-timeout 15 \
                -D "$headers" \
                -H "Accept: application/vnd.github+json" \
                -H "X-GitHub-Api-Version: 2022-11-28" \
                -o "$destination" \
                -w '%{http_code}' \
                "$github_releases_url") || return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if [ -n "$github_token" ]; then
            wget --server-response --tries=1 --timeout=15 \
                --header="Accept: application/vnd.github+json" \
                --header="Authorization: Bearer $github_token" \
                --header="X-GitHub-Api-Version: 2022-11-28" \
                -O "$destination" "$github_releases_url" 2>"$headers" || true
        else
            wget --server-response --tries=1 --timeout=15 \
                --header="Accept: application/vnd.github+json" \
                --header="X-GitHub-Api-Version: 2022-11-28" \
                -O "$destination" "$github_releases_url" 2>"$headers" || true
        fi
        status=$(sed -n \
            's/^[[:space:]]*HTTP\/[^ ]*[[:space:]]*\([0-9][0-9][0-9]\).*/\1/p' \
            "$headers" | tail -n 1)
    else
        fail "curl or wget is required"
    fi

    case "$status" in
        2??) return 0 ;;
    esac

    remaining=$(sed -n \
        's/^[[:space:]]*[Xx]-[Rr]ate[Ll]imit-[Rr]emaining:[[:space:]]*//p' \
        "$headers" | tail -n 1 | tr -d '\r')
    reset=$(sed -n \
        's/^[[:space:]]*[Xx]-[Rr]ate[Ll]imit-[Rr]eset:[[:space:]]*//p' \
        "$headers" | tail -n 1 | tr -d '\r')
    if { [ "$status" = 403 ] || [ "$status" = 429 ]; } && [ "$remaining" = 0 ]; then
        if [ -n "$reset" ]; then
            printf 'azel installer: GitHub API rate limit exhausted; resets at Unix time %s\n' \
                "$reset" >&2
        else
            printf '%s\n' \
                'azel installer: GitHub API rate limit exhausted' >&2
        fi
        if [ -z "$github_token" ]; then
            printf '%s\n' \
                'azel installer: set GH_TOKEN or GITHUB_TOKEN to authenticate the fallback request' >&2
        fi
    else
        printf 'azel installer: GitHub release request failed with HTTP %s\n' \
            "${status:-unknown}" >&2
    fi
    return 1
}

latest_channel=0
if [ -z "$version" ] || [ "$version" = latest ]; then
    latest_channel=1
    version=
    [ -z "$archive_path" ] || fail "set --version when installing a local archive"
    metadata_dir=$(mktemp -d "${TMPDIR:-/tmp}/azel-metadata.XXXXXX")
    metadata="$metadata_dir/release"
    headers="$metadata_dir/headers"
    trap 'rm -rf "$metadata_dir"' EXIT HUP INT TERM
    if download "$release_index_url" "$metadata" 2>/dev/null; then
        version=$(sed -n '1{s/[[:space:]]*$//;p;}' "$metadata")
    else
        download_github_release_metadata "$metadata" "$headers" || \
            fail "could not determine the latest release; pass --version VERSION to bypass release discovery"
        tag=$(sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' "$metadata")
        case "$tag" in
            v*) version=${tag#v} ;;
            "") fail "no Azel release has been published yet; build from source (see docs/install.md)" ;;
            *) fail "latest release tag is not an Azel version" ;;
        esac
    fi
    rm -rf "$metadata_dir"
    trap - EXIT HUP INT TERM
fi

case "$version" in
    v*) version=${version#v} ;;
esac
case "$version" in
    *[!0-9A-Za-z.+-]*|'') fail "invalid release version: $version" ;;
esac

install_root=${AZEL_INSTALL_ROOT:-${XDG_DATA_HOME:-"$HOME/.local/share"}/azel}
bin_dir=${AZEL_BIN_DIR:-"$HOME/.local/bin"}
if [ "$daemon_only" = 1 ] || [ "$guard_latest" = 1 ] || [ "$guard_current" = 1 ]; then
    codex_home=${CODEX_HOME:-"$HOME/.codex"}
    if [ "$daemon_only" = 1 ]; then
        install_root="$codex_home/packages/azel-daemon"
    else
        install_root="$codex_home/packages/azel"
    fi
fi
# Symlink targets and the generated launcher must work from any directory.
# Only complete a relative path: resolving symlinks would pin a home or data
# directory that is itself a symlink to wherever it points today.
absolute_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *)
            working_directory=$(pwd)
            printf '%s/%s\n' "$working_directory" "$1"
            ;;
    esac
}
install_root=$(absolute_path "$install_root")
bin_dir=$(absolute_path "$bin_dir")
selection=current
if [ "$defer_selection" = 1 ]; then
    [ "$daemon_only" = 1 ] || fail "deferred selection requires daemon-only installation"
    selection=.migration-current
fi
asset="azel-package-$target.tar.gz"
release_name="$version-$target"
release_dir="$install_root/releases/$release_name"
temporary_dir=$(mktemp -d "${TMPDIR:-/tmp}/azel.XXXXXX")
stage=
displaced=
lock_kind=
lock_dir="$install_root/install.lock.d"
lock_owner=
reclaimed="$install_root/.install-lock-reclaimed.$$"
current_link=
cleanup() {
    # The installer's own status is the result, whatever these commands return.
    set +e
    rm -rf "$temporary_dir"
    if [ -n "$current_link" ]; then
        rm -f "$current_link"
    fi
    if [ -n "$stage" ] && [ -d "$stage" ]; then
        rm -rf "$stage"
    fi
    if [ -n "$displaced" ]; then
        # An interrupted repair must not leave the release missing.
        if [ ! -e "$release_dir" ] && [ -e "$displaced/release" ]; then
            mv "$displaced/release" "$release_dir"
        fi
        rm -rf "$displaced"
    fi
    # Release the lock last: the paths above are only ours while it is held.
    if [ "$lock_kind" = file ]; then
        exec 9>&-
    elif [ -n "$lock_owner" ]; then
        if [ "$lock_dir/pid" -ef "$lock_owner/pid" ]; then
            rm -f "$lock_dir"
        fi
        rm -rf "$lock_owner" "$reclaimed"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
archive="$temporary_dir/$asset"

if [ -n "$archive_path" ]; then
    cp "$archive_path" "$archive"
else
    release_url="https://github.com/$repository/releases/download/v$version"
    download "$release_url/$asset" "$archive"
    download "$release_url/$asset.sha256" "$temporary_dir/$asset.sha256"
    expected=$(sed -n '1{s/[[:space:]].*//;p;}' "$temporary_dir/$asset.sha256")
    [ -n "$expected" ] || fail "release checksum is empty"
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum "$archive" | sed 's/[[:space:]].*//')
    elif command -v shasum >/dev/null 2>&1; then
        actual=$(shasum -a 256 "$archive" | sed 's/[[:space:]].*//')
    else
        fail "sha256sum or shasum is required"
    fi
    [ "$actual" = "$expected" ] || fail "release checksum verification failed"
fi

tar -tzf "$archive" | while IFS= read -r entry; do
    case "$entry" in
        /*|../*|*/../*) fail "archive contains an unsafe path: $entry" ;;
    esac
done

# Identifies one run of a PID, so that a recycled PID is not mistaken for the
# installer that took a lock. Prints nothing where no such record exists.
process_start() {
    if [ -r "/proc/$1/stat" ]; then
        # The start time is field 22. Count from the parenthesis that closes
        # the command name, which may itself contain spaces.
        sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d ' ' -f 20
    else
        LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null || true
    fi
}
take_directory_lock() {
    # ln would place the link inside a directory that is already there.
    [ ! -d "$lock_dir" ] || return 1
    ln -sn "$lock_owner" "$lock_dir" 2>/dev/null || return 1
    [ "$lock_dir/pid" -ef "$lock_owner/pid" ]
}
# The daemon and earlier installers treat this lock as abandoned once it is ten
# minutes old and its owner is gone. A live owner keeps a lock of any age,
# unless the start time recorded with the lock shows that its PID now belongs
# to another process.
directory_lock_is_stale() {
    [ -n "$(find "$lock_dir" -prune -mmin +10 2>/dev/null)" ] || return 1
    lock_pid=$(cat "$lock_dir/pid" 2>/dev/null) || lock_pid=
    lock_started=$(cat "$lock_dir/started_at" 2>/dev/null) || lock_started=
    case "$lock_pid" in
        ''|0*|*[!0-9]*) return 0 ;;
    esac
    # kill also fails for a live process of another user; ps still lists it.
    kill -0 "$lock_pid" 2>/dev/null || ps -p "$lock_pid" >/dev/null 2>&1 || return 0
    recorded=$(cat "$lock_dir/process_start" 2>/dev/null) || recorded=
    running=$(process_start "$lock_pid")
    [ -n "$recorded" ] && [ -n "$running" ] && [ "$recorded" != "$running" ]
}
# Renaming first lets exactly one waiter remove a stale lock. A waiter that
# instead catches a lock taken in the meantime puts it back.
reclaim_directory_lock() {
    rm -rf "$reclaimed"
    mv "$lock_dir" "$reclaimed" 2>/dev/null || return 1
    if [ "$(cat "$reclaimed/pid" 2>/dev/null)" != "$lock_pid" ] ||
        [ "$(cat "$reclaimed/started_at" 2>/dev/null)" != "$lock_started" ]; then
        mv "$reclaimed" "$lock_dir" 2>/dev/null || rm -rf "$reclaimed"
        return 1
    fi
    for abandoned in "$install_root"/.install-lock.?????? "$install_root"/install-lock-??????; do
        [ ! "$abandoned/pid" -ef "$reclaimed/pid" ] || rm -rf "$abandoned"
    done
    rm -rf "$reclaimed"
}

mkdir -p "$install_root/releases"
case "$target" in
    *apple-darwin) lock_command=lockf ;;
    *) lock_command=flock ;;
esac
if ! command -v "$lock_command" >/dev/null 2>&1; then
    lock_command=flock
fi
# Locks descriptor 9 for as long as it stays open. Older macOS releases ship a
# lockf that can only wrap a command; perl, which they include, takes the same
# lock on the descriptor.
lock_descriptor() {
    "$lock_command" 9 2>/dev/null ||
        perl -e 'open(my $lock, ">&=", 9) or exit 1; flock($lock, 2) or exit 1' 2>/dev/null
}
if command -v "$lock_command" >/dev/null 2>&1; then
    exec 9>"$install_root/install.lock"
    if lock_descriptor; then
        lock_kind="file"
    else
        exec 9>&-
    fi
fi
if [ "$lock_kind" != file ]; then
    # Take the lock the way the daemon does: a symlink to a private directory
    # that already names its owner. The lock and its metadata then appear in
    # one step, and an interruption cannot leave a lock that nobody owns.
    lock_owner=$(mktemp -d "$install_root/.install-lock.XXXXXX")
    printf '%s\n' "$$" >"$lock_owner/pid"
    date +%s >"$lock_owner/started_at"
    process_start "$$" >"$lock_owner/process_start"
    deadline=$(($(date +%s) + 30))
    until take_directory_lock; do
        [ "$(date +%s)" -lt "$deadline" ] ||
            fail "timed out waiting for installer lock $lock_dir"
        if ! { directory_lock_is_stale && reclaim_directory_lock; }; then
            sleep 1
        fi
    done
fi
if [ "$defer_selection" = 1 ]; then
    [ ! -e "$install_root/current" ] && [ ! -L "$install_root/current" ] || \
        fail "daemon selection changed before migration"
fi
if [ "$guard_latest" = 1 ] || [ "$guard_current" = 1 ]; then
    [ "$latest_channel" = 1 ] || fail "guarded installation requires the latest channel"
    previous=${CODEX_UPDATE_FROM_RELEASE:-}
    case "$previous" in
        ''|*[!0-9A-Za-z._+-]*) fail "invalid guarded release" ;;
    esac
    selected=$(cd "$install_root/current" 2>/dev/null && pwd -P || true)
    releases=$(cd "$install_root/releases" && pwd -P)
    if [ "$selected" != "$releases/$previous" ]; then
        [ "$guard_current" != 1 ] || fail "daemon selection changed before restoration"
        exit 0
    fi
    if [ "$guard_latest" = 1 ]; then
        marker=$(cat "$install_root/auto-update-version" 2>/dev/null || true)
        [ "$marker" = "$previous" ] || exit 0
    fi
fi
package_executables="bin/codex bin/codex-exec-server bin/codex-code-mode-host codex-path/rg"
case "$target" in
    *linux*) package_executables="$package_executables codex-resources/bwrap" ;;
esac
# Names the first required file a package lacks; prints nothing when complete.
missing_package_file() {
    if [ ! -f "$1/codex-package.json" ] || [ ! -r "$1/codex-package.json" ]; then
        printf '%s\n' codex-package.json
        return
    fi
    for file in $package_executables; do
        if [ ! -f "$1/$file" ] || [ ! -x "$1/$file" ]; then
            printf '%s\n' "$file"
            return
        fi
    done
}
# An installed release is reused only while it still holds every file of the
# verified archive. Leaving such a release alone keeps a running daemon's
# executable identity; anything else is replaced below rather than patched.
release_matches_stage() {
    [ -z "$(missing_package_file "$release_dir")" ] || return 1
    (cd "$stage" && find . -type f) | (
        while IFS= read -r file; do
            cmp -s "$stage/$file" "$release_dir/$file" || exit 1
        done
    )
}
# Stages and displaced releases exist only while their installer holds the
# lock, so any that remain were abandoned by an interrupted install.
rm -rf "$install_root"/releases/.install.* 2>/dev/null || true
stage=$(mktemp -d "$install_root/releases/.install.XXXXXX")
tar -xzf "$archive" -C "$stage" --strip-components 1
missing=$(missing_package_file "$stage")
[ -z "$missing" ] || fail "package does not contain $missing"
installed_version=$("$stage/bin/codex" --version)
case "$installed_version" in
    *" $version") ;;
    *) fail "archive contains version '$installed_version', expected $version" ;;
esac

if release_matches_stage; then
    rm -rf "$stage"
else
    if [ -e "$release_dir" ] || [ -L "$release_dir" ]; then
        # Processes started from the old copy keep their open files, and find
        # the complete release under the same path afterwards.
        displaced=$(mktemp -d "$install_root/releases/.install.XXXXXX")
        mv "$release_dir" "$displaced/release"
    fi
    mv "$stage" "$release_dir"
fi
stage=

if [ "$daemon_only" = 1 ] && [ "$defer_selection" != 1 ]; then
    "$release_dir/bin/codex" app-server daemon pid-update-loop --check-package-ownership || \
        fail "release does not support daemon package ownership"
fi
# The release this install replaces, when it is one under releases/. Compare
# resolved paths, because either directory may be reached through a symlink.
replaced=
releases=$(cd "$install_root/releases" && pwd -P)
selected=$(cd "$install_root/current" 2>/dev/null && pwd -P) || selected=
case "$selected" in
    "$releases"/*/*) ;;
    "$releases"/*) replaced=${selected#"$releases"/} ;;
esac
current_link="$install_root/.current.$$"
ln -s "$release_dir" "$current_link"
case "$target" in
    aarch64-apple-darwin|x86_64-apple-darwin)
        /bin/mv -fh "$current_link" "$install_root/$selection"
        ;;
    aarch64-unknown-linux-musl|x86_64-unknown-linux-musl)
        mv -fT "$current_link" "$install_root/$selection"
        ;;
esac

active_version=$("$install_root/$selection/bin/codex" --version)
case "$active_version" in
    *" $version") ;;
    *) fail "activated version '$active_version', expected $version" ;;
esac

if [ "$latest_channel" = 1 ]; then
    printf '%s' "$version-$target" >"$install_root/.auto-update-version.$$"
    mv -f "$install_root/.auto-update-version.$$" "$install_root/auto-update-version"
else
    rm -f "$install_root/auto-update-version"
fi
if [ "$daemon_only" = 1 ] || [ "$guard_latest" = 1 ] || [ "$guard_current" = 1 ]; then
    printf 'Azel %s prepared for the daemon.\n' "$version"
    exit 0
fi
mkdir -p "$bin_dir"
launcher_path() {
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
}
launcher="$bin_dir/.azel.$$"
{
    printf '%s\n' '#!/bin/sh' 'set -eu'
    printf "install_root='%s'\n" "$(launcher_path "$install_root")"
    printf "bin_dir='%s'\n" "$(launcher_path "$bin_dir")"
    # shellcheck disable=SC2016
    printf '%s\n' \
        '# A relative override would name another directory from each working directory.' \
        'case ${AZEL_INSTALL_ROOT:-} in' \
        '    /*) install_root=$AZEL_INSTALL_ROOT ;;' \
        'esac' \
        'case ${AZEL_BIN_DIR:-} in' \
        '    /*) bin_dir=$AZEL_BIN_DIR ;;' \
        'esac' \
        'export AZEL_MANAGED=1' \
        'export AZEL_INSTALL_ROOT="$install_root"' \
        'export AZEL_BIN_DIR="$bin_dir"' \
        'export CODEX_CODE_MODE_HOST_PATH="$install_root/current/bin/codex-code-mode-host"' \
        'export PATH="$install_root/current/codex-path:$PATH"' \
        'exec "$install_root/current/bin/codex" "$@"'
} >"$launcher"
chmod 755 "$launcher"
mv -f "$launcher" "$bin_dir/azel"

manifest_field() {
    sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
        "$1/codex-package.json" 2>/dev/null | head -n 1
}
# Only a directory whose manifest agrees with its own name was created by this
# installer. The daemon prunes its own packages by the same rule.
release_is_prunable() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    manifest_version=$(manifest_field "$1" version)
    [ -n "$manifest_version" ] &&
        [ "${1##*/}" = "$manifest_version-$(manifest_field "$1" target)" ]
}
# A session that outlives an update still finds its helpers next to its own
# binary, so a release with running processes is kept until a later install.
# A release whose state cannot be determined counts as busy.
release_is_busy() {
    release_path=$(cd -P -- "$1" && pwd -P) || return 0
    set -- "$1"/bin/* "$1"/codex-path/* "$1"/codex-resources/*
    if [ -d /proc/self ]; then
        for exe in /proc/[0-9]*/exe; do
            for file; do
                [ ! "$exe" -ef "$file" ] || return 0
            done
        done
        # Under binary translation /proc/PID/exe names the translator. The
        # guest executable still has its own file-backed memory mapping.
        grep -Fq -- " $release_path/" /proc/[0-9]*/maps 2>/dev/null
        return $?
    fi
    command -v lsof >/dev/null 2>&1 || return 0
    # lsof reports failure when any one of the files is unused, so read its
    # output instead of its status.
    [ -n "$(lsof -t -- "$@" 2>/dev/null)" ]
}
# Renaming first means an interrupted removal never leaves a release
# half-deleted under its own name. The next install clears what is left.
remove_release() {
    retired=$(mktemp -d "$install_root/releases/.install.XXXXXX") || return 1
    if ! mv "$1" "$retired/release"; then
        rmdir "$retired"
        return 1
    fi
    rm -rf "$retired"
}
# Keep the selected release and the one it replaced. Daemon packages are pruned
# by the daemon itself and never reach this point.
prune_releases() {
    if [ -n "$replaced" ] && [ "$replaced" != "$release_name" ]; then
        printf '%s\n' "$replaced" >"$install_root/.previous-release.$$" &&
            mv -f "$install_root/.previous-release.$$" "$install_root/previous-release" ||
            return 1
    fi
    kept=$(cat "$install_root/previous-release" 2>/dev/null) || kept=
    # Earlier installers recorded the whole path.
    kept=${kept##*/}
    failed=0
    for old in "$install_root"/releases/*; do
        name=${old##*/}
        [ "$name" != "$release_name" ] && [ "$name" != "$kept" ] || continue
        release_is_prunable "$old" || continue
        ! release_is_busy "$old" || continue
        remove_release "$old" || failed=1
    done
    return "$failed"
}
# The new release is already active, so a leftover package is not a failure.
prune_releases ||
    printf '%s\n' 'azel installer: could not remove every old release; the next install retries' >&2

printf 'Azel %s installed to %s\n' "$version" "$bin_dir/azel"
case ":$PATH:" in
    *":$bin_dir:"*) ;;
    *) printf 'Add %s to PATH before running azel.\n' "$bin_dir" ;;
esac
