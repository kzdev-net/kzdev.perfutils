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
# Optional host inputs (unset and empty are treated the same):
#   LINUXTEST_TFM          When set, add --framework <value> to the Explicit dotnet test.
#   LINUXTEST_TEST_FILTER  When set, use --filter "(TestMode=Explicit)&(<value>)" so the trait constraint stays required.
#
# xUnit result files are written to <results mount>/explicit so they can never overwrite the unit results, which are
# written directly in the results mount. Stale result files for this project in that folder are removed first, so the
# evidence checked afterwards belongs to this run.
#
# Exit codes: the exit code of 'dotnet test' when it is non-zero (a test verdict), except that a filtered run whose
# non-zero exit means only that no tests matched is treated as success; 0 when the tests passed and, for an unfiltered
# run, at least one test was executed (neither skipped nor not run); 126 when the helper could not run or could not show
# that any Explicit test was executed on an unfiltered run (bad argument, missing project or overlay file, no
# xunit.runner.json to overlay, or no executed test in the result files). A filtered run that exits 0 with at least one
# result file succeeds even when zero tests executed.
#
# Note: no 'set -e'. Control flow and exit codes are explicit.

set -u

app_dir="/app"
bin_dir="/artifacts/bin"
overlay_source="${app_dir}/Tst/xunit.runner.explicit.json"
results_dir="${app_dir}/Tst/linux-tests-results/explicit"
helper_error_code=126
tfm="${LINUXTEST_TFM:-}"
test_filter="${LINUXTEST_TEST_FILTER:-}"
filtered=0
if [ -n "$test_filter" ]; then
    filtered=1
fi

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

filter_expr="TestMode=Explicit"
if [ "$filtered" -eq 1 ]; then
    filter_expr="(TestMode=Explicit)&(${test_filter})"
fi

dotnet_args=(dotnet test "$project_file" -c Release --no-build --filter "$filter_expr")
if [ -n "$tfm" ]; then
    dotnet_args+=(--framework "$tfm")
fi
dotnet_args+=(--logger "xunit;LogFileName={assembly}.{framework}.results.xml" --results-directory "$results_dir")
dotnet_args+=(-- xUnit.Explicit=only xUnit.MaxParallelThreads=1 xUnit.ParallelizeAssembly=false xUnit.ParallelizeTestCollections=false)

test_output=""
if [ "$filtered" -eq 1 ]; then
    test_output="$("${dotnet_args[@]}" 2>&1)"
    test_rc=$?
    printf '%s\n' "$test_output"
else
    "${dotnet_args[@]}"
    test_rc=$?
fi

file_count=0
executed_count=0
failed_count=0
while IFS= read -r result_file; do
    [ -z "$result_file" ] && continue
    file_count=$((file_count + 1))
    file_executed="$(grep -c -E '<test [^>]*result="(Pass|Fail)"' "$result_file" || true)"
    file_failed="$(grep -c -E '<test [^>]*result="Fail"' "$result_file" || true)"
    executed_count=$((executed_count + ${file_executed:-0}))
    failed_count=$((failed_count + ${file_failed:-0}))
done < <(find "$results_dir" -maxdepth 1 -type f -name "${project}.*.results.xml")

if [ "$test_rc" -ne 0 ]; then
    if [ "$filtered" -eq 1 ] && [ "$failed_count" -eq 0 ]; then
        no_match=0
        case "$test_output" in
            *"No test matches"* | *"no test matches"* | *"No tests matched"* | *"no tests matched"* | \
            *"No test matches the given testcase filter"* | *"zero tests ran"*)
                no_match=1
                ;;
        esac
        if [ "$no_match" -eq 1 ]; then
            printf 'linuxtest-explicit: %s: filtered run matched no Explicit test (dotnet test exit code %s).\n' \
                "$project" "$test_rc"
            exit 0
        fi
    fi
    exit "$test_rc"
fi

if [ "$file_count" -eq 0 ]; then
    lt_fail "no result files for ${project} were written to ${results_dir}; cannot show that Explicit tests were executed."
fi
if [ "$filtered" -eq 1 ]; then
    printf 'linuxtest-explicit: %s: %s Explicit test(s) executed across %s result file(s).\n' \
        "$project" "$executed_count" "$file_count"
    exit 0
fi
if [ "$executed_count" -eq 0 ]; then
    lt_fail "no Explicit test was executed for ${project} (${file_count} result file(s), none with an executed test)."
fi
printf 'linuxtest-explicit: %s: %s Explicit test(s) executed across %s result file(s).\n' "$project" "$executed_count" "$file_count"
exit 0
