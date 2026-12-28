# PatternGuard Check

Shows which C# types in a pull request are out of your team's layout order, and how to fix them. Each one becomes a
warning on the pull request's changed files, and the run's summary lists them all.

You need a [PatternGuard Team](https://patternguard.tools/pricing) license. The key is checked offline and uses no seat.
Your code is not sent anywhere: the check runs on the GitHub machine.

## Set it up

1. Commit your layout. It is a file under `.patternguard/layouts/`; in Visual Studio, save the layout to the **Solution**
   scope to put it there.
2. Store your license key, the text beginning `PG1.`, as a repository or organization secret named
   `PATTERNGUARD_LICENSE_KEY`.
3. Save this as `.github/workflows/patternguard.yml`:

```yaml
name: PatternGuard
on: pull_request

permissions:
  contents: read

jobs:
  layout:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: patternguard/check-action@v1
        with:
          license-key: ${{ secrets.PATTERNGUARD_LICENSE_KEY }}
```

Only the files the pull request changes are checked, so you can start on an old codebase without fixing all of it first.
It runs on Linux and Windows. It is meant to run on macOS too, but this version hasn't been confirmed there yet.

## Options

| Input | Default | What it does |
|---|---|---|
| `license-key` | | Your Team license key. You can set the environment variable `PATTERNGUARD_LICENSE_KEY` instead. |
| `files` | `changed` | `changed` checks the C# files the pull request or push changes. `all` checks every C# file. |
| `paths` | everything | Folders or files to check, one per line, relative to `working-directory`. |
| `fail-on-problems` | `true` | `false` shows the problems but lets the step pass. |
| `check-configuration` | `false` | `true` also reports PatternGuard layout and configuration files that have a problem. |
| `check-conventions` | `false` | `true` also reports when `.patternguard/conventions.md`, the instructions for AI assistants, is out of date. |
| `solution` | | The solution file or folder, when it is not in `working-directory` or a folder above it. |
| `layouts` | | Layout files to use instead of the ones in `.patternguard/layouts`, one per line. |
| `working-directory` | `.` | The folder to run in, when you check out into a subfolder. |
| `version` | newest | The version of [PatternGuard.Cli](https://www.nuget.org/packages/PatternGuard.Cli) to use. |

| Output | What it holds |
|---|---|
| `result` | `passed`, `problems`, `skipped` or `error`. |
| `types-out-of-order` | How many types are out of layout order. |

## Good to know

- **Start gently.** With `fail-on-problems: false` the warnings appear and nothing is blocked. A missing license or
  layout still fails the step, so a broken setup doesn't look like a clean result.
- **Forks and Dependabot.** GitHub gives them no secrets, so their pull requests are skipped, with a note on the run. To
  check Dependabot's, add the key as a Dependabot secret too.
- **GitHub shows 10 warnings from a step.** The summary lists up to 200 types, and the log lists all of them.
- **Generated files** (`*.g.cs`, `*.g.i.cs` and `*.Designer.cs`) are left out.
- **Pushes and merge queues** work too. The first push of a branch and a manual run have nothing to compare with, so every
  file is checked.

## Help

[Pull requests and CI](https://patternguard.tools/docs/ci) covers Azure Pipelines and the free analyzer. For anything
else, write to support@amerilytics.com.
