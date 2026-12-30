#!/bin/bash
# Sourced by backend build/test/inspection entry points after PROJECT_ROOT is set.
# Go verifies downloaded toolchains through its module checksum mechanism.
KEYBASE_MINIMAL_GO_VERSION="$(cat "$PROJECT_ROOT/.go-version")"
[[ "$KEYBASE_MINIMAL_GO_VERSION" =~ ^1\.[0-9]+\.[0-9]+$ ]] || {
    printf '%s\n' 'Invalid pinned Go toolchain version.' >&2
    exit 1
}
export GOMODCACHE="${KEYBASE_MINIMAL_GOMODCACHE:-${GOMODCACHE:-$PROJECT_ROOT/build/go-mod}}"
export GOCACHE="${KEYBASE_MINIMAL_GOCACHE:-${GOCACHE:-$PROJECT_ROOT/build/go-cache}}"
export GOENV=off GOTOOLCHAIN="go$KEYBASE_MINIMAL_GO_VERSION" GOWORK=off GOFLAGS= GOSUMDB=sum.golang.org GOTELEMETRY=off
export GOPROXY=https://proxy.golang.org,direct
# Unsetting these alone allows persistent `go env -w` values to take effect.
# Disable the saved configuration and explicitly clear bypasses inherited from
# the invoking shell before downloading either dependencies or the scanner.
export GOPRIVATE= GONOSUMDB= GONOPROXY= GOINSECURE=
# A target, compiler or experiment inherited from the invoking shell would
# change the helper without changing any recorded build input. Use the host
# target and the default toolchain settings.
unset GOOS GOARCH GOARM64 GOAMD64 GOEXPERIMENT CGO_ENABLED CC CXX AR
KEYBASE_MINIMAL_MACOS_VERSION="$(cat "$PROJECT_ROOT/.macos-version")"
[[ "$KEYBASE_MINIMAL_MACOS_VERSION" =~ ^[0-9]+\.[0-9]+$ ]] || {
    printf '%s\n' 'Invalid macOS deployment version.' >&2
    exit 1
}
export MACOSX_DEPLOYMENT_TARGET="$KEYBASE_MINIMAL_MACOS_VERSION"
# External CGO linking otherwise inherits the installed SDK's minimum version.
export CGO_CFLAGS="-O2 -g -mmacosx-version-min=$KEYBASE_MINIMAL_MACOS_VERSION"
export CGO_CXXFLAGS="$CGO_CFLAGS"
export CGO_CPPFLAGS="-mmacosx-version-min=$KEYBASE_MINIMAL_MACOS_VERSION"
export CGO_LDFLAGS="-O2 -g -mmacosx-version-min=$KEYBASE_MINIMAL_MACOS_VERSION"
case "${KEYBASE_MINIMAL_RELEASE:-0}" in
    0) ;;
    1) [ -n "${KEYBASE_MINIMAL_SIGN_IDENTITY:-}" ] && [ "$KEYBASE_MINIMAL_SIGN_IDENTITY" != '-' ] || {
        printf '%s\n' 'A Developer ID Application identity is required for release builds.' >&2
        exit 1
    } ;;
    *) printf '%s\n' 'KEYBASE_MINIMAL_RELEASE must be 0 or 1.' >&2; exit 1 ;;
esac
