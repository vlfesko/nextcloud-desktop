#!/bin/zsh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Optimized build of the fork for Apple silicon, into $NCFORK_BUILD/product.
# Build output stays out of the repository. NCFORK_IDENTITY: the Developer ID identity to sign with.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin   # Homebrew's Qt must not mix with Craft's
R=${0:A:h:h:h}
B=${NCFORK_BUILD:-$HOME/Library/Caches/nextcloud-desktop-build}
IDENTITY=${NCFORK_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)}
# NCFORK_ARCHS="arm64 x86_64" also builds for Intel and merges both.
ARCHS=(${=NCFORK_ARCHS:-arm64})
for arch in $ARCHS; do
  [ $arch = arm64 ] && target=macos-clang-arm64 || target=macos-64-clang
  rm -rf $B/craft/$target/build/nextcloud-client $B/product/$arch
  mkdir -p $B/product/$arch   # mac-crafter copies nothing into a missing folder
  (cd $R/admin/osx/mac-crafter && swift run --scratch-path $B/spm mac-crafter build $R -b $B/craft -p $B/product/$arch --arch $arch \
    --build-file-provider-module --disable-auto-updater --app-name MacCloud --no-build-tests \
    -c "$IDENTITY")
  code=$?; echo "BUILD $arch EXIT $code"; [ $code = 0 ] || exit $code
done
echo "ALL BUILT"

A=$B/product/$ARCHS[1]/MacCloud.app
if [ $#ARCHS = 2 ]; then
  # One app for both processors, signed again from the inside out.
  U=$B/product/universal; rm -rf $U
  python3 $R/admin/osx/make_universal.py $B/product/x86_64/MacCloud.app $B/product/arm64/MacCloud.app $U | grep "Could not" && exit 1
  A=$U/MacCloud.app
  sign() { codesign --force --timestamp --options runtime --preserve-metadata=identifier,entitlements --sign "$IDENTITY" "$@"; }
  find $A/Contents -type f \( -name "*.dylib" -o -name "*.so" -o -perm +111 \) -print0 | while IFS= read -r -d '' f; do
    file -b $f | grep -q Mach-O && { sign $f 2>/dev/null || exit 1; }
  done || exit 1
  find $A/Contents -depth -type d \( -name "*.framework" -o -name "*.bundle" -o -name "*.appex" -o -name "*.app" \) -print0 | while IFS= read -r -d '' d; do
    [ -d $d/Contents/MacOS ] || [ -d $d/Versions ] || continue
    sign $d 2>/dev/null || exit 1
  done || exit 1
  sign $A 2>/dev/null && codesign --verify --deep --strict $A || exit 1
fi

# The image to install from.
S=$(mktemp -d); ditto $A $S/MacCloud.app; ln -s /Applications $S/Applications
V=$(plutil -extract CFBundleShortVersionString raw $A/Contents/Info.plist)
rm -f $B/product/MacCloud-$V.dmg
hdiutil create -quiet -volname MacCloud -srcfolder $S -format ULFO $B/product/MacCloud-$V.dmg && codesign --timestamp --sign "$IDENTITY" $B/product/MacCloud-$V.dmg
rm -rf $S
# NCFORK_NOTARY: the notarytool keychain profile; without it the image is not notarized.
if [ -n "$NCFORK_NOTARY" ]; then
  xcrun notarytool submit $B/product/MacCloud-$V.dmg --keychain-profile $NCFORK_NOTARY --wait && xcrun stapler staple $B/product/MacCloud-$V.dmg || exit 1
fi
echo "IMAGE $B/product/MacCloud-$V.dmg"
