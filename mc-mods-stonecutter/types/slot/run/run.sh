#!/usr/bin/env bash
set -euo pipefail

: "${MODE:?}" "${REPO:?}" "${GH_TOKEN:?}"

script="${GITHUB_ACTION_PATH}/slot.sh"

mc="${MC:-}"
if [[ -z "$mc" && -n "${TARGET:-}" ]]; then
  mc="${TARGET%%/*}"
fi

args=()
case "$MODE" in
  event)
    args=(event)
    ;;
  reconcile)
    args=(reconcile)
    [[ -n "$mc" ]] && args+=(--mc "$mc")
    [[ "${FORCE:-false}" == "true" ]] && args+=(--force)
    ;;
  take | take-chore)
    kind=pr
    [[ "$MODE" == "take-chore" ]] && kind=chore
    args=(take --kind "$kind" --sha "${SHA:?}" --fork "${FORK:-false}" --minutes "${MINUTES:-90}")
    [[ -n "${PR:-}" ]] && args+=(--pr "$PR")
    [[ -n "${TARGET:-}" ]] && args+=(--target "$TARGET")
    [[ -n "${COMPARE:-}" ]] && args+=(--compare "$COMPARE")
    [[ -n "${HEAD_REPO:-}" ]] && args+=(--head-repo "$HEAD_REPO")
    ;;
  release)
    args=(release --sha "${SHA:?}")
    [[ -n "${PR:-}" ]] && args+=(--pr "$PR")
    [[ -n "${TARGET:-}" ]] && args+=(--target "$TARGET")
    ;;
  status)
    args=(status)
    [[ -n "$mc" ]] && args+=(--mc "$mc")
    ;;
  hold)
    args=(hold --mc "${mc:?}")
    [[ -n "${PR:-}" ]] && args+=(--pr "$PR")
    ;;
  free)
    args=(free --mc "${mc:?}")
    ;;
  *)
    echo "::error::unknown mode '$MODE'" >&2
    exit 1
    ;;
esac

bash "$script" "${args[@]}"
