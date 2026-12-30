#!/usr/bin/env bash
# usage: package-mac-app-store.sh APP PROFILE OUTPUT_PKG
# Signs a sandboxed NipaPlay.app for the Mac App Store with identities that are
# already in the keychain, then wraps it in a signed installer package.
set -euo pipefail
app=$1 profile=$2 output=$3
bundle=com.aimessoft.nipaplay
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

security cms -D -i "$profile" > "$work/profile.plist"
app_identity=$(python3 - "$work/profile.plist" <<'PY'
import hashlib, plistlib, re, subprocess, sys
profile = plistlib.load(open(sys.argv[1], 'rb'))
allowed = {hashlib.sha1(c).hexdigest().upper() for c in profile['DeveloperCertificates']}
found = subprocess.check_output(['security', 'find-identity', '-v', '-p', 'codesigning'], text=True)
print(next(i for i in re.findall(r'([0-9A-F]{40}) "Apple Distribution', found) if i in allowed))
PY
)
installer_identity=$(security find-identity -v | sed -nE 's/.*\) ([0-9A-F]{40}) "3rd Party Mac Developer Installer.*/\1/p' | head -1)
test -n "$app_identity" && test -n "$installer_identity"

team=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$work/profile.plist")
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = "$bundle"
cp macos/Runner/Release.entitlements "$work/app.entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.$bundle" "$work/app.entitlements"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$work/app.entitlements"
test "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$work/app.entitlements")" = true

# The App Store accepts only letters, digits, hyphens and periods in the bundle
# identifiers of embedded code (error 90277). media-kit ships one with "_".
while IFS= read -r -d '' plist; do
  identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null) || continue
  fixed=${identifier//[^A-Za-z0-9.-]/-}
  [[ "$fixed" == "$identifier" ]] && continue
  echo "identifier: $identifier -> $fixed"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $fixed" "$plist"
done < <(find "$app/Contents/Frameworks" -name Info.plist -type f -print0)

cp "$profile" "$app/Contents/embedded.provisionprofile"
xattr -cr "$app"

# Any other executable in the bundle has to inherit the sandbox.
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.app-sandbox bool true' \
  -c 'Add :com.apple.security.inherit bool true' "$work/helper.entitlements" >/dev/null
main="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
while IFS= read -r file; do
  [[ "$file" == "$main" ]] && continue
  kind=$(file -b "$file")
  [[ "$kind" == *Mach-O* ]] || continue
  if [[ "$kind" == *executable* && "$kind" != *"shared library"* && "$file" != *.framework/* ]]; then
    echo "helper: ${file#"$app/"}"
    codesign --force --timestamp=none --entitlements "$work/helper.entitlements" --sign "$app_identity" "$file"
  else
    codesign --force --timestamp=none --sign "$app_identity" "$file"
  fi
done < <(find "$app/Contents" -type f)
# Deepest bundles first, so every seal covers finished content.
find "$app/Contents" -depth -type d \( -name '*.framework' -o -name '*.bundle' -o -name '*.xpc' -o -name '*.appex' \) -print0 |
  while IFS= read -r -d '' nested; do
    if [[ "$nested" == *.bundle ]] && ! find "$nested" -type f -exec file -b {} + | grep -q Mach-O; then continue; fi
    codesign --force --timestamp=none --sign "$app_identity" "$nested"
  done
codesign --force --timestamp=none --entitlements "$work/app.entitlements" --sign "$app_identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

productbuild --component "$app" /Applications --sign "$installer_identity" "$output"
pkgutil --check-signature "$output" | sed -E 's/(Installer|Distribution|Developer[^:]*): .*/\1: …/'
