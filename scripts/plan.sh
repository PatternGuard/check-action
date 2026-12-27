#!/usr/bin/env bash
# Decides what to check, before anything is installed.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require_true_or_false check-configuration "$PG_CHECK_CONFIGURATION"
require_true_or_false check-conventions "$PG_CHECK_CONVENTIONS"
require_true_or_false fail-on-problems "$PG_FAIL_ON_PROBLEMS"
case $PG_FILES in changed | all) ;; *) stop "files must be 'changed' or 'all', not '$PG_FILES'." ;; esac

if [ -z "${PG_LICENSE_KEY:-${PATTERNGUARD_LICENSE_KEY:-}}" ]; then
  # GitHub gives no secrets to a pull request from a fork or from Dependabot. Its author cannot fix that.
  if [ "$GITHUB_EVENT_NAME" = pull_request ] && { [ "$PG_IS_FORK" = true ] || [ "$GITHUB_ACTOR" = 'dependabot[bot]' ]; }; then
    notice "The layout check was skipped: GitHub does not give the license key to pull requests from forks or from Dependabot."
    output result skipped
    output run false
    exit 0
  fi
  stop "No license key. Store your PatternGuard Team key as a secret named PATTERNGUARD_LICENSE_KEY, and pass it to this action as license-key: \${{ secrets.PATTERNGUARD_LICENSE_KEY }}" 77
fi

enter_working_directory

# A container job runs as a user who does not own the checkout, which git refuses to read by default.
repo_git() { git -c safe.directory='*' "$@"; }
have() { repo_git cat-file -e "$1^{commit}" 2> /dev/null; }
fetch_commit() { have "$1" || repo_git fetch --quiet --no-tags --depth=1 origin "$1"; }

# Sets 'base' to the commit to compare with. Leaves it empty when there is none, so everything is checked.
find_base() {
  base=
  repo_git rev-parse --git-dir > /dev/null 2>&1 ||
    stop "This folder is not a git repository. Add actions/checkout before this action, or set files: all."
  local head
  head=$(repo_git rev-parse HEAD) || stop "The repository has no commits."

  case $GITHUB_EVENT_NAME in
    pull_request)
      if [ "$head" = "$GITHUB_SHA" ]; then
        # GitHub checks out the pull request merged into its target. The first parent is the target, so comparing
        # with it gives exactly what the pull request changes. The raw commit names it even in a shallow checkout.
        local parents
        parents=$(repo_git cat-file -p "$head" | sed -n '/^$/q; s/^parent //p')
        if [ "$(printf '%s\n' "$parents" | grep -c .)" -eq 2 ]; then
          base=$(printf '%s\n' "$parents" | head -n 1)
          fetch_commit "$base" || stop "Could not read the target branch. Set fetch-depth: 2 on actions/checkout."
          return
        fi
      fi
      base_from_history "$head"
      ;;
    pull_request_target)
      [ "$head" = "$GITHUB_SHA" ] &&
        stop "On pull_request_target, actions/checkout gets the target branch, not the pull request. Use on: pull_request."
      base_from_history "$head"
      ;;
    *)
      case $PG_BASE in
        '' | *[!0]*) ;;
        *) PG_BASE= ;; # All zeros: a new branch.
      esac
      if [ -n "$PG_BASE" ] && fetch_commit "$PG_BASE"; then base=$PG_BASE; fi
      ;;
  esac
}

# The pull request's own branch is checked out, so the comparison starts where it left the target.
base_from_history() {
  if [ "$(repo_git rev-parse --is-shallow-repository)" = true ]; then
    repo_git fetch --quiet --no-tags --unshallow origin || stop "Could not read the history. Set fetch-depth: 0 on actions/checkout."
  fi
  have "$PG_BASE" || repo_git fetch --quiet --no-tags origin "$PG_BASE" ||
    stop "Could not read the target branch. Set fetch-depth: 0 on actions/checkout."
  base=$(repo_git merge-base "$PG_BASE" "$1") || stop "The pull request and its target share no history."
}

if [ "$PG_FILES" = changed ]; then
  find_base
  if [ -z "$base" ]; then
    notice "There is no earlier commit to compare with, so every C# file is checked."
    PG_FILES=all
  fi
fi

run=true
if [ "$PG_FILES" = changed ]; then
  read_lines "$PG_PATHS"
  [ ${#lines[@]} -gt 0 ] || lines=(.)
  list=$RUNNER_TEMP/patternguard-files-$RANDOM$RANDOM
  all=$list.all
  GIT_LITERAL_PATHSPECS=1 repo_git diff -z --name-only --diff-filter=ACMR --relative --no-ext-diff "$base" HEAD -- "${lines[@]}" > "$all" ||
    stop "git could not list the changed files."

  count=0
  : > "$list"
  while IFS= read -r -d '' file; do
    # The same generated files the tool leaves out when it is given a folder.
    case $(printf '%s' "$file" | tr '[:upper:]' '[:lower:]') in
      *.g.cs | *.g.i.cs | *.designer.cs) continue ;;
      *.cs) ;;
      *) continue ;;
    esac
    printf './%s\0' "$file" >> "$list"
    count=$((count + 1))
  done < "$all"
  output file-list "$list"
  echo "C# files changed: $count"

  if [ "$count" -eq 0 ] && [ "$PG_CHECK_CONFIGURATION" = false ] && [ "$PG_CHECK_CONVENTIONS" = false ]; then
    echo "Nothing to check."
    output result passed
    run=false
  fi
fi

output files "$PG_FILES"
output run "$run"

# Asked from outside the repository, whose global.json can name an SDK that is not installed.
sdks=$(cd "$RUNNER_TEMP" && dotnet --list-sdks 2> /dev/null)
if grep -Eq '^([89]|[1-9][0-9]+)\.' <<< "$sdks"; then
  output needs-dotnet false
else
  output needs-dotnet true
fi
