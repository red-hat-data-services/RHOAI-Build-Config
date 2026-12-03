#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=publish-fbc.sh
source "$SCRIPT_DIR/publish-fbc.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local expected=$1 actual=$2
    [[ "$expected" == "$actual" ]] || fail "expected [$expected], got [$actual]"
}

assert_eq adopt "$(pin_action_for_compare ahead 0)"
assert_eq adopt "$(pin_action_for_compare identical 0)"
assert_eq keep "$(pin_action_for_compare behind 4)"
assert_eq keep "$(pin_action_for_compare diverged 2)"
assert_eq keep "$(pin_action_for_compare ahead 1)"

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
BRANCH="$ROOT/rhoai-3.6"
mkdir -p "$BRANCH/catalog" "$BRANCH/schedule"
PINNED_IMAGE=quay.io/rhoai/odh-operator-bundle@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
TRIGGER_IMAGE=quay.io/rhoai/odh-operator-bundle@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
cat > "$BRANCH/catalog/catalog-patch.yaml" << YAML
patch:
  olm.bundle:
    - ${PINNED_IMAGE}
    # only for nudging purpose
YAML
printf '%s\n' "$TRIGGER_IMAGE" > "$BRANCH/schedule/catalog-github-trigger.txt"

bundle_git_commit() {
    case "$1" in
        "$PINNED_IMAGE") echo pinnedcommit ;;
        "$TRIGGER_IMAGE") echo triggercommit ;;
        *) echo "unexpected image $1" >&2; return 1 ;;
    esac
}
github_compare() {
    printf '%s\n' "$MOCK_COMPARE"
}

MOCK_COMPARE='{"status":"ahead","behind_by":0,"ahead_by":3}'
advance_catalog_pin_to_nightly_bundle >/tmp/pin-adopt.out
got=$(yq -e '.patch["olm.bundle"][0]' "$BRANCH/catalog/catalog-patch.yaml")
assert_eq "$TRIGGER_IMAGE" "$got"
grep -q "only for nudging purpose" "$BRANCH/catalog/catalog-patch.yaml" || fail "nudging comment was dropped"
grep -q "Advancing catalog pin" /tmp/pin-adopt.out

# A nightly bundle that does not contain the pin must leave the pin in place.
cat > "$BRANCH/catalog/catalog-patch.yaml" << YAML
patch:
  olm.bundle:
    - ${PINNED_IMAGE}
    # only for nudging purpose
YAML
MOCK_COMPARE='{"status":"behind","behind_by":5,"ahead_by":0}'
advance_catalog_pin_to_nightly_bundle >/tmp/pin-keep.out
got=$(yq -e '.patch["olm.bundle"][0]' "$BRANCH/catalog/catalog-patch.yaml")
assert_eq "$PINNED_IMAGE" "$got"
grep -q "Keeping catalog pin" /tmp/pin-keep.out

MOCK_COMPARE='{"status":"diverged","behind_by":2,"ahead_by":2}'
advance_catalog_pin_to_nightly_bundle >/tmp/pin-diverged.out
got=$(yq -e '.patch["olm.bundle"][0]' "$BRANCH/catalog/catalog-patch.yaml")
assert_eq "$PINNED_IMAGE" "$got"

printf '%s\n' "$PINNED_IMAGE" > "$BRANCH/schedule/catalog-github-trigger.txt"
advance_catalog_pin_to_nightly_bundle >/tmp/pin-same.out
grep -q "already matches" /tmp/pin-same.out

echo "ok"
