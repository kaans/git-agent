#!/bin/sh
# Installs a git-agents release into <prefix> (default ~/.local), checked
# against the release's SHA256SUMS, and update-git-agents, which updates it
# with the same prefix. --uninstall removes all of it again; the agent refs
# in your repositories stay.
#
#   curl -fsSL https://raw.githubusercontent.com/kaans/git-agent/master/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --version 0.1.0 --prefix ~/opt
#   sh install.sh --from zig-out/release --version 0.1.0    # local archives
#   sh install.sh --uninstall --prefix ~/opt                 # or: update-git-agents --uninstall
#
# While the repository is private, downloads need the GitHub CLI, signed
# in (`gh auth login`): it is used when the plain download is refused.
set -eu

repo='kaans/git-agent'
version='' prefix="${HOME:-}/.local" from=''
# --no-verify does not persist: it has to be asked for on every run
no_verify=0 uninstall=0

die() { echo "error: $*" >&2; exit 1; }
opts='--version x.y.z, --prefix dir, --from dir, --no-verify, --uninstall'

have_gh() { command -v gh >/dev/null 2>&1; }

# Only what this script installed, and only if bin/git-agents is ours.
remove_all() {
    cd "$prefix" 2>/dev/null && [ -e bin/git-agents ] || die "nothing to uninstall: there is no $prefix/bin/git-agents"
    case "$(bin/git-agents version 2>/dev/null || true)" in
    'git-agents version '*) ;;
    *) die "$prefix/bin/git-agents isn't git-agents; nothing was removed" ;;
    esac
    rm -rf share/doc/git-agents
    rm -f bin/update-git-agents bin/git-agents
    echo "Uninstalled git-agents from $prefix; the agent refs in your repositories stay"
}

# get <file>: a release file into $tmp, from --from or the release page
get() {
    if [ -n "$from" ]; then
        cp "$from/$1" "$tmp/"
    elif curl -fsSL --proto '=https' -o "$tmp/$1" "https://github.com/$repo/releases/download/v$version/$1" 2>/dev/null; then
        :
    elif have_gh && gh release download "v$version" --repo "$repo" --pattern "$1" --dir "$tmp" --clobber; then
        :
    else
        die "could not download $1 for $version (a private repository needs the GitHub CLI, signed in)"
    fi
}

latest_version() {
    if tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest" 2>/dev/null) &&
        [ "${tag##*/v}" != "$tag" ]; then
        echo "${tag##*/v}"
    elif have_gh && tag=$(gh release view --repo "$repo" --json tagName --jq .tagName); then
        echo "${tag#v}"
    else
        return 1
    fi
}

verify() {
    if [ "$no_verify" -eq 1 ]; then
        echo
        echo "########################################################################"
        echo "# WARNING: checksum verification is disabled.                          #"
        echo "# Nothing was checked; the download is trusted on TLS alone.           #"
        echo "########################################################################"
        echo
        return
    fi
    get SHA256SUMS
    command -v sha256sum >/dev/null || sha256sum() { shasum -a 256 "$@"; }
    (cd "$tmp" && grep "  $archive\$" SHA256SUMS | sha256sum -c - >/dev/null) ||
        die "$archive does not match SHA256SUMS; refusing to install it"
}

# write_updater <file>
write_updater() {
    printf '%s\n' \
        '#!/bin/sh' \
        '# Updates git-agents with the current install.sh, keeping the prefix.' \
        '# Extra arguments go to install.sh.' \
        'set -eu' \
        'prefix=$(cd "$(dirname "$0")/.." && pwd)' \
        "repo='$repo'" \
        'script=$(curl -fsSL --proto =https "https://raw.githubusercontent.com/$repo/master/install.sh" 2>/dev/null) ||' \
        '    script=$(gh api "repos/$repo/contents/install.sh" -H "Accept: application/vnd.github.raw") ||' \
        '    { echo "error: could not download install.sh" >&2; exit 1; }' \
        'printf "%s\n" "$script" | sh -s -- --prefix "$prefix" "$@"' \
        >"$1"
    chmod 755 "$1"
}

# Everything runs from here, on the last line: a download cut off midway
# is a syntax error, so curl | sh runs none of it.
main() {
    while [ $# -gt 0 ]; do
        case "$1" in
        --no-verify) no_verify=1 ;;
        --uninstall) uninstall=1 ;;
        --version | --prefix | --from)
            [ $# -ge 2 ] || die "$1 requires a value ($opts)"
            eval "${1#--}=\$2" && shift ;;
        *) die "unknown option $1 ($opts)" ;;
        esac
        shift
    done
    version=${version#v}

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT

    [ "$uninstall" -eq 0 ] || { remove_all; exit; }

    case "$(uname -s)" in Linux) os=linux ;; Darwin) os=macos ;; *) die "no release for $(uname -s); see README.md" ;; esac
    case "$(uname -m)" in x86_64 | amd64) arch=x86_64 ;; aarch64 | arm64) arch=aarch64 ;; *) die "no release for $(uname -m); see README.md" ;; esac

    if [ -z "$version" ]; then
        [ -z "$from" ] || die "--from needs --version"
        version=$(latest_version) || die "could not find the latest release; give --version"
    fi
    archive="git-agents-$version-$arch-$os.tar.gz"

    get "$archive"
    verify

    # Unlink first: overwriting a running binary or script in place breaks it.
    updater="$prefix/bin/update-git-agents"
    mkdir -p "$prefix" && rm -f "$prefix/bin/git-agents" "$updater"
    tar -xzf "$tmp/$archive" --strip-components=1 -C "$prefix"
    write_updater "$updater"

    echo "Installed $("$prefix/bin/git-agents" version) into $prefix"
    echo "update-git-agents updates it with the same prefix"
    case ":$PATH:" in *":$prefix/bin:"*) ;; *) echo "Add $prefix/bin to PATH; then \`git agents\` works in every repository" ;; esac
}

main "$@"
