# MacCloud: what this fork changes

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

## Ignore files

A file named `.mcignore` in any folder keeps new items below that folder on the Mac. Its format is that of `.gitignore`: comments,
`!` to take a path back, a trailing `/` for folders only, `*`, `?`, `[a-z]`, `**`; letter case does not matter. The file is
synchronized like any other, so its rules reach every Mac, and it never applies to itself. `.sync-exclude.lst` in a folder is
read too, in the format of the client's own list.

Only new items are asked about. What the server holds already stays there and keeps synchronizing, as a tracked file does in
git; nothing is ever deleted from the server because of a rule. When rules exist and cannot be read, new items below them wait.
An ignored item shows a struck-through cloud in Finder. After a rule file changes, here or on another Mac, the system offers the
kept items again.

## Keeping one item on this Mac only

Finder's own menu entry for excluding an item from sync is switched on (the official client keeps it off). Chosen on
a file or a folder, it makes macOS download the item with everything in it, then the item is deleted on the server
(to the server's trash) and stays on this Mac with the struck-through cloud. Other devices lose it. It is offered only
where the server lets the item be deleted. An ignore file is the other tool: it works by name and deletes nothing.

## What is being synchronized, and the pause

The account popup of the menu bar icon begins with a "Synchronization" block: how many files are left, the upload and
download speed, the time left, the first five files in transfer with their progress, and the items whose last attempt
failed. It follows the extension once a second. Below it synchronization can be paused for 30 minutes, for an hour,
until tomorrow (eight in the morning) or until resumed by hand. The pause is the extension's `blockSync` with an end
beside it (`blockSyncUntil`); the extension keeps it through a restart and ends it by itself, also when the app is not
running. Transfers already running when the pause begins are finished.

## Parts

- **Client**: `shell_integration/MacOSX/NextcloudFileProviderKit`, mostly `MacAttributes.swift`,
  `Item+MacAttributes.swift` and `LocalAttributes.swift`. Packages handed over whole use upstream's draft
  nextcloud/desktop#11615, which is included.
- **Server app** `server-app/mac_attributes` (Nextcloud 33 to 35): one table, no change to files. It keeps the attributes
  beside the file as the WebDAV property `{https://fesko.dev/ns}mac-attributes`, copies them with the file and gives
  the file a new ETag when they change, so other Macs learn of it. Without it links and rights reach only the user
  who made them, and changes of attributes alone reach no other Mac.

The client signs and identifies itself as `dev.fesko.maccloud`, so it can be installed beside the official one. Do not
let the official client synchronize a folder with packages: it still empties them.

## Build

    admin/osx/make_maccloud.sh     # an image for Apple silicon, needs Xcode and a Developer ID certificate

If it waits at `core/cacert`, the KDE mirror is down: put `cacert-2025-09-09.zip` from another mirror (SHA-256
`f976dfe287484e786c899e2f009efc2ba290eb1cdb204a537ca89aa5a16700a7`) into `craft/<target>/download/archives/core/cacert/`.

## Updating from the official client

    admin/osx/update_maccloud.sh             # what is new, and which files would conflict
    admin/osx/update_maccloud.sh v36.0.0     # merge that version into the branch update/v36.0.0 and run the tests

Always merge, never rebase: a conflict solved once is remembered. Then build, try it with a test account (a package handed
over whole and one item by item, links, rights, the Trash), and only then merge the branch into `packages`.

What is ours is kept apart on purpose, so that little can conflict:

- files of our own: `theme/maccloud/` (the icon), `server-app/`, `FORK.md`, `admin/osx/make_maccloud.sh`,
  `update_maccloud.sh`, `MacAttributes.swift`, `Item+MacAttributes.swift`, `LocalAttributes.swift`;
- name and identity: a few lines at the top of `NEXTCLOUD.cmake`, one in `src/gui/CMakeLists.txt`, `theme.cpp` and `configfile.cpp`;
- the rest are changes inside `NextcloudFileProviderKit`, where most conflicts will be.

nextcloud/desktop#11615 is included from its draft. Once upstream merges it, take upstream's side wherever only that
change conflicts, and keep three things of ours: the mark of a package decides, not its name; links and executables do not exclude
a package; attributes travel with the item.

## Install the server app

Copy `server-app/mac_attributes` to `custom_apps/` of the server, owned by the web server's user, then
`php occ app:enable mac_attributes`. `php occ app:remove mac_attributes` takes it away again.

## Beside the official client, and back

The two clients have identities of their own, so each keeps its own folder in `~/Library/CloudStorage`:
`Nextcloud-<server>-<name>` and `MacCloud-<server>-<name>`. Never point one at the other's folder. What they share
is the server, so what one does wrong there reaches the other.

Moving to the fork:

1. Install the server app.
2. Make sure that the official client has nothing left to upload, and compare its folder with the server.
3. Install the fork and sign in. Its folder fills from the server; nothing is copied by hand.
4. Sign the official client out, on every Mac.

If the official client has to stay signed in for a while, let it only read. It shows a link as a small text file with
the target in it. A package must not be opened or changed through it.

Moving back, once an official release synchronizes packages:

1. The server needs no conversion. Files are ordinary files, packages ordinary folders, and links small text files.
2. Test the release with a copy of one package on another account first.
3. Install it, sign in, and let its own folder fill from the server. Sign the fork out afterwards.
4. Links and rights to execute stay in the server app's table until the official client can keep them. A folder which
   depends on them (a git working copy, an `.app`) is packed into an archive before the move.
5. Leave the server app installed until nobody needs the attributes: it costs nothing and does not change what the
   official client sees.
