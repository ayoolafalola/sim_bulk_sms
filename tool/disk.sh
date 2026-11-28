# Disk space for release and deploy scripts. Source it, then:
#
#   disk_ensure 15 ios "$APP_DIR"      # stop unless 15 GB are free, freeing iOS rebuildables if needed
#
# When enough space is already available, nothing is removed. App folders are
# Flutter apps. When space is short, old signed bundles go first: only the
# newest $DISK_KEEP_RELEASES (default 2) of each kind in build/releases are
# kept, since the stores keep every uploaded build. Then caches that are
# reclaimable but not rebuilt by every build, one at a time: each app's
# .dart_tool/flutter_build, the Dart analysis server's cache, the Codex,
# Swift Package Manager, npm and Spotify caches, and Gradle's temporary files.
# Other build/ output and caches are cleared only if that is not enough. Kinds are ios, android,
# ios,android or none. The other platform's caches go first (Gradle for iOS,
# Xcode for Android); only if that is not enough are the platform's own caches
# cleared too, before giving up. Gradle's unpacked libraries always go last:
# the next Android build has to unpack them again. Kind none (API/web) never clears app caches.
#
# Otherwise only rebuildable files are removed. Always kept: the newest signed
# releases (build/releases), deploy logs, crash-report debug info (*debug-info),
# exported .ipa files (build/ios/ipa), downloaded dependencies (Gradle's
# downloaded libraries, which take a long time to fetch again, the pub cache
# and Pods), simulators and their data, Xcode archives, the Trash and
# anything outside these caches.
# Keep this file in sync with Contacts++ (mobile/tool/disk.sh).

disk_free_gb() { df -g "$HOME" | awk 'NR == 2 { print $4 }'; }

DISK_KEEP_RELEASES="${DISK_KEEP_RELEASES:-2}"

# Signed bundles already uploaded to the stores (which keep them): keep the
# newest DISK_KEEP_RELEASES of each kind, delete the older ones.
_disk_prune_releases() {
  local dir="$1/build/releases" pattern item
  [[ -d "$dir" ]] || return 0
  for pattern in '*.aab' '*.apk' '*.ipa' 'ios-*'; do
    # shellcheck disable=SC2086 # the pattern must expand
    ls -1dt "$dir"/$pattern 2>/dev/null | tail -n "+$((DISK_KEEP_RELEASES + 1))" |
      while IFS= read -r item; do rm -rf "$item"; done
  done
  return 0
}

# An app's build/ output, except what must be kept (see above).
_disk_clear_app_build() {
  local app="$1" item name sub
  [[ -d "$app/build" ]] || return 0
  for item in "$app"/build/* "$app"/build/.[!.]*; do
    [[ -e "$item" ]] || continue
    name="${item##*/}"
    case "$name" in
      releases | deploy-logs | *debug-info*) continue ;;
      ios)
        for sub in "$item"/* "$item"/.[!.]*; do
          [[ -e "$sub" && "${sub##*/}" != ipa ]] && rm -rf "$sub"
        done
        ;;
      *) rm -rf "$item" ;;
    esac
  done
  return 0
}

# Each app's Flutter build cache (rebuilt by the next build).
_disk_clear_flutter_build() {
  local app
  for app in "$@"; do rm -rf "$app/.dart_tool/flutter_build"; done
  return 0
}

_disk_clear_dart_analysis() { rm -rf "$HOME/.dartServer/.analysis-driver"; return 0; }
_disk_clear_codex() { rm -rf "$HOME/Library/Caches/com.openai.codex"; return 0; }
_disk_clear_swiftpm() { rm -rf "$HOME/Library/Caches/org.swift.swiftpm"; return 0; }
_disk_clear_npm() { command -v npm >/dev/null 2>&1 && npm cache clean --force >/dev/null 2>&1; return 0; }
_disk_clear_spotify() { rm -rf "$HOME/Library/Caches/com.spotify.client"; return 0; }
_disk_clear_gradle_tmp() { rm -rf "$HOME/.gradle/.tmp"; return 0; }

_disk_clear_xcode() {
  rm -rf "$HOME/Library/Developer/Xcode/DerivedData/"* "$HOME/Library/Developer/CoreSimulator/Caches/"* 2>/dev/null
  return 0
}

_disk_clear_xcode_downloads() {
  rm -rf "$HOME/Library/Caches/CocoaPods/"* "$HOME/Library/Caches/com.apple.dt.Xcode/"* 2>/dev/null
  return 0
}

_disk_clear_gradle() {
  rm -rf "$HOME/.gradle/caches/build-cache-"* 2>/dev/null
  find "$HOME/.gradle/daemon" -name '*.log' -type f -delete 2>/dev/null
  return 0
}

# Gradle's unpacked/transformed libraries: rebuilt from the downloaded ones, no network needed.
# Running Gradle daemons remember these files, so stop them first or the next
# build fails with NoSuchFileException on a transformed jar.
_disk_clear_gradle_transforms() {
  pkill -f 'org.gradle.launcher.daemon.bootstrap.GradleDaemon' 2>/dev/null && sleep 2
  rm -rf "$HOME/.gradle/caches/"*/transforms "$HOME/.gradle/caches/transforms-"* 2>/dev/null
  return 0
}

# Device support for iPhones not connected in 30 days (Xcode copies it again when one is).
_disk_clear_old_device_support() {
  local dir
  for dir in "$HOME/Library/Developer/Xcode/iOS DeviceSupport" "$HOME/Library/Developer/Xcode/watchOS DeviceSupport"; do
    [[ -d "$dir" ]] && find "$dir" -mindepth 1 -maxdepth 1 -mtime +30 -exec rm -rf {} + 2>/dev/null
  done
  xcrun simctl delete unavailable >/dev/null 2>&1
  return 0
}

# disk_ensure GB KINDS [app folders...]: succeeds when GB are free, after
# freeing rebuildable files step by step if needed (the other platform's
# first, then the platform's own); fails
# (status 1) otherwise.
disk_ensure() {
  local need="$1" kinds="$2"; shift 2
  local free step label app
  local -a steps=()
  # Reclaimable caches no build needs back straight away come first, before
  # the build caches each build would only make again.
  # Never Gradle's downloaded libraries: fetching them again takes too long.
  local -a reclaim=(flutter_build dart_analysis codex swiftpm npm spotify gradle_tmp)
  case "$kinds" in
    none) steps=(releases) ;;
    ios) steps=(releases "${reclaim[@]}" gradle device_support apps xcode xcode_downloads transforms) ;;
    android) steps=(releases "${reclaim[@]}" xcode device_support xcode_downloads apps gradle transforms) ;;
    ios,android|android,ios) steps=(releases "${reclaim[@]}" device_support apps xcode gradle xcode_downloads transforms) ;;
    *) echo "✗ Unknown disk cache kind: $kinds" >&2; return 2 ;;
  esac
  free="$(disk_free_gb)"
  if (( free >= need )); then
    echo "▸ Disk: $free GB free (this needs $need GB)"
    return 0
  fi
  echo "▸ Disk: only $free GB free and this needs $need GB; freeing rebuildable files"
  for step in "${steps[@]}"; do
    case "$step" in
      releases) label="old signed releases (newest $DISK_KEEP_RELEASES kept)"; for app in "$@"; do _disk_prune_releases "$app"; done ;;
      flutter_build) label="Flutter build caches (.dart_tool/flutter_build)"; _disk_clear_flutter_build "$@" ;;
      dart_analysis) label="Dart analysis cache"; _disk_clear_dart_analysis ;;
      codex) label="Codex cache"; _disk_clear_codex ;;
      swiftpm) label="Swift Package Manager cache"; _disk_clear_swiftpm ;;
      npm) label="npm cache"; _disk_clear_npm ;;
      spotify) label="Spotify cache"; _disk_clear_spotify ;;
      gradle_tmp) label="Gradle temporary files"; _disk_clear_gradle_tmp ;;
      apps) label="old build output"; for app in "$@"; do _disk_clear_app_build "$app"; done ;;
      xcode) label="Xcode build caches"; _disk_clear_xcode ;;
      xcode_downloads) label="Xcode and CocoaPods download caches"; _disk_clear_xcode_downloads ;;
      gradle) label="Gradle build cache"; _disk_clear_gradle ;;
      transforms) label="Gradle's unpacked libraries"; _disk_clear_gradle_transforms ;;
      device_support) label="old iPhone device support"; _disk_clear_old_device_support ;;
    esac
    free="$(disk_free_gb)"
    echo "  cleared $label: $free GB free"
    (( free >= need )) && return 0
  done
  echo "✗ Still only $free GB free; this needs $need GB. Empty the Trash or move large files off this Mac, then run again." >&2
  return 1
}
