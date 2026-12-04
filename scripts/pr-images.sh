#!/usr/bin/env bash
# What a pull request must build and test, as JSON (story DX.3):
#   scripts/pr-images.sh <base-sha> <head-sha>
#   {"dirs":["images/<name>",...],"stacks":["stacks/<name>",...]}
#
# Only what the change can affect:
#   - a file under images/<name>/ (any file, tests included): that image; every
#     image whose own files read its directory (images/<name>/), repeated until
#     nothing is added; and every stack that lists any of those images. An image
#     that only uses our published build of it (pinned in tools.env) is not
#     listed: a source change does not change what its test runs, and a
#     tools.env bump tests everything;
#   - a file under stacks/<name>/: that stack and the images it lists;
#   - docs/, approved/, site/, .claude/ and top-level *.md: nothing;
#   - anything else (scripts/, tools.env, Makefile, workflows, tests/, ...):
#     every image and every stack. Unknown means everything, never nothing.
# An all-zero <base> (not a pull request) lists everything. Images and stacks
# that no longer exist at <head> are left out. The publish workflow does not
# use this: it publishes what changed-images.sh lists.
set -euo pipefail
export LC_ALL=C # one sort order for sort, comm and the JSON lists

BASE=${1:?usage: pr-images.sh <base-sha> <head-sha>}
HEAD=${2:?usage: pr-images.sh <base-sha> <head-sha>}
SLUG='[a-z0-9]([a-z0-9-]*[a-z0-9])?'

json() { jq -R 'select(. != "")' | jq -cs .; }
# Directories under <top> at HEAD with a plain slug name that hold <file>.
dirs_with() { # <top> <file>
  git ls-tree -d --name-only "$HEAD" "$1/" | { grep -E "^$1/$SLUG\$" || true; } |
    while IFS= read -r d; do
      if git cat-file -e "$HEAD:$d/$2" 2>/dev/null; then echo "$d"; fi
    done
}
stack_images() { # <stack-dir>: the images it lists, as images/<name>
  git show "$HEAD:$1/images" 2>/dev/null | { grep -E "^$SLUG\$" || true; } | sed 's|^|images/|'
}

all_images=$(dirs_with images image.yaml | sort)
all_stacks=$(dirs_with stacks images | sort)

if [[ "$BASE" =~ ^0+$ ]]; then
  everything=1
else
  everything=0
  files=$(git diff --name-only "$BASE" "$HEAD")
fi

images='' stacks='' stack_imgs=''
if [ "$everything" = 0 ]; then
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [[ "$f" =~ ^images/($SLUG)/ ]]; then
      images+="images/${BASH_REMATCH[1]}"$'\n'
    elif [[ "$f" =~ ^stacks/($SLUG)/ ]]; then
      stacks+="stacks/${BASH_REMATCH[1]}"$'\n'
      stack_imgs+="$(stack_images "stacks/${BASH_REMATCH[1]}")"$'\n'
    elif [[ "$f" =~ ^(docs|approved|site|\.claude)/ || "$f" =~ ^[^/]+\.md$ ]]; then
      :
    else
      everything=1
      break
    fi
  done <<<"$files"
fi

if [ "$everything" = 1 ]; then
  jq -cn --argjson d "$(json <<<"$all_images")" --argjson s "$(json <<<"$all_stacks")" '{dirs: $d, stacks: $s}'
  exit 0
fi

# Images whose own files read the directory of one already in the set, until none is added.
images=$(sort -u <<<"$images")
while [ -n "$images" ]; do
  pattern=''
  while IFS= read -r dir; do
    [ -z "$dir" ] || pattern+="|$dir/"
  done <<<"$images"
  more=$({ git grep -l -E "${pattern#|}" "$HEAD" -- images/ || true; } | sed -E 's|^[^:]*:images/([^/]+)/.*|images/\1|' | sort -u |
    comm -23 - <(printf '%s\n' "$images"))
  [ -n "$more" ] || break
  images=$(printf '%s\n%s\n' "$images" "$more" | sort -u)
done

# Stacks that run any of those images.
for s in $all_stacks; do
  if stack_images "$s" | grep -qxF -f <(printf '%s\n' "$images"); then stacks+="$s"$'\n'; fi
done

# Only what exists at HEAD.
keep() { grep -xF -f <(printf '%s\n' "$1") || true; }
dirs=$(printf '%s\n%s\n' "$images" "$stack_imgs" | sort -u | keep "$all_images" | json)
stacks=$(printf '%s\n' "$stacks" | sort -u | keep "$all_stacks" | json)
jq -cn --argjson d "$dirs" --argjson s "$stacks" '{dirs: $d, stacks: $s}'
