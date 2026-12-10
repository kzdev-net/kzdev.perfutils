#!/usr/bin/env bash
# In-image Explicit test runner for the Linux container test workflow.
#
# Run inside the perfutils-linux-tests image by linuxtest.ps1 / linuxtest.sh (as 'bash /app/linuxtest-explicit.sh
# <ProjectName>'), once per Explicit project, in its own container. It repeats what the CI job test-explicit does for one
# project:
#
#   1. Overlays Tst/xunit.runner.explicit.json onto every built xunit.runner.json under /artifacts/bin (this happens only
#      in the container's own writable layer, which is discarded with the container, so it never reaches the image).
#   2. Runs 'dotnet test' for the project in Release with --no-build, --filter "TestMode=Explicit", and the serialized
#      xUnit.* settings (xUnit.Explicit=only xUnit.MaxParallelThreads=1 xUnit.ParallelizeAssembly=false
#      xUnit.ParallelizeTestCollections=false).
#
# xUnit result files are written to <results mount>/explicit so they can never overwrite the unit results, which are
# written directly in the results mount. Stale result files for this project in that folder are removed first, so the
# evidence checked afterwards belongs to this run.
#
# Exit codes: the exit code of 'dotnet test' when it is non-zero (a test verdict); 0 when the tests passed and at least
# one test was executed (neither skipped nor not run); 126 when the helper could not run or could not show that any
# Explicit test was executed (bad argument, missing project or overlay file, no xunit.runner.json to overlay, or no
# executed test in the result files).
#
# Note: no 'set -e'. Control flow and exit codes are explicit.

set -u

app_dir="/app"
bin_dir="/artifacts/bin"
overlay_source="${app_dir}/Tst/xunit.runner.explicit.json"
results_dir="${app_dir}/Tst/linux-tests-results/explicit"
helper_error_code=126

lt_fail() {
    printf 'linuxtest-explicit: error: %s\n' "$1" >&2
    exit "$helper_error_code"
}

if [ $# -ne 1 ]; then
    lt_fail "expected exactly one argument (the Explicit test project name)."
fi
project="$1"
if ! [[ "$project" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    lt_fail "invalid project name '${project}'."
fi

project_file="${app_dir}/Tst/${project}/${project}.csproj"
if [ ! -f "$project_file" ]; then
    lt_fail "project file not found: ${project_file}"
fi
if [ ! -f "$overlay_source" ]; then
    lt_fail "cannot apply explicit runner overlay: ${overlay_source} not found."
fi

# Overlay (CI parity): copy the explicit runner configuration over every built xunit.runner.json.
overlay_count=0
while IFS= read -r runner_file; do
    [ -z "$runner_file" ] && continue
    if ! cp "$overlay_source" "$runner_file"; then
        lt_fail "cannot apply explicit runner overlay to ${runner_file}."
    fi
    overlay_count=$((overlay_count + 1))
done < <(find "$bin_dir" -name xunit.runner.json -type f 2> /dev/null)
if [ "$overlay_count" -eq 0 ]; then
    lt_fail "no xunit.runner.json found under ${bin_dir}; cannot apply explicit runner overlay."
fi
printf 'Overlay applied to %s xunit.runner.json file(s).\n' "$overlay_count"

if ! mkdir -p "$results_dir"; then
    lt_fail "cannot create the results folder ${results_dir}."
fi
find "$results_dir" -maxdepth 1 -type f -name "${project}.*.results.xml" -delete 2> /dev/null

cd "$app_dir" || lt_fail "cannot change directory to ${app_dir}."
dotnet test "$project_file" -c Release --no-build --filter "TestMode=Explicit" \
    --logger "xunit;LogFileName={assembly}.{framework}.results.xml" --results-directory "$results_dir" \
    -- xUnit.Explicit=only xUnit.MaxParallelThreads=1 xUnit.ParallelizeAssembly=false xUnit.ParallelizeTestCollections=false
test_rc=$?
if [ "$test_rc" -ne 0 ]; then
    exit "$test_rc"
fi

# Evidence guard: a zero exit is only a pass when the result files show that Explicit tests actually ran. The xunit
# logger writes one <test ... result="Pass|Fail|Skip|NotRun"> element per test.
file_count=0
executed_count=0
while IFS= read -r result_file; do
    [ -z "$result_file" ] && continue
    file_count=$((file_count + 1))
    file_executed="$(grep -c -E '<test [^>]*result="(Pass|Fail)"' "$result_file")"
    executed_count=$((executed_count + ${file_executed:-0}))
done < <(find "$results_dir" -maxdepth 1 -type f -name "${project}.*.results.xml")

if [ "$file_count" -eq 0 ]; then
    lt_fail "no result files for ${project} were written to ${results_dir}; cannot show that Explicit tests were executed."
fi
if [ "$executed_count" -eq 0 ]; then
    lt_fail "no Explicit test was executed for ${project} (${file_count} result file(s), none with an executed test)."
fi
printf 'linuxtest-explicit: %s: %s Explicit test(s) executed across %s result file(s).\n' "$project" "$executed_count" "$file_count"
exit 0
