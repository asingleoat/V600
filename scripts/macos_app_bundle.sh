#!/bin/sh
# Assemble CerealGrain.app around a release cerealgrain-ui and put it in a disk
# image for sharing. Every
# library it loads from outside macOS goes into Contents/Frameworks with the
# load commands pointed there, and everything is signed ad hoc: no identity,
# so nothing in the signature names a person. Run by `zig build app-bundle`.
#
# usage: macos_app_bundle.sh <cerealgrain-ui> <cerealgrain> <output dir> <version>
#
# The version is the commit's short hash, which build.zig reads from git.
set -eu
# codesign, ditto, and plutil are macOS's own; a Nix shell may not list them.
PATH=$PATH:/usr/bin:/bin

exe=$1
cli=$2
out=$3
version=$4
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
app=$out/CerealGrain.app
frameworks=$app/Contents/Frameworks
# macOS compares bundle versions by CFBundleVersion, a number: the commit count.
build=$(git -C "$repo" rev-list --count HEAD 2>/dev/null || echo 0)
case $version in
  unknown) echo "app-bundle: the build could not read the commit from git" >&2; exit 1 ;;
  *-dirty) echo "app-bundle: warning: building from uncommitted changes ($version)" >&2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$frameworks" "$app/Contents/Resources"
cp "$exe" "$app/Contents/MacOS/cerealgrain-ui"
cp "$cli" "$app/Contents/MacOS/cerealgrain"
chmod 755 "$app/Contents/MacOS/cerealgrain-ui" "$app/Contents/MacOS/cerealgrain"

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>CerealGrain</string>
  <key>CFBundleDisplayName</key><string>CerealGrain</string>
  <key>CFBundleIdentifier</key><string>io.github.asingleoat.cerealgrain</string>
  <key>CFBundleExecutable</key><string>cerealgrain-ui</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
plutil -lint "$app/Contents/Info.plist" > /dev/null

# install_name_tool warns that each edit invalidates the signature, and
# codesign that it replaces one; show their output only when they fail.
quiet() {
  "$@" 2> "$work/stderr" || { cat "$work/stderr" >&2; return 1; }
}

rpaths_of() {
  otool -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }'
}

# Prints "reference resolved-path" for each library $1 (bundled copy) loads
# from outside macOS, resolving @rpath and @loader_path against $2 (where the
# library came from). Its own install name is skipped.
bundled_deps() {
  image=$1
  origin_dir=$(dirname "$2")
  self=$(otool -D "$image" | tail -n +2)
  rpaths=$(rpaths_of "$image" | sed "s|@loader_path|$origin_dir|")
  otool -L "$image" | tail -n +2 | awk '{ print $1 }' | while read -r ref; do
    [ "$ref" = "$self" ] && continue
    case $ref in
      /usr/lib/* | /System/* | @executable_path/*) ;;
      @rpath/*)
        found=
        for dir in $rpaths; do
          if [ -f "$dir/${ref#@rpath/}" ]; then
            found=$dir/${ref#@rpath/}
            break
          fi
        done
        echo "$ref ${found:-unresolved}"
        ;;
      @loader_path/*) echo "$ref $origin_dir/${ref#@loader_path/}" ;;
      *) echo "$ref $ref" ;;
    esac
  done
}

# Breadth first from the executables: copy each library once, by the name of
# the file behind any symlinks, and point every reference at the copy. Two
# different builds of one library (Nix can carry both) each keep their own
# copy, the second prefixed with its store hash.
: > "$work/copied"
printf '%s\n' "$app/Contents/MacOS/cerealgrain-ui $exe" "$app/Contents/MacOS/cerealgrain $cli" > "$work/queue"
while [ -s "$work/queue" ]; do
  mv "$work/queue" "$work/current"
  : > "$work/queue"
  while read -r image origin; do
    bundled_deps "$image" "$origin" > "$work/deps"
    while read -r ref path; do
      if [ ! -f "$path" ]; then
        echo "app-bundle: cannot find $ref, needed by $origin" >&2
        exit 1
      fi
      case $(basename "$path") in
        # Nix's libiconv on macOS is Apple's own (libiconv-109, partly
        # APSL), which macOS ships: load the system's instead of a copy.
        libiconv.2.dylib | libcharset.1.dylib)
          quiet install_name_tool -change "$ref" "/usr/lib/$(basename "$path")" "$image"
          continue
          ;;
      esac
      real=$(realpath "$path")
      name=$(awk -v real="$real" '$1 == real { print $2 }' "$work/copied")
      if [ -z "$name" ]; then
        name=$(basename "$real")
        if [ -e "$frameworks/$name" ]; then
          name=$(echo "$real" | sed -n 's|^/nix/store/\([a-z0-9]\{8\}\).*|\1|p')-$name
        fi
        if [ -e "$frameworks/$name" ]; then
          echo "app-bundle: two different libraries named $name" >&2
          exit 1
        fi
        cp "$real" "$frameworks/$name"
        chmod 644 "$frameworks/$name"
        quiet install_name_tool -id "@executable_path/../Frameworks/$name" "$frameworks/$name"
        echo "$real $name" >> "$work/copied"
        echo "$frameworks/$name $real" >> "$work/queue"
      fi
      quiet install_name_tool -change "$ref" "@executable_path/../Frameworks/$name" "$image"
    done < "$work/deps"
    # Run paths into the Nix store mean nothing on another Mac.
    for dir in $(rpaths_of "$image"); do
      quiet install_name_tool -delete_rpath "$dir" "$image"
    done
  done < "$work/current"
done

# The third_party/ folder holding each library's license, by library name
# (a second copy carries a store-hash prefix).
license_dir() {
  case $1 in
    *libSDL3.*) echo sdl3 ;;
    *libtiff.*) echo libtiff ;;
    *libjpeg.*) echo libjpeg-turbo ;;
    *libwebp.* | *libsharpyuv.*) echo libwebp ;;
    *libLerc.*) echo lerc ;;
    *liblzma.*) echo xz ;;
    *libzstd.*) echo zstd ;;
    *libdeflate.*) echo libdeflate ;;
    *libz.*) echo zlib ;;
    *libusb-1.0.*) echo libusb ;;
    *liblcms2.*) echo lcms2 ;;
    *libraw_r.*) echo libraw ;;
    *libjxl.* | *libjxl_cms.* | *libjxl_threads.*) echo libjxl ;;
    *libbrotli*) echo brotli ;;
    *libintl.*) echo gettext ;;
    *) return 1 ;;
  esac
}
# Every shipped library needs its license (third_party/README.md lists them).
licenses=$app/Contents/Resources/Licenses
mkdir -p "$licenses"
cp "$repo/LICENSE" "$licenses/CerealGrain-LICENSE.txt"
cp -R "$repo/third_party/." "$licenses/"
for library in "$frameworks"/*; do
  name=$(basename "$library")
  dir=$(license_dir "$name") || {
    echo "app-bundle: no license known for $name: add it to third_party/ and to license_dir" >&2
    exit 1
  }
  [ -d "$licenses/$dir" ] || { echo "app-bundle: third_party/$dir is missing" >&2; exit 1; }
done

for library in "$frameworks"/* "$app/Contents/MacOS/cerealgrain"; do
  quiet codesign --force --sign - "$library"
done
quiet codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

for image in "$app/Contents/MacOS/"* "$frameworks"/*; do
  if otool -L "$image" | grep -q "/nix/store"; then
    echo "app-bundle: $image still loads from the Nix store" >&2
    exit 1
  fi
done
# The build machine's home directory must not ship (the project is published
# under a pseudonym).
if grep -rlF "$HOME" "$app" > "$work/leaks"; then
  echo "app-bundle: these files contain $HOME:" >&2
  cat "$work/leaks" >&2
  exit 1
fi

# The disk image opens on the app beside an Applications link to drag it
# onto, with the read-me and licenses.
mkdir "$work/CerealGrain"
ditto "$app" "$work/CerealGrain/CerealGrain.app"
cp "$here/macos_app_readme.txt" "$work/CerealGrain/Read Me.txt"
ditto "$licenses" "$work/CerealGrain/Licenses"
ln -s /Applications "$work/CerealGrain/Applications"
rm -f "$out"/CerealGrain-*-macos-arm64.zip "$out"/CerealGrain-*-macos-arm64.dmg
dmg=$out/CerealGrain-$version-macos-arm64.dmg
# hdiutil can fail while the disk arbitration daemon is busy (it does on CI
# runners); try again before giving up.
tries=1
until hdiutil create -quiet -volname CerealGrain -srcfolder "$work/CerealGrain" -fs HFS+ -format UDZO -ov "$dmg"; do
  if [ "$tries" -ge 3 ]; then
    echo "app-bundle: hdiutil could not make $dmg" >&2
    exit 1
  fi
  tries=$((tries + 1))
  sleep 5
done

echo "app-bundle: $app ($(ls "$frameworks" | wc -l | tr -d ' ') libraries, $(du -sh "$app" | cut -f1))"
echo "app-bundle: $dmg ($(du -h "$dmg" | cut -f1))"
