#!/usr/bin/env bash
# Start the offline installer build for new ESP-IDF v5.x releases.
# The build (build-installer.yml) then opens the release PR.
#
# Needs an authenticated gh. Set DRY_RUN=1 to only print what would be started.
set -euo pipefail

REPO="${GITHUB_REPOSITORY:-espressif/idf-installer}"
BUILD_WORKFLOW=build-installer.yml
RELEASES_JSON="$(dirname "$0")/../src/Resources/download/releases.json"
# Do not start builds for old releases that never got an installer.
MAX_AGE_DAYS=30
# A release PR, a build or missing documentation holding back a release for longer than this needs a person.
MAX_WAIT_DAYS=3

# ESP-IDF v6.0 and newer are installed by EIM and have no offline installer here.
releases="$(gh release list --repo espressif/esp-idf --exclude-drafts --exclude-pre-releases \
    --limit 50 --json tagName,publishedAt |
    jq -r --argjson days "$MAX_AGE_DAYS" '
        map(select(.tagName | test("^v5\\.[0-9]+(\\.[0-9]+)?$"))
            | .age = (now - (.publishedAt | fromdateiso8601)) / 86400
            | select(.age < $days))
        | sort_by(-.age)[] | "\(.tagName | ltrimstr("v")) \(.age | floor)"')"
installer_tags="$(gh release list --repo "$REPO" --limit 100 --json tagName --jq '.[].tagName')"
runs="$(gh run list --repo "$REPO" --workflow "$BUILD_WORKFLOW" --limit 100 \
    --json displayTitle,status,conclusion,startedAt,url)"

# Anyone can open a PR from a fork with such a branch name, build-installer.yml never does.
release_prs="$(gh pr list --repo "$REPO" --state open --limit 100 --json headRefName,isCrossRepository,createdAt,url \
    --jq 'map(select((.isCrossRepository | not) and (.headRefName | test("^release-.*-installer$"))))')"

# Every release PR edits the same lines of releases.json, so two open at once would conflict.
# Releases are built one at a time, so the age of the blocker matters and not the age of the waiting release.
blocker="" blocker_age=0
read -r blocker blocker_age < <(jq -r --argjson prs "$release_prs" '
    map(select(.status != "completed") | {url, since: .startedAt}) + ($prs | map({url, since: .createdAt}))
    | min_by(.since) // empty
    | "\(.url) \((now - (.since | fromdateiso8601)) / 86400 | floor)"' <<<"$runs") || true

docs_published() {
    local version="$1" file="esp-idf-en-v$1.zip" status
    # Build-Installer.ps1 bundles the PDF documentation for versions before v5.3.
    [[ "$version" =~ ^5\.[0-2](\.|$) ]] && file="esp-idf-en-v$version-esp32.pdf"
    status="$(curl --silent --head --output /dev/null --write-out '%{http_code}' --retry 3 \
        "https://docs.espressif.com/projects/esp-idf/en/v$version/esp32/$file")" || return 1
    [[ "$status" == 200 ]]
}

exit_code=0
while read -r version age; do
    [[ -n "$version" ]] || continue

    if jq -e --arg v "$version" 'any(.type == "offline" and .version == $v)' "$RELEASES_JSON" >/dev/null; then
        echo "v$version: already published"
        continue
    fi

    # The title is set by run-name in build-installer.yml.
    read -r status conclusion url < <(jq -r --arg title "Build offline installer $version" \
        'map(select(.displayTitle == $title))[0] // empty
         | "\(.status) \(if .conclusion == "" then "none" else .conclusion end) \(.url)"' <<<"$runs") || true
    if [[ -n "$url" && "$status" != completed ]]; then
        echo "v$version: build already started ($status): $url"
        continue
    fi
    if [[ -n "$url" && "$conclusion" != success ]]; then
        # Nobody is notified about an unsuccessful run started by a bot, so fail this one too.
        echo "::error::Offline installer build for v$version did not succeed ($conclusion), see README.md for how to re-run it: $url"
        exit_code=1
        continue
    fi

    # The branch name is set in build-installer.yml.
    pr="$(jq -r --arg branch "release-offline$version-installer" \
        'map(select(.headRefName == $branch))[0].url // empty' <<<"$release_prs")"
    if [[ -n "$pr" ]]; then
        echo "::notice::v$version: waiting for its release PR to be merged: $pr"
        continue
    fi

    # The installer may be downloadable already, but the web page does not list it and nothing else would report it.
    if [[ -n "$url" ]]; then
        echo "::error::Offline installer for v$version was built, but it is not in releases.json and has no open release PR, see README.md for how to create the PR again: $url"
        exit_code=1
        continue
    fi
    if grep -qxF "offline-$version" <<<"$installer_tags"; then
        echo "::error::The GitHub release offline-$version exists, but v$version is not in releases.json and has no build or open release PR. Delete that GitHub release and start $BUILD_WORKFLOW manually."
        exit_code=1
        continue
    fi

    reason="" waiting_days=0
    if [[ -n "$blocker" ]]; then
        reason="waiting for $blocker"
        # The blocker can be older than the release.
        waiting_days=$((age < blocker_age ? age : blocker_age))
    elif ! docs_published "$version"; then
        reason="waiting for its documentation on docs.espressif.com"
        waiting_days="$age"
    fi
    if [[ -n "$reason" ]]; then
        if ((waiting_days >= MAX_WAIT_DAYS)); then
            echo "::error::Offline installer for v$version is still $reason (for $waiting_days days)"
            exit_code=1
        else
            echo "::notice::v$version: $reason"
        fi
        continue
    fi

    echo "::notice::v$version: starting the offline installer build"
    if [[ -z "${DRY_RUN:-}" ]]; then
        gh workflow run "$BUILD_WORKFLOW" --repo "$REPO" \
            -f installer_type=offline -f esp_idf_version="$version"
    fi
    blocker="the v$version build" blocker_age=0
done <<<"$releases"

exit "$exit_code"
