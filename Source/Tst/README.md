# Tests folder

This document covers **local `dotnet test`** workflows (standard vs Explicit) and **Linux Docker** runs.

Unless noted otherwise, run commands from the **`Source`** directory (the folder that contains `KZDev.PerfUtils.slnx`). The solution uses **artifacts output** (`UseArtifactsOutput`); test build outputs live under **`artifacts/bin/<ProjectName>/release_net*`** at the repository root, not under each project’s `bin` folder.

---

## Local: standard full suite (Release)

Restores, builds, and runs **non-Explicit** tests with the defaults wired in `Directory.Build.props` / `Directory.Build.targets` (`xunit.runner.json`, `KZDev.PerfUtils.tests.runsettings`).

**PowerShell or cmd (from `Source`):**

```cmd
dotnet restore KZDev.PerfUtils.slnx
dotnet build KZDev.PerfUtils.slnx -c Release
dotnet test KZDev.PerfUtils.slnx -c Release --no-build
```

**bash (from `Source`):**

```bash
dotnet restore KZDev.PerfUtils.slnx
dotnet build KZDev.PerfUtils.slnx -c Release
dotnet test KZDev.PerfUtils.slnx -c Release --no-build
```

`[Fact(Explicit = true)]` tests are **skipped** in this default configuration.

---

## Local: Explicit-only run (serialized xUnit)

Explicit stress tests are marked with **`[Trait(TestMode, Explicit)]`** (see `KZDev.PerfUtils.TestBase/TestConstants.cs`: trait name **`TestMode`**, value **`Explicit`**). Prefer **trait-based** selection so shared test sources are not tied to fragile method-name lists.

This repository’s `dotnet test` path uses **VSTest** (not Microsoft Testing Platform by default). Use a VSTest **`--filter`** for the trait, and pass **xUnit RunSettings** after `--` so explicit tests **execute** and xUnit runs **single-threaded** with **no assembly/collection parallelism** (same values as `Tst/xunit.runner.explicit.json`).

**One-shot command (from `Source`, after a Release build):**

```cmd
dotnet test KZDev.PerfUtils.slnx -c Release --no-build --filter "TestMode=Explicit" -- xUnit.Explicit=only xUnit.MaxParallelThreads=1 xUnit.ParallelizeAssembly=false xUnit.ParallelizeTestCollections=false
```

**bash** (keep the filter expression in quotes so the shell does not treat `=` specially):

```bash
dotnet test KZDev.PerfUtils.slnx -c Release --no-build --filter "TestMode=Explicit" -- xUnit.Explicit=only xUnit.MaxParallelThreads=1 xUnit.ParallelizeAssembly=false xUnit.ParallelizeTestCollections=false
```

**Notes:**

- Do **not** pass xUnit query filters such as `--filter-query /[TestMode=Explicit]` after `--` with this VSTest setup; the leading `/` is treated like a runsettings token and triggers **“invalid token”** errors. Prefer the `--filter` + `xUnit.*` form above.
- **CI parity (optional):** To match the workflow that copies `Tst/xunit.runner.explicit.json` over each test output `xunit.runner.json`, run a **Release** `dotnet build` first, then copy that file onto every `artifacts/bin/*/release_net*/xunit.runner.json` under the repo root, then run the same `dotnet test` line **including** `--filter "TestMode=Explicit"` and `-- xUnit.Explicit=only` (the copy adjusts parallelism; the filter + `Explicit=only` still selects and runs explicit tests).

**Optional stricter host parallelism:** To cap VSTest process parallelism as well, copy `KZDev.PerfUtils.tests.runsettings` to a local file, set `<MaxCpuCount>1</MaxCpuCount>` under `<RunConfiguration>`, and add `dotnet test ... --settings path\to\your.runsettings`. Session timeout and other settings can stay aligned with the checked-in runsettings.

---

## Trait convention for new Explicit tests

Add **`[Trait(TestConstants.TestTrait.TestMode, TestConstants.TestMode.Explicit)]`** (or the string literals **`TestMode`** / **`Explicit`**) alongside **`[Fact(Explicit = true)]`** so Explicit-only runs remain discovery-based across assemblies that share source files.

---

## Maintainers: branch protection (Build / Test)

Configure GitHub **branch protection** status checks to match how the workflow gates merges:

- **`main`:** Require **`test-standard`** and **`test-explicit`** from the **Build / Test** workflow so both jobs must pass before merge.
- **`dev`:** Require **`test-standard`** only. **`test-explicit`** is informational on `dev` (workflow uses `continue-on-error` for pushes to `dev` and for pull requests whose base branch is not `main`).

Fork pull requests need repository settings that allow GitHub Actions to run from forks if you want CI for external contributors.

---

## Linux: Docker-based test run

The supported Linux container path is the pair of entry-point scripts in `Source/`: `linuxtest.ps1` on Windows, and `linuxtest.sh` on Linux or WSL. The scripts derive the container SDK line from the repository, run the setup guards, build the image `perfutils-linux-tests`, run tests, and write results under the repository-root `TestResults/linux/` folder by default. This tooling is local only. CI does not run these scripts or the drift check, and `.github/workflows/ci.yml` is independent of this path.

Commands in this section run from the **`Source`** directory. Paths used by the scripts themselves resolve from the script location. A relative `-ResultsDir` / `--results-dir` is resolved against the caller's current directory, which is why the examples below start from `Source/`.

### What this path does

`unit` (the default mode) runs the standard, non-Explicit test suite inside a Linux container on every test target framework (`net10.0`, `net9.0`, and `net8.0` today). `all` runs that suite and then the Explicit stress tests. `check` verifies setup without building. `clean` removes the tagged image and, when asked, the NuGet cache volume.

The scripts derive the SDK major.minor line from the highest modern target framework declared anywhere under `Source/` (`Directory.Build.props`, `Directory.Build.targets`, and `*.csproj`, including `Dev`). Today that highest value is `net10.0`, so the SDK line is `10.0`. Runtime channels come from the unique modern test TFMs under `Source/Tst`, minus the SDK line. Today `Source/Tst/Directory.Build.props` is `net10.0;net9.0;net8.0`, so the channels are `8.0,9.0`. The Dockerfile requires `SDK_VERSION` and has no default. The scripts always pass both `SDK_VERSION` and `RUNTIME_CHANNELS`. A host .NET SDK is not required for this path, because the scripts read TFM files as text and the tests run inside the image.

### Prerequisites

- Docker Desktop on Windows, using **Linux containers**. The WSL 2 backend is the expected Windows setup.
- Docker Engine on Linux, or Docker reachable from WSL with Linux containers. Git Bash/MSYS is not a supported host for `linuxtest.sh` runs.
- Give Docker Desktop enough CPU and memory for a .NET SDK image build and a full unit run. Optional Docker `--memory` / `--cpus` limits are not part of this tooling.
- `docker` on `PATH`, and the daemon running. The scripts do not start Docker.
- A checkout of this repository.
- Windows: Windows PowerShell 5.1 or PowerShell 7+. If `.\linuxtest.ps1` is blocked by ExecutionPolicy, run it for that invocation with `powershell -ExecutionPolicy Bypass -File .\linuxtest.ps1` or `pwsh -File .\linuxtest.ps1`. A permanent machine-wide policy change is not required.
- Linux/WSL: `./linuxtest.sh` or `bash ./linuxtest.sh`. The file is executable in the repository (`100755`) and stored with LF endings (`*.sh text eol=lf` in `.gitattributes`).
- The reader does not choose an SDK version for the supported path. The scripts derive it.

WSL must be able to reach Docker. If WSL reports that Docker integration is not active, enable Docker Desktop WSL integration for that distro, or run from a Linux host with Docker.

### Getting started (zero to a passing `unit` run)

1. Install and start Docker as described in Prerequisites. Confirm that Docker is using Linux containers.
2. Open a shell in `Source/`.
3. Run the recommended first command, `check`. It does not build the image and does not create `TestResults/linux/`.

   PowerShell:

   ```powershell
   .\linuxtest.ps1 check
   ```

   bash (Linux or WSL):

   ```bash
   ./linuxtest.sh check
   ```

   On a healthy tree, `check` reports highest TFM `net10.0`, SDK line `10.0`, `global.json` consistent, Docker Linux mode OK, then `linuxtest: PASS (check)` and exit code `0`.

4. Run the standard suite:

   PowerShell:

   ```powershell
   .\linuxtest.ps1
   ```

   or:

   ```powershell
   .\linuxtest.ps1 unit
   ```

   bash (Linux or WSL):

   ```bash
   ./linuxtest.sh
   ```

   or:

   ```bash
   ./linuxtest.sh unit
   ```

5. A successful run builds the image with the derived SDK line, asserts the expected SDK and runtimes inside the image, runs the standard tests on `net10.0`, `net9.0`, and `net8.0`, leaves Explicit tests unexecuted, writes xUnit XML under `TestResults/linux/`, prints `linuxtest: PASS (unit) - results: ...`, and exits `0`.
6. Results appear in the repository-root `TestResults/linux/` folder. The script creates that folder, including missing parents. Do not create it by hand first.
7. For anything beyond the first passing `unit` run, see Modes, Options, Results, ownership, and coverage, Exit codes and summary lines, and Teardown.
8. Print the in-script usage text with `-Help` / `-h` / `--help` on PowerShell, or `-h` / `--help` on bash. Help exits `0`.

### Modes

Mode is positional, defaults to `unit`, and is case-insensitive. PowerShell and bash expose the same modes.

| Mode | What it does |
|---|---|
| `unit` | Runs the standard suite. Explicit tests are never run. One build and one in-image assertion run per invocation. `docker build` always runs, with no `--pull` and no `--no-cache`. |
| `all` | Uses the same prepare sequence, then the unit segment, then the five CI Explicit projects, serialized, one container each. Expect a long run. |
| `check` | Verifies layout, derivation, `global.json` drift, Docker preflight, and the results directory. It never builds, never runs tests, and never creates the results directory. |
| `clean` | Removes the tagged image `perfutils-linux-tests`. It needs only Docker preflight, so a drifted repository can still be cleaned. |

**`check`** prints aligned labels: Source root, Highest TFM, SDK line, Test TFMs, Runtime channels, Ignored TFMs, global.json SDK, Docker build args, Docker, Results directory. Warnings print before the summary and never change the exit code. Success is `linuxtest: PASS (check)`. Failure is `linuxtest: FAIL (check) - <n> problem(s)` with exit `2`. `check` uses `-ResultsDir` / `--results-dir` for the results-directory preflight only. It accepts and ignores the filter, coverage, and volume options. It warns when the resolved results directory is inside `Source/` and no path segment below `Source/` is a name `Source/.dockerignore` excludes.

**`unit`** runs layout, derivation, drift, Docker preflight, and results-directory preflight; creates the results directory if missing; builds with the derived `SDK_VERSION` and `RUNTIME_CHANNELS`; asserts the image; then runs the script-owned unit command (Release, all test TFMs unless `-Tfm` / `--tfm` is set, Explicit tests excluded). The image default `CMD` remains the manual-run definition of the unfiltered, coverage-off standard suite. Success is `linuxtest: PASS (unit) - results: <abs path> (<n> result file(s))`. Failure is `linuxtest: FAIL (unit) - <reason>`, with ` - results: <abs path>` appended once the results directory was reached.

The unfiltered, coverage-off start line is:

```text
linuxtest: running unit tests in the container (Release, all test TFMs, Explicit tests excluded) ...
```

A filtered start line names the TFM or `all test TFMs` and, when present, `filter: <expr>`. Coverage-on adds `coverage: Cobertura`.

**`all`** runs these segments in order, and every segment runs even when an earlier one fails:

1. the unit segment
2. `KZDev.PerfUtils.Memory.Heap.Sequential.UnitTests`
3. `KZDev.PerfUtils.Memory.Heap.UnitTests`
4. `KZDev.PerfUtils.Memory.Native.UnitTests`
5. `KZDev.PerfUtils.Memory.Fixed.UnitTests`
6. `KZDev.PerfUtils.Memory.UnitTests`

Each Explicit project runs in its own container through `bash /app/linuxtest-explicit.sh <ProjectName>`, using `--filter "TestMode=Explicit"` plus the serialized xUnit settings that match CI. The helper overlays `Tst/xunit.runner.explicit.json` onto built `xunit.runner.json` files inside that container. Explicit results go under `<results>/explicit/`. The run prints per-segment start and end lines, a `linuxtest: segment results:` table, and one aggregate summary.

One measured PowerShell 7 unfiltered `all` took about 3 hours 19 minutes and executed 66 Explicit tests. CI allows up to 120 minutes for its Explicit job. Local `all` is expected to be long. Let it finish. Use filters when a narrower run is intended.

Unfiltered Explicit evidence: a segment with no executed Explicit test is an error, not a pass (`explicit runner could not run or could not show executed tests (docker run exit code <n>)`, including helper exit `126`). A filtered Explicit project that matches no test and still writes its result files is a successful segment. A filtered non-zero exit recognized as a no-match is also success.

`all` success:

```text
linuxtest: PASS (all) - results: <abs path> (unit: <n> result file(s); explicit: <p> project(s), <m> result file(s) in <abs path>/explicit)
```

`all` failure with tests only:

```text
linuxtest: FAIL (all) - tests failed in <k> of 6 segment(s): <names> - results: <abs path>
```

`all` failure with any `ERROR`:

```text
linuxtest: FAIL (all) - <e> of 6 segment(s) could not be tested: <names>
```

When any segment also failed, that line also includes `; tests failed in <k>: <names>`, then ` - results: <abs path>`. A pre-loop `all` failure uses the same `FAIL (all) - <reason>` shape as `unit`. Aggregate exit is `2` if any segment is `ERROR`, else `1` if any is `FAIL`, else `0`.

`all` preflights each listed project's `Tst/<Project>/<Project>.csproj`, `Tst/xunit.runner.explicit.json`, and `linuxtest-explicit.sh` before the build. A missing file fails with `explicit project check failed`.

**`clean`** lists containers whose ancestor is `perfutils-linux-tests`. If any exist, running or stopped, it prints their IDs and `docker rm -f` commands, removes nothing, and exits `2` with reason `leftover container(s) use the image (<n>)`. It never stops or removes containers itself, and it never deletes host results. An absent image is success. Otherwise it runs `docker rmi perfutils-linux-tests`.

Without the volume flag, success is one of:

```text
linuxtest: PASS (clean) - image 'perfutils-linux-tests' removed
linuxtest: PASS (clean) - image 'perfutils-linux-tests' not found; nothing to remove
```

### Options

PowerShell and bash expose the same options, with platform spellings. After the delivered coverage work, every option below is implemented. Usage errors print `linuxtest: error: ...` plus usage on stderr and exit `2`.

| Meaning | PowerShell | bash |
|---|---|---|
| Results folder | `-ResultsDir <path>` | `--results-dir <path>` |
| TFM filter | `-Tfm <tfm>` | `--tfm <tfm>` |
| Test filter | `-TestFilter <expr>` | `--test-filter <expr>` |
| Coverage | `-Coverage` | `--coverage` |
| Remove NuGet volume | `-RemoveNugetVolume` | `--remove-nuget-volume` |
| Help | `-Help`, `-h`, `--help` | `-h`, `--help` |

| Option | `unit` | `all` | `clean` | `check` |
|---|---|---|---|---|
| Results dir | Active. Default `<repo-root>/TestResults/linux/`. | Active. Same default. | Accepted and ignored. | Used for the results-directory preflight. Does not create the directory. |
| `-Tfm` / `--tfm` | Limits the unit run to one derived test TFM. | Applies `--framework` to the unit segment and every Explicit project. | Usage error, exit `2`. | Accepted and ignored. |
| `-TestFilter` / `--test-filter` | Passed through to `--filter`. Explicit tests stay excluded. | Unit segment uses the expression as `--filter`. Explicit projects combine it as `(TestMode=Explicit)&(<expression>)`. | Usage error, exit `2`. | Accepted and ignored. |
| `-Coverage` / `--coverage` | Collects Cobertura for the unit run. Default off. | Collects Cobertura for the unit segment only. Explicit runs stay coverage-off. | Usage error, exit `2`. | Accepted and ignored. |
| `-RemoveNugetVolume` / `--remove-nuget-volume` | Usage error, exit `2`. | Usage error, exit `2`. | Also removes volume `perfutils-linux-nuget`. A missing volume is success. | Accepted and ignored. |

Wrong-mode use prints `linuxtest: error: option '<spelling>' cannot be used with '<mode>'.` plus usage, exits `2`, and does no guard or Docker work.

`-Tfm` / `--tfm` accepts one derived test TFM of shape `net<major>.<minor>`, case-insensitive, with no platform suffix. The value is normalized by numeric major and minor (`net08.0` becomes `net8.0`). A malformed value exits `2` with reason `invalid target framework filter '<value>'`. A well-formed value that is not a derived test TFM exits `2` with reason `unknown test target framework '<value>'`. Empty or whitespace-only values are parser errors (`requires a non-empty value`), exit `2`. A flag given a value is a parser error (`does not take a value`), exit `2`. `-Tfm` and `-TestFilter` may be combined. Coverage may be combined with `-Tfm`, `-TestFilter`, and the results-dir option on `unit` and `all`.

`-Tfm` is a test-time restriction. Derivation, SDK line, runtime channels, restore, build, and the in-image assertion stay independent of it, so a TFM filter does not skip lower-runtime install or the assertion.

### Results, ownership, and coverage

`unit` and `all` create the resolved results directory, including missing parents. The default location is `<repo-root>/TestResults/linux/`, which `.gitignore` already ignores through `[Tt]est[Rr]esult*/`. Unit XML is `*.results.xml` directly in the results directory, named `{assembly}.{framework}.results.xml`. Explicit XML is written under `<results>/explicit/`.

The results directory is never fully cleared. Stale `*.results.xml` files can remain and can satisfy the "at least one result file" check. Coverage-on runs remove prior Cobertura artifacts only. Each Explicit project removes only that project's stale `<Project>.*.results.xml` files in `explicit/`.

The results path must not contain `,` or `"`, because the path is used in a Docker `--mount` value. A results directory inside `Source/` whose path segments below `Source/` do not match a `.dockerignore` excluded name produces a warning only, on `check`, `unit`, and `all`. Use the default location or a path outside `Source/` for a custom directory.

Windows Docker Desktop leaves result, `explicit/`, and Cobertura files owned by the current user and usable without an extra step. Linux/WSL applies `linuxtest-chown.sh` after each unit and Explicit test container, including after a failed container, so the invoking user can read and delete the tree without `sudo`. Test containers stay root so `/nuget` stays writable. `/nuget` stays mounted, writable, and root-owned. Do not `chown` or `sudo` after a successful Linux/WSL run.

If ownership fails after an otherwise passing segment, the reason is `could not set results ownership` (exit `2` on `unit`; `all` aggregation otherwise). If the segment already failed or errored, the original status is kept and `linuxtest: warning: could not set results ownership` is printed.

Coverage is off by default. When `-Coverage` / `--coverage` is on, the script collects Cobertura XML only, using the existing `coverlet.collector`. It does not produce HTML. Output is GUID folders under the results tree, each containing `coverage.cobertura.xml`. Unit `*.results.xml` stay directly in the results directory. Explicit evidence stays under `explicit/`. Coverage applies to `unit` and the `all` unit segment. Explicit stress runs stay coverage-off. A successful coverage-on unit with no Cobertura file fails with `no coverage files were produced`. PASS/FAIL summary strings stay unchanged when coverage is on. The unit start line names `coverage: Cobertura`. A coverage-on test failure stays exit `1`. A manual `docker run` stays coverage-off because coverage attaches to the script-owned unit command, not to the image `CMD`.

### Exit codes and summary lines

| Code | Meaning |
|---|---|
| `0` | Pass. Help also exits `0`. |
| `1` | Test verdict only. `unit`: the test container ran and returned a non-Docker-reserved non-zero code. `all`: at least one segment `FAIL` and no segment `ERROR`. A coverage-on test failure stays exit `1` / segment `FAIL`. A failing unit test prints a FAIL line, exits `1`, and leaves the failing test name visible in the command output. |
| `2` | Nothing was tested, or a run-mode outcome that is not a test verdict. This code is not "drift only". A failed build is `2`, not `1`. Usage errors exit `2`, never `1`. |

Exit `2` includes: a guard, usage, or environment problem; a wired option used with the wrong mode; an invalid or unknown `-Tfm`; a results directory that cannot be created; image build failure; in-image assertion failure; a container that could not start or run (Docker codes 125-127); no result files produced; `no coverage files were produced` after a successful coverage-on unit segment; `could not set results ownership` after an otherwise passing segment; a `clean` failure; and an `all` segment that could not be tested.

Reason strings are identical in both scripts. Troubleshooting-oriented reasons include `layout check failed`, `no target frameworks found`, `no test target frameworks found`, `global.json check failed`, `Docker preflight failed`, `results directory check failed`, `could not create the results directory`, `explicit project check failed`, `invalid target framework filter '<value>'`, `unknown test target framework '<value>'`, `image build failed (docker build exit code <n>)`, `image assertion failed`, `container could not run the test command (docker run exit code <n>)`, `tests failed (container exit code <n>)` (exit `1`), `no test result files were produced`, `no coverage files were produced`, `could not set results ownership`, `explicit runner could not run or could not show executed tests (docker run exit code <n>)`, `leftover container(s) use the image (<n>)`, `could not remove the image (docker rmi exit code <n>)`, and `could not remove the NuGet volume (docker volume rm exit code <n>)`.

Drift failure names the highest TFM, where it is declared, the required SDK line, the actual `global.json` version, and what to update: `Update sdk.version in Source/global.json to a <line>.x SDK, or correct the TargetFrameworks declaration.` `global.json` must stay on the same major.minor line as the highest TFM. A higher or a lower line both fail. Patch may float within the line.

### Filters and `all` filter interaction

Limit a unit run to one framework:

PowerShell:

```powershell
.\linuxtest.ps1 unit -Tfm net8.0
```

bash:

```bash
./linuxtest.sh unit --tfm net8.0
```

Restrict tests with a `--filter` expression. Quote the expression in bash examples.

PowerShell:

```powershell
.\linuxtest.ps1 unit -TestFilter "FullyQualifiedName~MemoryStreamSlim"
```

bash:

```bash
./linuxtest.sh unit --test-filter "FullyQualifiedName~MemoryStreamSlim"
```

On `all`, `-Tfm` / `--tfm` applies `--framework` to the unit segment and every Explicit project. The unit segment uses a supplied test filter as `--filter`. Explicit projects keep `TestMode=Explicit` and combine a supplied expression as `(TestMode=Explicit)&(<expression>)`. Filtered Explicit no-match is success when the helper treats it as success.

Filters may be combined with each other and with coverage:

PowerShell:

```powershell
.\linuxtest.ps1 all -Tfm net8.0 -TestFilter "FullyQualifiedName~Heap" -Coverage
```

bash:

```bash
./linuxtest.sh all --tfm net8.0 --test-filter "FullyQualifiedName~Heap" --coverage
```

### Cache and rebuilds

Restore inputs are copied with `COPY --parents` before `dotnet restore`. Remaining source is copied afterward, so a source-only edit reuses the restore layer. Unit and Explicit test containers mount the named volume `perfutils-linux-nuget` at `/nuget` with `NUGET_PACKAGES=/nuget`. Docker creates that volume implicitly on first mount. Package downloads persist across `--rm` containers.

Full-suite wall time is dominated by test execution, so cache reuse shows up as a cached restore rather than as a large drop in elapsed time.

Host script edits do not invalidate image layers while `linuxtest.ps1` and `linuxtest.sh` stay excluded from the image by exact name. The next `unit` or `all` still runs `docker build`, which can reuse cache. Helper scripts `linuxtest-assert.sh`, `linuxtest-explicit.sh`, and `linuxtest-chown.sh` remain in the image. Helper script edits still rebuild the source-copy layer; restore stays cached if restore inputs are unchanged. `Docs/` and `Notes/` stay in the Docker context. Host `artifacts/` already sits outside the `Source/` build context.

The in-image assertion reports `Image SDK` and `Image runtimes`. It receives the expected SDK line and runtime channels from the script at run time.

### Teardown

Remove the tagged image:

PowerShell:

```powershell
.\linuxtest.ps1 clean
```

bash:

```bash
./linuxtest.sh clean
```

Also remove the NuGet volume:

PowerShell:

```powershell
.\linuxtest.ps1 clean -RemoveNugetVolume
```

bash:

```bash
./linuxtest.sh clean --remove-nuget-volume
```

With the volume flag, the volume is removed after the image step. A missing volume is success. Image-removal failure exits `2` and does not remove the volume. Success names both outcomes, for example `... PASS (clean) - <image outcome>; NuGet volume 'perfutils-linux-nuget' removed` or `... NuGet volume 'perfutils-linux-nuget' not found; nothing to remove`. Volume-removal failure is `could not remove the NuGet volume (docker volume rm exit code <n>)`, exit `2`.

`clean` removes only the tagged image. Without the volume flag it leaves `perfutils-linux-nuget` in place. It also leaves dangling images from earlier rebuilds, the BuildKit cache, base images, and host results. Containers started by the scripts use `--rm`, so a completed run should not leave containers behind. An interrupted run may leave containers; `clean` then refuses until those containers are removed with the printed `docker rm -f` commands. `clean` can be used after a drift failure, because it does not run the drift check.

### Troubleshooting

| Symptom | What it means | What to do |
|---|---|---|
| `.\linuxtest.ps1` cannot run because of ExecutionPolicy | PowerShell blocked the script file | Use `powershell -ExecutionPolicy Bypass -File .\linuxtest.ps1 ...` or `pwsh -File .\linuxtest.ps1 ...` for that invocation. |
| `\r: command not found`, or a bad interpreter error, when running `linuxtest.sh` | The `.sh` file has CRLF endings | Restore LF endings. The repository stores `*.sh` as LF through `.gitattributes`, and `linuxtest.sh` is committed as `100755`. |
| `docker: command not found` / `Docker CLI not found on PATH.` | Docker CLI is missing from `PATH` | Install Docker and open a new shell so `docker` resolves. |
| `Cannot reach the Docker daemon` | Daemon is not running or not reachable | Start Docker Desktop or the Docker service. The scripts do not start it. |
| `Docker is not in Linux containers mode` | Docker is in Windows containers mode, or otherwise not Linux | Switch Docker to Linux containers. The preflight text is `Docker is not in Linux containers mode (OSType=<value>). Switch Docker to Linux containers.` |
| Drift failure / `global.json check failed` | Highest TFM SDK line and `global.json` disagree, or `global.json` cannot be read | Read the drift message. Update `Source/global.json` `sdk.version` to the required `<line>.x` SDK, or correct the TFM declaration. Then run `check`. |
| `no target frameworks found` / `no test target frameworks found` | Derivation found no usable modern TFMs | Check TFM declarations under `Source/` and under `Source/Tst`. |
| Missing runtime, including `Microsoft.NETCore.App 8.0.0` not found, or assertion text `missing runtime(s)` | The image lacks a runtime required by a test TFM | Read the `Image SDK` and `Image runtimes` lines from the assertion. Rebuild through `unit` or `all` so the scripts pass derived `RUNTIME_CHANNELS`. A manual build that omits `RUNTIME_CHANNELS` installs no extra runtimes. |
| Manual `docker build` fails because `SDK_VERSION` was not supplied | The Dockerfile requires `SDK_VERSION` and has no default | Use the scripts. If building manually, pass `--build-arg SDK_VERSION=<line>` and `--build-arg RUNTIME_CHANNELS=<channels>`. |
| `image build failed` | `docker build` returned non-zero | Exit code is `2`. Read the build output. This is not a test verdict. |
| `image assertion failed` | Built image SDK or runtimes did not match the derived expectation | Exit code is `2`. Use the `Image SDK` / `Image runtimes` lines. |
| Results path rejected for `,` or `"` | The path cannot be used in a Docker `--mount` value | Choose a path without those characters. |
| Warning that the results directory is inside `Source/` and not excluded by `.dockerignore` | A custom results path will enter the build context | Use the default location or a path outside `Source/`. The warning does not fail the run. |
| `no test result files were produced` | The test command returned success but no expected XML was found | Exit code is `2`. Inspect the results directory. Remember that stale files from an earlier run can also satisfy the check, so a reused directory can hide a missing write. |
| `leftover container(s) use the image` | `clean` found containers created from `perfutils-linux-tests` | Remove the listed containers with the printed `docker rm -f` commands, then rerun `clean`. |
| `all` ran for a long time | Expected. One measured unfiltered PowerShell 7 run took about 3 hours 19 minutes. | Let it finish. Use filters when a narrower run is intended. |
| Explicit segment error that no Explicit test executed | Unfiltered evidence guard | The segment is `ERROR` rather than a pass. Confirm the project still has Explicit tests and that the run was unfiltered. |
| Permission errors reading or deleting results on Linux/WSL after a successful run | Ownership should already have been applied | Confirm the run completed the ownership step. If ownership failed, look for `could not set results ownership` or the ownership warning. |
| `linuxtest.sh` misbehaves under Git Bash | Unsupported host for the run path | Run from Linux or WSL. |
| WSL cannot reach Docker | Docker integration is inactive for that distro | Enable Docker Desktop WSL integration for that distro, or run from a Linux host with Docker. Git Bash is not the workaround. |
| Container start fails on the results bind mount | Docker Desktop must be able to bind-mount the results path | Use a path that Docker can share. A path outside shared locations can fail at container start. |

### Add a target framework

This checklist applies to **any project under `Source/`**, because the highest-TFM scan covers the whole tree, including `Dev`. Adding a TFM only to `Src`, `Perf`, or `Dev` can still change the highest TFM and therefore the SDK line.

1. Update the `TargetFramework` / `TargetFrameworks` declaration in the relevant `Directory.Build.props`, `Directory.Build.targets`, or `.csproj` under `Source/`.
2. If tests must run on the new TFM, update the test TFM declarations under `Source/Tst` as well. Runtime channels are derived from `Source/Tst` only.
3. Add or update the per-TFM package block in `Source/Directory.Packages.props` when the new TFM needs conditioned package versions. Current blocks cover `net10.0`, `net9.0`, and `net8.0` for `Microsoft.Extensions.Configuration`, `Microsoft.Extensions.DependencyInjection`, and `Microsoft.Extensions.Hosting`.
4. If the new TFM is the new highest, update `Source/global.json` so `sdk.version` stays on that TFM's SDK major.minor line. Patch may float within the line.
5. Run `check` and confirm Highest TFM, SDK line, Test TFMs, Runtime channels, and `global.json` consistency.
6. Run `unit` (or `all`) so the image rebuilds with the derived `SDK_VERSION` and `RUNTIME_CHANNELS`. The scripts always pass both build args.
7. If the new TFM is lower than the SDK line and is a test TFM, confirm the next assertion lists its runtime.

Do not hard-code a new SDK tag in the Dockerfile. CI `setup-dotnet` currently uses `dotnet-version: 10.x`. That value is separate from this local tooling. This documentation does not edit CI. A CI SDK change is a CI-owner decision and is not a required step of the local container path.

### Add an Explicit project

`all` runs the five projects listed in both scripts, in the same order as CI job `test-explicit`. The lists in `linuxtest.ps1`, `linuxtest.sh`, and `.github/workflows/ci.yml` are separate. The scripts do not read `ci.yml`.

Adding an Explicit project means adding `Tst/<Project>/<Project>.csproj`, keeping `Tst/xunit.runner.explicit.json`, and updating the duplicated lists in **both** scripts. Updating the CI list is a separate maintainer action. This documentation phase does not edit `ci.yml`. `all` preflights each listed project's csproj, the overlay file, and `linuxtest-explicit.sh` before the build. A missing file fails with `explicit project check failed`.

### Manual image build (secondary)

The scripts are the supported path. A maintainer who builds the image by hand, from `Source/`, must supply the derived arguments:

```text
docker build --build-arg SDK_VERSION=<line> --build-arg RUNTIME_CHANNELS=<channels> -t perfutils-linux-tests -f linuxtest.dockerfile .
```

Today those derived values are `10.0` and `8.0,9.0`. They come from derivation rather than from a permanent pin. `SDK_VERSION` is required. Omitting `RUNTIME_CHANNELS` installs no extra runtimes. A manual `docker run` uses the image default `CMD` (unfiltered standard suite, coverage off). The scripts own the results mount (`--mount type=bind`).

### Known verification limits

- Real-Docker `linuxtest.sh unit` and `all` have not been verified on this development machine, because Ubuntu WSL reports that Docker integration is not active, and Git Bash/MSYS is not a supported host for that path. Linux and WSL remain the supported `.sh` hosts.
- Linux/WSL ownership of files produced by a real `.sh` run remains unverified for the same reason. The ownership behavior is implemented.
- A full unfiltered coverage-on `all` was not run during the coverage work. Filtered `all -Coverage` passed on the PowerShell real-Docker path.
- A full real `all` under Windows PowerShell 5.1 was not run. PowerShell 5.1 remains a supported host.
