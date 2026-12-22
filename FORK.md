# What this fork changes

A build of the Nextcloud desktop client for macOS (File Provider mode) which keeps packages, symbolic links and file
attributes. Branch `packages`, based on `6daadba8e0` of upstream `master`.

| | Official client | This fork |
|---|---|---|
| Packages (`.sparsebundle`, `.xcodeproj`, `.app`, …) | emptied, with numbered copies beside them | synchronized |
| Symbolic links | refused | kept as links |
| Right to execute | lost after the upload | kept |
| Finder tags, extended attributes, hidden flag, type codes | not synchronized | kept |

Not kept: hard links (macOS hands over each name as a file of its own, so the contents are safe), owner, group and
access control lists. Tags are seen by everyone the file is shared with.

## Parts

- **Client**: `shell_integration/MacOSX/NextcloudFileProviderKit`, mostly `MacAttributes.swift`,
  `Item+MacAttributes.swift` and `LocalAttributes.swift`. Packages handed over whole use upstream's draft
  nextcloud/desktop#11615, which is included.
- **Server app** `server-app/mac_attributes` (Nextcloud 33 to 35): one table, no change to files. It keeps the attributes
  beside the file as the WebDAV property `{https://fesko.dev/ns}mac-attributes`, copies them with the file and gives
  the file a new ETag when they change, so other Macs learn of it. Without it links and rights reach only the user
  who made them, and changes of attributes alone reach no other Mac.

The client signs and identifies itself as `dev.fesko.nextcloud`, so it can be installed beside the official one. Do not
let the official client synchronize a folder with packages: it still empties them.

## Build

    admin/osx/build-fork.sh        # both processors, needs Xcode and a Developer ID certificate

If it waits at `core/cacert`, the KDE mirror is down: put `cacert-2025-09-09.zip` from another mirror (SHA-256
`f976dfe287484e786c899e2f009efc2ba290eb1cdb204a537ca89aa5a16700a7`) into `craft/<target>/download/archives/core/cacert/`.

## Install the server app

Copy `server-app/mac_attributes` to `custom_apps/` of the server, owned by the web server's user, then
`php occ app:enable mac_attributes`. `php occ app:remove mac_attributes` takes it away again.
