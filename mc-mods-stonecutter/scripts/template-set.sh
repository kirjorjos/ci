#!/usr/bin/env bash

template_selection() {
  local table="$1" dir="$2" skip="$3" types="$4"
  local file rel owners
  while IFS= read -r file; do
    rel="${file#"$dir"/}"
    if jq -e --arg path "$rel" 'index($path) != null' <<<"$skip" >/dev/null; then
      printf 'drop\t%s\t%s\n' "$rel" registry
      continue
    fi

    owners=$(jq -r --arg rel "$rel" \
      'if has($rel) then (.[$rel] | join(" ")) else "any" end' <<<"$table") || return 1
    case "$owners" in
      any)
        ;;
      "")
        printf 'drop\t%s\t%s\n' "$rel" 'no type implies it'
        continue
        ;;
      *)
        if ! jq -n -e --arg owners "$owners" --argjson have "$types" \
          '$owners | split(" ") | any(. as $want | $have | index($want))' >/dev/null; then
          printf 'drop\t%s\t%s\n' "$rel" "no ${owners// / or } type"
          continue
        fi
        ;;
    esac

    printf 'keep\t%s\n' "$rel"
  done < <(find "$dir" -type f | sort)
}
