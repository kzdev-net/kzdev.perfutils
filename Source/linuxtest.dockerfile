# Linux test image for the standard test suite (same projects as CI job test-standard).
#
# Build context: the Source directory (see Tst/README.md and Source/.dockerignore).
#
# Build arguments:
#   SDK_VERSION      (required, no default) SDK line used for the base image tag, for example 10.0.
#                    It must match the SDK line in Source/global.json. The build fails when it is not supplied.
#   RUNTIME_CHANNELS (optional) Comma-separated Microsoft.NETCore.App runtime channels to install in
#                    addition to the runtime that ships with the SDK image, for example 8.0,9.0. These are the
#                    lower target frameworks of the test projects (see Source/Tst/Directory.Build.props).
#                    Whitespace and empty entries are ignored. Empty or absent means no extra runtimes.
#
# The SDK image only contains the runtime for its own SDK line. xUnit v3 test projects are executables that
# need the exact runtime major version of each target framework, so every lower test target framework needs
# its runtime installed here or its test host aborts with a missing-framework error.
#
# Manual build example (run from the Source directory):
#   docker build --build-arg SDK_VERSION=10.0 --build-arg RUNTIME_CHANNELS=8.0,9.0 -t perfutils-linux-tests -f linuxtest.dockerfile .
ARG SDK_VERSION
FROM mcr.microsoft.com/dotnet/sdk:${SDK_VERSION}

ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1

# Install the lower Microsoft.NETCore.App runtimes into the same dotnet root the SDK image uses.
# Placed before the source COPY so source edits do not re-run it. Any install failure fails the build.
ARG RUNTIME_CHANNELS
RUN set -euf; \
    dotnet_root="$(dirname "$(readlink -f "$(command -v dotnet)")")"; \
    channels="$(printf '%s' "${RUNTIME_CHANNELS:-}" | tr ',' ' ')"; \
    if [ -n "$(printf '%s' "${channels}" | tr -d '[:space:]')" ]; then \
        curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh; \
        for channel in ${channels}; do \
            bash /tmp/dotnet-install.sh --runtime dotnet --channel "${channel}" --install-dir "${dotnet_root}"; \
        done; \
        rm -f /tmp/dotnet-install.sh; \
    fi

# Set the working directory inside the container
WORKDIR /app

# Build context is the Source directory (see Tst/README.md).
COPY . .

# Restore the project dependencies
RUN dotnet restore KZDev.PerfUtils.slnx

# Build the project
RUN dotnet build KZDev.PerfUtils.slnx -c Release --no-restore

# Standard tests only (same as CI job test-standard); all TFMs; Release must match build above.
CMD ["dotnet", "test", "KZDev.PerfUtils.slnx", "-c", "Release", "--no-build", "--logger", "xunit;LogFileName={assembly}.{framework}.results.xml", "--results-directory", "/app/Tst/linux-tests-results"]
