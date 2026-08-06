#!/bin/zsh

bridge_load_release_metadata() {
  local root="$1"
  local version_file="$root/VERSION"
  local build_file="$root/BUILD_NUMBER"
  local version build_number

  if [[ ! -f "$version_file" ]]; then
    print -u2 -- "error: version file not found at $version_file"
    return 1
  fi
  version="$(tr -d '[:space:]' < "$version_file")"
  if [[ "$version" != <->.<->.<-> ]]; then
    print -u2 -- "error: VERSION must contain a semantic version (X.Y.Z); found '$version'"
    return 1
  fi

  if [[ ! -f "$build_file" ]]; then
    print -u2 -- "error: build number file not found at $build_file"
    return 1
  fi
  build_number="$(tr -d '[:space:]' < "$build_file")"
  if [[ "$build_number" != <-> ]]; then
    print -u2 -- "error: BUILD_NUMBER must contain a nonempty decimal value; found '$build_number'"
    return 1
  fi

  if (( ${+APP_BUILD_NUMBER} )); then
    if [[ "$APP_BUILD_NUMBER" != <-> ]]; then
      print -u2 -- "error: APP_BUILD_NUMBER must be a nonempty decimal value; found '$APP_BUILD_NUMBER'"
      return 1
    fi
    if [[ "$APP_BUILD_NUMBER" != "$build_number" ]]; then
      print -u2 -- "error: APP_BUILD_NUMBER '$APP_BUILD_NUMBER' does not match BUILD_NUMBER '$build_number'; update BUILD_NUMBER instead of overriding release identity"
      return 1
    fi
  fi

  typeset -g BRIDGE_RELEASE_VERSION="$version"
  typeset -g BRIDGE_RELEASE_BUILD_NUMBER="$build_number"
}

bridge_load_git_metadata() {
  local root="$1"
  local revision="unknown"
  local dirty="false"

  if git -C "$root" rev-parse --verify HEAD >/dev/null 2>&1; then
    revision="$(git -C "$root" rev-parse HEAD)"
    if ! git -C "$root" diff-index --quiet HEAD --; then
      dirty="true"
    fi
  fi

  typeset -g BRIDGE_GIT_REVISION="$revision"
  typeset -g BRIDGE_GIT_DIRTY="$dirty"
}

bridge_validate_artifact_version() {
  local requested="$1"
  local artifact="$2"

  if [[ -n "$requested" && "$requested" != "$artifact" ]]; then
    print -u2 -- "error: requested VERSION '$requested' does not match built bundle version '$artifact'"
    return 1
  fi
}
