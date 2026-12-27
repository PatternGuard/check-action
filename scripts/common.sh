# Shared by plan.sh and check.sh. Runs on Linux, macOS (bash 3.2) and Windows (Git Bash).

escape_data() { local s=$1; s=${s//'%'/%25}; s=${s//$'\r'/%0D}; s=${s//$'\n'/%0A}; printf '%s' "$s"; }
escape_property() { local s; s=$(escape_data "$1"); s=${s//:/%3A}; s=${s//,/%2C}; printf '%s' "$s"; }

notice() { printf '::notice title=PatternGuard::%s\n' "$(escape_data "$1")"; }
output() { printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; }

# A problem with the setup rather than the code. Always fails the step.
stop() {
  printf '::error title=PatternGuard::%s\n' "$(escape_data "$1")"
  output result error
  exit "${2:-2}"
}

require_true_or_false() {
  case $2 in true | false) ;; *) stop "$1 must be 'true' or 'false', not '$2'." ;; esac
}

enter_working_directory() {
  cd "$GITHUB_WORKSPACE" && cd "$PG_WORKING_DIRECTORY" || stop "The working-directory '$PG_WORKING_DIRECTORY' does not exist."
}

# Reads one entry per line into the array 'lines', without blank lines or surrounding spaces.
read_lines() {
  lines=()
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] && lines+=("$line")
  done <<< "$1"
}
