#!/usr/bin/env bash
# Runs the action's scripts against real git repositories, with a stand-in for the .NET SDK and the PatternGuard tool,
# so it needs no license and no network. Usage: bash tests/run.sh
set -uo pipefail
action=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export GIT_CONFIG_GLOBAL=$root/gitconfig GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global core.autocrlf false
git config --global uploadpack.allowAnySHA1InWant true # As GitHub allows.

# --- The stand-ins -----------------------------------------------------------------------------------------------
mkdir "$root/bin"
cat > "$root/bin/dotnet" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --list-sdks ]; then [ -n "${STUB_NO_SDK:-}" ] || echo "10.0.100 [/sdk]"; exit 0; fi
if [ "$1" = --list-runtimes ]; then
  echo "Microsoft.AspNetCore.App 10.0.0 [/my dotnet/shared/Microsoft.AspNetCore.App]"
  printf '%s\r\n' "Microsoft.NETCore.App 10.0.0 [${STUB_RUNTIMES:-/my dotnet/shared/Microsoft.NETCore.App}]"
  exit 0
fi
[ -n "${STUB_INSTALL_FAILS:-}" ] && { echo "NU1101: no such package"; exit 1; }
while [ $# -gt 0 ]; do
  case $1 in --tool-path) folder=$2 ;; --version) echo "version $2" >> "$STUB_LOG" ;; esac
  shift
done
mkdir -p "$folder"; cp "$(dirname "$0")/tool" "$folder/patternguard"; chmod +x "$folder/patternguard"
STUB
# Reports every file that contains the word BAD.
cat > "$root/bin/tool" <<'STUB'
#!/usr/bin/env bash
echo "run $*" >> "$STUB_LOG"
echo "root $DOTNET_ROOT." >> "$STUB_LOG"
[ -n "${STUB_EXIT:-}" ] && { echo "error: ${STUB_MESSAGE:-failed}" >&2; exit "$STUB_EXIT"; }
command=$1; shift
case $command in
  check)
    files=() code=0
    while [ $# -gt 0 ]; do
      case $1 in --format | --solution | --layouts) shift ;; --*) ;; *) files+=("$1") ;; esac
      shift
    done
    while IFS= read -r file; do
      echo "::warning file=${file#./},line=3,col=1,title=PatternGuard PG001::The members of $(basename "$file" .cs) are not in your team's layout order. Run it."
      code=1
    done < <(grep -rl --include='*.cs' BAD "${files[@]}" | sort)
    exit $code ;;
  validate) [ -z "${STUB_VALIDATE:-}" ] && exit 0; printf '%s\n' "$STUB_VALIDATE"; exit 1 ;;
  regen-conventions) [ -z "${STUB_STALE:-}" ] && exit 0; echo "drift: out of date" >&2; exit 1 ;;
esac
STUB
chmod +x "$root/bin/dotnet" "$root/bin/tool"

# --- The repository ----------------------------------------------------------------------------------------------
# main: Old.cs (BAD), then the pull request branch, then main moves on with MainOnly.cs (BAD).
seed=$root/seed
git init -q "$seed" && cd "$seed" || exit 1
mkdir -p src/Orders docs
echo BAD > src/Old.cs; echo good > src/Fine.cs; echo BAD > src/Gone.cs; echo x > docs/readme.md
git add . && git commit -qm base
first=$(git rev-parse HEAD)
git switch -qc feature
echo BAD > "src/Orders/Refund Service.cs"; echo BAD > src/Orders/Æ.cs; echo good > src/Orders/Good.cs
echo BAD > src/View.g.cs; echo BAD > src/Form.Designer.cs; echo BAD > docs/notes.txt
git rm -q src/Gone.cs
git add . && git commit -qm feature
feature=$(git rev-parse HEAD)
git switch -q main
echo BAD > src/MainOnly.cs; git add . && git commit -qm "main moves on"
main=$(git rev-parse HEAD)
git switch -q --detach main && git merge -q --no-ff -m merge feature && merge=$(git rev-parse HEAD)
git update-ref refs/pull/1/merge "$merge"
git switch -qc docs-only main && echo y >> docs/readme.md && git commit -qam docs && docs=$(git rev-parse HEAD)
git switch -q main
url=file://$seed
case $(uname -s) in MINGW* | MSYS*) url=file:///$(cygpath -m "$seed") ;; esac

checkout() { # commit depth
  rm -rf "$root/work"
  git init -q "$root/work" && cd "$root/work" && git remote add origin "$url"
  if [ "$2" = 0 ]; then git fetch -q origin '+refs/heads/*:refs/remotes/origin/*' "$1"; else git fetch -q --depth="$2" origin "$1"; fi
  git checkout -q --detach "$1"
}

# --- Running the action --------------------------------------------------------------------------------------------
defaults() {
  unset "${!STUB_@}"
  export PATH=$root/bin:$original_path STUB_LOG=$root/stub.log
  export GITHUB_WORKSPACE=$root/work RUNNER_TEMP=$root/temp GITHUB_OUTPUT=$root/output GITHUB_STEP_SUMMARY=$root/summary
  export GITHUB_EVENT_NAME=pull_request GITHUB_SHA=$merge GITHUB_ACTOR=someone
  export PG_LICENSE_KEY=PG1.key PG_FILES=changed PG_PATHS=. PG_WORKING_DIRECTORY=. PG_SOLUTION= PG_LAYOUTS= PG_VERSION=
  export PG_CHECK_CONFIGURATION=false PG_CHECK_CONVENTIONS=false PG_FAIL_ON_PROBLEMS=true PG_BASE=$first PG_IS_FORK=false
  unset PATTERNGUARD_LICENSE_KEY PG_FILE_LIST DOTNET_ROOT
}
original_path=$PATH

value() { sed -n "s/^$1=//p" "$root/output" | tail -n 1; }

act() {
  rm -rf "$root/temp"; mkdir "$root/temp"; : > "$root/output"; : > "$root/summary"; : > "$STUB_LOG"
  log=$(
    bash "$action/scripts/plan.sh" 2>&1 || exit
    [ "$(value run)" = true ] || exit 0
    PG_FILES=$(value files) PG_FILE_LIST=$(value file-list) bash "$action/scripts/check.sh" 2>&1
  )
  status=$?
}

passed=0 failed=0
# expect <name> <exit code> <result> <types out of order>
expect() {
  if [ "$status" = "$2" ] && [ "$(value result)" = "$3" ] && [ "$(value types-out-of-order)" = "$4" ]; then
    passed=$((passed + 1)); echo "ok    $1"
  else
    failed=$((failed + 1))
    echo "FAIL  $1: exit $status (want $2), result $(value result) (want $3), types $(value types-out-of-order) (want $4)"
    printf '%s\n' "$log" | sed 's/^/      /'
  fi
}
says() { # name text [file]
  local text=$log
  [ $# -gt 2 ] && text=$(cat "$3")
  case $text in
    *"$2"*) passed=$((passed + 1)); echo "ok    $1" ;;
    *) failed=$((failed + 1)); echo "FAIL  $1: no '$2' in:"; printf '%s\n' "$text" | sed 's/^/      /' ;;
  esac
}
silent() { # name text [file]
  local text=$log
  [ $# -gt 2 ] && text=$(cat "$3")
  case $text in
    *"$2"*) failed=$((failed + 1)); echo "FAIL  $1: found '$2'" ;;
    *) passed=$((passed + 1)); echo "ok    $1" ;;
  esac
}

for depth in 1 2 0; do
  defaults; checkout "$merge" "$depth"; act
  expect "pull request, fetch-depth $depth: only the files it changes" 1 problems 2
  says "  a name with a space, depth $depth" 'file=src/Orders/Refund Service.cs'
  silent "  not a file only the target changed, depth $depth" MainOnly
done
silent "generated files are left out" 'View.g'
silent "generated designer files are left out" 'Designer'
says "the summary lists the type" '`Refund Service` in `src/Orders/Refund Service.cs:3`' "$root/summary"
silent "the summary does not repeat the whole message" 'are not in your' "$root/summary"

for depth in 1 0; do
  defaults; checkout "$feature" "$depth"; act
  expect "pull request with its own branch checked out, fetch-depth $depth" 1 problems 2
done

defaults; checkout "$merge" 1; export PG_FAIL_ON_PROBLEMS=false; act
expect "fail-on-problems: false passes and still reports" 0 problems 2
defaults; checkout "$merge" 1; export PG_PATHS=$'docs\n  src/Fine.cs  \n'; act
expect "paths limits the changed files" 0 passed ''
defaults; checkout "$merge" 1; export PG_FILES=all; act
expect "files: all checks everything" 1 problems 6
defaults; checkout "$merge" 1; export PG_FILES=all PG_PATHS=src/Orders; act
expect "files: all with paths" 1 problems 2
defaults; checkout "$merge" 1; export PG_FILES=all PG_PATHS=nowhere; act
expect "a path that does not exist fails" 2 error ''
defaults; checkout "$merge" 1; export PG_WORKING_DIRECTORY=src; act
expect "working-directory" 1 problems 2

defaults; checkout "$docs" 1; export GITHUB_EVENT_NAME=push GITHUB_SHA=$docs PG_BASE=$main; act
expect "a push that changes no C#" 0 passed ''
silent "  installs nothing" run "$STUB_LOG"
defaults; checkout "$docs" 1; export GITHUB_EVENT_NAME=push GITHUB_SHA=$docs PG_BASE=$main PG_CHECK_CONVENTIONS=true; act
expect "no C# changed, but the instructions are checked" 0 passed 0
defaults; checkout "$main" 1; export GITHUB_EVENT_NAME=push GITHUB_SHA=$main PG_BASE=$first; act
expect "a push compares with the commit before it" 1 problems 1
defaults; checkout "$main" 1; export GITHUB_EVENT_NAME=push GITHUB_SHA=$main PG_BASE=0000000000000000000000000000000000000000; act
expect "the first push of a branch checks everything" 1 problems 3
defaults; checkout "$main" 1; export GITHUB_EVENT_NAME=workflow_dispatch GITHUB_SHA=$main PG_BASE=; act
expect "a manual run checks everything" 1 problems 3
defaults; checkout "$merge" 1; export GITHUB_EVENT_NAME=merge_group PG_BASE=$main; act
expect "a merge queue compares with its base" 1 problems 2
defaults; checkout "$main" 1; export GITHUB_EVENT_NAME=pull_request_target GITHUB_SHA=$main; act
expect "pull_request_target with the target checked out is refused" 2 error ''

defaults; checkout "$merge" 1; export PG_LICENSE_KEY=; act
expect "no license key fails" 77 error ''
defaults; checkout "$merge" 1; export PG_LICENSE_KEY= PATTERNGUARD_LICENSE_KEY=PG1.key; act
expect "the key can come from the environment" 1 problems 2
defaults; checkout "$merge" 1; export PG_LICENSE_KEY= PG_IS_FORK=true; act
expect "a pull request from a fork is skipped" 0 skipped ''
says "  and says so" '::notice title=PatternGuard::The layout check was skipped'
defaults; checkout "$merge" 1; export PG_LICENSE_KEY= GITHUB_ACTOR='dependabot[bot]'; act
expect "a Dependabot pull request is skipped" 0 skipped ''
defaults; checkout "$merge" 1; export PG_LICENSE_KEY= PG_IS_FORK=true GITHUB_EVENT_NAME=push; act
expect "only pull requests are skipped" 77 error ''
defaults; checkout "$merge" 1; export STUB_EXIT=77 STUB_MESSAGE='a Team license is needed'; act
expect "a refused license fails" 77 error ''
says "  with the tool's own words" '::error title=PatternGuard::a Team license is needed'
defaults; checkout "$merge" 1; export STUB_EXIT=2 PG_FAIL_ON_PROBLEMS=false; act
expect "fail-on-problems: false does not hide a broken setup" 2 error ''

defaults; checkout "$merge" 1; export PG_VERSION=1.2.3 PG_SOLUTION='src/My App.sln' PG_LAYOUTS=$'a b.json\nc.json'; act
says "version is passed on" 'version 1.2.3' "$STUB_LOG"
says "solution and layouts are passed on" '--solution src/My App.sln --layouts a b.json --layouts c.json' "$STUB_LOG"
defaults; checkout "$merge" 1; export PG_CHECK_CONFIGURATION=true PG_PATHS=docs
export STUB_VALIDATE="$GITHUB_WORKSPACE/src/a,b.json(4,2): warning PG900: '$GITHUB_WORKSPACE/src/a,b.json' is 100% \`bad\`"$'\npatternguard : warning PGL001: [Team] odd'; act
expect "configuration problems fail" 1 problems 0
says "  with a position" '::warning file=src/a%2Cb.json,line=4,col=2,title=PatternGuard PG900::'"'src/a,b.json' is 100%25 \`bad\`"
says "  and without one" '::warning title=PatternGuard PGL001::[Team] odd'
says "  in the summary, as code" "- \`'src/a,b.json' is 100% 'bad'\`" "$root/summary"
defaults; checkout "$merge" 1; export PG_CHECK_CONVENTIONS=true PG_PATHS=docs STUB_STALE=1; act
expect "out-of-date instructions fail" 1 problems 0

defaults; checkout "$merge" 1; export PG_FILES=some; act
expect "an unknown files value is refused" 2 error ''
defaults; checkout "$merge" 1; export PG_FAIL_ON_PROBLEMS=no; act
expect "an unknown true/false value is refused" 2 error ''
defaults; checkout "$merge" 1; export STUB_NO_SDK=1; act
says "a machine without the SDK asks for it" 'needs-dotnet=true' "$root/output"
defaults; checkout "$merge" 1; act
says "the tool is told where .NET is" 'root /my dotnet.' "$STUB_LOG"
defaults; checkout "$merge" 1; export STUB_RUNTIMES='C:\Program Files\dotnet\shared\Microsoft.NETCore.App'; act
says "  on Windows too" 'root C:\Program Files\dotnet.' "$STUB_LOG"
defaults; checkout "$merge" 1; export DOTNET_ROOT=/chosen; act
says "  unless the machine already says" 'root /chosen.' "$STUB_LOG"
defaults; checkout "$merge" 1; rm -rf "$root/work/.git"; act
expect "not a git repository" 2 error ''

# More changed files than fit in one command.
cd "$seed" && git switch -qc many main && mkdir many
for i in $(seq 300); do echo BAD > "many/SomeFairlyLongFileName$i.cs"; done
git add . && git commit -qm many && many=$(git rev-parse HEAD)
defaults; checkout "$many" 1; export GITHUB_EVENT_NAME=push GITHUB_SHA=$many PG_BASE=$main; act
expect "300 changed files" 1 problems 300
says "  the summary stops at 200" 'and 100 more' "$root/summary"
runs=$(grep -c '^run' "$STUB_LOG")
if [ "$runs" -gt 1 ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL  300 files went in one command"; fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
