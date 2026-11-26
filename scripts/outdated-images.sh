#!/usr/bin/env bash
# Print the ids (JSON array) of published images whose sources have changed since they were built:
# - the base image: the org.opencontainers.image.base.digest label (set by build.sh) differs from its current digest
# - for images with "php_package": the hr.maidea.php-package label differs from the package's current version
# - apt has updates for the image's packages (e.g. Debian security fixes not yet in the base image)
# - the image's Composer is older than the latest release of its line (2.2 LTS or 2.x)
# Only images with "track_upstream": true are checked.
set -eo pipefail

cd "$(dirname "$0")/.."
REPO=maidea/webserver
outdated=()
COMPOSER_VERSIONS=$(curl -fsS https://getcomposer.org/versions)
# Each base image is looked up once, with a HEAD request (not counted against Docker Hub's pull limit)
CACHE=$(mktemp -d)
trap 'rm -rf "$CACHE"' EXIT

while IFS=$'\t' read -r id tag base package; do
    labels=$(docker buildx imagetools inspect "$REPO:$tag" --format '{{json .Image}}' 2>/dev/null \
        | jq -c '(if has("config") then . else ."linux/amd64" end).config.Labels // {}' || echo '{}')
    built=$(jq -r '.["org.opencontainers.image.base.digest"] // empty' <<< "$labels")
    f="$CACHE/${base//[^A-Za-z0-9.-]/_}"
    [ -f "$f" ] || scripts/registry-digest.sh "$base" > "$f"
    current=$(cat "$f")
    if [ "$built" != "$current" ]; then
        echo "$id: base $base changed (built from ${built:-unknown}, now $current)" >&2
        outdated+=("$id")
        continue
    fi
    if [ -n "$package" ]; then
        built=$(jq -r '.["hr.maidea.php-package"] // empty' <<< "$labels")
        current="$package=$(scripts/php-package-version.sh "$package")"
        if [ "$built" != "$current" ]; then
            echo "$id: PHP package changed (built from ${built:-unknown}, now $current)" >&2
            outdated+=("$id")
            continue
        fi
    fi
    # Package updates the image's upgrade step would install now, and its Composer version (pulls the image: one counted request)
    out=$(docker run --rm --pull always --quiet --platform linux/amd64 --entrypoint sh "$REPO:$tag" -c \
        'apt-get update -qq >/dev/null && apt-get -s upgrade && { composer --version 2>/dev/null || true; }')
    docker rmi -f "$REPO:$tag" >/dev/null
    composer=$(sed -n 's/^Composer version \([^ ]*\).*/\1/p' <<< "$out")
    if [ -n "$composer" ]; then
        case "$composer" in 2.2.*) line=2.2 ;; *) line=2 ;; esac
        latest=$(jq -r --arg line "$line" '.[$line][0].version' <<< "$COMPOSER_VERSIONS")
        if [ "$composer" != "$latest" ]; then
            echo "$id: Composer $composer, latest $latest" >&2
            outdated+=("$id")
            continue
        fi
    fi
    updates=$(sed -n 's/^Inst \([^ ]*\) \[\([^]]*\)\] (\([^ ]*\).*/\1 \2 -> \3/p' <<< "$out")
    if [ -n "$updates" ]; then
        echo "$id: package updates:" >&2
        sed 's/^/    /' <<< "$updates" >&2
        outdated+=("$id")
        continue
    fi
    echo "$id: up to date" >&2
done < <(jq -r '.images[] | select(.track_upstream) | [.id, .tags[0], .base, (.php_package // "")] | @tsv' matrix.json)

if [ ${#outdated[@]} -eq 0 ]; then echo '[]'; else printf '%s\n' "${outdated[@]}" | jq -R . | jq -sc .; fi
