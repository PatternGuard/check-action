#!/usr/bin/env bash
# Installs the command-line tool and runs the checks plan.sh chose.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

export DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
# Slim containers have no ICU library, and .NET stops without it. The tool's answers do not depend on it.
export DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1

# Its own folder, so it neither uses nor replaces a copy the workflow installed. Run from outside the repository,
# whose global.json and nuget.config are about its own build.
install_tool() {
  local folder=$RUNNER_TEMP/patternguard-tool-${PG_VERSION:-newest} attempt log
  tool=$folder/patternguard
  [ -x "$tool" ] || [ -x "$tool.exe" ] && return
  log=$RUNNER_TEMP/patternguard-install.log
  for attempt in 1 2 3; do
    (cd "$RUNNER_TEMP" && dotnet tool install PatternGuard.Cli --tool-path "$folder" ${PG_VERSION:+--version "$PG_VERSION"}) > "$log" 2>&1 && break
    [ "$attempt" -lt 3 ] && sleep $((attempt * 5))
  done
  cat "$log"
  [ -x "$tool" ] || [ -x "$tool.exe" ] || stop "PatternGuard.Cli could not be installed from NuGet. The log above says why."
}

# The installed tool is its own program and looks for .NET only in the standard places, which GitHub's Macs do not use.
# Point it at the .NET that installed it.
find_dotnet() {
  [ -z "${DOTNET_ROOT:-}" ] || return
  local place='s/^Microsoft\.NETCore\.App .* \[\(.*\)[\\/]shared[\\/]Microsoft\.NETCore\.App\]$/\1/p' folder
  folder=$(cd "$RUNNER_TEMP" && dotnet --list-runtimes | tr -d '\r' | sed -n "$place" | tail -n 1)
  [ -z "$folder" ] || export DOTNET_ROOT=$folder
}

common_options=()
[ -n "$PG_SOLUTION" ] && common_options+=(--solution "$PG_SOLUTION")
layout_options=()
read_lines "$PG_LAYOUTS"
for layout in ${lines[@]+"${lines[@]}"}; do layout_options+=(--layouts "$layout"); done

errors=$RUNNER_TEMP/patternguard-errors.log
found=$RUNNER_TEMP/patternguard-found.log
: > "$found"
problems=0

# Runs the tool. 0 and 1 are answers; anything else means it could not do its work.
run_tool() {
  "$tool" "$@" > "$RUNNER_TEMP/patternguard-output.log" 2> "$errors"
  code=$?
  case $code in
    0 | 1) ;;
    *)
      cat "$RUNNER_TEMP/patternguard-output.log"
      local message
      message=$(sed 's/^error: //' "$errors")
      stop "${message:-The tool stopped with exit code $code.}" "$code"
      ;;
  esac
  cat "$errors" >&2
}

check_layout() {
  run_tool check --format github --quiet ${common_options[@]+"${common_options[@]}"} ${layout_options[@]+"${layout_options[@]}"} "$@"
  cat "$RUNNER_TEMP/patternguard-output.log"
  tr -d '\r' < "$RUNNER_TEMP/patternguard-output.log" | grep '^::warning ' >> "$found"
  [ "$code" -eq 0 ] || problems=1
}

# In batches, because Windows limits the length of a command.
check_changed_files() {
  local batch=() length=0 file
  while IFS= read -r -d '' file; do
    if [ "$length" -gt 0 ] && [ $((length + ${#file})) -gt 6000 ]; then
      check_layout "${batch[@]}"
      batch=() length=0
    fi
    batch+=("$file")
    length=$((length + ${#file} + 3))
  done < "$PG_FILE_LIST"
  [ "$length" -eq 0 ] || check_layout "${batch[@]}"
}

check_configuration() {
  run_tool validate --strict --format msbuild ${common_options[@]+"${common_options[@]}"} ${layout_options[@]+"${layout_options[@]}"}
  [ "$code" -eq 0 ] || problems=1
  local folder=$GITHUB_WORKSPACE/ windows_folder=$GITHUB_WORKSPACE\\
  local line at='^(.+)\(([0-9]+),([0-9]+)\): warning ([A-Z0-9]+): (.*)$' plain='^patternguard : warning ([A-Z0-9]+): (.*)$'
  while IFS= read -r line; do
    line=${line%$'\r'}
    # The tool names files by their full path. People, and GitHub, know them by their place in the repository.
    line=${line//"$folder"/}
    line=${line//"$windows_folder"/}
    if [[ $line =~ $at ]]; then
      configuration_problems+=("${BASH_REMATCH[5]}")
      printf '::warning file=%s,line=%s,col=%s,title=PatternGuard %s::%s\n' "$(escape_property "${BASH_REMATCH[1]//\\//}")" \
        "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "$(escape_data "${BASH_REMATCH[5]}")"
    elif [[ $line =~ $plain ]]; then
      configuration_problems+=("${BASH_REMATCH[2]}")
      printf '::warning title=PatternGuard %s::%s\n' "${BASH_REMATCH[1]}" "$(escape_data "${BASH_REMATCH[2]}")"
    elif [ -n "$line" ]; then
      printf '%s\n' "$line"
    fi
  done < "$RUNNER_TEMP/patternguard-output.log"
}

check_conventions() {
  run_tool regen-conventions --check ${common_options[@]+"${common_options[@]}"}
  if [ "$code" -eq 0 ]; then return; fi
  problems=1
  stale=1
  printf '::warning title=PatternGuard::%s\n' "The instructions for AI assistants are out of date. Run: patternguard regen-conventions"
}

unescape() { local s=$1; s=${s//%2C/,}; s=${s//%3A/:}; s=${s//%0A/ }; s=${s//%0D/ }; s=${s//%25/%}; printf '%s' "$s"; }
# Text from the repository, shown as code: a backtick would end the code and a line break the list item.
as_code() { local s=${1//\`/\'}; printf '`%s`' "${s//$'\n'/ }"; }

write_summary() {
  local shown=0 line where='file=([^,]*),line=([0-9]+)' type='^The members of (.+) are not in ' text
  {
    echo '### PatternGuard'
    echo
    if [ "$problems" -eq 0 ]; then
      echo 'No problems found.'
      return
    fi
    if [ "$count" -gt 0 ]; then
      [ "$count" -eq 1 ] && echo '**1 type is out of layout order.**' || echo "**$count types are out of layout order.**"
      echo 'Run **Organize Code** in Visual Studio, or `patternguard organize` on the file.'
      echo
      while IFS= read -r line; do
        [ "$shown" -lt 200 ] || break
        shown=$((shown + 1))
        text=$(unescape "${line#*::*::}")
        [[ $text =~ $type ]] && text=${BASH_REMATCH[1]}
        [[ $line =~ $where ]] && echo "- $(as_code "$text") in $(as_code "$(unescape "${BASH_REMATCH[1]}"):${BASH_REMATCH[2]}")"
      done < "$found"
      [ "$count" -gt "$shown" ] && echo "- and $((count - shown)) more, listed in the log"
      echo
    fi
    if [ ${#configuration_problems[@]} -gt 0 ]; then
      echo '**PatternGuard configuration files with problems:**'
      echo
      for text in "${configuration_problems[@]}"; do echo "- $(as_code "$text")"; done
      echo
    fi
    [ "$stale" -eq 0 ] || echo '**The instructions for AI assistants are out of date.** Run `patternguard regen-conventions`.'
  } >> "$GITHUB_STEP_SUMMARY"
}

install_tool
find_dotnet
enter_working_directory
configuration_problems=()
stale=0

if [ "$PG_FILES" = all ]; then
  read_lines "$PG_PATHS"
  [ ${#lines[@]} -gt 0 ] || lines=(.)
  for path in "${lines[@]}"; do [ -e "$path" ] || stop "The path '$path' does not exist."; done
  check_layout "${lines[@]}"
else
  check_changed_files
fi
[ "$PG_CHECK_CONFIGURATION" = true ] && check_configuration
[ "$PG_CHECK_CONVENTIONS" = true ] && check_conventions

count=$(grep -c . "$found")
write_summary
output types-out-of-order "$count"

if [ "$problems" -eq 0 ]; then
  output result passed
  echo 'PatternGuard found no problems.'
  exit 0
fi
output result problems
echo "PatternGuard: $count out of layout order. Every problem is listed above; GitHub shows the first 10 as annotations."
[ "$PG_FAIL_ON_PROBLEMS" = true ] && exit 1
exit 0
