#!/usr/bin/env bash
#
# scripts/compat.sh [--dry-run] <flutter-version>...
#
# Compatibility check. For each Flutter version: creates a new app
# with that version's `flutter create`, applies only the steps in the docs' Flutter setup page,
# adds the plugins from this repo, and builds a debug APK and an iOS simulator app. That tests
# the plugins and the docs together. Nothing in the repo changes. The app is built in a temp dir,
# kept when a build fails so it can be inspected.
#
# Flutter comes from fvm (~/fvm/versions/<version>, installed if missing), or $FLUTTER for a
# single version (CI), with an empty Flutter config. iOS builds with the selected Xcode
# (DEVELOPER_DIR); the matrix says which.
# WAVEBROOK_REPO_URL and WAVEBROOK_REPO_TOKEN give the Maven repository and its token (the token can
# also come from the wavebrook_repo_token Gradle property).
# COMPAT_TARGETS="apk" or "ios" builds only one of them (CI runs Android on Linux).
#
set -euo pipefail
PLUGINS="$(cd "$(dirname "$0")/.." && pwd)"

info() { printf '▸ %s\n' "$*"; }
ok()   { printf '✓ %s\n' "$*"; }
die()  { printf '✗ %s\n' "$*" >&2; exit 1; }

DRY_RUN=0; ARGS=()
for a in "$@"; do if [[ "$a" == --dry-run ]]; then DRY_RUN=1; else ARGS+=("$a"); fi; done
[[ ${#ARGS[@]} -gt 0 ]] || die "usage: scripts/compat.sh [--dry-run] <flutter-version>..."
MAVEN_REPO="${WAVEBROOK_REPO_URL:-}"
[[ $DRY_RUN -eq 1 || -n "$MAVEN_REPO" ]] || die "set WAVEBROOK_REPO_URL to the Maven repository URL"

# The minimums in the docs' Flutter setup page.
MIN_AGP="8.9.1"; MIN_GRADLE="8.11.1"; MIN_KOTLIN="2.1.21"
DESUGAR="com.android.tools:desugar_jdk_libs:2.0.4"

ver_lt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | sed -n 1p)" == "$1" ]]; }
# pin <file> <plugin id> <version>: raises a settings.gradle(.kts) plugin version to at least <version>.
pin() {
  local cur
  cur="$(perl -ne 'print $1 if /\Q'"$2"'\E"\)? version "([0-9.]+)"/' "$1")"
  [[ -n "$cur" ]] || die "no $2 version in $1"
  if ver_lt "$cur" "$3"; then
    info "$2 ${cur} → $3"
    perl -pi -e 's/(\Q'"$2"'\E"\)? version ")[0-9.]+/${1}'"$3"'/' "$1"
    return 0
  fi
  return 1
}

prepare() {
  local v="$1" app="$2" flutter="$3" kts=0 ext=""
  "$flutter" create --org com.example --platforms android,ios --project-name compat "$app" >/dev/null
  cd "$app"

  # Plugins from local source; pub still checks their Flutter/Dart constraints against this version.
  perl -pi -e 's/^dependencies:\n/dependencies:\n  wavebrook: any\n  wavebrook_netsignal: any\n/' pubspec.yaml
  printf 'dependency_overrides:\n  wavebrook:\n    path: %s/wavebrook\n  wavebrook_netsignal:\n    path: %s/wavebrook_netsignal\n' \
    "$PLUGINS" "$PLUGINS" >> pubspec.yaml

  # Android: AGP, Kotlin, compileSdk, Java 17, desugaring, Maven repository.
  [[ -f android/settings.gradle.kts ]] && kts=1 && ext=".kts"
  if pin "android/settings.gradle${ext}" com.android.application "$MIN_AGP"; then
    perl -pi -e 's/gradle-[0-9.]+-(all|bin)\.zip/gradle-'"$MIN_GRADLE"'-$1.zip/' android/gradle/wrapper/gradle-wrapper.properties
  fi
  pin "android/settings.gradle${ext}" org.jetbrains.kotlin.android "$MIN_KOTLIN" || true
  local gradle="android/app/build.gradle${ext}" repo
  perl -pi -e 's/VERSION_1_8|VERSION_11/VERSION_17/g' "$gradle"
  if [[ $kts -eq 1 ]]; then
    perl -pi -e 's/compileSdk = flutter\.compileSdkVersion/compileSdk = maxOf(36, flutter.compileSdkVersion)/;
                 s/^(\s*)compileOptions \{\n/$1compileOptions {\n$1    isCoreLibraryDesugaringEnabled = true\n/' "$gradle"
    printf '\ndependencies {\n    coreLibraryDesugaring("%s")\n}\n' "$DESUGAR" >> "$gradle"
    repo='maven { url = uri("'"${MAVEN_REPO}"'"); credentials { username = "token"; password = providers.gradleProperty("wavebrook_repo_token").orElse(providers.environmentVariable("WAVEBROOK_REPO_TOKEN")).orNull } }'
  else
    perl -pi -e 's/compileSdk = flutter\.compileSdkVersion/compileSdk = Math.max(36, flutter.compileSdkVersion)/;
                 s/^(\s*)compileOptions \{\n/$1compileOptions {\n$1    coreLibraryDesugaringEnabled = true\n/' "$gradle"
    printf '\ndependencies {\n    coreLibraryDesugaring "%s"\n}\n' "$DESUGAR" >> "$gradle"
    repo="maven { url '${MAVEN_REPO}'; credentials { username 'token'; password providers.gradleProperty('wavebrook_repo_token').orElse(providers.environmentVariable('WAVEBROOK_REPO_TOKEN')).getOrNull() } }"
  fi
  grep -q coreLibraryDesugaringEnabled "$gradle" || grep -q isCoreLibraryDesugaringEnabled "$gradle" || die "couldn't enable desugaring in $gradle"
  REPO_LINE="$repo" perl -0pi -e 's/(mavenCentral\(\)\n)/$1        $ENV{REPO_LINE}\n/' "android/build.gradle${ext}"
  grep -q wavebrook_repo_token "android/build.gradle${ext}" || die "couldn't add the Maven repository"

  # iOS: deployment target 15. Before Flutter 3.44 the default is CocoaPods, which needs the specs
  # repository (those versions can't build with Xcode 27, even without our plugins: use 26.x).
  perl -pi -e 's/IPHONEOS_DEPLOYMENT_TARGET = 1[0-4]\.0;/IPHONEOS_DEPLOYMENT_TARGET = 15.0;/' ios/Runner.xcodeproj/project.pbxproj
  if ver_lt "$v" 3.44.0; then # ponytail: SwiftPM became the default in 3.44 (flutter_tools features.dart)
    { printf "source 'https://github.com/wavebrook/cocoapods-specs.git'\nsource 'https://cdn.cocoapods.org/'\n"
      sed "s/^# platform :ios, .*/platform :ios, '15.0'/" \
        "$(ls "$(dirname "$(dirname "$flutter")")"/packages/flutter_tools/templates/cocoapods/Podfile-ios{-swift,} 2>/dev/null | sed -n 1p)"
    } > ios/Podfile
  fi
}

failed=()
for v in "${ARGS[@]}"; do
  flutter="${FLUTTER:-$HOME/fvm/versions/$v/bin/flutter}"
  xcode="$(xcodebuild -version 2>/dev/null | sed -n 1p || true)"
  info "Flutter ${v} (${xcode:-no Xcode})"
  if [[ ${DRY_RUN} -eq 1 ]]; then
    [[ -x "$flutter" ]] || printf '  [dry-run] fvm install %s\n' "$v"
    printf '  [dry-run] flutter create, apply the docs setup steps, flutter build apk --debug, flutter build ios --debug --no-codesign --simulator\n'
    continue
  fi
  [[ -x "$flutter" ]] || fvm install "$v" >/dev/null
  app="$(mktemp -d "${TMPDIR:-/tmp}/compat.XXXXXX")/compat-${v}"
  # An empty Flutter config, as on CI: the version's own defaults (a global
  # enable-swift-package-manager would hide the CocoaPods path before 3.44).
  export XDG_CONFIG_HOME="$(dirname "$app")/config"; mkdir -p "$XDG_CONFIG_HOME"
  ( prepare "$v" "$app" "$flutter" ) || die "couldn't set up the app for Flutter ${v} (${app})"
  for target in ${COMPAT_TARGETS:-apk ios}; do
    log="${app}/build-${target}.log"
    if [[ "$target" == apk ]]; then cmd=(build apk --debug); else cmd=(build ios --debug --no-codesign --simulator); fi
    if (cd "$app" && "$flutter" pub get && "$flutter" "${cmd[@]}") > "$log" 2>&1; then
      ok "Flutter ${v}: ${target}"
    else
      printf '✗ Flutter %s: %s failed, see %s\n' "$v" "$target" "$log"; failed+=("${v}/${target}")
    fi
  done
  [[ " ${failed[*]-} " == *" ${v}/"* ]] || rm -rf "$(dirname "$app")"
done

[[ ${#failed[@]} -eq 0 ]] || die "failed: ${failed[*]}"
ok "all builds passed"
