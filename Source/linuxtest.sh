#!/usr/bin/env bash
# Runs PerfUtils tests in a Linux container.
#
# Entry point for the Linux container test workflow. This file lives next to linuxtest.dockerfile in the Source
# directory and has the same modes and options as linuxtest.ps1.
#
# Modes:
#   unit    Run the standard test suite in the Linux container (default): verify the setup, build the image, verify the
#           SDK and runtimes inside it, run the suite with the results directory and the NuGet cache volume mounted, and
#           print a PASS or FAIL summary. Explicit tests are not run. --tfm limits the run to one test target framework.
#           --test-filter is passed to --filter and still does not execute Explicit tests. --coverage collects Cobertura
#           XML under the results tree.
#   all     Run the unit suite as 'unit' does, then the Explicit stress tests (TestMode=Explicit) of the five CI projects,
#           one project per container, serialized, in the CI invocation shape. Every segment runs even when an earlier
#           one fails. Explicit results are written to <results>/explicit. Prints one result line per segment and a PASS
#           or FAIL summary (exit 2 when any segment could not be tested, else 1 when any segment failed). Expect a long
#           run time. --tfm applies to the unit segment and every Explicit project. --test-filter applies to the unit
#           segment as --filter and to Explicit projects as (TestMode=Explicit)&(<expression>). --coverage collects
#           Cobertura XML for the unit segment only; Explicit runs stay coverage-off.
#   check   Verify the setup without building or running tests: derive the SDK line and runtime channels from the
#           target frameworks, verify Source/global.json is on that SDK line, verify Docker is reachable in Linux
#           containers mode, and verify the results directory can be used.
#   clean   Remove the Linux test image (perfutils-linux-tests). A missing image is not an error. Refuses (exit 2) when
#           containers created from the image exist; it never removes containers or host results. Without
#           --remove-nuget-volume the NuGet cache volume is left in place. With --remove-nuget-volume the volume
#           perfutils-linux-nuget is also removed; a missing volume is not an error.
#
# Options:
#   --results-dir <path>      Results directory (default: <repo>/TestResults/linux).
#   --tfm <tfm>               Limit unit and all runs to one derived test target framework (for example net8.0).
#   --test-filter <expr>      Restrict unit tests with a --filter expression. With all, Explicit projects combine it
#                             with TestMode=Explicit.
#   --coverage                Collect Cobertura coverage for unit and the all unit segment (default off). Explicit runs
#                             stay coverage-off. Cannot be used with clean.
#   --remove-nuget-volume     With 'clean', also remove the NuGet cache volume perfutils-linux-nuget.
#   -h, --help                Show usage and exit 0.
#
# Exit codes: 0 = pass, 1 = the test run executed and failed, 2 = no test verdict exists (guard, usage, or environment
# problem, image build or assertion failure, the container could not run, no result files were produced). For 'all', the
# exit code is 2 when any segment could not be tested, else 1 when any segment failed, else 0.
#
# Note: no 'set -e'. The check mode aggregates failures and the run modes map exit codes themselves, so control flow is
# explicit.

set -u

LT_LABEL_WIDTH=19
LT_IMAGE_NAME='perfutils-linux-tests'
LT_NUGET_VOLUME_NAME='perfutils-linux-nuget'
LT_NUGET_PACKAGES_PATH='/nuget'
LT_CONTAINER_RESULTS_PATH='/app/Tst/linux-tests-results'
# Projects that define TestMode=Explicit tests; must equal the explicit_projects list of the CI job test-explicit
# (.github/workflows/ci.yml), in the same order. Each is Tst/<name>/<name>.csproj under the Source directory.
LT_EXPLICIT_PROJECTS=(
    'KZDev.PerfUtils.Memory.Heap.Sequential.UnitTests'
    'KZDev.PerfUtils.Memory.Heap.UnitTests'
    'KZDev.PerfUtils.Memory.Native.UnitTests'
    'KZDev.PerfUtils.Memory.Fixed.UnitTests'
    'KZDev.PerfUtils.Memory.UnitTests'
)
LT_EXPLICIT_HELPER_NAME='linuxtest-explicit.sh'
LT_CONTAINER_EXPLICIT_HELPER_PATH='/app/linuxtest-explicit.sh'
LT_EXPLICIT_RESULTS_FOLDER='explicit'
LT_EXPLICIT_RUNNER_OVERLAY_PATH='Tst/xunit.runner.explicit.json'
LT_CONTAINER_CHOWN_HELPER_PATH='/app/linuxtest-chown.sh'
LT_COVERAGE_COLLECT_ARGUMENT='XPlat Code Coverage;Format=cobertura'
LT_COVERAGE_FILE_SUFFIX='.cobertura.xml'
LT_PROBLEMS=0
LT_TMP_FILES=""

#region Output helpers

lt_out() {
    printf '%s\n' "$1"
}

lt_err() {
    printf '%s\n' "$1" >&2
}

lt_usage_lines() {
    cat <<'EOF'
Usage: linuxtest.sh [unit|all|check|clean] [options]

Modes (default: unit):
  unit     Run the standard test suite in the Linux container.
  all      Run the standard test suite, then the Explicit tests of the CI projects, one per container.
  check    Verify SDK/runtime derivation, global.json, Docker, and the results directory.
  clean    Remove the Linux test image (perfutils-linux-tests).

Options:
  --results-dir <path>     Results directory (default: <repo>/TestResults/linux).
  --tfm <tfm>              Limit unit and all runs to one test target framework (for example net8.0).
  --test-filter <expr>     Restrict unit tests with a --filter expression. With all, Explicit projects keep
                           TestMode=Explicit and combine the expression as (TestMode=Explicit)&(<expression>).
  --coverage               Collect Cobertura coverage for unit and the all unit segment (default off).
                           Explicit runs stay coverage-off. Cannot be used with clean.
  --remove-nuget-volume    With clean, also remove the NuGet cache volume perfutils-linux-nuget.
  -h, --help               Show this help and exit 0.

Exit codes: 0 = pass, 1 = test failure, 2 = guard, usage, or environment problem (nothing was tested).
EOF
}

lt_report_line() {
    printf '  %-*s: %s\n' "$LT_LABEL_WIDTH" "$1" "$2"
}

lt_cleanup() {
    local file
    for file in $LT_TMP_FILES; do
        rm -f "$file"
    done
}

#endregion

#region Result helpers

# Each check sets LT_STATUS (PASS|FAIL|SKIPPED), LT_MESSAGE, and LT_VALUE (see lt_result_text).
lt_result() {
    LT_STATUS="$1"
    LT_MESSAGE="$2"
    LT_VALUE="$3"
}

lt_result_text() {
    if [ "$LT_STATUS" = "PASS" ]; then
        printf '%s' "$LT_VALUE"
    elif [ "$LT_STATUS" = "SKIPPED" ]; then
        printf 'SKIPPED (%s)' "$LT_MESSAGE"
    elif [ -z "$LT_VALUE" ]; then
        printf 'FAIL: %s' "$LT_MESSAGE"
    else
        printf '%s - FAIL: %s' "$LT_VALUE" "$LT_MESSAGE"
    fi
}

#endregion

#region Text helpers

lt_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

lt_trim() {
    local text="$1"
    text="${text#"${text%%[![:space:]]*}"}"
    text="${text%"${text##*[![:space:]]}"}"
    printf '%s' "$text"
}

# Prints the first non-blank line of stdin (trimmed), or nothing.
lt_first_line() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        line="$(lt_trim "$(printf '%s' "$line" | tr -d '\r')")"
        if [ -n "$line" ]; then
            printf '%s' "$line"
            return 0
        fi
    done
    return 0
}

# Joins stdin lines with the given separator.
lt_join_lines() {
    local separator="$1" result="" line first=1
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        if [ "$first" -eq 1 ]; then
            result="$line"
            first=0
        else
            result="${result}${separator}${line}"
        fi
    done
    printf '%s' "$result"
}

# Sorts "major.minor" version lines numerically (descending, unique).
lt_versions_desc() {
    grep -v '^$' | sort -t. -k1,1nr -k2,2nr -u
}

# Sorts "major.minor" version lines numerically (ascending, unique).
lt_versions_asc() {
    grep -v '^$' | sort -t. -k1,1n -k2,2n -u
}

#endregion

#region Argument parsing

LT_MODE=""
LT_RESULTS_DIR=""
LT_TFM=""
LT_TEST_FILTER=""
LT_COVERAGE=0
LT_REMOVE_NUGET_VOLUME=0
LT_HELP=0
LT_PARSE_ERROR=""
LT_FIRST_RESERVED=""
LT_TFM_SPECIFIED=0
LT_TEST_FILTER_SPECIFIED=0
LT_TFM_SPELLING=""
LT_TEST_FILTER_SPELLING=""
LT_REMOVE_NUGET_VOLUME_SPELLING=""
LT_COVERAGE_SPELLING=""
LT_FIRST_CLEAN_FILTER_SPELLING=""
LT_TFM_NORMALIZED=""

# Records the spelling of the first unimplemented option seen. No option remains unimplemented after coverage is wired.
lt_note_reserved() {
    if [ -z "$LT_FIRST_RESERVED" ]; then
        LT_FIRST_RESERVED="$1"
    fi
}

lt_set_first_error() {
    if [ -z "$LT_PARSE_ERROR" ]; then
        LT_PARSE_ERROR="$1"
    fi
}

# Stores a value option. Arguments: option-name, variable-name, value.
lt_store_value() {
    if [ -z "$(lt_trim "$3")" ]; then
        lt_set_first_error "option '$1' requires a non-empty value"
        return 0
    fi
    printf -v "$2" '%s' "$3"
}

lt_parse_args() {
    local arg
    while [ $# -gt 0 ]; do
        arg="$1"
        shift
        case "$arg" in
            -h | --help)
                LT_HELP=1
                ;;
            --results-dir | --tfm | --test-filter)
                local var
                case "$arg" in
                    --results-dir) var=LT_RESULTS_DIR ;;
                    --tfm) var=LT_TFM ;;
                    *) var=LT_TEST_FILTER ;;
                esac
                if [ "$arg" = "--tfm" ]; then
                    LT_TFM_SPECIFIED=1
                    if [ -z "$LT_TFM_SPELLING" ]; then
                        LT_TFM_SPELLING="$arg"
                    fi
                    if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                        LT_FIRST_CLEAN_FILTER_SPELLING="$arg"
                    fi
                elif [ "$arg" = "--test-filter" ]; then
                    LT_TEST_FILTER_SPECIFIED=1
                    if [ -z "$LT_TEST_FILTER_SPELLING" ]; then
                        LT_TEST_FILTER_SPELLING="$arg"
                    fi
                    if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                        LT_FIRST_CLEAN_FILTER_SPELLING="$arg"
                    fi
                fi
                if [ $# -ge 1 ] && [ "${1#-}" = "$1" ]; then
                    lt_store_value "$arg" "$var" "$1"
                    shift
                else
                    lt_set_first_error "option '$arg' requires a value"
                fi
                ;;
            --results-dir=* | --tfm=* | --test-filter=*)
                local name="${arg%%=*}"
                if [ "$name" = "--tfm" ]; then
                    LT_TFM_SPECIFIED=1
                    if [ -z "$LT_TFM_SPELLING" ]; then
                        LT_TFM_SPELLING="$name"
                    fi
                    if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                        LT_FIRST_CLEAN_FILTER_SPELLING="$name"
                    fi
                elif [ "$name" = "--test-filter" ]; then
                    LT_TEST_FILTER_SPECIFIED=1
                    if [ -z "$LT_TEST_FILTER_SPELLING" ]; then
                        LT_TEST_FILTER_SPELLING="$name"
                    fi
                    if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                        LT_FIRST_CLEAN_FILTER_SPELLING="$name"
                    fi
                fi
                case "$name" in
                    --results-dir) lt_store_value "$name" LT_RESULTS_DIR "${arg#*=}" ;;
                    --tfm) lt_store_value "$name" LT_TFM "${arg#*=}" ;;
                    *) lt_store_value "$name" LT_TEST_FILTER "${arg#*=}" ;;
                esac
                ;;
            --coverage)
                if [ -z "$LT_COVERAGE_SPELLING" ]; then
                    LT_COVERAGE_SPELLING="$arg"
                fi
                if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                    LT_FIRST_CLEAN_FILTER_SPELLING="$arg"
                fi
                LT_COVERAGE=1
                ;;
            --remove-nuget-volume)
                if [ -z "$LT_REMOVE_NUGET_VOLUME_SPELLING" ]; then
                    LT_REMOVE_NUGET_VOLUME_SPELLING="$arg"
                fi
                LT_REMOVE_NUGET_VOLUME=1
                ;;
            --coverage=*)
                if [ -z "$LT_COVERAGE_SPELLING" ]; then
                    LT_COVERAGE_SPELLING="${arg%%=*}"
                fi
                if [ -z "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
                    LT_FIRST_CLEAN_FILTER_SPELLING="${arg%%=*}"
                fi
                lt_set_first_error "option '$arg' does not take a value"
                ;;
            --remove-nuget-volume=*)
                if [ -z "$LT_REMOVE_NUGET_VOLUME_SPELLING" ]; then
                    LT_REMOVE_NUGET_VOLUME_SPELLING="${arg%%=*}"
                fi
                lt_set_first_error "option '$arg' does not take a value"
                ;;
            -*)
                lt_set_first_error "unknown option '$arg'"
                ;;
            *)
                if [ -n "$LT_MODE" ]; then
                    lt_set_first_error "more than one mode specified ('$LT_MODE' and '$arg')"
                else
                    LT_MODE="$arg"
                fi
                ;;
        esac
    done

    if [ -z "$LT_MODE" ]; then
        LT_MODE="unit"
    else
        LT_MODE="$(lt_lower "$LT_MODE")"
        case "$LT_MODE" in
            unit | all | check | clean) ;;
            *) lt_set_first_error "unknown mode '$LT_MODE'" ;;
        esac
    fi
}

#endregion

#region Paths

# Prints an absolute, normalized path (no trailing slash except for the root). Does not touch the file system.
lt_abs_path() (
    path="$1"
    case "$path" in
        /*) ;;
        *) path="$PWD/$path" ;;
    esac
    result=""
    IFS='/'
    set -f
    for segment in $path; do
        case "$segment" in
            '' | .) ;;
            ..) result="${result%/*}" ;;
            *) result="$result/$segment" ;;
        esac
    done
    if [ -z "$result" ]; then
        result="/"
    fi
    printf '%s' "$result"
)

lt_source_root() {
    local script_path="${BASH_SOURCE[0]}"
    local script_dir
    script_dir="$(cd "$(dirname "$script_path")" > /dev/null 2>&1 && pwd)"
    lt_abs_path "$script_dir"
}

# Arguments: results-dir (may be empty), source-root.
lt_resolve_results_dir() {
    local path="$1" source_root="$2"
    if [ -z "$path" ]; then
        path="$(dirname "$source_root")/TestResults/linux"
    fi
    lt_abs_path "$path"
}

#endregion

#region Derivation

# Prints the relative paths (using / separators) of the files that can declare target frameworks, sorted ordinally.
lt_scan_files() {
    local root="$1" file
    find "$root" \
        \( -type d \( -name bin -o -name obj -o -name .vs -o -name .idea -o -name .vscode -o -name TestResults \
        -o -name linux-tests-results -o -name BenchmarkDotNet.Artifacts -o -name node_modules -o -name .git \) -prune \) \
        -o -type f \( -name Directory.Build.props -o -name Directory.Build.targets -o -name '*.csproj' \) -print 2> /dev/null |
        while IFS= read -r file; do
            printf '%s\n' "${file#"$root"/}"
        done | LC_ALL=C sort
}

# Prints the text content of every TargetFramework/TargetFrameworks element in a file, one per line.
lt_extract_tfm_values() {
    awk '
        { s = s $0 " " }
        END {
            out = ""
            while ((i = index(s, "<!--")) > 0) {
                out = out substr(s, 1, i - 1)
                s = substr(s, i + 4)
                j = index(s, "-->")
                if (j == 0) { s = ""; break }
                s = substr(s, j + 3)
            }
            print out s
        }' "$1" |
        tr '\t\r' '  ' |
        grep -o -i -E '<TargetFrameworks?([[:space:]][^>]*)?>[^<]*</TargetFrameworks?[[:space:]]*>' |
        sed -E 's/^<[^>]*>//; s/<[^<]*$//'
}

# Derivation outputs (set by lt_derive).
LT_DV_FAILURE=""
LT_DV_HIGHEST=""
LT_DV_SDK_LINE=""
LT_DV_TEST_TFMS=""
LT_DV_CHANNELS=""
LT_DV_SOURCES=""
LT_DV_IGNORED=""
LT_DV_WARNINGS=""

lt_derive() {
    local root="$1" rel file value token trimmed major minor version suffix
    local declarations="" ignored="" warnings="" nl=$'\n'
    local token_pattern='^net([0-9]+)\.([0-9]+)(-.+)?$'

    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        file="$root/$rel"
        while IFS= read -r value; do
            while IFS= read -r token; do
                trimmed="$(lt_trim "$token")"
                [ -z "$trimmed" ] && continue
                case "$trimmed" in
                    *'$('*)
                        ignored="${ignored}${trimmed}${nl}"
                        warnings="${warnings}WARNING: unresolved MSBuild property in target framework value '${trimmed}' in ${rel}; it was ignored.${nl}"
                        continue
                        ;;
                esac
                if [[ "$(lt_lower "$trimmed")" =~ $token_pattern ]] && [ $((10#${BASH_REMATCH[1]})) -ge 5 ]; then
                    major=$((10#${BASH_REMATCH[1]}))
                    minor=$((10#${BASH_REMATCH[2]}))
                    suffix="${BASH_REMATCH[3]}"
                    version="${major}.${minor}"
                    if [ -n "$suffix" ]; then
                        warnings="${warnings}WARNING: platform-specific target framework '${trimmed}' in ${rel} was normalized to net${version}; it generally cannot build in a Linux container.${nl}"
                    fi
                    declarations="${declarations}${rel}|${version}${nl}"
                else
                    ignored="${ignored}${trimmed}${nl}"
                fi
            done <<< "$(printf '%s\n' "$value" | tr ';' '\n')"
        done <<< "$(lt_extract_tfm_values "$file")"
    done <<< "$(lt_scan_files "$root")"

    local all_versions test_versions
    all_versions="$(printf '%s' "$declarations" | awk -F'|' 'NF == 2 { print $2 }' | lt_versions_desc)"
    test_versions="$(printf '%s' "$declarations" | awk -F'|' 'NF == 2 && index($1, "Tst/") == 1 { print $2 }' | lt_versions_desc)"

    LT_DV_FAILURE=""
    LT_DV_HIGHEST=""
    LT_DV_SDK_LINE=""
    LT_DV_TEST_TFMS=""
    LT_DV_CHANNELS=""
    LT_DV_SOURCES=""
    if [ -z "$all_versions" ]; then
        LT_DV_FAILURE="NoTfms"
    else
        LT_DV_SDK_LINE="$(printf '%s\n' "$all_versions" | head -n 1)"
        LT_DV_HIGHEST="net${LT_DV_SDK_LINE}"
        LT_DV_SOURCES="$(printf '%s' "$declarations" | awk -F'|' -v v="$LT_DV_SDK_LINE" 'NF == 2 && $2 == v && !seen[$1]++ { print $1 }')"
        if [ -z "$test_versions" ]; then
            LT_DV_FAILURE="NoTestTfms"
        else
            LT_DV_TEST_TFMS="$(printf '%s\n' "$test_versions" | sed 's/^/net/')"
            LT_DV_CHANNELS="$(printf '%s\n' "$test_versions" | grep -v -x -F "$LT_DV_SDK_LINE" | lt_versions_asc | lt_join_lines ',')"
        fi
    fi
    LT_DV_IGNORED="$(printf '%s' "$ignored" | grep -v '^$' | LC_ALL=C sort -u)"
    LT_DV_WARNINGS="$(printf '%s' "$warnings" | grep -v '^$' | awk '!seen[$0]++')"
}

# Prints the docker build argument list (one argument per line). The only place SDK_VERSION and RUNTIME_CHANNELS
# build arguments are constructed; both are always emitted, and RUNTIME_CHANNELS may be empty.
lt_docker_build_args() {
    printf '%s\n' '--build-arg' "SDK_VERSION=${LT_DV_SDK_LINE}" '--build-arg' "RUNTIME_CHANNELS=${LT_DV_CHANNELS}"
}

# Prints the docker run arguments (one per line) that supply the run-time expectations for linuxtest-assert.sh. The only
# place they are constructed; they come from the same derivation as the build arguments, and
# LINUXTEST_RUNTIME_CHANNELS is always supplied (possibly empty).
lt_docker_assert_args() {
    printf '%s\n' '-e' "LINUXTEST_SDK_LINE=${LT_DV_SDK_LINE}" '-e' "LINUXTEST_RUNTIME_CHANNELS=${LT_DV_CHANNELS}"
}

lt_no_tfms_message() {
    printf '%s' "no .NET 5+ target framework is declared in Directory.Build.props, Directory.Build.targets, or *.csproj files under the Source directory."
}

lt_no_test_tfms_message() {
    printf '%s' "no .NET 5+ target framework is declared under Tst; runtime channels cannot be derived."
}

#endregion

#region Guard checks

lt_check_layout() {
    local root="$1" missing="" name
    for name in linuxtest.dockerfile global.json; do
        if [ ! -f "$root/$name" ]; then
            if [ -z "$missing" ]; then
                missing="$name"
            else
                missing="${missing}, ${name}"
            fi
        fi
    done
    if [ -n "$missing" ]; then
        lt_result FAIL "missing required file(s) in ${root}: ${missing}. linuxtest must run from the Source directory next to linuxtest.dockerfile and global.json." ""
        return 0
    fi
    lt_result PASS "" "OK"
}

lt_check_global_json() {
    local root="$1" path="$1/global.json" text actual actual_line value message
    local version_pattern='^([0-9]+)\.([0-9]+)([.-].*)?$'
    if [ ! -f "$path" ]; then
        lt_result SKIPPED "global.json is missing" ""
        return 0
    fi
    text="$(tr '\n\r\t' '   ' < "$path")"
    actual="$(printf '%s' "$text" | sed -n -E 's/.*"sdk"[[:space:]]*:[[:space:]]*\{[^}]*"version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p')"
    if [ -z "$(printf '%s' "$text" | grep -E '"sdk"[[:space:]]*:[[:space:]]*\{[^}]*"version"[[:space:]]*:[[:space:]]*"[^"]*"')" ]; then
        lt_result FAIL "Source/global.json has no sdk.version value. Set sdk.version to a ${LT_DV_SDK_LINE}.x SDK." ""
        return 0
    fi
    if ! [[ "$actual" =~ $version_pattern ]]; then
        lt_result FAIL "Source/global.json sdk.version '${actual}' is not a parsable version (expected <major>.<minor>.<patch>). Set it to a ${LT_DV_SDK_LINE}.x SDK." ""
        return 0
    fi
    actual_line="$((10#${BASH_REMATCH[1]})).$((10#${BASH_REMATCH[2]}))"
    value="${actual} (line ${actual_line})"
    if [ "$actual_line" != "$LT_DV_SDK_LINE" ]; then
        message="DRIFT: highest target framework is ${LT_DV_HIGHEST} (SDK line ${LT_DV_SDK_LINE}, declared in $(printf '%s\n' "$LT_DV_SOURCES" | head -n 1)), but Source/global.json sdk.version is ${actual} (line ${actual_line}). Update sdk.version in Source/global.json to a ${LT_DV_SDK_LINE}.x SDK, or correct the TargetFrameworks declaration."
        lt_result FAIL "$message" "$value"
        return 0
    fi
    lt_result PASS "" "${value} - OK"
}

lt_check_docker() {
    local err_file output error_line output_line rc os_type server_version message
    if ! command -v docker > /dev/null 2>&1; then
        lt_result FAIL "Docker CLI not found on PATH." ""
        return 0
    fi

    err_file="$(mktemp "${TMPDIR:-/tmp}/linuxtest.XXXXXX")"
    LT_TMP_FILES="$LT_TMP_FILES $err_file"
    output="$(docker info --format '{{.OSType}}|{{.ServerVersion}}' 2> "$err_file")"
    rc=$?
    error_line="$(lt_first_line < "$err_file")"
    output_line="$(printf '%s\n' "$output" | lt_first_line)"
    rm -f "$err_file"

    if [ "$rc" -ne 0 ] || [ -z "$output_line" ] || [ "${output_line#*|}" = "$output_line" ]; then
        message="Cannot reach the Docker daemon"
        if [ -n "$error_line" ]; then
            message="${message}: ${error_line%.}"
        fi
        message="${message}. Start Docker Desktop or the Docker service."
        lt_result FAIL "$message" ""
        return 0
    fi

    os_type="$(lt_trim "${output_line%%|*}")"
    server_version="$(lt_trim "${output_line#*|}")"
    if [ "$(lt_lower "$os_type")" != "linux" ]; then
        lt_result FAIL "Docker is not in Linux containers mode (OSType=${os_type}). Switch Docker to Linux containers." ""
        return 0
    fi
    lt_result PASS "" "OK - Linux containers, server ${server_version}"
}

# Creates and removes a probe file in the directory. Returns 0 when the directory is writable.
lt_probe_writable() {
    local probe="$1/.linuxtest-probe-$$-${RANDOM}${RANDOM}"
    if (set -C; : > "$probe") 2> /dev/null; then
        rm -f "$probe"
        return 0
    fi
    rm -f "$probe"
    return 1
}

lt_check_results_dir() {
    local path="$1" probe_dir ancestor will_create=0
    case "$path" in
        *,* | *'"'*)
            lt_result FAIL "the path contains ',' or '\"', which cannot be used in a Docker --mount value." "$path"
            return 0
            ;;
    esac
    if [ -f "$path" ]; then
        lt_result FAIL "the path exists and is a file, not a directory." "$path"
        return 0
    fi
    if [ -d "$path" ]; then
        probe_dir="$path"
    else
        will_create=1
        ancestor="$(dirname "$path")"
        while [ ! -e "$ancestor" ] && [ "$ancestor" != "/" ] && [ "$ancestor" != "." ]; do
            ancestor="$(dirname "$ancestor")"
        done
        if [ ! -d "$ancestor" ]; then
            lt_result FAIL "cannot create the results directory because '${ancestor}' is not a directory." "$path"
            return 0
        fi
        probe_dir="$ancestor"
    fi
    if ! lt_probe_writable "$probe_dir"; then
        lt_result FAIL "'${probe_dir}' is not writable." "$path"
        return 0
    fi
    if [ "$will_create" -eq 1 ]; then
        lt_result PASS "" "${path} - OK (will be created)"
    else
        lt_result PASS "" "${path} - OK"
    fi
}

#endregion

#region Modes

lt_count_if_failed() {
    if [ "$LT_STATUS" = "FAIL" ]; then
        LT_PROBLEMS=$((LT_PROBLEMS + 1))
    fi
}

# Prints a list of "net<version>" lines (stdin) joined with ", ".
lt_tfm_list() {
    lt_join_lines ', '
}

lt_run_check() {
    local source_root="$1" results_dir="$2" resolved warning channel_text directory_warning
    LT_PROBLEMS=0

    lt_out "linuxtest check"
    lt_report_line "Source root" "$source_root"

    lt_check_layout "$source_root"
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "Layout" "$(lt_result_text)"
        lt_count_if_failed
    fi

    lt_derive "$source_root"

    if [ "$LT_DV_FAILURE" = "NoTfms" ]; then
        lt_report_line "Highest TFM" "FAIL: $(lt_no_tfms_message)"
        lt_report_line "SDK line" "SKIPPED (no TFMs)"
        lt_report_line "Test TFMs" "SKIPPED (no TFMs)"
        lt_report_line "Runtime channels" "SKIPPED (no TFMs)"
        LT_PROBLEMS=$((LT_PROBLEMS + 1))
    else
        lt_report_line "Highest TFM" "${LT_DV_HIGHEST} (declared in: $(printf '%s\n' "$LT_DV_SOURCES" | lt_join_lines ', '))"
        lt_report_line "SDK line" "$LT_DV_SDK_LINE"
        if [ "$LT_DV_FAILURE" = "NoTestTfms" ]; then
            lt_report_line "Test TFMs" "FAIL: $(lt_no_test_tfms_message)"
            lt_report_line "Runtime channels" "SKIPPED (no test TFMs)"
            LT_PROBLEMS=$((LT_PROBLEMS + 1))
        else
            lt_report_line "Test TFMs" "$(printf '%s\n' "$LT_DV_TEST_TFMS" | lt_tfm_list)"
            channel_text="$LT_DV_CHANNELS"
            if [ -z "$channel_text" ]; then
                channel_text="(none)"
            fi
            lt_report_line "Runtime channels" "$channel_text"
        fi
    fi

    if [ -n "$LT_DV_IGNORED" ]; then
        lt_report_line "Ignored TFMs" "$(printf '%s\n' "$LT_DV_IGNORED" | lt_tfm_list)"
    else
        lt_report_line "Ignored TFMs" "(none)"
    fi

    if [ "$LT_DV_FAILURE" = "NoTfms" ]; then
        lt_report_line "global.json SDK" "SKIPPED (no TFMs)"
        lt_report_line "Docker build args" "SKIPPED (no TFMs)"
    elif [ "$LT_DV_FAILURE" = "NoTestTfms" ]; then
        lt_report_line "global.json SDK" "SKIPPED (no test TFMs)"
        lt_report_line "Docker build args" "SKIPPED (no test TFMs)"
    else
        lt_check_global_json "$source_root"
        lt_report_line "global.json SDK" "$(lt_result_text)"
        lt_count_if_failed
        lt_report_line "Docker build args" "$(lt_docker_build_args | lt_join_lines ' ')"
    fi

    lt_check_docker
    lt_report_line "Docker" "$(lt_result_text)"
    lt_count_if_failed

    resolved="$(lt_resolve_results_dir "$results_dir" "$source_root")"
    lt_check_results_dir "$resolved"
    lt_report_line "Results directory" "$(lt_result_text)"
    lt_count_if_failed
    directory_warning="$(lt_results_dir_warning "$resolved" "$source_root")"
    if [ -n "$directory_warning" ]; then
        lt_out "$directory_warning"
    fi

    if [ -n "$LT_DV_WARNINGS" ]; then
        while IFS= read -r warning; do
            lt_out "$warning"
        done <<< "$LT_DV_WARNINGS"
    fi

    if [ "$LT_PROBLEMS" -eq 0 ]; then
        lt_out "linuxtest: PASS (check)"
        return 0
    fi
    lt_out "linuxtest: FAIL (check) - ${LT_PROBLEMS} problem(s)"
    return 2
}

# Prints the warning text when the results directory is inside the Source build context and no path segment below Source
# is excluded by Source/.dockerignore; prints nothing otherwise. Arguments: results-path, source-root.
lt_results_dir_warning() (
    results="$1"
    root="${2%/}"
    relative=""
    case "$results" in
        "$root") ;;
        "$root"/*) relative="${results#"$root"/}" ;;
        *) exit 0 ;;
    esac
    IFS='/'
    set -f
    for segment in $relative; do
        case "$segment" in
            bin | obj | TestResults | linux-tests-results | BenchmarkDotNet.Artifacts | .vs | .idea | .vscode) exit 0 ;;
        esac
    done
    printf "WARNING: results directory '%s' is inside the Source build context and is not excluded by Source/.dockerignore; it will be sent to Docker on every build and will invalidate the image cache layers after the source copy. Use the default location or a path outside Source." "$results"
)

# Prints the final FAIL summary line. Arguments: mode, reason, results-path (may be empty).
lt_fail_summary() {
    local text="linuxtest: FAIL ($1) - $2"
    if [ -n "${3:-}" ]; then
        text="${text} - results: $3"
    fi
    lt_out "$text"
}

# Shared guard sequence for the run modes: layout, derivation, global.json drift, Docker preflight, and results directory
# preflight, fail-fast. Prints the run header (and the failing labeled line on failure). Arguments: mode, source-root,
# results-dir. Sets LT_GUARD_REASON and LT_GUARD_RESULTS_PATH; returns 0 on success, 1 on failure. The derivation is left
# in the LT_DV_* variables.
LT_GUARD_REASON=""
LT_GUARD_RESULTS_PATH=""
lt_guard_sequence() {
    local mode="$1" source_root="$2" results_dir="$3" channel_text warning directory_warning
    LT_GUARD_REASON=""
    LT_GUARD_RESULTS_PATH=""

    lt_out "linuxtest ${mode}"
    lt_report_line "Source root" "$source_root"

    lt_check_layout "$source_root"
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "Layout" "$(lt_result_text)"
        LT_GUARD_REASON="layout check failed"
        return 1
    fi

    lt_derive "$source_root"
    if [ "$LT_DV_FAILURE" = "NoTfms" ]; then
        lt_report_line "Highest TFM" "FAIL: $(lt_no_tfms_message)"
        LT_GUARD_REASON="no target frameworks found"
        return 1
    fi
    lt_report_line "Highest TFM" "${LT_DV_HIGHEST} (declared in: $(printf '%s\n' "$LT_DV_SOURCES" | lt_join_lines ', '))"
    lt_report_line "SDK line" "$LT_DV_SDK_LINE"
    if [ "$LT_DV_FAILURE" = "NoTestTfms" ]; then
        lt_report_line "Test TFMs" "FAIL: $(lt_no_test_tfms_message)"
        LT_GUARD_REASON="no test target frameworks found"
        return 1
    fi
    channel_text="$LT_DV_CHANNELS"
    if [ -z "$channel_text" ]; then
        channel_text="(none)"
    fi
    lt_report_line "Runtime channels" "$channel_text"

    lt_check_global_json "$source_root"
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "global.json SDK" "$(lt_result_text)"
        LT_GUARD_REASON="global.json check failed"
        return 1
    fi

    lt_check_docker
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "Docker" "$(lt_result_text)"
        LT_GUARD_REASON="Docker preflight failed"
        return 1
    fi

    LT_GUARD_RESULTS_PATH="$(lt_resolve_results_dir "$results_dir" "$source_root")"
    lt_check_results_dir "$LT_GUARD_RESULTS_PATH"
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "Results directory" "$(lt_result_text)"
        LT_GUARD_REASON="results directory check failed"
        return 1
    fi

    lt_report_line "Image" "$LT_IMAGE_NAME"
    lt_report_line "NuGet volume" "$LT_NUGET_VOLUME_NAME"
    lt_report_line "Results directory" "$LT_GUARD_RESULTS_PATH"
    if [ -n "$LT_DV_WARNINGS" ]; then
        while IFS= read -r warning; do
            lt_out "$warning"
        done <<< "$LT_DV_WARNINGS"
    fi
    directory_warning="$(lt_results_dir_warning "$LT_GUARD_RESULTS_PATH" "$source_root")"
    if [ -n "$directory_warning" ]; then
        lt_out "$directory_warning"
    fi
    return 0
}

# Checks the files that 'all' needs beyond the standard run: the Explicit test projects, the explicit runner overlay, and the
# in-image Explicit helper. Prints nothing when they all exist; otherwise prints the problem text. Argument: source-root.
lt_explicit_layout_problem() {
    local root="$1" project relative missing=""
    local -a required=()
    for project in "${LT_EXPLICIT_PROJECTS[@]}"; do
        required+=("Tst/${project}/${project}.csproj")
    done
    required+=("$LT_EXPLICIT_RUNNER_OVERLAY_PATH" "$LT_EXPLICIT_HELPER_NAME")
    for relative in "${required[@]}"; do
        if [ ! -f "${root}/${relative}" ]; then
            missing="${missing:+${missing}, }${relative}"
        fi
    done
    if [ -n "$missing" ]; then
        printf 'missing required file(s) in %s: %s.' "$root" "$missing"
    fi
}

# Validates LT_TFM against the derived test target frameworks. Sets LT_TFM_NORMALIZED on success. Prints the FAIL
# reason through the caller. Returns 0 on success, 1 on failure, and sets LT_TFM_REASON.
LT_TFM_REASON=""
lt_validate_tfm() {
    local value="$1" lowered major minor normalized tfm found=0
    LT_TFM_REASON=""
    LT_TFM_NORMALIZED=""
    lowered="$(lt_lower "$value")"
    if ! [[ "$lowered" =~ ^net([0-9]+)\.([0-9]+)$ ]]; then
        LT_TFM_REASON="invalid target framework filter '${value}'"
        return 1
    fi
    major=$((10#${BASH_REMATCH[1]}))
    minor=$((10#${BASH_REMATCH[2]}))
    normalized="net${major}.${minor}"
    while IFS= read -r tfm; do
        [ -z "$tfm" ] && continue
        if [ "$tfm" = "$normalized" ]; then
            found=1
            break
        fi
    done <<< "$LT_DV_TEST_TFMS"
    if [ "$found" -ne 1 ]; then
        LT_TFM_REASON="unknown test target framework '${value}'"
        return 1
    fi
    LT_TFM_NORMALIZED="$normalized"
    return 0
}

# Prints the unit-segment start line. Unfiltered wording stays comparable with earlier phases.
lt_unit_start_line() {
    local tfm="$1" test_filter="$2" coverage="$3" tfm_text text
    if [ -z "$tfm" ] && [ -z "$test_filter" ]; then
        if [ "$coverage" -eq 1 ]; then
            printf '%s' "linuxtest: running unit tests in the container (Release, all test TFMs, Explicit tests excluded, coverage: Cobertura) ..."
            return 0
        fi
        printf '%s' "linuxtest: running unit tests in the container (Release, all test TFMs, Explicit tests excluded) ..."
        return 0
    fi
    tfm_text="all test TFMs"
    if [ -n "$tfm" ]; then
        tfm_text="$tfm"
    fi
    text="linuxtest: running unit tests in the container (Release, ${tfm_text}, Explicit tests excluded"
    if [ -n "$test_filter" ]; then
        text="${text}, filter: ${test_filter}"
    fi
    if [ "$coverage" -eq 1 ]; then
        text="${text}, coverage: Cobertura"
    fi
    printf '%s' "${text}) ..."
}

# Removes prior Cobertura artifacts so the coverage evidence check refers to this run. Leaves unit XML and explicit/.
lt_remove_prior_coverage() {
    local results_path="$1" file directory nested found
    if [ ! -d "$results_path" ]; then
        return 0
    fi
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        rm -f "$file"
    done < <(find "$results_path" -maxdepth 1 -type f -name "*${LT_COVERAGE_FILE_SUFFIX}")
    while IFS= read -r directory; do
        [ -z "$directory" ] && continue
        if [ "$(basename "$directory")" = "$LT_EXPLICIT_RESULTS_FOLDER" ]; then
            continue
        fi
        found=0
        while IFS= read -r nested; do
            [ -z "$nested" ] && continue
            found=1
            break
        done < <(find "$directory" -type f -name "*${LT_COVERAGE_FILE_SUFFIX}")
        if [ "$found" -eq 1 ]; then
            rm -rf "$directory"
        fi
    done < <(find "$results_path" -mindepth 1 -maxdepth 1 -type d)
}

# Prints Cobertura files under the results tree, excluding anything under explicit/. Argument: results-path.
lt_coverage_files() {
    local results_path="$1" file
    if [ ! -d "$results_path" ]; then
        return 0
    fi
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        case "$file" in
            "${results_path}/${LT_EXPLICIT_RESULTS_FOLDER}" | "${results_path}/${LT_EXPLICIT_RESULTS_FOLDER}/"*) continue ;;
        esac
        printf '%s\n' "$file"
    done < <(find "$results_path" -type f -name "*${LT_COVERAGE_FILE_SUFFIX}")
}

# Applies host-friendly ownership of the bind-mounted results tree to the invoking uid:gid. Returns 0 on success.
lt_apply_results_ownership() {
    local results_path="$1" uid gid rc
    uid="$(id -u)"
    gid="$(id -g)"
    docker run --rm --mount "type=bind,source=${results_path},target=${LT_CONTAINER_RESULTS_PATH}" \
        -e "LINUXTEST_HOST_UID=${uid}" -e "LINUXTEST_HOST_GID=${gid}" \
        "$LT_IMAGE_NAME" bash "$LT_CONTAINER_CHOWN_HELPER_PATH"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    return 0
}

# Applies results ownership after a segment outcome is known. A passing segment becomes ERROR when ownership fails;
# a failed or errored segment keeps its status and prints a warning.
lt_apply_ownership_to_segment() {
    local results_path="$1"
    if lt_apply_results_ownership "$results_path"; then
        return 0
    fi
    if [ "$LT_SEG_STATUS" = "PASS" ]; then
        LT_SEG_STATUS="ERROR"
        LT_SEG_REASON="could not set results ownership"
        return 0
    fi
    lt_out "linuxtest: warning: could not set results ownership"
}

# Shared prepare sequence of the run modes: guard sequence, optional Explicit file preflight, TFM filter validation,
# results directory creation, one image build, and one in-image assertion. Prints the FAIL summary itself when a step
# fails. Arguments: mode, source-root, results-dir, check-explicit (0 or 1). Returns 0 on success and sets
# LT_PREPARE_RESULTS_PATH; returns 1 on failure. The derivation is left in the LT_DV_* variables.
LT_PREPARE_RESULTS_PATH=""
lt_prepare() {
    local mode="$1" source_root="$2" results_dir="$3" check_explicit="$4" results_path rc line problem
    local -a build_args=() assert_args=()
    LT_PREPARE_RESULTS_PATH=""
    LT_TFM_NORMALIZED=""

    if ! lt_guard_sequence "$mode" "$source_root" "$results_dir"; then
        lt_fail_summary "$mode" "$LT_GUARD_REASON" ""
        return 1
    fi
    results_path="$LT_GUARD_RESULTS_PATH"

    if [ -n "$LT_TFM" ]; then
        if ! lt_validate_tfm "$LT_TFM"; then
            lt_fail_summary "$mode" "$LT_TFM_REASON" ""
            return 1
        fi
    fi

    if [ "$check_explicit" -eq 1 ]; then
        problem="$(lt_explicit_layout_problem "$source_root")"
        if [ -n "$problem" ]; then
            lt_report_line "Explicit projects" "FAIL: ${problem}"
            lt_fail_summary "$mode" "explicit project check failed" "$results_path"
            return 1
        fi
    fi

    if ! mkdir -p "$results_path"; then
        lt_err "linuxtest: error: cannot create '${results_path}'"
        lt_fail_summary "$mode" "could not create the results directory" ""
        return 1
    fi

    lt_out "linuxtest: building image '${LT_IMAGE_NAME}' ..."
    while IFS= read -r line; do
        build_args+=("$line")
    done < <(lt_docker_build_args)
    docker build "${build_args[@]}" -t "$LT_IMAGE_NAME" -f "${source_root}/linuxtest.dockerfile" "$source_root"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        lt_fail_summary "$mode" "image build failed (docker build exit code ${rc})" "$results_path"
        return 1
    fi

    lt_out "linuxtest: verifying image SDK and runtimes ..."
    while IFS= read -r line; do
        assert_args+=("$line")
    done < <(lt_docker_assert_args)
    docker run --rm "${assert_args[@]}" "$LT_IMAGE_NAME" bash /app/linuxtest-assert.sh
    rc=$?
    if [ "$rc" -ne 0 ]; then
        lt_fail_summary "$mode" "image assertion failed" "$results_path"
        return 1
    fi

    LT_PREPARE_RESULTS_PATH="$results_path"
    return 0
}

# Segment outcome (set by lt_unit_segment and lt_explicit_segment): LT_SEG_STATUS is PASS, FAIL, or ERROR; LT_SEG_REASON
# explains FAIL and ERROR; LT_SEG_FILES is the number of result files counted for PASS.
LT_SEG_STATUS=""
LT_SEG_REASON=""
LT_SEG_FILES=0

# Runs the standard unit suite in the container with a script-owned command that matches the image default CMD when no
# filter is set. Argument: results-path.
lt_unit_segment() {
    local results_path="$1" rc count coverage_count
    local -a run_args=()
    LT_SEG_STATUS="PASS"
    LT_SEG_REASON=""
    LT_SEG_FILES=0

    if [ "$LT_COVERAGE" -eq 1 ]; then
        lt_remove_prior_coverage "$results_path"
    fi
    lt_out "$(lt_unit_start_line "$LT_TFM_NORMALIZED" "$LT_TEST_FILTER" "$LT_COVERAGE")"
    run_args=(run --rm
        --mount "type=volume,source=${LT_NUGET_VOLUME_NAME},target=${LT_NUGET_PACKAGES_PATH}"
        -e "NUGET_PACKAGES=${LT_NUGET_PACKAGES_PATH}"
        --mount "type=bind,source=${results_path},target=${LT_CONTAINER_RESULTS_PATH}"
        "$LT_IMAGE_NAME"
        dotnet test KZDev.PerfUtils.slnx -c Release --no-build
        --logger "xunit;LogFileName={assembly}.{framework}.results.xml"
        --results-directory "$LT_CONTAINER_RESULTS_PATH")
    if [ -n "$LT_TFM_NORMALIZED" ]; then
        run_args+=(--framework "$LT_TFM_NORMALIZED")
    fi
    if [ -n "$LT_TEST_FILTER" ]; then
        run_args+=(--filter "$LT_TEST_FILTER")
    fi
    if [ "$LT_COVERAGE" -eq 1 ]; then
        run_args+=(--collect "$LT_COVERAGE_COLLECT_ARGUMENT")
    fi
    docker "${run_args[@]}"
    rc=$?
    if [ "$rc" -ge 125 ] && [ "$rc" -le 127 ]; then
        LT_SEG_STATUS="ERROR"
        LT_SEG_REASON="container could not run the test command (docker run exit code ${rc})"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        LT_SEG_STATUS="FAIL"
        LT_SEG_REASON="tests failed (container exit code ${rc})"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi

    count=$(($(find "$results_path" -maxdepth 1 -type f -name '*.results.xml' | wc -l)))
    if [ "$count" -eq 0 ]; then
        LT_SEG_STATUS="ERROR"
        LT_SEG_REASON="no test result files were produced"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi
    LT_SEG_FILES="$count"
    if [ "$LT_COVERAGE" -eq 1 ]; then
        coverage_count=$(($(lt_coverage_files "$results_path" | wc -l)))
        if [ "$coverage_count" -eq 0 ]; then
            LT_SEG_STATUS="ERROR"
            LT_SEG_REASON="no coverage files were produced"
            lt_apply_ownership_to_segment "$results_path"
            return 0
        fi
    fi
    lt_apply_ownership_to_segment "$results_path"
}

# Runs the Explicit tests of one project in its own container through the in-image helper. Arguments: results-path,
# project.
lt_explicit_segment() {
    local results_path="$1" project="$2" rc count explicit_path
    local -a run_args=()
    LT_SEG_STATUS="PASS"
    LT_SEG_REASON=""
    LT_SEG_FILES=0

    lt_out "linuxtest: running Explicit tests for ${project} in the container (serialized, TestMode=Explicit) ..."
    run_args=(run --rm
        --mount "type=volume,source=${LT_NUGET_VOLUME_NAME},target=${LT_NUGET_PACKAGES_PATH}"
        -e "NUGET_PACKAGES=${LT_NUGET_PACKAGES_PATH}"
        --mount "type=bind,source=${results_path},target=${LT_CONTAINER_RESULTS_PATH}")
    if [ -n "$LT_TFM_NORMALIZED" ]; then
        run_args+=(-e "LINUXTEST_TFM=${LT_TFM_NORMALIZED}")
    fi
    if [ -n "$LT_TEST_FILTER" ]; then
        run_args+=(-e "LINUXTEST_TEST_FILTER=${LT_TEST_FILTER}")
    fi
    run_args+=("$LT_IMAGE_NAME" bash "$LT_CONTAINER_EXPLICIT_HELPER_PATH" "$project")
    docker "${run_args[@]}"
    rc=$?
    if [ "$rc" -ge 125 ] && [ "$rc" -le 127 ]; then
        LT_SEG_STATUS="ERROR"
        LT_SEG_REASON="explicit runner could not run or could not show executed tests (docker run exit code ${rc})"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        LT_SEG_STATUS="FAIL"
        LT_SEG_REASON="tests failed (container exit code ${rc})"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi

    explicit_path="${results_path}/${LT_EXPLICIT_RESULTS_FOLDER}"
    count=0
    if [ -d "$explicit_path" ]; then
        count=$(($(find "$explicit_path" -maxdepth 1 -type f -name "${project}.*.results.xml" | wc -l)))
    fi
    if [ "$count" -eq 0 ]; then
        LT_SEG_STATUS="ERROR"
        LT_SEG_REASON="no test result files were produced"
        lt_apply_ownership_to_segment "$results_path"
        return 0
    fi
    LT_SEG_FILES="$count"
    lt_apply_ownership_to_segment "$results_path"
}

lt_run_unit() {
    local source_root="$1" results_dir="$2" results_path

    if ! lt_prepare unit "$source_root" "$results_dir" 0; then
        return 2
    fi
    results_path="$LT_PREPARE_RESULTS_PATH"

    lt_unit_segment "$results_path"
    if [ "$LT_SEG_STATUS" = "ERROR" ]; then
        lt_fail_summary unit "$LT_SEG_REASON" "$results_path"
        return 2
    fi
    if [ "$LT_SEG_STATUS" = "FAIL" ]; then
        lt_fail_summary unit "$LT_SEG_REASON" "$results_path"
        return 1
    fi
    lt_out "linuxtest: PASS (unit) - results: ${results_path} (${LT_SEG_FILES} result file(s))"
    return 0
}

# Formats a number of seconds as hh:mm:ss (hours are not wrapped at 24).
lt_format_elapsed() {
    local total="$1"
    printf '%02d:%02d:%02d' $((total / 3600)) $(((total % 3600) / 60)) $((total % 60))
}

# Runs the unit segment and then the Explicit segment of every CI project (serialized, one container each). Every segment
# runs even when an earlier one fails. Exit code: 2 when any segment could not be tested (or a step before the first
# segment failed), else 1 when any segment failed, else 0.
lt_run_all() {
    local source_root="$1" results_dir="$2" results_path
    local -a names=(unit "${LT_EXPLICIT_PROJECTS[@]}")
    local -a labels=() statuses=() files=()
    local total=${#names[@]} index name label prefix started elapsed width=0 entry
    local failed_count=0 errored_count=0 failed_names="" errored_names=""
    local unit_files=0 explicit_files=0 explicit_projects=0 reason

    if ! lt_prepare all "$source_root" "$results_dir" 1; then
        return 2
    fi
    results_path="$LT_PREPARE_RESULTS_PATH"

    for ((index = 0; index < total; index++)); do
        name="${names[$index]}"
        label="$name"
        if [ "$index" -gt 0 ]; then
            label="explicit: ${name}"
        fi
        prefix="linuxtest: [$((index + 1))/${total}] ${label}"
        lt_out "${prefix} ..."

        started=$SECONDS
        if [ "$index" -eq 0 ]; then
            lt_unit_segment "$results_path"
        else
            lt_explicit_segment "$results_path" "$name"
        fi
        elapsed="$(lt_format_elapsed $((SECONDS - started)))"

        if [ "$LT_SEG_STATUS" = "PASS" ]; then
            lt_out "${prefix} - PASS (${LT_SEG_FILES} result file(s), ${elapsed})"
        else
            lt_out "${prefix} - ${LT_SEG_STATUS} (${LT_SEG_REASON}, ${elapsed})"
        fi
        labels+=("$label")
        statuses+=("$LT_SEG_STATUS")
        files+=("$LT_SEG_FILES")
    done

    for label in "${labels[@]}"; do
        if [ "${#label}" -gt "$width" ]; then
            width=${#label}
        fi
    done
    lt_out "linuxtest: segment results:"
    for ((index = 0; index < total; index++)); do
        printf '  %-*s: %s\n' "$width" "${labels[$index]}" "${statuses[$index]}"
        entry="${statuses[$index]}"
        if [ "$entry" = "FAIL" ]; then
            failed_count=$((failed_count + 1))
            failed_names="${failed_names:+${failed_names}, }${names[$index]}"
        elif [ "$entry" = "ERROR" ]; then
            errored_count=$((errored_count + 1))
            errored_names="${errored_names:+${errored_names}, }${names[$index]}"
        fi
    done

    if [ "$failed_count" -eq 0 ] && [ "$errored_count" -eq 0 ]; then
        for ((index = 0; index < total; index++)); do
            if [ "${names[$index]}" = "unit" ]; then
                unit_files=$((unit_files + files[index]))
            else
                explicit_projects=$((explicit_projects + 1))
                explicit_files=$((explicit_files + files[index]))
            fi
        done
        lt_out "linuxtest: PASS (all) - results: ${results_path} (unit: ${unit_files} result file(s); explicit: ${explicit_projects} project(s), ${explicit_files} result file(s) in ${results_path}/${LT_EXPLICIT_RESULTS_FOLDER})"
        return 0
    fi

    if [ "$errored_count" -gt 0 ]; then
        reason="${errored_count} of ${total} segment(s) could not be tested: ${errored_names}"
        if [ "$failed_count" -gt 0 ]; then
            reason="${reason}; tests failed in ${failed_count}: ${failed_names}"
        fi
        lt_fail_summary all "$reason" "$results_path"
        return 2
    fi
    lt_fail_summary all "tests failed in ${failed_count} of ${total} segment(s): ${failed_names}" "$results_path"
    return 1
}

lt_run_clean() {
    local containers images rc container_id count=0

    lt_out "linuxtest clean"

    lt_check_docker
    if [ "$LT_STATUS" = "FAIL" ]; then
        lt_report_line "Docker" "$(lt_result_text)"
        lt_fail_summary clean "Docker preflight failed" ""
        return 2
    fi

    containers="$(docker ps -a -q --filter "ancestor=${LT_IMAGE_NAME}")"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        lt_fail_summary clean "could not list containers (docker ps exit code ${rc})" ""
        return 2
    fi
    if [ -n "$(lt_trim "$containers")" ]; then
        lt_out "linuxtest: containers created from image '${LT_IMAGE_NAME}' exist and were not stopped or removed:"
        while IFS= read -r container_id; do
            container_id="$(lt_trim "$container_id")"
            [ -z "$container_id" ] && continue
            count=$((count + 1))
            lt_out "  ${container_id}   (remove with: docker rm -f ${container_id})"
        done <<< "$containers"
        lt_fail_summary clean "leftover container(s) use the image (${count})" ""
        return 2
    fi

    images="$(docker image ls -q "$LT_IMAGE_NAME")"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        lt_fail_summary clean "could not query the image (docker image ls exit code ${rc})" ""
        return 2
    fi
    local image_absent=0 image_text volume_text
    if [ -z "$(lt_trim "$images")" ]; then
        image_absent=1
    else
        docker rmi "$LT_IMAGE_NAME"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            lt_fail_summary clean "could not remove the image (docker rmi exit code ${rc})" ""
            return 2
        fi
    fi

    if [ "$LT_REMOVE_NUGET_VOLUME" -ne 1 ]; then
        if [ "$image_absent" -eq 1 ]; then
            lt_out "linuxtest: PASS (clean) - image '${LT_IMAGE_NAME}' not found; nothing to remove"
        else
            lt_out "linuxtest: PASS (clean) - image '${LT_IMAGE_NAME}' removed"
        fi
        return 0
    fi

    local volume_absent=0
    if ! docker volume inspect "$LT_NUGET_VOLUME_NAME" > /dev/null 2>&1; then
        volume_absent=1
    else
        docker volume rm "$LT_NUGET_VOLUME_NAME"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            lt_fail_summary clean "could not remove the NuGet volume (docker volume rm exit code ${rc})" ""
            return 2
        fi
    fi

    if [ "$image_absent" -eq 1 ]; then
        image_text="image '${LT_IMAGE_NAME}' not found; nothing to remove"
    else
        image_text="image '${LT_IMAGE_NAME}' removed"
    fi
    if [ "$volume_absent" -eq 1 ]; then
        volume_text="NuGet volume '${LT_NUGET_VOLUME_NAME}' not found; nothing to remove"
    else
        volume_text="NuGet volume '${LT_NUGET_VOLUME_NAME}' removed"
    fi
    lt_out "linuxtest: PASS (clean) - ${image_text}; ${volume_text}"
    return 0
}

lt_main() {
    lt_parse_args "$@"

    if [ "$LT_HELP" -eq 1 ]; then
        lt_usage_lines
        return 0
    fi
    if [ -n "$LT_PARSE_ERROR" ]; then
        lt_err "linuxtest: error: ${LT_PARSE_ERROR}"
        lt_usage_lines >&2
        return 2
    fi

    if { [ "$LT_MODE" = "unit" ] || [ "$LT_MODE" = "all" ] || [ "$LT_MODE" = "clean" ]; } && [ -n "$LT_FIRST_RESERVED" ]; then
        lt_err "linuxtest: error: option '${LT_FIRST_RESERVED}' is not implemented yet and cannot be used with '${LT_MODE}'."
        lt_usage_lines >&2
        return 2
    fi

    if [ "$LT_MODE" = "clean" ] && [ -n "$LT_FIRST_CLEAN_FILTER_SPELLING" ]; then
        lt_err "linuxtest: error: option '${LT_FIRST_CLEAN_FILTER_SPELLING}' cannot be used with 'clean'."
        lt_usage_lines >&2
        return 2
    fi
    if { [ "$LT_MODE" = "unit" ] || [ "$LT_MODE" = "all" ]; } && [ "$LT_REMOVE_NUGET_VOLUME" -eq 1 ]; then
        local spelling="$LT_REMOVE_NUGET_VOLUME_SPELLING"
        if [ -z "$spelling" ]; then
            spelling="--remove-nuget-volume"
        fi
        lt_err "linuxtest: error: option '${spelling}' cannot be used with '${LT_MODE}'."
        lt_usage_lines >&2
        return 2
    fi

    case "$LT_MODE" in
        check)
            lt_run_check "$(lt_source_root)" "$LT_RESULTS_DIR"
            return $?
            ;;
        unit)
            lt_run_unit "$(lt_source_root)" "$LT_RESULTS_DIR"
            return $?
            ;;
        all)
            lt_run_all "$(lt_source_root)" "$LT_RESULTS_DIR"
            return $?
            ;;
        clean)
            lt_run_clean
            return $?
            ;;
    esac
}

#endregion

trap lt_cleanup EXIT
lt_main "$@"
exit_code=$?
exit "$exit_code"
