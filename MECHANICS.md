# Niu — how it works

Niu (NIU: Navigable Insight Utility, for databases) is the application of the Falciot Niu project. The rules Niu follows when it stores connections, keeps their passwords, opens databases and shows them, and
the decisions behind its interface. The numbers are also in `mechanics.json`.

## Storage

- One YAML file per connection in the data folder, `type: connection.niu`, `schema_version: '1.0'`
  (`ConnectionFile`, Store.swift). Fields: `id`, `name`, `kind` always; `group`, `tag`, `host`, `port`, `user`,
  `password`, `database`, `filePath`, `useTLS`, `tlsInsecure` ("Don't check the certificate", written only when on;
  missing reads as off), `ssh{host,port,user,password,keyPath}`, `options` only when they say something. File-based kinds (SQLite, CSV) write `filePath` and no server fields.
- `options` is written last with its keys sorted, so a save that changes nothing changes no file. A file is
  rewritten only when its text changes.
- File name: the connection name folded to `a–z0-9` with dashes, at most 60 characters, `.yaml`; `-2`, `-3`… when
  the name is taken. Renaming a connection keeps its file.
- Only `.yaml`/`.yml` files whose `type` is a connection type are loaded: `connection.niu`, or `connection.` and any
  other single lowercase word (the type of a file this app wrote under another name; recognised by that shape, never
  by a list of names), read the same way and written as `connection.niu` the next time it is saved. Anything else
  in the folder is left alone. A file that names a kind this build has no driver for is skipped. A `.yaml`/`.yml` file that is not UTF-8, cannot be
  read or parsed, or repeats the id of a file loaded before it (by name order) is reported and not loaded. A file of
  more than 1,000 lines or 1 MB is reported and not parsed (`ConnectionStore.decodeFile`): Yams takes time that grows
  with the square of a mapping's keys, and a file of 20,000 options in a shared folder held the launch for 40 s.
- Loading rewrites a file only when it must be brought to the current mode: in team mode, a file with any secret in
  it; in personal mode, a file with a secret in the clear or missing one that `.secrets` has. A file that needs
  nothing keeps its comments, key order and fields this build does not know. A file with a value the key does not
  open is never rewritten by loading.
- A file whose `schema_version` is newer than `1.0` (or not a version number) is read-only: shown and usable, reported
  once per load, never rewritten; saving changes to that connection is refused with a message.
- If the data folder cannot be read the window says so, the list is empty and saving is refused until it can be read
  (or another folder is chosen). Only the default folder is created when missing; a chosen folder that is gone
  (unmounted disk, moved repository) is reported, never created empty.
- Deleting a connection moves its file to the Trash and deletes its secrets.
- The data folder defaults to `Connections` inside the app's folder (`~/Library/Application Support/Niu`);
  Settings › General can point it at any folder (a git repository, a synced folder). The settings and the
  encryption key always stay in the app's folder, never in the data folder.
- `settings.json` (it holds the MCP token) and `secrets.key` are written owner-only (0600) from the moment they
  exist: a temporary file made 0600 in the same folder, renamed over the old one. Each setting is read on its own: one
  of the wrong type keeps its default, the rest are kept, and the window names it. A file that is there but is not a
  JSON object (or cannot be read) is copied to `settings.corrupt-<timestamp>.json`, left as it is and reported; the
  defaults are used, and nothing is saved until a setting is changed.
- `--profile <folder>` runs the app with its settings, key and default data folder in that folder; screenshot runs
  always use a throwaway folder with the demo data (a SQLite "Demo shop" and an "Orders CSV"), `niu-shot-<pid>`
  in the temporary folder, removed by the run itself when it exits (after the history and saved queries are flushed).
- Change History (`ChangeHistoryStore`, Core/ChangeHistory.swift): each save of Review Changes that the server kept
  becomes entries, one per table and operation (insert, update, delete), with the connection's id and name, tag, kind,
  database, date and rows. A row keeps its key (primary key, else every column, as loaded), the changed columns before
  and after (a deleted row whole; an inserted row's set columns, and its key only when every key column was set by
  hand), and for MongoDB the `_id` and the whole document before and after as canonical Extended JSON. Only grid and
  document-editor changes carry a draft (`PendingChange.history`); query tabs, imports and structure changes do not.
  Each entry is one file `ChangeHistory/<ms>-<uuid>.enc` in the app's folder, AES-GCM sealed with the secrets key
  (random nonce), written owner-only on a serial queue; with no key in use nothing is recorded or read, and files the
  key does not open are counted and left alone; a removed or pruned entry's file is found by its id (a date read back
  from the file has lost its milliseconds). `--selftest` (`SelfTestChangeHistory`, alone with
  `NIU_SELFTEST_ONLY=changes`) checks the restore statements, the conflict check, the sealed files and pruning, and
  undo in a table tab. Settings: `changeHistoryEnabled` (true), `changeHistoryDays` (90; 0 =
  for ever, pruned at load and on change), `changeHistoryOff` (connection ids not recorded).
  The tab (one per database: the row `changes` first in each database of the sidebar, or a table's Show Change
  History, which filters on it; its Database filter can widen it to the connection) restores only entries
  of its own connection: it first reads each row by its key after the change (SQL `SELECT … LIMIT 2`/`TOP 2`, MongoDB
  find by `_id`) and lists what differs from what the change left (DEFAULT values are not compared); then stages one
  change per row in the database's `StagedChanges` (SQL: UPDATE of the old values, INSERT of a deleted row, DELETE of
  an inserted one; MongoDB: replaceOne of the old document, upserted for a deleted one, `$set`/`$unset` for some
  fields, deleteOne for an insert) and opens Review Changes. A restore is recorded as an entry of its own that names
  the one it restores (`restores`): the list marks the original "restored" and the restore "restore", and the link
  button of either filters the list to that group (every entry reachable through `restores`, both ways). The detail
  is a trailing pane (`SidePaneSplit`, its width kept while the app runs) and shows each field with the inline
  `ValueDiffView` of Review Changes (old value struck through in red, new one in green); the buttons are icons: tick
  or untick every row and field, restore the ticked ones (hidden when nothing is ticked), copy their revert
  statements. A field (or a row, in the row list) that a later restore put back says "Restored" (`restoredFields`:
  the restore's row with the same key or `_id`; a restored insert or delete counts every field), its diff dimmed, so
  what is still to restore stands out. When Apply saves a restore, the open tabs of that table or collection with no changes of their own
  load their rows again (`WorkspaceModel.refresh`).
- Undo in a table tab (`TableTabModel.undo`, ⌘Z / Edit › Undo while the grid has the focus and no cell is being typed
  in): before each pending change (edit, DEFAULT, add row, delete row, revert) the tab keeps the rows and their pending
  state (`checkpoint`, once per event, so a paste over many cells is one step; at most 200); Undo puts the latest back,
  so changes are taken back in the reverse of the order they were made. Loading rows, a save the server kept and
  Discard empty it. The grid answers `undo:` only when given `onUndo`, so other grids leave it to the window.
- Saving (`SaveFlow`, Core/PendingChanges.swift; `WorkspaceModel.save()`): ⌘S, a table's Save and Save Changes of a
  MongoDB tab open Review Changes instead of saving when `reviewBeforeSave` is on (off by default) or the person has
  never saved (`saveTourReviewed` false): that first sheet carries a note and an "every time" checkbox; a save that the
  server kept marks it done. The first kept save of a connection that records Change History (`saveTourHistoryShown`)
  then shows an alert pointing at the sidebar's Change History, with a button that opens it. Screenshot and probe runs
  (and `--selftest`, which never applies settings) skip both steps. Apply in Review Changes always saves at once.
  Settings › Tips › Reset Tips (`AppSettings.resetTips`) brings both steps back, with Global SQL's explanation and
  its glowing button; the choices made (Review changes before saving, the donation note) stay. Off until a step was seen.
- `history.json` (the query history), `saved-queries.json` (saved queries) and `global-queries.json` (saved Global SQL
  queries) live in the app's folder (so they follow `--profile`), never in the data folder. All three are written owner-only (0600), atomically (a temporary file renamed
  over the old one) on a serial background queue, never on the main thread; quitting waits for the last write. A file
  that does not read (not JSON, or JSON of the wrong shape) is moved aside to `<name>.corrupt-<timestamp>.json` (then
  `-2`, `-3`… if taken), the store starts empty and the window says so once at launch. A write that fails is said in
  the banner and stops nothing.

## Passwords and the encryption key

- Secrets are the database password, the SSH password and the MongoDB connection string (`mongo.uri`).
- Every secret on disk is encrypted with AES-GCM under a key derived from the Mac's encryption key
  (PBKDF2-SHA256, 600,000 iterations, salt `niu.secrets.v1`, then HKDF for the cipher and nonce keys).
- The encryption key: 25 characters from a 32-letter alphabet without look-alikes, in groups of five (125 bits),
  made on first run and kept in `secrets.key` (0600) in the app's folder. A key set by hand needs at least 16
  characters. Setting the key of another Mac makes that Mac's secrets readable here.
- A new key is made only when there is no `secrets.key` at all. One that is there but cannot be read, or is empty,
  is left as it is: the window and Settings › General say so, no secret is opened and none is written (a connection
  with a password cannot be saved) until a key is set. There is never a random key in its place.
- Changing the key: the old key is first saved as `secrets.key.previous` (0600), then the new one is saved and the
  folder read again (what only the new key opens, another Mac's, opens now). Every connection that was readable
  before is written again with its secrets under the new key. `secrets.key.previous` is deleted when that is done,
  and kept (with a message) if anything failed or stayed locked; setting it as the key again recovers those secrets.
- Team mode ("Keep passwords out of the files", the default): connection files carry no secret; each connection's
  secrets go to `<data folder>/.secrets/<id>.enc` (0600 from the moment it exists). The data folder's `.gitignore`
  gets `.secrets/` (created or extended), so git never carries them while a synced folder does. A value sealed in the
  file (`enc:niu:v1:…`) that this Mac's key does not open stays in the file as it is: it cannot be moved to
  `.secrets` without being opened.
- Personal mode: each secret is written inside the connection file as `enc:niu:v1:…`. The nonce comes from a
  keyed hash of the place and the value, so the same value gives the same text and saving again changes nothing.
- Only `enc:niu:v1:` is opened. Any other text of the shape `enc:<one lowercase word>:v1:…` is a sealed value nobody
  here can open: like a value of another Mac's key, it is kept as it is, counted as locked, and never taken as the
  secret itself (never sealed again as plain text). A secret the key did not open is never sent: connecting refuses
  before any ssh or socket starts, saying which secret and what to do; in the window an unopened database or SSH
  password reads as missing, so it is asked for. A fixed vector in the self-test pins the derivation (salt, iterations,
  HKDF labels, nonce, prefix): every saved secret depends on it.
- Switching mode rewrites every connection in the new form at once.
- A secret this Mac's key cannot open is never thrown away: it stays as it is (an unreadable `.enc` is kept beside as
  `<id>.unreadable.enc` if something new must be written), and the window shows "N passwords cannot be opened with
  this Mac's key…" until the right key is set in Settings › General.
- A connection that names a user but has no password asks for it when connecting, in a small sheet with "Save the
  password" (on by default). Unsaved, the password lives until the app quits. The same goes for an SSH server reached
  by password. A prompt left empty is not asked again in the same run. An SSH server that refuses the login without a
  password or a key passphrase asks for them after the refusal (see SSH tunnels); a passphrase is never saved.

### Saved passwords are bound to their server

- A shared data folder lets someone else change a connection's file. So each saved database password and SSH
  password is recorded, inside the encrypted `.secrets/<id>.enc` (`Entry.bound`), with where it may be sent
  (`Secrets.endpoint`): for the database password the engine, host (lower-cased; 127.0.0.1 when empty), port (the
  kind's default when 0), user, whether TLS is on and checked, and the SSH route (SSH user, host or alias, port) when
  there is one; for the SSH password the SSH user, host and port. A ProxyJump comes from this Mac's own ssh config, not
  from the data folder. Nobody without this Mac's key can write a matching record.
- Personal mode keeps the sealed passwords in the connection file, so the record travels there too: `secretsBound:
  enc:niu:v1:…`, one sealed JSON with, per password, where it may go and the sealed text it is for (a record copied
  next to another connection's password does not fit it). Sealed deterministically like the passwords, so saving
  again changes nothing. Another Mac with the same key and no `.secrets` (a synced folder) checks against it.
  Older versions ignore and drop the field when they rewrite a file; such a file is then treated as unrecorded.
- Loading puts a saved password into the connection only while the connection still goes there. Otherwise the
  password is held back: the connection loads without it, so connecting opens the password sheet, which says "The saved
  password was not sent: it was saved for <where>, and the connection has changed since…". Nothing is lost: the held
  back value stays in `.secrets` with its old record (also when the connection is saved again for another reason) and
  is used again if the connection goes back there. Typing a password and saving it (sheet or editor) records it for the
  connection as it is now. A plain password written in the file itself is the file's own and is used as it is. A
  MongoDB connection string is recorded but never held back: it names its own servers, cannot be changed without the
  key, and the sheet could not ask for it.
- Every local save records the connection as it is saved, so editing a connection here never holds its password back.
- Passwords saved before this existed have no record. The rule: the first time this version loads a data folder on
  this Mac, every password without a record is taken as recorded for where its connection goes at that moment, the
  record is written to `.secrets`, and the folder is noted in `secret-bindings.json` in the app's own folder (never in
  the data folder, so a shared folder can't claim it was done). From then on a password without a record (one that
  appears later, e.g. an `.enc` copied from elsewhere) is held back like a changed one ("…saved without a record of the
  server it is for…"). So unchanged connections keep their passwords with no question, and a change made after that
  first load is always caught. The one window left: a change made to the shared folder before this version first loads
  it on this Mac is trusted once (there is no earlier local record to compare with). A connection whose secrets this
  Mac's key does not open is left alone.

## Window

- One main window: the sidebar on the left, the selected connection's tabs on the right. No window per connection.
- Horizontal tabs are the first row of the content area, 52 pt, at the top of the window: falciot-core's
  `WorkspaceTabs` (shared with Falciot Vola, here without its "+") and then the band's buttons (`TabStripButtons`:
  unsaved changes, Global SQL, the console button, reload, query log; the same buttons in the same order as with
  vertical tabs). Tabs share the width equally down to 124 pt each, then scroll sideways (a
  mouse wheel scrolls them too); only the active tab has a fill. Each `WorkspaceTabLabel` shows the tab's symbol (table,
  query, view…) before its centred title, the close button on hover at its left, and an orange dot for unsaved changes.
  The symbol is in the colour its kind has in the sidebar (`TabChipView.iconStyle`: tables blue, views purple, queues
  pink…, Global SQL its gradient; a tool such as a console, Roles or Change History stays grey), or all grey with
  Settings › Appearance › Tabs › Icons in colour off (`tabIconsInColor`, on by default; the vertical column too).
  With several databases open, a tab shows its database after the title in tertiary colour when it fits whole
  (`WorkspaceTabLabel`'s `detail`; the vertical column groups tabs under their database instead).
  The console, reload and query-log buttons are round, a symbol in a 31 pt circle (`RoundButtonLabel`, filled while
  the log shows); Global SQL keeps its text and its effects, in a capsule as tall as they are. The console button (a terminal symbol) opens the
  connection's console (⌘T); a Business Central, OData or OpenAPI connection has no console, so it does not show
  there (`hasConsole`).
- Sidebar toggle: the system's own (SwiftUI's split view puts it in the title bar, a 36 pt glass circle after the
  traffic lights or at the sidebar's right edge). With Glass panels on it is the app's own in the same two places
  (`SidebarToggleItem`), a bare glyph without the circle: the system's place cannot be set, and its circle came out
  2 pt from the edge of the sidebar's panel. It and Show or Hide Sidebar (⌃⌘S, View menu) both set the split
  view's column visibility, so the menu works whatever has the focus. With the sidebar hidden the tab strip (and the
  vertical tabs' header) starts 142 pt from the window's left edge, past the traffic lights and the toggle.
- Double-click on the top band (`TitleBarDoubleClick`, TitleBarDoubleClick.swift): the window draws no title bar of
  its own (the content runs under it), so AppKit's own title-bar double-click only reached the few points where nothing
  of the content lay over it. A double-click whose two clicks both land on empty top band now does what System
  Settings › Desktop & Dock › "Double-click a window's title bar to" says (`AppleActionOnDoubleClick`, read at each
  double-click, never written): Zoom ("Maximize") and Fill zoom (`performZoom`), Minimize minimises, Do Nothing does
  nothing (the click goes on as before); no value or an unknown one zooms, the system's default. Fill: AppKit's own fill
  has no public API, and its difference from a zoom could not be measured here (posted events never start AppKit's
  title-bar double-click, on any window and whatever the setting: AppKit logs "Window move completed without
  beginning"), so Fill zooms; on the test screen the zoomed frame was the screen's visible frame.
  - Empty top band: the tab row's empty space (its edges around the track and the buttons), the row's room
    beside the traffic lights with the sidebar hidden, the vertical layout's band (its title and empty middle; the room
    beside the traffic lights with the sidebar hidden), the sidebar's top inside the title bar area (beside and under the traffic lights) and
    the toolbar's empty space. Not band: a tab, a close button, the band's buttons, the sidebar toggle and any other
    toolbar item or control, the search field and the content below the band. A first click that changes what is under the pointer (a
    close button closing its tab) leaves the second on whatever moved there, which is not a double-click on band.
  - How: invisible `TitleBarAreaView`s sit behind the band's content (behind the horizontal tab row; behind the
    vertical band; under the sidebar, counting only inside the
    title bar area). With vertical tabs the tab column's scroll view reaches up under the title bar (and left under the
    sidebar), in front of the band's left part, and takes the clicks there: one more marker lies in front of it over
    that part (the room beside the traffic lights and the column's width, kept 160 pt clear of the band's right end
    and its buttons); the clicks there still go to the scroll view, as before. Their `hitTest` is nil, so an ordinary hit test, single clicks, drags, tooltips and whatever the
    window does with a drag in its title bar area are unchanged. One local `.leftMouseDown` monitor asks the window
    once more what is under the point with the markers answering: when a marker is what would get it, nothing in front
    of it wants the click; a control the click would reach (an AppKit button or field) is never band, whatever marker
    is in front of it. Over the window's own chrome (the toolbar's empty space) the point counts unless it is a
    control or a toolbar item's view; where the frame view itself gets the click (the window's top-left resize corner,
    whose double-click moves those edges to the screen's) it is left to AppKit. A taken double-click is used up (Zoom,
    Minimize), so nothing else acts on it; with Do Nothing it goes on. A mouse-down with a timestamp already seen is let
    through untouched: with Do Nothing the double-click came back to the monitor as two more mouse-downs with the same
    timestamp (posted events) and was counted twice. Not in a sheet, not in full screen.
  - Checked by the `SelfTestTitleBar` self-test (the setting's values from a private defaults suite; a window never
    shown with a marker, a button in front of it and a title-bar-only marker: what counts, that an ordinary hit test
    never finds a marker, and the double-click's rules with events handed to the handler) and by the `title-zoom`
    screenshot view with posted events, run once per value with the setting injected for that run only
    (`-AppleActionOnDoubleClick Maximize|Fill|Minimize|None`, argument domain): see its header for the points. Not
    checked: a real mouse (posted events go through the same monitor but not through the window server), and whether
    an empty part of the band drags the window, today or after this change (posted events cannot start a window drag;
    the markers return nil from ordinary hit tests, so whatever happened before still happens).
- Colour: the chrome is neutral grey whatever accent is chosen in System Settings (`Palette`, Appearance.swift), by
  drawing it ourselves through public API only: no method swapping, nothing put in the defaults (argument domain
  included), no private SwiftUI or AppKit internals. Icons (sidebar, toolbar, tabs, close crosses) are the
  secondary-label grey; text, including the active tab, the footer database and the breadcrumb, is the primary label
  colour. Drawn by the app: the primary button of an area (Find, Save Changes, a sheet's default button:
  `PrimaryButtonStyle`), the one coloured button: a fixed blue (`Palette.action`, `#0B5CC7` light / `#2D6BD0` dark,
  not the system accent, so it is the same in a background window and white text stays readable whatever accent is
  chosen) with white text, `#0A52B3` / `#285FC4` under the pointer, `#08469A` / `#1F4F9F` pressed; every other push
  button (`SecondaryButtonStyle`, set on the window's sidebar and content columns and its banner, at the root of
  Settings, and on every sheet and popover — not on the window's root, where it also reached the system sidebar
  toggle in the title bar, which then drew our bordered button inside its glass, 42 × 24 pt instead of 36 × 36, and
  the glass came out wider than the title bar is tall, cut flat at top and bottom; sheets and popovers are shown
  through `appSheet` / `appPopover`, which give their content the app's locale, tint and button style — a sheet is a
  new presentation root and inherits none of them, which drew its push buttons and pop-ups in the system's dim dark
  style; `tools/check-chrome.py`, run by `make strings`, fails on any `.sheet(` or `.popover(` outside
  Appearance.swift): a soft grey fill without an outline, `#E8E8EB` / `#3A3A3D`, `#D0D0D5` / `#2E2E31` pressed (`#DDDDE1` / `#444448` under the pointer), primary text `#1D1D1F` /
  `#F2F2F4`, a destructive role's text `#A3221B` / `#FF9A91`; an icon-only button (`iconControl`, in the bottom bars and headers) a bare glyph `#55555A` / `#B8B8BE`
  with a band only under the pointer (`#E8E8EB` / `#3A3A3D`) or pressed (`#D9D9DE` / `#48484C`); disabled, every push
  button the primary one included: a flatter fill `#F3F3F5` / `#2A2A2C` and text `#A1A1A6` / `#6E6E73` (a bare glyph
  `#BDBDC2` / `#58585D`), so a disabled button never looks enabled — before, a disabled primary in dark faded to the
  very fill of an enabled secondary. The styles draw no focus ring: the system draws its own (one ring, in the
  accent) when keyboard navigation is on. The self-test checks white on the blue ≥ 4.5:1 in every state, the blue
  ≥ 3:1 against the window background (light: also the sheet and panel greys; dark: the window's `#1E1E1E` — on the
  lighter dark greys of sheets and panels no blue that keeps white text at 4.5:1 reaches 3:1, printed as INFO),
  hover and pressed apart from normal and from each other, secondary and destructive text ≥ 4.5:1 on every fill, bare glyphs ≥ 3:1,
  disabled text under 3:1 and at least 4 apart from enabled, and the disabled fill apart from the enabled one, in
  both appearances. The `buttons` screenshot view shows every kind normal, under the pointer, pressed and disabled
  (`forcedButtonLook`, set only there). Alerts and confirmation dialogs are the system's own and keep its buttons.
  Liquid Glass (Settings › Appearance › Liquid Glass › Glass panels, `liquidGlass` in the settings, off by default;
  `\.liquidGlass` in the environment of the main window's content column): `chromeSurface()` then draws each band as
  a floating glass panel (`glassEffect`, radius 12, 6 × 3 pt inside the band's frame, behind the band, so nothing
  moves) instead of the flat surface; push buttons and filter pop-ups on it are translucent keys (`GlassKey`, the
  text's colour at 9 % at rest, 14 % under the pointer, 20 % pressed, 4 % disabled; `\.onGlass`), and the hairline
  under the tab strip is not drawn (`bandDivider()`). The state bars of the queue board and of a queue, plain
  content otherwise, are glass panels too (`glassBand()`), without the hairlines around them; each card of the queue board is an
  glass panel (radius 14, no outline except under the pointer; each card's own, since a glass container around the
  grid draws the glass over the text) and its bar a lit tube (a highlight along the top) instead of the flat one, both 8 pt; a
  job's detail header is a glass panel too. The MongoDB Table view's breadcrumb bar (`DrillBar`) is a glass panel as well.
  The sidebar is one floating panel too (`SidebarSurface` in MainView.swift): 6 pt inside its column on every side,
  the title bar included (the window buttons and the sidebar toggle are on it), 16 pt corners, a hairline edge. The
  system draws the sidebar column edge to edge with a divider line at its right and offers nothing public to inset
  it or to remove the line, and no system view is looked for or changed: the column is covered with the window's
  colour, the panel (`glassEffect`) is drawn over that behind the list, and a 1 pt line of the same colour, drawn
  from the window's root in front of the split view (`SidebarDividerCover`, placed by the content column's left
  edge, taking no click so the edge still resizes), hides the divider. The list blurs what scrolls under its header
  and footer, the panel included, which smeared its corners: the panel's surround and edge are drawn again in front
  of the content (`SidebarPanelSurround`).
- Translucent sidebar (Settings › Appearance › Sidebar, `translucentSidebar` in the settings, off by default): the
  desktop shows, blurred, behind the sidebar (an `NSVisualEffectView`, sidebar material, behind-window blending,
  in place of the list's own background). With Glass panels on it is the floating panel's surface, rounded by the
  view's mask image (a behind-window material ignores layer masks and clip shapes). `--translucent` turns it on in a
  screenshot run.
- The MongoDB Table view has a Row panel like a table's (`MongoRowPanel`, toggled from the bottom bar, width dragged
  200–560): with one row selected it lists the document's fields (at a drilled level, the selected row's value: a
  document's fields, an array's elements, or the one scalar), each with its type, in the document's order or A–Z (the
  Row panel's own setting, shared with tables; an array keeps its order), with a search by name or value.
  A scalar is a text field holding the whole value (up to 12 lines shown; a string's own text with its line breaks,
  anything else in shell syntax on one line): Return or leaving the field stages a `$set`, ⌥Return adds a line, Escape
  puts the value back; a string stays a string exactly as typed, any other value is parsed (`null`, `42`, `true`,
  `ISODate('…')`, quoted text to make it a string) and one that does not parse stays with the reason under it. A
  field with a staged change has the pending fill. Not edited in place: `_id` (a click opens the whole document), a
  document marked for deletion or without `_id`, and text over 20,000 characters (a click opens the sheet). A nested
  document or array shows the start of its content with a chevron: a click opens it as a level of the Table view (the
  breadcrumb leads back). A field's view is named by its document and path, so text typed and not committed is
  dropped, never staged into the row selected next. At most 1,000 fields are listed, the rest counted. Going back a
  level, the panel takes the selection the grid puts back.
- MongoDB Cards view (`DocumentCards`, between Tree and JSON; the Tree stays the table it was): each document is a
  card in the manner of the system's settings: a rounded panel a shade off the ground, no outline, no lines
  (each row draws its piece, `DocCardRowView`, and keeps it: scrolling draws nothing).
  It is a plain `NSTableView`, not an outline: the controller keeps what is open (`openDocs` the cards, `expanded`
  the objects and arrays, by ids) and writes the rows itself (`rebuild`: all of them and `reloadData`, or one
  document's, `rebuild(_:)`, taking out and putting in its rows only). A row is a `Line`:
  the header, or a line of the card with what is at its left and, in two columns, at its right (`LineCell` holds a
  `CardCell` for each, placed by `cellFrame`).
  Two columns when the cards are wide enough (`minTwo`): the plain fields at the left, the objects and arrays
  with something inside as a tree at the right (`lines`, `Item.home`). The last plain fields go on at the right,
  to make the columns alike, only when nothing at the right is closed or the document has no objects at all. There every row is
  one line tall, and a wrapped text (open card) takes as many rows of its column as it needs (`Slot.part/span`:
  each of those rows shows the whole text moved up to its part, clipped), so the other column goes on beside it.
  A closed card nobody has opened anything in shows its objects opened out, level by level, as far as they take
  no more rows than the plain fields beside them (`lines`; `expanded` has no entry for an untouched card).
  Narrower, or with objects only, a card is one column with rows as tall as their text.
  A card is closed (header and all its own fields, one line each, what is inside them closed) or open (everything
  inside them too, every text whole and wrapped): the header's chevron, or Open among the buttons (Open/Close,
  Edit, Copy, Delete, `CardButtons`) on a pill of glass (`ButtonPill`) in the middle of the header, there while
  the pointer is over the card and always on an open one. A card with nothing to open (`canOpen`) has neither
  chevron nor Open. Once an open card's own pill would scroll above its place under the view's top, the same pill
  floats there (`updateBar`, a subview of the scroll view put in and taken out, over the header's: nothing
  jumps); closing from there scrolls to the card's header. Cells make their chevron, pill and right-hand cell only
  when first needed. Expand All / Collapse All and the bar's fold button open and close every card.
  Header: number, `_id`, pinned fields as labels, how long ago it was made (from an ObjectId `_id`). Fields read
  as a form: key, then the value at one place per parent and side (`keyColumn`), in its type's colour. Values are
  written for reading: dates in the user's format with how long ago, ObjectIds as digits, booleans with a dot,
  strings without quotes, web addresses as links (also Open Link in the menu). Raw values (the bar's braces
  button, Settings › MongoDB documents, `mongoCardsRaw`) writes them as the shell does. The same settings card
  holds the shell's first-run limit (`mongoShellLimit`, see the Shell tab). The one column follows
  the visible width (`fitColumn`, also from the table's `tile`). The table has no selection of its own (a row can
  hold two items): `select` keeps the item, its cell shows an accent wash; arrows move it within its column and
  open or close. The fills of a cell (staged edit, selection) are set in `updateLayer`, where colours resolve in
  the view's appearance. Text can be selected by dragging (within one row of a text that takes many); a double
  click edits. Compact applies to the Tree and the Cards.
  `--cards-demo <png> [compact] [dark] [pins] [raw] [hover] [closed] [narrow] [marks] [scrolled]` draws it off
  screen with invented documents.
- Cards, drawn rows (`DocumentCardsController.wantsLive`, `DocCardRowView.parts`): the table has no cells of its
  own. A row is drawn by its row view (the card's piece, each item's text, chevron, staged-change fill and
  selection, placed by `CardCell.geometry`), and has a cell (`LineCell`, put over the row view by `setLive`) only
  while something in it can be used: the pointer is over it (text selection, chevron, tooltip, the date's card), it
  is the header of an open card or of the card under the pointer (the buttons), or some of its text is selected.
  While the view scrolls no row has the pointer's cell; the one it stops on gets it. A click on the chevron of a
  drawn row is taken by the table (`chevronItem`). A drawn row must look as with its cell: the text goes through a
  label of the cell's size, drawn twice (a label on screen shows its translucent colours that much darker), and the
  row view is opaque. Cells are placed by frames, no constraints. `--cards-demo - bench [docs N]` times the view
  (showing a page, a staged change, scrolling, opening and closing cards, the selection, the pointer, resizing);
  with 50 documents, debug build: a page 97 ms before and 30 after, a scroll step of three rows 8.9 ms and 2.9,
  open all 133 ms and 41. At another width only the open cards are measured again, and an open card in two columns
  gets its rows again only if its texts now take other rows.
- Time under the results (`formatElapsed`, `ElapsedText`: table, query and MongoDB tabs): milliseconds under a
  second, seconds from there ("11,08 s"), minutes from a minute; the tooltip has the exact milliseconds. A MongoDB
  find also says the size of the documents it brought (their BSON, `MongoCollectionModel.received`).
- Texts that are documents (Cards): a string that reads whole as JSON (it starts with `{` or `[`) or as YAML
  (several lines, every line at the margin a `key:` or `- item`, or a `---` first line) shows as what it holds,
  with JSON or YAML before its kind, and opens like an object (`EmbeddedText`, `Item.parsed/shape`; an own strict
  JSON reader keeps the order of the keys). What is inside has no path in the real document (`Item.embedded`): a
  double click and the menu act on the text field (`Item.host`), Copy Value on what was clicked. Raw values shows
  the text as it is. Texts over 1 MB (YAML 200 KB) are not tried.
- MongoDB completion (`MongoCompletion`, shown by the SQL editor's list, `CompletingTextView`): in the find's
  filter, projection and sort and in the pipeline editor, the names of the fields of the documents on screen
  (dotted paths, quoted when they need it; `MongoCollectionModel.completionFields`, once per result) and the
  operators after `$` (stages, expressions and `$field` in a pipeline); a path may hold `@` and `-` (quoted, as any
  path that is not a plain name). The shell completes them too, with its own commands around them (see the Shell
  tab, `MongoShellAssist`). Not the collection's whole schema: a field
  no document of the page has is not offered. In the filter and in a pipeline's `$match` the place of the cursor is
  read (`MongoCompletion.place`: key or value, the field's path, its operator). At a value: what the field's type can
  be (a date's `today`, `yesterday`, `tomorrow` and `now`, written as `ISODate('…Z')`; `true` / `false`; `ObjectId('…')`)
  and the operators, written whole with the cursor inside (`{ $gte: | }`, then the dates at once); never field names. At a
  key inside a field's document: its operators and its own fields. An operator shows its sign (`=` `≠` `>` `≥` `<` `≤`
  `∈` `∉`…) and what it says, and is found without its `$` and by plain words in English, Spanish and Catalan
  (`equal`, `igual`, `mayor`, `desde`). Nothing inside strings, patterns and calls. Typing `$` opens the list, and so
  does a space where the values are known. In the find's fields Return runs the find and ⇧↩ or ⌥↩ is a new
  line (`CodeEditor.returnRuns`); with the list open Return takes the candidate. Tab there goes to the next field
  and ⇧Tab to the one before (the window's key view loop), instead of indenting.
- Sidebar folder labels that are not selectable rows (the "Databases" not open of a connection, drawn with
  `sidebarLeveled`): a double click on the label opens or closes the folder, like its chevron (`PathIndent`).
- Dates' card (`DateHint`, `DateHintPanel`), everywhere a date shows: the pointer resting on it shows a small
  glass panel (not a tooltip, so the pointer can go into it) with how long ago or in how long it is, the moment in
  UTC, in the Mac's time zone (both as the Mac's region writes a date and its time, not as code) and as seconds
  and milliseconds; a click on a line copies it. It leaves when the
  pointer leaves both, and on a scroll, a key or a click elsewhere. A text is a date when it is one whole
  (`2024-05-01`, with a time, with a zone or not; without a zone it is read as UTC and the card says so). A place
  with a date is a `DateHover` (a tracking area with its own owner). Cards: Dates and such texts, which also have
  the "ago" after them. Tree: the value column. Grids (tables, query results, MongoDB's Table and the shell's): the cells of the
  columns whose first value reads as a date (`Coordinator.dateIDs`), and of columns of MongoDB ObjectIds
  (`GridCellKind.objectId`), whose card has the second the ObjectId was made (`DateHint.objectId`, its first four
  bytes), as the Cards' header says how long ago a document was made. Not in the JSON view nor the Row panel.
  Pictures: the scene `mongo-cards-date` shows the card at once as a child of the window (`showForPicture`), since a
  capture takes the window and its children, and a row of the Cards view only has real cells under the pointer.
- Editing one value of a document (`DocEdit`): a string as its own text, a boolean with a true/false control and
  a date with a date control to the second in the Mac's time zone, its UTC form shown beside (`DocEdit.Pick`), so
  neither can be set to something invalid; a date left on its second keeps its milliseconds. Edit as Text turns
  either into shell syntax, the way to another type or to null. Anything else is shell syntax.
- Code editor colours for the shell syntax (find, projection, sort, pipelines, document editor): a key is a key
  whether bare or quoted, in the JSON view's key colour; strings in its string colour; braces and commas keep the
  text colour.
- MongoDB JSON view, line breaks (the bar's button, or Settings): each `\n` inside a string is shown as a line break
  with a hanging indent under the string's start. The shown text keeps its length (`JSONFoldController.softBreaks`:
  zero-width space + U+2028), so folding, colours, marks and line numbers are untouched, and copying always gives
  the JSON itself. Not applied above 30 million characters shown.
- Sidebar footer, + button (`NewObjectMenu`): what can be created in the focused database. SQL: New Table, View,
  Index, Function, Procedure, Trigger, Sequence, Schema, Database, Role or User, as the dialect has them
  (`NewObject.available`); each opens a query tab with the statement to fill in (`NewObject.template`, qualified
  with the schema on screen) and runs nothing. MongoDB: New Collection… Not shown on CSV connections.
- MongoDB find fields: find, projection and sort are always shown, each a small code editor (coloured, several
  lines, growing with its text); ⌘↩ finds, Return is a new line. The count of what a filter matches has a server
  time limit (`countLimitMS`, 4 s): a filter no index serves reads the whole collection to count, and the session
  sends one command at a time, so a long count held the next find back. Past the limit there is no total.
- MongoDB Show All (beside Find, as in a table's filter bar; off without a filter; also a button under "No documents match"): the
  find goes back to `{}` and the first page is read; projection, sort and limit stay.
- MongoDB find: the row under the find field (projection, sort) also has skip and limit; Find applies them (a new
  limit starts from the first document unless a skip was typed). The query builder has a Limit too, and its fields
  are picked from a list that typing filters (`FieldPicker`).
- New Collection… (a MongoDB database's menu and a collection's): asks a name, creates the empty collection, opens it.
- MongoDB query builder (`MongoQueryBuilder`, the wand beside the find field, a popover): conditions of field,
  operator (= ≠ > ≥ < ≤, contains, starts with, is one of, exists, does not exist, is null) and value, all (AND) or
  any (OR); the fields returned (with Hide _id); and the sort (fields, ascending or descending). Fields are picked
  from the dotted paths of the documents on the page (objects opened three levels, arrays not; up to 400) or typed.
  A value is read by the field's type on the page: text for a string field, an ObjectId for 24 hex digits in an
  ObjectId field, a date for an ISO date in a date field; otherwise shell syntax (`42`, `true`, `null`) and, failing
  that, the text itself. Text searches are escaped regular expressions, case-insensitive. All conditions go in one
  document, `$and` when a field repeats, `$or` for any; a condition without a field is left out. The popover shows
  the find it would write; Apply replaces the find, projection and sort fields and runs it (asking first with staged
  edits, as any find). It does not read an existing find back into conditions; its state lasts while the tab does.
  The limit stays the page size of the bottom bar.
- The sheet that sets one MongoDB value edits a string as its own text (`DocEdit.plain`: real line breaks, no quotes
  or escapes, no Format button, saved as typed); other values stay in shell syntax.
- Grid cells (every grid) have a tooltip with the whole value when the cell does not show it all (wider than its
  column, or more than one line), cut at 2,000 characters: one tooltip rectangle moved to the pointer's cell
  (`GridTableView.updateTip`). Screenshot runs take
  `--glass` to switch it on. Sheets, popovers and Settings are unchanged. Not checked by a
  test: the app's own pictures do not draw glass.
  The chrome surface (`Theme.chromeSurface`, `#F5F5F7` light / `#262628` dark, put on with `chromeSurface()`): the
  bands around a tab's content stand on one grey a step apart from the content, which keeps the window's own white
  (dark: its near black): the tab strip (and, with vertical tabs, the band above them; the column of tabs keeps the
  content's background), every tab's header (`TabHeader`) and bottom bar (`BottomBar`), the table's filter bar
  (its rows and the AND/OR and Apply All row) and the Row panel's header block (its title, the search and the field
  order). The grid, the Row panel's fields, the editors and every other pane keep the content background, and each
  band meets the content at the hairline `Divider` it already had. Solid, not a material: a material inside the window
  would only have the white content under it, and it goes flat in a background window and with Reduce transparency;
  one colour is the same in all of them. Shared, not per tab kind: the header and bottom bar of the query, Mongo,
  Redis, Bull, roles, routines, schema objects and slots tabs take it through the shared views; the Mongo query
  fields, the Redis key pattern row and the query editor itself are their own views and keep the content background.
  On the surface the push buttons and the filter pop-ups are keys raised off it (the grey fill would sink into it):
  `#FFFFFF` / `#3A3A3D` with a hairline edge `#D2D2D7` / `#505054` and the faint shadow of a selected segment;
  unchanged under the pointer, `#E4E4E8` / `#303033` pressed (no shadow); disabled, and a filter pop-up of
  an unticked row, a slot of the surface's own colour inside the hairline with the disabled text, so an enabled key and
  a disabled one never look alike (`SecondaryButtonStyle.fill(onChrome:…)`, `pushFill`). The same buttons on the
  content, in sheets, popovers and Settings keep the grey fill. The blue primary button stays as it is (disabled, it
  takes the slot too). Icon-only buttons (the gear, − and +, the header's and the strip's glyphs) stay bare glyphs, and
  the segmented choices keep their look: a track a step darker than the surface with the selected segment white. The
  focused filter row has no band of its own: the field's focus ring marks it. The Row panel's search field is drawn on the
  content's text background with a hairline edge. `SelfTestChromeSurface` checks, light and dark: the surface at least
  1.08:1 from the content and the text fields; text at least 4.5:1; the keys' text (and destructive text) at least
  4.5:1 at rest and pressed; the key at rest at least 1.08:1 from the surface (white on `#F5F5F7` is
  1.09:1, so the hairline carries the shape: at least 1.3:1 from the surface and 1.15:1 from the key's fill in every
  state); the key the same under the pointer and at least 1.1:1 darker pressed; a
  disabled key exactly the surface's colour, at least 1.08:1 from an enabled one, its text under 3:1 and at least 4
  below the enabled text's ratio; keys only on the surface, the grey fill elsewhere; bare glyphs at least 3:1; the
  segmented track apart from it; the secondary captions keep 90% of the contrast they have
  on the content (both are the system's grey, under 4.5:1 in light mode on white as well: 3.88 on the surface, 3.95 on
  white; dark 5.57 and 5.98); and, drawn off screen on an invented SQLite table, the header, the bottom bar, the filter
  bar and the Row panel's header painted with the surface and the Row panel's fields not, and a push button drawn as a
  key in a bottom bar and with the grey fill on the content (in dark mode the key's fill and the grey fill are the same
  `#3A3A3D`: only the hairline tells them apart there, which this pixel check does not see).
  Every segmented choice
  (`SegmentedPicker`: a white segment with primary text on a light grey track in light mode, `#636366` with white-ish
  primary text in dark; an unselected segment `#DCDCDF` / `#3A3A3D` under the pointer, `#CFCFD3` / `#46464A` pressed; the same in a key or background window; segments are buttons, the arrow keys move the choice,
  VoiceOver reads one picker); tabs (selected `#E4E4E6` / `#3E3E42`, hover `#EEEEF0` / `#323236`, primary text,
  a hairline edge). Colour is kept where it means something: red an error or a destructive action; orange a change
  waiting to be saved; green connected; teal "referenced by"; the environment tags and engine badges; diff red/green;
  value colours (below).
  Every SwiftUI root also has `.tint(Palette.tint)`, which the controls that honour it take. Still on the system
  accent, because public API cannot restyle them and they stay readable: checkboxes and switches that ignore the tint,
  focus rings, text selection, the selection of the lists and tables SwiftUI builds
  for us outside the sidebar (query log, Redis keys, pending changes sheet, roles, schema objects, query history,
  structure sections, Bull queues, slots, sequences), menus, and system panels (open/save, colour, fonts).
- Value colours (`ValueColors`, the same in the Tree, the Table and every grid; JSON and code have their own, `JSONColors`, below): strings and plain
  values the primary text colour; numbers blue (`#1A55B0` / `#86B8F4`), booleans purple (`#833A9F` / `#D4ADEF`), null
  and missing grey (`#5B5B60` / `#B4B4BA`), ObjectId teal (`#0B6B66` / `#66CCC3`), dates brown (`#8A5300` /
  `#E6B868`), JSON keys slate (`#45576A` / `#AEBCCB`). Pending, deleted and inserted cells have opaque fills (`#FFF0B3`
  / `#37311A`, `#FBDDDB` / `#3F2424`, `#DDF2E1` / `#1B3422`); every value colour is at least 4.5:1 on the plain and
  striped rows, the selection band and each of those fills, light and dark (checked by the self-test).
- Selection: in our own tables and outlines (the tree, every grid) the row view is ours (`NeutralRowView`): a light
  grey band (`#DCDCDE` / `#46464A`) with the row's own text, icon and value colours, focused or not; it is never
  emphasised (only our subclass says so; AppKit's own row views are left as they are). The sidebar is a plain list
  with no native selection: the selected row draws its own grey band (`listRowBackground`), a click on a row selects
  it at once (a click never waits to see whether a second one follows), a second click on the same row (the event's
  click count 2, `MainModel.rowTapped`) runs its primary action, a click counted 2 on another row only selects that
  row, the context menu belongs to the row, and ↑ ↓, ← → (fold, or go to the row above it a level up; open, or go
  down) and Return work while the list has the focus (each row carries a small AppKit anchor view, and on a key press the rows are put in order by
  where those anchors are in the window then, so the arrows follow what is on screen: scrolling, closed sections, the
  search, a connection moving to or from Connected).
- Sidebar: a search field (the app's own, `SidebarSearchField`: the system's sat 3 pt from the edge of the floating
  panel, its focus ring over the edge, with a placeholder that could not be read on it in dark mode; Esc or × clears
  it, and so does connecting, so a search left in the field never hides part of what the connection loads), the
  "Connections" header with the count and a + menu (New Connection…, Open File…,
  Import…), the connections in sections, and at the bottom the database and schema of the selected connection.
- The header's filter button (beside +, `ConnectionFilterMenu`): a menu with the order (Sort by: Tag, the default;
  Group; Last connection; `sidebarConnectionSort` in the settings), the kinds to list (Type: one tick per kind some
  connection has, shown when there are two or more) the environment tags to list (Tag: one tick per tag in use, shown when there are two or more) and the
  groups to list (Group: one tick per group, plus "No group" when some connection has none), and Show All. Ticks add
  up within Type, within Tag and within Group; a connection must match the three. The filter lasts for the session only (`MainModel.connectionFilter`): nothing is hidden at the next
  launch. While it is on the icon is filled and tinted and the count reads "shown/total". A kind or group that no
  connection has any more stops filtering (`ConnectionFilter.effective`). The search runs within what the filter shows.
  By group: Connected, then a section per group in alphabetical order (by name inside), "No group" last. By last
  connection: Connected, then one "Last connection" section with every connection, the most recently connected
  first and those never connected after them in the store's order. A connected one is listed there too, so
  connecting B among A, B, C gives B, A, C at once: under Connected it has its tree, in the list it is a plain row
  (`SidebarAliasRow`: click and menu as the other, but the selection highlight, arrow keys and Reveal go by the row
  under Connected). The time is noted when a session connects (`MainModel.noteConnected`, not
  on a failed attempt) and kept per Mac in the settings (`connectionLastUsed`), not in the connection's file.
- Sections (`SidebarGrouping`), by tag: "Connected" first (every connection that is connected, `MainModel.isConnected`; one
  that is connecting stays in its environment with a spinner on its row until connected, so a connect that fails
  moves nothing in the list),
  then the others by environment tag in the tag's order: Local, Development, Testing, Staging, Production last. Each
  header has the tag's colour dot and a count; empty sections are left out. Within a section the store's order is
  kept (group, then name), and a connection's `group` shows as a small caption beside its name. A connection moves
  to Connected when it connects and back to its environment when it disconnects; its row identity, selection and
  expansion state stay. A connection whose connect failed is not listed under Connected: it stays in its
  environment with the red dot and a "Could not connect" line under it, and selecting it shows the failed screen.
  Every connection has a tag (new ones start as Local), so there is no "untagged" section.
  Move to Group and Rename Group… still set `group`; the sidebar no longer has one section per group.
- A connection's rows that are not objects come first, so they are seen before the long lists: Saved Queries, then
  the server's rows (Roles or Users, Replication Slots), once. A connection with more than one database (dataset for
  BigQuery, `dbN` for Redis) then has a closed "Databases" ("Datasets") folder with the databases not open (choosing
  one opens it beside the others) and each OPEN database as a section of its own (a cylinder, its name, `· schema`
  when it has several, a spinner while it connects), with its items under it. Inside a database the same holds:
  Change History, the schema switcher, Sequences and Enum Types, then the Tables, Views, Functions folders. This
  holds with a single database open too (its section names it); a connection with one database only (SQLite, CSV, a
  server that lists one) shows its items directly, as before. A database's context menu: New Query Tab, Reload, Back Up…,
  Restore…, and Close Database (Close Dataset) when more than one is open. The footer picker lists every database (the
  open ones ticked: choosing one brings it forward, another opens it) and the schemas of the focused one.
- A database's items are never shown empty while they are not known (`SidebarSpaceStatus`): while the connection reads
  its databases and then the first database's tables or collections, the connection and the database show a spinner
  and "Loading…"; a listing that failed shows its message in place with Retry (it used to go to the transient banner
  and leave the database empty for good); "No tables" / "No collections" only once a listing came back empty.
  Clicking or opening a database row whose listing is missing or failed reads it again. Overlapping reloads keep the
  spinner until the last one ends, and only the latest listing is applied (`DatabaseSpace.itemsGeneration`).
- Sidebar check (`SidebarHealth`): an open database of a connected connection always has rows under it when no search
  is on, so a database row drawn without its triangle, or open with no rows, means the drawn list no longer matches
  the model. Looked at 0.6 s and 2 s after any change of what the connected connections hold (state, databases open,
  listings, queues, sections open), on the rows drawn only (the list is found through its own rows, not through what
  lies under it: the detail's content can reach under the sidebar). When seen: one line in the system log
  (subsystem `xjrcode.niu`, category `sidebar`; ids and counts only, never a name, host or key; read it with
  `log show --last 1d --predicate 'subsystem == "xjrcode.niu" AND category == "sidebar"'`). It only logs: the
  self-heal that closed and reopened a branch went with the system outline. Never seen in the tests (two
  connections to the same database, Redis and MongoDB; 94 saved connections, 43 queues, one connection over SSH
  connecting while the other's queues are still being read, a failed connect, the server dropping every connection).
  Every row is at the list's top level, so a row's children are the rows after it drawn at a deeper level, and its
  triangle is the app's own chevron (`RowLevelView` gives each row's level and whether it folds); the line also says
  how many rows the list itself could fold (always 0).
- The sidebar's outline is the app's own at every density: no `DisclosureGroup`, `Section(isExpanded:)`,
  `OutlineGroup` or `List(children:)`. Every row (section header, connection, database, folder, object) is a plain row
  of the list at its top level, indented by its level, with the app's chevron; an open row is followed by its children
  as plain rows, a closed one by nothing. Folding goes only through the model (`MainModel.toggle`), so the list has
  nothing it could open or close by itself (the crash reports showed SwiftUI's outline coordinator asserting while it
  collapsed rows of the system outline, Comfortable and Cosy). The `SelfTestSidebarOutline` self-test puts the real
  sidebar in an off-screen window with an invented SQLite file connected and checks, at each density, through the
  health check's accessor, that every row of the list is one of the sidebar's own and none is expandable, and that
  folding a connection or a section header takes exactly its rows away.
- Objects in the sidebar (`SidebarObjectKind`): each kind has its own symbol and colour, the colour never the only
  difference: tables and collections `tablecells` blue (#1C5FC4 light, #6FA8FF dark), views
  `rectangle.on.rectangle.dashed` (a dashed outline: rows that are not stored) purple (#7A3DB8 / #C59BFF),
  materialized views `rectangle.on.rectangle` (the same shape, solid: rows stored) teal (#0A7A72 / #4CCFC2),
  functions, procedures, aggregates and window functions orange (#A35400 / #FFAE57), sequences and enum types green
  (#2E7A36 / #78D687), queues pink (#B02D6E / #FF8CC4), keys and saved queries amber (#8A5F00 / #F2C14E), system
  objects grey (#6B6B70 / #A3A3A8). Each at least 3:1 on the sidebar's backgrounds and its selection band, light and
  dark (the self-test computes it; worst 3.74, system objects on the dark selection). Shell, Console, Roles and
  Replication Slots keep the neutral icon colour. A materialized view (PostgreSQL relkind `m`, BigQuery
  `MATERIALIZED_VIEW`) is listed with the views, with its own icon, and is dropped with DROP MATERIALIZED VIEW.
- A row shows the kind badge, the name, a status dot when connected (green ready, red failed; a spinner while
  connecting; a small turning arc while a query has run for 0.4 s — `StatusDot`, a fixed 10-point box drawn in
  SwiftUI: swapping the dot for a system spinner on every query made the List lay out all its rows again, freezing a
  long sidebar for a second or more each time a tab ran a few quick queries) and
  the environment tag (local, development, testing, staging, production, each with its colour).
- A click on a row selects it and does nothing else: nothing opens or closes, the list does not scroll, and nothing in
  the list changes size, so the rows in view, the list's height, its scroll offset and the clicked row's place stay
  exactly as they were. The footer under the list (the database and schema pickers of the selected connection) keeps
  one height with or without its pickers (16 pt), so selecting a connection that has none does not change the list's
  bottom inset (it did by 2 pt, which moved every row at the end of the list). The list has nothing it could open or
  close by itself (see the outline above). If the list still moves after a click (looked at 0.1 s and 0.7 s after it: the row's place, the offset, the height, rows closed),
  the sidebar health log says so with the numbers only.
- A double-click (the second click of the row's tap, counted 2 by the event) on a connection that is not connected
  starts its connect. Nothing in the list moves while it connects (its row stays in its section, with a spinner) or
  when it fails (the row stays where it was, with its red dot). The `sidebar-click` and `sidebar-jump` screenshot views
  check it (see their headers: real clicks need a key window, which a background run does not get, so they check the
  click's own code without the event), and the `SelfTestSidebarOutline` self-test connects from the end of a long list
  (a connect refused at once: the list's offset is the same before, during and after; a connect that succeeds: the row
  ends in view and selected).
- Double-click or Return connects; on a connected row it opens or closes its items. A connect started there scrolls the
  sidebar once, when connected (the row has then moved to Connected; top first, so its items show under it), right
  after the list has laid it out there, and only when the row is out of view then; a failed connect never scrolls; it stays the selected row unless another was chosen meanwhile. A connect
  started anywhere else (menu, file, password sheet of another connection) never scrolls the sidebar. A connected connection lists its
  tables, views, functions and system tables (in folders when there is more than one kind), Roles or Users and
  Replication Slots (see below), its collections and shell, its Redis keys, console and queues. Choosing an item opens its tab or brings it to the front, and the selected tab selects its
  row.
- Sections, connections and folders remember being closed while the app runs; everything new starts open; while
  searching every section is open. Search matches names, kinds, hosts, groups and tags, and the items of connected
  connections. Under the search field, while searching with a connection on screen, a scope switch: the connection
  (named; the default) or All. Starting a search remembers the sidebar's place (closed sections, selected row,
  scroll offset); clearing it (or leaving only spaces) puts all three back exactly when nothing was opened during the
  search (the scroll is set on the list's own scroll view once it has laid out, twice). When a result was opened
  (a click or Return on an item row), clearing keeps THAT row selected: the sections, connection, database and folder
  around it open (each row knows the keys around it from where it was drawn), every other section and the scroll
  as before, then the row is scrolled into view if the restored offset leaves it out.
- The connection on screen is marked in the sidebar beyond the selected row: its name in semibold with a tinted dot
  after it (the vertical column's header uses the same mark), in the normal tree and among search results (and "Current connection" for VoiceOver and
  in its tooltip).
- Below a connected SQL connection's items: Sequences and Enum Types (PostgreSQL; they open the tabs described in
  "Structure"), and "Saved Queries", which shows the saved-queries pane beside a query tab (the open one, or a new
  one).
- Context menu of a connection: Connect / Disconnect / Reconnect, New Query Tab, Edit…, Duplicate (name + " copy",
  passwords included), Move to Group (No Group, existing groups, New Group…), Rename Group…, Show File in Finder,
  Delete… (asks first).
- The tabs of every connected connection stay in view, whichever connection is on screen, one that is not connected
  included (`MainModel.shownTabs`, `keepsOtherTabs`). In the row they are in the order they were opened or dragged to
  (`WorkspaceTab.place`, one count for the window), each with its connection after the title when several are
  connected and there is room for it whole (the tooltip always has it; two connections with one name also say their
  group or environment). A click brings the tab's connection to the front. Closing the active tab shows the next one in
  the row, whichever connection it is from. Close Other Tabs closes every other tab shown, asking once. Settings ›
  Appearance › Tabs › Tabs shown, a tab's menu and the column's foot choose between All Connections (the default) and
  This Connection (`tabsShown`; the `tabScope` of 0.7.4 and before, saved by every version whether chosen or not, is
  not read). Each connection still owns its tabs (`WorkspaceModel.tabs`), which close with it. Tabs:
  middle-click or × closes, the context menu closes the others, the new-query button opens a query (SQL), a
  shell (MongoDB) or the console (Redis). At the right of the tab row: "N unsaved" (orange, only while something
  waits in Review Changes; it opens it), the new-query button, Reload, and the query log button. The new-query button
  is a terminal symbol and the console's name in a light outline — "SQL", "Shell" (MongoDB), "Console" (Redis) — so
  it does not read as "add a record"; its tooltip and ⌘T are as before. A tab with unsaved changes has an orange
  dot. Tabs are dragged to reorder them. Window menu: Show Next Tab (⇧⌘]), Show Previous Tab (⇧⌘[), positional;
  ⌘1…⌘9 show the first nine (⌘9 the last), in the order shown (vertical: group by group, connection by
  connection).
- ⌃Tab goes by use, not by position: to the tab used before; each further Tab while ⌃ is held goes one step further
  back in use order; releasing ⌃ commits and puts the tab reached first. ⌃⇧Tab walks the other way (on its own: the
  least recently used tab). Visited 1, 3, 5 (on 5): ⌃Tab → 3; Tab again → 1; release; ⌃Tab → 5. During the walk
  the use order does not move; tabs never shown come after the used ones, in shown order. The walk goes through the
  tabs shown (every connection's, or the connection's with This Connection, switching connection when it reaches
  another's). Only in the main window with no sheet on it; elsewhere ⌃Tab keeps its
  usual meaning. Leaving the app also commits. A local key monitor reads the key and the ⌃ release (flagsChanged);
  the order is `TabMRU` (pure, tested) and the `tabs-mru` scene posts real key and flagsChanged events.
- Tab layout (Settings > Appearance): Horizontal, the row above the content; or Vertical, a column between the
  sidebar and the content, with the same tabs, icons, titles, unsaved dot, ×, middle-click, context menu, drag to
  reorder and +. The vertical column shows the buttons of the row (unsaved count, +, Reload, query log) in a band
  above the content with the active tab's title; with several databases open its tabs are under a header per
  database (and "Server"). Its width is dragged at its right edge (140–480 pt, kept in the settings): the grip is
  9 pt of layout with the 1 pt line in its middle, so the mouse takes it ±4 pt around the line (an overlay over the
  neighbouring lists only took the line's own pixel; `tab-divider` hit-tests it). The change
  applies at once; tabs, their order and their state are the same in both. In the column
  the tabs are under a header per connection that has any, in the sidebar's order, the one on screen marked with a
  tinted dot, bold name and "Current", the others with their tab count; no header when all of them come from the one on
  screen. Global SQL tabs are a group of their own, first. Clicking another connection's header or tab brings that
  connection to the front (with that tab). Only the connection on screen shows an active tab. The column's foot has the
  choice of This Connection or All Connections.
- Anything that would drop unsaved table changes asks first, once, with "Review Changes…" as the other answer:
  closing a table tab or several (Close Other Tabs), closing a database, Disconnect, Reconnect, deleting a connected
  connection, choosing another data folder, quitting. Reloading a table, sorting, paging, changing the page size and
  applying a filter or Show All ask too, for that table only.
- Nothing selected: the mark, one line, and New Connection…, Open a SQLite or CSV File…, Import…
- Finder's Open With lists Niu for SQLite files (`.sqlite`, `.sqlite3`, `.db`, `.db3`) and for CSV and TSV files
  (`CFBundleDocumentTypes` in build-app.sh, as an alternate: never the default app). The file opens as a connection, the
  one that already points at it if there is one (`MainModel.openFile`). Not checked in Finder. A single CSV or TSV file
  (Open With, a drop on the Dock icon, or Open a SQLite or CSV File…, which goes the same way) also opens the tab of
  its one table and selects its row in the sidebar, once the connection is up and its objects are listed (the end of
  `WorkspaceModel.connect`, or at once when it already is: `opensFileTable`, no timer): for a new connection and for
  one already saved, connected or not; an open tab of it comes forward, never a second one. A folder of CSV files and a
  SQLite file open no tab; a file that cannot be read opens nothing and its connection shows the error
  (`SelfTestOpenFile`).
- Notices and errors appear one at a time in a banner at the bottom of the window, with a close button.
- While a scroll is going on in the main window it is not movable, and it is again 0.15 s after the last scroll event
  (`WindowDragPause`). The content reaches under the title bar, so with a movable window AppKit works out the drag
  region again after every frame in which the sidebar's list recycles rows, walking all its views: measured on screen
  at 60 Hz, 6 to 11 late frames of about 90 in a one-second sidebar scroll, 1 to 4 with the pause.

## Connection editor

- A sheet: kind (two rows under the headings Databases and SQL over API; the databases nine buttons: each kind's badge with its name under it; the Redis one says "Valkey" in small
  secondary text under "Redis", `DBKind.alsoCovers`, since the kind connects to both: nothing else is named or stored
  for it; every tile is 64 pt tall with its badge and name at the same place from the top), then cards. Connection: name, group (free text with the groups in use as
  suggestions), tag. Server: host, port (the kind's default port follows a kind change while it was untouched),
  user, password ("Asked when connecting if empty"), database, "Use TLS" and, with TLS on, "Don't check the
  certificate (insecure)" (off by default; see TLS certificates). Kind-specific cards for SQLite (file), CSV (path,
  delimiter, header row, the separators of its numbers, what each column is read as: see CSV), BigQuery (project, key file, default dataset, location as a fallback), MongoDB (connection string, auth database, and a
  "TLS certificate" card: CA certificate file with Choose…, and the same "Don't check the certificate (insecure)",
  which applies to the server fields and to the connection string, see MongoDB › Connecting), Redis (database index,
  queue prefixes). Options: `mongo.authSource`, `mongo.tlsCAFile`. The former `mongo.tlsInsecure: 'true'` option is
  read as `tlsInsecure` and not written again.
- SSH tunnel card for server kinds: "Connect through an SSH server", SSH host and port, SSH user, Authentication
  ("Key or agent": an optional private key, Choose… opens `~/.ssh` with hidden files shown; "Password": the SSH
  password). The SSH host field suggests the `Host` aliases of the ssh config (also from `Include`d files, nested 16
  deep at most; patterns such as `*.internal`, `!x` or `?` and names with spaces are skipped), and a menu beside it
  lists them. When the host is an alias, `ssh -G` runs 200 ms after the last keystroke (waited for on a GCD thread
  of its own, not on Swift's concurrency pool: see Backup and restore) and the empty user, port and
  key fields show what the config gives as placeholders ("ops (from ssh config)"), with a line "From ssh config:
  user@hostname[:port] · through <jump>"; the fields stay empty, so ssh keeps deciding. For MongoDB a second line says
  that every server is reached by its name from the SSH server and that `mongodb+srv://` names are looked up here.
- Test's error shows up to 5 lines (selectable).
- Redis: a connection counts as made once the server has answered a PING (sent after AUTH / SELECT; without a
  password nothing else would have been sent, and a server that accepts and then drops the connection showed as
  connected). An error reply counts as an answer, except NOAUTH. When a plain connection is dropped there, the
  message adds that the server may require TLS. Test fails with that message too.
- Test connects with the values in the sheet and reports "Connected" with the number of databases (or the MongoDB
  version), or the error. Save and Connect both save.
- MongoDB: a `mongodb://` or `mongodb+srv://` address typed in the Host field goes to the connection string field
  (when that is empty) on Test, Save and Connect, and Host goes back to 127.0.0.1: an address is never used as a host
  name.
- A connection whose session failed (or is still connecting) is never reused: saving it closes that session, and
  Connect, a double-click and the failed screen's Try Again start a new one from the connection as saved now (the
  passwords typed in this run still apply). A connected session is left as it is on save; Reconnect applies the edit.
- The failed screen shows one message. When the SSH server could not open the connection to the database, it is
  "Through SSH, <ssh host> couldn't reach <host:port>: <ssh's own reason>" in the app's language (with a hint when the
  name doesn't resolve there); the driver's own text is added only when it says something else.
- Default ports: PostgreSQL 5432, MySQL and MariaDB 3306, SQL Server 1433, Redis 6379, MongoDB 27017.

## TLS certificates

- With "Use TLS" the server's certificate is checked by default, on every engine: the chain against the roots this
  Mac trusts (MongoDB also its CA file) with the basic X.509 policy, and the name (subject alternative names, `*` for
  one left-most label, IP addresses only against IP names, the common name only when there are none) against the host
  typed in the connection, also through an SSH tunnel (`tlsServerName`). PostgreSQL, MySQL/MariaDB, SQL Server and Redis
  used to accept any certificate; MongoDB already checked. Connections saved before this check certificates too.
- "Don't check the certificate (insecure)" (per connection, off by default, stored as `tlsInsecure`) accepts any
  certificate, also a self-signed one: the traffic is encrypted but anyone in between could read and change it.
- A refused certificate fails with "TLS handshake with … failed: the server's certificate isn't trusted: <why>. If this
  server uses a self-signed certificate, turn on “Don't check the certificate (insecure)” in the connection."
- No downgrade: with TLS on, a PostgreSQL server that answers `N` to SSLRequest, a MySQL server without the SSL
  capability and a SQL Server that says ENCRYPT_NOT_SUP are errors; Redis and MongoDB start with TLS. Without TLS the
  password goes as the server asks (the person chose a plain connection), except MySQL's `mysql_clear_password`, which
  is refused without TLS (as the mysql client does): "The server asked for the password in clear text … so it was not
  sent." SQL Server without "Use TLS" still encrypts the login (or everything, when the server insists) without
  checking the certificate, as the official drivers do with Encrypt off.
- The official tools get the same decision (see Backup and restore › Restore).

## Settings (⌘,)

- A window of its own with three tabs. Each row: name, one sentence on what it does, the control on the right.
- General: Import…; Keep a query history (on by default; off: nothing new is recorded, what is there stays);
  Keep passwords out of the files; Encryption key (Show/Hide, Copy, Change… with Generate and the
  length check); Data folder (Reveal, Choose…, which disconnects everything before switching, after asking when
  there are unsaved changes).
- Appearance: language (Same as the system, English, Español, Català) and theme (Same as the system, Light, Dark),
  both applied at once. Text built by the app, window contents and sheets change immediately; menus are rebuilt;
  what macOS draws itself (standard panels) follows the chosen language from the next launch.
  Tabs: Horizontal or Vertical (see Window). Column order (after MongoDB): Filter columns list, Row panel fields and
  Table grid, each Table order or Alphabetical (see the Filter bar, the Row panel and "Columns read" under Table tabs;
  the grid's is the default for a table without an order of its own). Two fonts for database text, each a card with Font, Style, Size (Tables
  and fields also Fixed-width digits and Number alignment), a preview and Use Default Font; the app's own text (labels, headers, buttons,
  the filter bar) keeps the system font. Defaults: Tables and fields the system font (SF Pro, stored as "@system") in
  its Medium face, 12 pt, fixed-width digits off; Code the system monospaced font (SF Mono, ""), regular, 12 pt. A
  stored value is used as it is ("" is SF Mono, chosen); only a missing key takes the default. Every save writes
  every key, so a settings file written by an earlier version keeps the table font it had (SF Mono if never changed)
  until it is changed or Use Default Font is pressed.
  - Tables and fields (`tableFontFamily`, `tableFontFace`, `tableFontSize`): grid cells of tables and query results
    (at size − 0.5, as before), the Row panel's values (summaries and their editors, the same height), value lists,
    the values of Structure, Sequences, Enum Types and Replication Slots, and the MongoDB tree. Grid row heights
    follow its line height (21 pt with the default) and starting column widths are measured in it.
  - Code (`codeFontFamily`, `codeFontFace`, `codeFontSize`): every code editor (SQL, definitions, DDL, routines, the
    MongoDB shell, aggregate and edit sheets, Redis and Bull JSON), the MongoDB JSON view and its find, projection
    and sort fields, completion lists and the Redis console.
  Font: a searchable list, each name drawn in its font: System monospaced (SF Mono, stored as "", the default), System
  (SF Pro, the proportional system font, stored as the token "@system", which no installed family name can be), then
  every installed family, monospaced ones first, proportional ones after (hidden families, whose names start with
  ".", are left out; the list is not limited to fixed-pitch families). Style: the family's installed faces
  (`NSFontManager` `availableMembers(ofFontFamily:)`), stored by PostScript name, the regular one as ""; for either
  system font its nine weights, upright and italic, stored as tokens ("medium", "bold-italic"; "" regular) and made
  with `monospacedSystemFont(ofSize:weight:)` or `systemFont(ofSize:weight:)`, plus the italic trait.
  A proportional font in tables keeps the rest as with SF Mono: rows follow its line height (SF Pro's is SF Mono's,
  so 21 pt at the default size), the grid is half a point smaller, starting column widths are measured in it (narrow
  letters take less room), NULL and DEFAULT are its italic, keys its semibold, and the Row panel's summary and editor
  stay the same height. Its digits may be proportional (SF Pro's are) unless Fixed-width digits is on: numbers of
  the same length then do not line up digit under digit (number columns are left-aligned unless Number alignment
  says otherwise; the row numbers are always right-aligned, in a font with fixed-width digits of their own). Choosing another family keeps the closest weight
  and italic. Size: 9 to 24 pt (default 12).
  Fixed-width digits (Tables and fields, off by default, `tableFontTabularDigits`): a proportional font's digits
  are made fixed-width (OpenType `tnum` through the font descriptor's feature settings, `CodeFont.tabularDigits`),
  so numbers in a column line up digit under digit; letters keep their widths. Applied where the font is made
  (`CodeFont.font`), so the grid, the Row panel, keys, NULL's italic and other sizes all have it. On a monospaced
  family (SF Mono, or one listed as monospaced) the switch shows on and is disabled: its digits are fixed already.
  Number alignment (Tables and fields, `tableNumberAlignment`: "left", the default, "center" or "right"; a missing or
  unknown value reads as left): Left · Centre · Right (Esquerra · Centre · Dreta, Izquierda · Centro · Derecha), a
  segmented control (`NumberAlignment`). Left is how every grid drew its values before the setting, so nothing moves
  for anyone who never changes it. It aligns the number cells of every grid whose owner knows its numbers, and the
  titles of number columns (other titles keep the header's natural alignment; a right-aligned title is held 2 pt in
  from the column's edge, as far as a left-aligned one sits from its own, `GridMetrics.headerTitle`); everything
  else stays left:
  - SQL tables and query results (every SQL engine, BigQuery and CSV): a column whose type `SQLTypeClass` reads as a
    number (integer, decimal, float: the classification the filters, imports and exports use; the grid itself had
    none, it drew every SQL value left-aligned in the label colour). Boolean columns shown as TRUE / FALSE are not
    numbers (MySQL `tinyint(1)` in a table tab). All the column's cells, NULL and DEFAULT included. A column without a
    type is not one: a SQLite (or CSV) query's expression columns (`SUM(x)`, `1.5 AS y`) have no declared type, so
    they stay left; PostgreSQL `money` is not a number there either.
  - MongoDB's Table view, its drilled levels and the shell's table: a value of a numeric BSON type (int32, int64,
    double, decimal128), the `GridCellKind.number` the grid colours as a number, cell by cell; a column whose values
    are all numbers (missing fields and nulls aside) is a number column, its nulls and title aligned too.
  - Redis: a list's indexes and a sorted set's scores.
  The Structure grids, the CSV import preview, the MongoDB tree and the Row panel are not grids of values by type and
  keep their alignment. Editing a cell in place keeps the cell's alignment (its field takes the cell's). Applied at once
  like the fonts (open tabs are drawn again), saved per profile with them; Use Default Font leaves it as it is (it sets
  the font back, not the alignment).
  Pickers: Style is an AppKit pop-up button (`FacePopUp`; a SwiftUI menu picker kept a narrower width of its own):
  the menu opens on the face in use, ticked, and a face the family lacks shows the regular one ticked. The Font list
  opens scrolled to the family in use, ticked and highlighted. Both controls are 300 pt wide (Catalan's name for SF
  Mono fits whole), start and end on the same lines and show their value in the system font. Use Default Font (its own row, 10 pt above and below like
  every row, trailing-aligned with the controls above) is disabled while the card already holds its default font
  (the number alignment is not part of it); its tooltip names them. The table preview is two grid rows whose number
  columns (an id and a total) are aligned as Number alignment says, and a NULL in italics, at the grid's size. Each font applies at once: open tabs are drawn again (their data, selection, place and edits
  stay). Both are made once when applied (`CodeFont.apply(table:code:)`), not in view bodies. A family no longer
  installed falls back to the system font, a face the family lacks to its regular face. Settings files from before
  the two fonts have only the code keys: when the code font there is not the Code default, the tables' font takes
  its values, so nothing looks different; otherwise (and in files without any font key) the defaults.
  Sidebar: Density (also View › Sidebar Density, with a tick on the current one), saved as `sidebarDensity` in
  settings.json (missing or unknown: Comfortable) and applied at once to the open window, without reconnecting
  (`SidebarDensity`):
  - Comfortable (default): the sidebar as it always was, the system's sidebar list at the row size of System Settings
    › Appearance › Sidebar icon size (32 pt rows at Medium on macOS 26), 19 pt connection badges, tags 10 pt.
  - Cosy: the same sidebar list at its small row size (24 pt rows, smaller icons: symbols 17 pt wide at most 15 pt tall) with Comfortable's text
    size (13 pt at the system's Medium sidebar size; the list gives its rows the font of their row size, so the size
    is set on each row's content), 2.5 pt above and below the content so the rows stay 24 pt, 17 pt badges,
    tags 9 pt, section dots 5 pt. A sidebar list draws no row shorter than its row size allows, whatever minimum
    height or insets it is given.
  - Compact: a plain list (no separators, the sidebar's background showing through) with rows as tall as their
    content: at least 20 pt, 2 pt above and below, 13 pt text, icons 15 pt wide at most 13 pt tall (12 pt text was asked before, but the size
    never reached the rows: they drew 13 pt; 13 pt fits 20 pt rows), 15 pt badges, tags 9 pt, section headers at
    least 22 pt (11 pt semibold header text). Its hierarchy is drawn by the app, not by the list: every row is a row
    of the list at the top level, indented 10 pt per level (section header level 0, connection 1, database or folder
    2, object 3, …), with a 10 pt chevron slot (9 pt chevron) 7 pt before its icon's slot; rows start 14 pt from the
    list's edges. A click on a section header (anywhere on it) or on any chevron folds or unfolds it through the model
    (`MainModel.toggle`), as VoiceOver's Expand / Collapse action does. Comfortable and Cosy draw their hierarchy the
    same way (see the outline above): 12.5 pt per level from the connection (the system outline's steps, measured on
    its stills), a 10 pt chevron 7 pt before the icon's slot, a section header's dot where it was and its chevron at the
    trailing end (shown on hover or while closed). A section header is now a row of the list, so it is as tall as the
    other rows (32 pt Comfortable, 24 pt Cosy; the system's section headers were 19 pt): a sidebar list draws no row
    shorter than its row size. Grey icons (folders, closed databases) are
    given the grey itself, which the plain list would tint with the accent colour.
  - Icon slot, at every density (`SidebarDensity.iconWidth`, `iconHeight`, `iconGap`, `chevronGap`;
    `SidebarLabelStyle`, set on every row by `SidebarIndent`; the table of symbols `SidebarSymbol`, drawn by
    `SidebarSymbolIcon`; the same rule as the owner's other app; the owner's rule, 2026-12-14): every row's icon (a
    connection's badge, a database, folder, object or server row's symbol, a spinner) is centred in a slot after the
    chevron slot, and there is as much space from the chevron to the slot as from the slot to the text. Every symbol
    is drawn at one font size, 17 pt Comfortable, 15 pt Cosy, 13 pt Compact (`iconHeight`). The slot is as wide as the
    median of the table's ink widths at that size, to the nearest half point: 17.5 / 15.5 / 13.5 pt (the median is
    the warning triangle's, 1.0225 pt of ink per point of font size); the badge is that wide (and square). The text
    starts 6 pt after the slot (`iconGap`) and the slot 7 pt after the 10 pt chevron slot (`chevronGap`, one more,
    the first letter's own margin: measured on a folder's row, an open chevron's ink ends 7 pt before the folder and
    the text's ink starts 7 pt after it; a closed chevron's ink is narrower, about 9.5 pt before). On one level every row's text starts on the same x. A symbol narrower than the median has
    more space on both sides, the same on each (`sum`, 9.5 pt wide at Comfortable, 4 pt more a side); one that
    would be wider is drawn smaller, exactly as wide as the slot (the table symbol 15 pt instead of 17 at Comfortable,
    `function` 13.5, Roles and the Shell's `</>` 13: none is wider than the median). Each symbol's ink is centred, not its
    image: the image's own margins are not even, so the table holds each symbol's ink measured (SwiftUI's image at
    100 pt rasterised at 4x: ink width, height and its margin on the right, per point). Before this rule each symbol
    was drawn at the size that made its ink one width, against the slot's trailing edge with the text 7 pt after
    it and the chevron 1.5 pt before (3 pt Compact): the chevron nearly touched the icon and the text was far from it.
    A section header's dot is not an icon of the outline: its text is 6 pt after it (and in Compact the dot 7 pt after
    the chevron slot).
    The `SelfTestSidebarDensity` self-test draws, at each density in the sidebar list, rows with every kind of icon
    (badge, folder, cylinder, table, Roles, spinner), with and without a chevron, and checks that their icons are
    centred on one x and their texts start on one x, 6 pt after the slot; it checks that every object kind's symbol
    is in the table; and it rasterises every symbol of the table as a row draws it, at each density, and fails if
    its ink is not the width the table gives at its size (within 0.5 pt), is wider than the slot or not centred in the slot (within 0.75 pt), or the
    badge not the slot's width. A symbol added to the sidebar needs a case in the table (the rows take
    a `SidebarSymbol`). The `sidebar-icons` screenshot view draws one row per icon (or, with
    `NIU_SIDEBAR_ICONS=tree`, a connection's tree) with invented names and no server, at the density of
    `NIU_SCREENSHOT_SIDEBAR_DENSITY`.
  The text is the same at every density in every window state; only sizes differ. In an active key window all three
  draw the label colour (measured: #000000 light). In a window that is not active the system's sidebar list
  (Comfortable, Cosy) draws its labels as vibrant text, which it dims; a plain list cannot, and any foreground style
  set on the sidebar list (even `.primary`) stops that dimming, so Compact alone is given the system's dimmed colours
  while its window is not active: primary #8D8C8C light / #747371 dark, secondary and tertiary #A7A6A6 / #5A5957
  (measured on the sidebar list's own rows; icons, badges and tags keep their colours, as there). Rows
  in a 1400 pt-high list (measured with 40 tables and 6 views open): Comfortable 44, Cosy 58 (+32%), Compact 69
  (+57%). Each density is a new list (a list told a new row size redraws only some rows at it); what is open and what
  is selected live in the model and stay, and the topmost row in full view is scrolled back to the top. The
  `sidebar-density` screenshot view measures and photographs the three, side by side, and compares the text of one
  row at each density (in the pictures' own Display P3 space, converted to sRGB). Real clicks are checked only in a
  run launched in front (`NIU_SIDEBAR_DENSITY_FRONT=1`) while the app really is active: events posted to a window
  that is not key are not acted on, and a process started in the background is usually not given the focus (the
  system took it back within 1–2 s in two of three tries), so otherwise they are reported as not judged.
  Group objects by type (on by default; also View › Group Objects by Type, ticked when on), `sidebarGroupObjects` in
  settings.json: on, a database's objects are in folders (Tables, Views, Functions, Collections, Queues…); off, its
  tables, views, materialized views, system objects and functions (MongoDB: collections and system collections)
  are one list in alphabetical order (`localizedStandardCompare`), each with its own icon and colour,
  and the connection's row (a database's own row when several are open) shows how many there are. Sequences, Enum
  Types, Roles, Replication Slots, Saved Queries and Keys stay rows of their own, and a Redis database's queues stay
  under their Bull row (see Bull and BullMQ queues). Applied at once, at every density;
  the selection, what is open and the search are kept (checked by the `sidebar-objects` screenshot view).
  MongoDB: Document view (Cards, Tree, JSON, Table; default Cards), how a collection tab shows its documents when it opens
  (`mongo.defaultView` in settings.json; an unknown value reads as Cards). Choosing a view in a tab still holds for
  that tab only; tabs already open keep theirs.
- MCP: the local server switch, port (default 7398), "Allow statements that change data" (off by default;
  production-tagged connections are never writable), status, access token (Show, Copy, New Token), address, the
  Claude Code command and the JSON client configuration.
- A page is as tall as its contents while that fits on the screen: at most the screen's visible height minus 120 pt
  (title bar and toolbar tabs), never under 240 pt, and never over 684 pt (`SettingsPageHeight.preferred`), so
  General and Appearance, both longer, keep one window height and switching tabs never resizes it (measuring
  General instead made the window grow with every card added to it). A taller page scrolls vertically inside the
  window, so every setting stays reachable; a shorter one
  (MCP) stays shorter; the tabs stay put. `NIU_SETTINGS_MAX_HEIGHT` (a positive number of points) sets the cap
  instead, for checks and screenshots. The `settings-heights` screenshot view checks it.

## Browsing tables

- A table tab shows the name, its kind and primary key, Save / Discard / Review… while something is unsaved, and at
  the header's trailing end its sections: Data / Structure (and Definition for a view, see View definitions) / Info
  (see Table information), the segmented control on the chrome surface (a track with the selected segment white),
  vertically centred in the header as the routines tab's buttons are. Short of room the title is cut first (it stays
  selectable), then the "Unsaved changes" note goes, then the sections become a pop-up (`ViewThatFits`): no control
  is drawn over another or cut at the edge (`SelfTestHeaderSections`, and the `header-narrow` and
  `header-narrow-unsaved` screenshot views at the window's minimum width with a very long name: at the minimum width
  with Discard, Review… and Save Changes in the header the sections are a pop-up). Only the table tab (tables, views,
  materialized views, SQLite and CSV tables, BigQuery tables) had its sections in the bottom bar; a MongoDB
  collection's were already in its header, and the other section controls (the Structure section's Indexes /
  Triggers…, a Bull job's Data / Options…, a Redis key's panes) belong to a pane, not the tab. The filter bar, when
  shown, sits above the grid. Everything else is one bar under the grid: on Data the filter
  button (it shows or hides the bar, ⌘F; "Filter (n)" with the ticked rows, and while a filter runs it becomes the
  tinted chip "Filtered: 2 conditions (OR)" with the WHERE as tooltip), icon-only + (add row) and − (mark the
  selected rows for deletion) with tooltips and accessibility labels, "Rows a–b of n · t ms", the Columns button (see
  "Columns read"), the page arrows, the page size and the row detail button. The rows text gives way first when the window is narrow.
  On Definition the bar has the definition's buttons (Format, Revert…) at the right, on Info Read again at the right; on Structure nothing (its
  own bar above holds its sections and actions), and the bar stays, empty and as tall as on Data, so the band under
  the tab lines up with the sidebar's footer and the content keeps its height between sections. Export and Import are
  not in the bar: File › Export Rows… (⌥⌘E; the table or the result tab on screen) and File › Import Rows into
  Table…, and Export Rows… / Import Rows… at the end of the grid's context menu.
- Column widths: a column starts wide enough for its name and the first 48 characters of the first 40 rows' values
  (60–420 pt, scaled with the tables' font). A double-click on a header's right edge fits the column to its name and
  every loaded value (their first 160 characters, at most 760 pt scaled), like a spreadsheet. Both widths add the room
  the column's cell marks take from its text, the very insets the cell lays out (`GridCellContent.markRoom`): 18 pt
  for "referenced by" (left), 16 pt for the foreign-key arrow and 14 pt for a value list's chevron (right), so a short
  key such as `4012` with the teal mark is not cut. A table's keys are read after its first page: when the marks
  arrive, a column the person has not sized takes its starting width again with their room. Widths worked out by the
  app are never kept, only a drag or a double-click is (`ColumnWidths`), so a table never stays at an old automatic
  width. `mark-widths` checks every mark and their combinations at sizes 9–24 in three fonts, left and right
  aligned, long names, the keys arriving late and a width set by hand left alone.
  A width set by hand (drag or double-click) is kept by grid and column name (`ColumnWidths`): a table's under its
  connection, database, schema and table, a MongoDB collection's (and its drilled level's) under the connection,
  database and collection, both in `column-widths.json` (the 400 most recently changed grids), so they come back
  after a tab switch, a reload, paging and a restart; a query tab's result (and a MongoDB shell's table) only while
  the app runs; the Structure grids share one set. Other columns are measured as before. `grid-widths` checks the
  double-click with real events, the width kept, the grid made again and the file read again.
- Where a tab was left (in memory only: it ends with the tab, and a disconnect drops every tab). Each tab switch, each
  switch to Structure, Info or Definition and back, and each new font makes the tab's views again; the tab's
  model keeps, and the new views put back:
  - the grid's scroll position both ways, as rows and columns, not points (`GridMemory` in `GridActions.memory`): the
    first row in view and how far into it, and the data column at the left edge and how far into it. A new font
    (other row heights and widths) comes back to the same row and column. Rows past the end after a reload come back
    as the last rows; a left column that is gone (another definition) puts the view at the left edge, the rows kept.
    It is noted at every move of the grid's view (the scroll view's bounds notification) once the grid is in a window
    and has put back what it had; a grid made while its rows are still being read waits for them.
  - the order the columns were dragged to (by name; a column not in it keeps its place). Columns rebuilt in a grid on
    screen (a query run again with other columns) come in the data's order, as before. A table tab's grid keeps it
    instead with the table's filter, across tabs and launches (see "Column order dragged by hand" below).
  - the Row panel's width as last dragged (`rowPanelWidth`), and whether it is open (`showDetail`, as before);
  - the Row panel's scroll position, put back only for the same row (by its identity) and the same search; another
    row or search starts at the top, as before, and a reload (new row identities) too.
  Sorting, filtering and paging change nothing here: they happen with the grid on screen, which keeps its place as
  before. Text typed in a Row panel field or a cell and not committed is dropped on switching (as before); staged
  changes live in the model and are never dropped. Also kept: a query tab's result grids (one place per result) and
  a MongoDB collection's Table view at the documents' level; not kept: a drilled MongoDB level (it has its own way
  back up), the MongoDB shell's table, Redis grids, the Structure grids and the import preview.
  Checked before building it (an off-screen window, `--selftest` harness): no move of the view is reported while a
  grid is taken down or made, and a scroll set before the new grid's first layout stays. `--selftest` checks the
  place after a mode switch, a tab switch and a font change (both ways), the dragged order, the panel's width and
  scroll, fewer rows, a column dropped, staged edits kept, and nothing kept after a disconnect. In that off-screen
  window the Row panel's scroll view comes back from another tab with no height (as it did before this memory) until
  something lays it out again; the check changes the window's width by a point after switching, as a window on screen
  lays itself out anyway.
- Loading: a click on a table or view in the sidebar creates and selects its tab at once, and a panel over the grid
  shows what is being read ("Reading the columns…", then "Reading the rows…"), the seconds so far and Cancel (as in
  MongoDB tabs). The page shows as soon as it arrives; the rows text then says "Rows a–b · counting…" until the
  count comes. Cancel stops waiting at once (the panel goes, a notice says the server may still be working on it,
  and whatever comes back later is dropped); the connection runs one request at a time, so the next one starts after
  the server finishes. Everything is read on the connection's queue: the main thread stays free while the server
  works (checked with a view that sleeps 4 s: no stall of 250 ms). The other way round too: a call to the connection
  (`DBSession.perform`) never waits for the main thread, neither to start nor to finish. The sidebar's busy dot
  (`busy`) is set at once when the window makes the call, and through a main-actor task when a backup, an export or
  an MCP request does; it shows a count kept under a lock, so it ends right whatever order those tasks run in. Calls
  reach the connection's serial queue in the order they were made (nothing is awaited before the work is queued) and
  run one at a time (`--selftest`: 50 calls in order with one at a time, a call from another thread done while the
  main thread is blocked, the dot on during a call and back to 0 after 40 from other threads). A wide result costs main-thread time to draw,
  because NSTableView makes a cell for every column of every row in view: the cells are laid out by hand with no
  constraints and their link marks made only for columns that have them (a 200-column table: about 1.6 s once, was
  16 s), and the grid is not reloaded again after the page unless the foreign-key marks changed.
- Rows per page: 300 by default; the menu offers 100, 300, 500, 1000, 5000, and Custom… (`PageSizeMenu`): a popover
  with Rows per page (a whole number, 1 to 100 000) and Offset (rows skipped before the page, 0 or more), Apply
  (Return) and Cancel (Esc); a size not among the presets is listed, ticked, above Custom… and shown on the button.
  The page asks for exactly that: LIMIT n OFFSET m (PostgreSQL, MySQL, MariaDB, SQLite, CSV, BigQuery), OFFSET m ROWS
  FETCH NEXT n ROWS ONLY (SQL Server), `skip`/`limit` in MongoDB's `find`. Nothing is read before the page; after it
  is shown come, as for every page, the foreign keys (first page of a tab only) and the count (SQL `COUNT(*)`,
  MongoDB the estimated or filtered count), which never hold the rows back. The arrows go on from the offset by the
  page size (next = offset + size); the range reads "Rows m+1–m+n of N". While rows are skipped the bar shows
  "Offset m ✕": a click on it starts again from the first row, keeping the size. A preset size, a new filter, a new
  sort or Clear starts from the first row too; the size and offset are the tab's own, like the presets (not kept
  across launches). Applies to SQL and BigQuery tables and MongoDB collections; Bull queues keep their own pager.
- Columns read (the bottom bar's Columns button, before the page arrows; `GridColumnsPopover`, `GridColumns`): a
  popover with a search field ("Search columns", matched as the filter's Column list matches), the column order
  (Table / A–Z, the same control as there) and a checkbox per column (its type dim at the right, a key on the
  primary key's), in that order; below, one checkbox for all (`Toggle(sources:)`, the system's mixed state: ticked
  when every column shows, empty when only the columns needed to find a row do, a dash between; a click shows all, or
  from all leaves out all it may), "n of N" and Apply (Return). The tab strip's SQL and Global SQL buttons are drawn
  as keys (`keyLook`: the push buttons' fill and edge), so they read as enabled beside them. Nothing changes until
  Apply; closing the popover drops the draft. Apply reads the page again (asking first about unsaved changes, as a
  new page size does) with a SELECT that lists the chosen columns in the chosen order instead of `*`
  (`SQLDialect.selectPage(columns:)`, every SQL engine and BigQuery, each quoting as it quotes; MongoDB collections
  and Redis keys have their own views and no Columns button). Nothing left out in table order reads `SELECT *` as
  before. While columns are left out the button shows "12/45" with the filled symbol.
- Sort (the bottom bar's Sort button, before Columns; `GridSortButton`, `GridSortPopover`): while a sort holds (a
  remembered one too) it shows "column ↑" or "↓" with the filled symbol, else just the symbol. Its popover has a
  search field, the direction (↑ ↓; turning it re-sorts the current column that way), the grid's columns the table
  can be sorted by (`TableTabModel.sortableColumns`, the current one ticked; a click sorts and closes), a line saying
  how many can't be sorted or are left out of the grid, and Default Order (`clearSort`). What can't be sorted
  (`unsortable`): on a GraphQL API what its sortKey has no value for (or descending without `reverse`); on SQL a
  column whose type has no order (`TableTabModel.sortable(type:dialect:)`: PostgreSQL json, xml and geometric types;
  SQL Server text, ntext, image, xml, geography, geometry; BigQuery ARRAY, STRUCT/RECORD, JSON, GEOGRAPHY). Those
  columns are marked in the header too (`GridData.unsortable`: tooltip, Sort items of the title's menu disabled, a
  click shows why and keeps the rows).
  - Always read: the columns edits and deletes find a row by (`TableTabModel.whereFor`): the primary key, and every
    column of a table without one. They stay ticked and cannot be unticked (tooltip says why); a table without a
    primary key can only change the order (the popover says so). A view is read-only in the tab: any column can be
    left out, but at least one stays. So an UPDATE or DELETE never targets its row by fewer columns than before.
  - A new row inserts only the cells typed (as before): a column not read takes its default, never NULL.
  - A sort on a column left out is dropped (no header would show or undo it; the key orders again). A filter on a
    column left out still applies (it is a WHERE); "Any column" searches every column of the table, those not read
    too. The count and paging are unchanged. Foreign-key arrows and "referenced by" marks show on the columns read.
  - The Row panel and Copy as SQL INSERT have the columns read only (the others were not fetched). Export reads its
    own rows: its sheet offers every column, those not read start unticked.
  - The Row panel in its Table order lists the fields as the grid has its columns, an order dragged there included
    (`RowDetail.ordered`); in A–Z it goes by name whatever the grid does.
  - With A–Z the grid's columns come by name. An order dragged in the grid (below) goes over the order chosen here:
    it stays when Apply only changes the columns shown (a column shown again comes back where it was), and gives way
    when Apply changes the order (Table ↔ A–Z), which can be dragged again afterwards.
  - Kept per table of a connection (connection, database, schema, table: the column widths' key) in
    `grid-columns.json` in the app's folder (or `--profile`'s), the columns left out rather than those chosen: a
    column added to the table later is shown; a remembered one the table no longer has is ignored and dropped at the
    next Apply. Every column in table order forgets the table. At most 400 tables, the least recently changed first.
  - The order: a table's own, kept with its columns once chosen in the popover, or else the default in Settings ›
    Appearance › Column order › Table grid (`TableSettings.gridColumnOrder`, Table order at first). The popover opens
    on the order the table has; Apply keeps an order of the table's own only when it differs from the default (the
    default chosen there leaves the table following the default, whatever it becomes). A new default applies to a
    table without its own at its next page read.
  - Three places choose a column order, each its own: the filter's Column list and the Row panel (app settings), and
    the grid (per table, over a default). All three are also in Settings › Appearance › Column order (Table order /
    Alphabetical; `ColumnOrderSettingsCard`): the first two are the very settings the in-place controls change, and
    `TablePrefs.value` is observed, so a change on either side shows on the other at once.
- Column order dragged by hand (a table tab's grid; `GridColumns.arranged`, `TableTabModel.columnsMoved`): a column
  title is dragged left or right in the header, as in every grid. The row numbers stay first: their title does not
  drag and no column drops before it (every grid). The move is the grid's only: the page's SELECT, the data's column
  indexes, the Row panel (its Table / A–Z setting, as before), Copy and Export keep the table's own order (the
  Columns popover's Table or A–Z, or the Settings default); sorting by a title, resizing (widths are kept by name),
  the titles' menu, the selection and the link and value-list marks' room are unchanged by it.
  - Kept per table of a connection with the filter and the sort, in the same entry of `table-filters.json`
    (`TableFilterState.columnOrder`): in memory at once, on disk 0.5 s after the last change and when the app quits;
    read back at the first load, with the sort (after the columns and the column choice, before the first page, which
    is still one query), so a new tab of the table (same session, another window, after a launch) shows its columns in
    that order. An entry written before (no order) reads as the table's own order.
  - What is kept is every column of the table by name, as the grid shows them after the drag, with those the Columns
    popover leaves out after the column they followed in the order kept before (so one shown again comes back where it
    was). Dragged back to the table's own order, nothing is kept (and an entry with no rows, no sort and no order
    leaves the file).
  - Read back: a name the table no longer has is dropped (and the entry written again without it); a column added to
    the table since comes right after the column before it in the table's own order, wherever that one was dragged
    (first when it is the first); a column left out is skipped.
  - Back to the table's order: the last item of a column title's menu, Reset Column Order (dimmed while the columns
    are in the table's own order, its tooltip saying so) puts the columns back and forgets the order. Choosing another
    order (Table ↔ A–Z) in the Columns popover does too; a new default in Settings does not (the dragged order stays).
  - A tab opened by a link keeps the remembered order; a drag there is kept alone (as a sort is). Query tabs' result
    grids and MongoDB's Table view keep a dragged order only while the tab is open (`GridMemory`, above), as before.
  - `--selftest` (`SelfTestColumnOrder`): the entry read back with and without the order (an older file too, and an
    order that does not read), the merge rule (a column gone, a new one, a subset, what a drag keeps), and a table tab
    hosted in a window with its real grid: a column moved as a drag reports it (`moveColumn`, the column-moved
    notification), kept and written; the row numbers held first; selection, header sort, resize and the link column's
    width unchanged; the tab closed and opened again, and after the file is read again, one page query each; a column
    added and one dropped; a subset and back; A–Z chosen; Reset Column Order through the title's menu. Not checked
    there: a real mouse drag in the header. `--screenshot-view column-order` shows the demo's orders with two columns
    moved, the tab closed and opened again, and the title's menu drawn open on Reset Column Order.
- Order: without a sort the rows come by the primary key (`ORDER BY` its columns, ascending, or as Settings say), so
  pages do not overlap or skip rows; a sort by a column (a click on its title, or its title's menu: Sort Ascending,
  Sort Descending, Clear Sort) is followed by the key's other columns as tie-breaker. The sort is one column; the
  header shows its arrow, a remembered sort included. It is kept per table with the filter (below): a new tab of the
  table reads its first page in that order (one query) and the Settings default applies only when none is kept. A
  kept sort on a column the table no longer has, or that the Columns popover leaves out, is dropped without a word
  and forgotten (as hiding the sorted column drops the sort); Clear Sort forgets it; a tab opened by a link keeps it. A view, or a table
  without a primary key, has no ORDER BY unless sorted (the server's order, which may change between pages). Every
  SQL engine (PostgreSQL, MySQL, MariaDB, SQL Server, SQLite, CSV, BigQuery when the table reports a key).
  The default (`TableSettings.defaultSort`: primary key ascending, descending, or none) is set in Settings › Rows ›
  Default sort and in the filter bar's gear menu (the same setting; the menu also reloads the tab). MongoDB follows it
  too: a find whose Sort field is empty asks for `{ _id: -1 }` when the setting is descending
  (`MongoCollectionModel.defaultSort`, also what Copy All and Export read) and sends no sort otherwise, since a
  collection's own order is already the order of insertion and a sort could take the planner off a filter's index.
- While a MongoDB find, pipeline or shell command runs, the card over the result (`RunningOverlay`) shows the time so
  far and, under it, what has arrived from the server since the request started (from 1 KB), every second: nothing
  arriving is a slow server, a growing size is a large answer. The count is the driver's (`MongoDriver.received`, a
  `ByteCounter` every socket of the driver adds what it reads to; read from the main thread under a lock). SQL tabs
  have no such card.
- A tab's context menu ends with Horizontal Tabs / Vertical Tabs, the same setting as Settings › Appearance › Tabs.
- Filters: a bar of rows under the header. Each row: a tick, a column picker (the columns, "Any column" and "Raw
  SQL"), an operator, a value (two for BETWEEN), its own Apply, − and +. Operators: =, <>, <, >, <=, >=, IN, NOT IN,
  BETWEEN, NOT BETWEEN, LIKE, NOT LIKE, ILIKE (PostgreSQL only), Contains, Not contains, Has prefix, Has suffix,
  IS NULL, IS NOT NULL, Is empty, Is not empty. IN takes `a, b, 'c, d'` (quotes keep commas). Contains and the
  prefix/suffix operators use ILIKE on PostgreSQL and LIKE elsewhere (case follows the column's collation there), with
  `%` and `_` in the value escaped. `<>` and Not contains do not match NULL (SQL's rule). "Any column" tries every
  column whose type can take the value (text is not compared with a number column) and matches when one of them
  does; the negative operators (<>, Not contains, NOT IN, NOT LIKE, NOT BETWEEN, IS NOT NULL, Is not empty) match when
  none of them has the positive form, so they are joined with AND. Raw SQL is used as typed,
  in parentheses; it is the only place text reaches the statement unbound.
- Values are written as literals of the column's type (numbers checked, text quoted and escaped per engine, booleans,
  dates as the engine reads them), never spliced. A value that does not read (`abc` for an integer, an unclosed quote
  in IN) shows a red line under its row and nothing is sent.
- A row's Apply (or Return in its value field) runs that row alone, ticked or not; Apply All (⌘↩) runs the ticked rows
  joined by the bar's single choice, Match all (AND) or Match any (OR). Show All reloads with the plain unfiltered
  SELECT and leaves every filter row as it was (column, operator, value, tick), so Apply or Apply All puts it back; it
  is disabled while no filter runs. Rows are removed only with − or ⇧⌘⌫. Rows also come from the grid: a cell's or a
  column title's Filter by This Value, and a title's Filter… (see "Filtering from the grid"). What
  runs is a snapshot taken at Apply: editing rows afterwards changes nothing until the next Apply. Applying goes back
  to the first page and keeps the sort; the WHERE comes before ORDER BY (the sort, then the primary key) and
  the engine's paging clause.
- Kept between launches, per table of a connection (`TableFilterMemory`; the key of the column widths: connection,
  database, schema, table): the rows (column, Any column or Raw SQL; operator; values; tick), Match all / Match any,
  whether the bar is shown, and the filter that runs (the rows as applied, alone or with Apply All, and how they
  combined; or none). In `table-filters.json` in the app's folder (or `--profile`'s) and nowhere else: values can be
  private (a customer's e-mail), they reach the server and the connection's query log only as the statements always
  did. Every change is kept in memory at once (a value being typed included), written 0.5 s after the last change and
  when the app quits (as the column widths). Opening the table again (a new tab, another window, after a launch) puts
  the rows, the choice and the bar back and runs the filter that ran: its first page is already filtered (one page
  query). A row whose operator or column kind the app does not know (a later version's), or that does not read, is
  left out alone; a running filter with such a row is not run. A remembered row on a column the table no longer has
  stays in the bar with its red line and is not sent; when it was part of what ran, nothing runs (as Apply All refuses
  a row that does not read) and the page is the whole table. Show All remembers that nothing runs, the rows kept;
  removing every row forgets the filter, and the table once it has no kept sort either (the entry, holding both,
  leaves the file); clearing the sort keeps the rows. The sort shares the entry because it is part of the same page
  query and is saved and read back at the same moments; the column choice (`GridColumnChoices`) stays apart, being
  what the grid shows rather than which rows come. At most 400 tables, the least recently changed
  first. There is no command that forgets every table's filters, nor any other per-table state (widths, columns read):
  the way to forget one table's is to remove its rows. A tab opened by following a link (see Foreign keys) gets the
  remembered rows first and the link's rows merged in as for an open tab (the others unticked, kept); that is not
  remembered: the table keeps what it had before the link until the person changes the filter in that tab (a tick, a
  value, Apply, Show All, the bar…), and from then on the tab's filter, the link's rows included, is what is kept.
  A sort changed in such a tab is kept alone (the filter stays as it was). MongoDB collections (filter, projection,
  sort) and Redis key patterns are not remembered.
- Keys: ⌘F shows or hides the bar (adding a row when there is none; in the SQL editor, the JSON views and other text
  views ⌘F is Find); Esc hides it and keeps the filter; ⌘I adds a row below the focused one; ⇧⌘⌫ removes the focused
  row; ⌘B ticks or unticks it; ⌘↩ is Apply All; Return in a value field applies that row. The bar lists these keys.
- SQL (in the bar) shows the exact SELECT the grid ran, selectable, with Copy; when the ticked rows say something else
  it also shows what Apply All would run.
- The gear menu: default column of a new row (first column, primary key, last used, any column), default operator (=,
  Contains, last used), whether new rows start ticked, the order of the Column list (table order or alphabetical; the
  same setting as the list's own Table / A–Z control),
  and the default sort (primary key ascending, descending, or none). Kept in settings; "last used" is remembered
  while the app runs.
- A tab keeps its rows and its filter while it is open (closing it forgets them). Filter values are never written to
  disk.
- Edits are pending until saved: edited cells yellow, new rows green, rows to delete red; Discard drops this table's.
  Each edited, added or deleted row is one pending change (one statement); editing the same row again updates its
  statement and keeps its place. Save Changes (⌘S) saves every pending change of the connection, all tables at
  once, in the order of Review Changes (next section); Review… opens it.
- UPDATE: the SET names only the columns whose value differs from what was loaded; typing a value back to the loaded
  one (or Revert Value) takes the column out, and a row with no column left is no change at all. A grid cell cut for
  display (over 300 characters, shown with "…"; line breaks shown as "↵ ") is not editable in the grid, only in the
  Row panel, and ending an edit without typing anything never stages the text as shown: before, such a cell could be
  saved cut, or with literal "↵ ".
- An edit lands in the row it was typed for. The Row panel's fields, their value lists and context menus hold the row's
  identity and the column's name, not their positions: rows taken out above it (a new row taken back, deleted rows
  saved) move it and the edit follows; after a reload, another page or a filter every row is new, and an edit made
  for the old rows writes nothing. A grid cell still being edited when the rows are replaced (another page, Reload)
  commits nothing for the same reason. The panel draws nothing for a row or column that has gone while it is being
  redrawn (before, a filter or page with fewer rows could end the app with "Index out of range"); Discard keeps no
  selection past the last row.
- An update or delete targets the primary key when the table has one, otherwise all the row's original values (MySQL
  adds `LIMIT 1`). When such a change touches more than one row, the tab says so.
- Several rows given the same SET (typically the Row panel with several rows selected) in a table whose primary key is
  one column share one statement: `UPDATE t SET c = v WHERE key IN (k1, k2, …)`, at most 500 keys each. It is one
  pending change ("orders · 3 rows"; Revert in Review Changes reverts all its rows) placed where its first row's change
  was. Why not one statement per row: the history and the query log (capped at 5000 entries) stay readable with
  thousands of rows, and one statement still checks itself, since a key matches one row at most: when the server
  changes fewer rows than keys (rows deleted meanwhile) or more, the tab says "An update meant for N rows changed M.".
  MySQL and MariaDB count only rows whose value really changed, so there only "more" is reported. A composite key or
  no key: one statement per row, with the checks above. Rows with different SETs never share a statement.
- The row detail on the right shows every field of the selected row; the ⋯ button of a field opens its value menu
  (below). A search field at its top ("Find a field or value", ⌥⌘F focuses it, Esc or × clears it) keeps the fields
  whose column name or current value contains the text, case and accents ignored; NULL, DEFAULT and the empty string
  are not text and never match; a staged edit matches on its new value. Nothing matching says "No field matches".
  The text stays while the tab is open, across rows. Beside it the field order, Table or A–Z (the control of the
  filter's Column list; `TableSettings.rowPanelColumnOrder`, its own app setting, also Settings › Appearance › Column
  order › Row panel fields; a change anywhere shows at once in every open panel). Display only: what is edited and saved is the same;
  Tab and Shift-Tab follow the order shown.
- Several rows selected: the panel ("N rows selected", "A value typed here is staged for every selected row.") lists
  every column once. A column whose selected rows all hold the same value shows it (NULL and DEFAULT as their badges,
  the empty string with its placeholder); one where they differ is empty with the placeholder "Multiple values".
  Typing a value and Return stages it for every selected row (rows marked for deletion are left out), each row its own
  change in the grid, saved as described above; Return in a "Multiple values" field with nothing typed changes nothing
  (Set Empty String in the ⋯ menu sets the empty string). The ⋯ menu (Set NULL, Set DEFAULT, Set Empty String, Revert
  Value) acts on all of them. Same editing rules as one row (views read-only; a key column editable as in the grid).
  The search keeps working: a column matches by name, or by value when all rows share it. The common value is
  computed only for the fields on screen and stops at the first difference.
- A filter row's column and operator pop-ups are drawn as the push buttons are (their fill and text: 10.1:1 dark,
  13.8:1 light, the fill apart from the bar's background), cut at the end, with the pop-up chevron at the right; the
  system's pop-ups were dark grey on near-black in dark mode and looked disabled. A row left out of Apply All (its
  checkbox off) draws its pop-ups in the disabled buttons' colours and its value field dimmed; it can still be
  changed and applied alone. The shortcut hint is in the secondary text colour (it was tertiary).
- The Column pop-up opens a popover (`ColumnChoiceList`, a `SearchList` as the enum value list is; a menu cannot hold
  a search field), the button drawn as before: a search field, focused ("Search columns"), and beside it the column
  order, Table (the table's order) or A–Z (`localizedStandardCompare`: case ignored, digits as numbers; equal names
  keep the table's order), kept in the settings (`TableSettings.filterColumnOrder`, also the gear menu's Column order
  and Settings › Appearance › Column order › Filter columns list: across tables and launches, per `--profile`; Table
  by default). Below: "Any column" and "Raw SQL" (in that order,
  kept while nothing is typed or while their title contains the text), a divider, the columns in the tables' font,
  cut in the middle with the whole name as tooltip, the type dim at the right and a key on the primary key's (from
  the columns the tab has read; no query of its own). Typing filters (`SearchMatch`, the same as the value lists:
  the text anywhere in the name, case and accents ignored, names starting with it first, then the others, each in the
  chosen order); nothing matching says "No column matches “…”.". The highlight starts on the row's column, goes to
  the first match when the text changes and stays on its column when the order changes; ↑ ↓ move it (stopping at the
  ends), Return or a click chooses and closes, Escape closes without changing. Choosing sets the row's column, as the
  menu did: nothing else follows it (the operator and the values stay; Raw SQL hides the operator as before), and the
  focus goes back where it was. 280 pt wide, the list at most 320 pt tall. The Operator pop-up stays a menu.
- The filter bar's lower row shows the shortcut hint when there is room, drops it when narrow, and at the narrowest
  shows AND / OR and an icon-only SQL button; Show All and Apply All never truncate.
- Special values (grid context menu, for the clicked column of the selected rows, and the field's ⋯ menu): Set NULL
  (nullable columns), Set DEFAULT (the column has a default or is identity / auto-increment / serial / generated),
  Set Empty String (text columns), Pretty-print JSON and Minify JSON (json columns and text holding a JSON object or
  array; one row), Revert Value (an edited cell). They are staged like typing: one pending change per row, undone
  one cell at a time with Revert Value or the whole change in Review Changes.
- NULL is grey italic `NULL`; DEFAULT is purple italic `DEFAULT`; the empty string is an empty cell with a faint
  "empty string" placeholder. Review Changes shows them as `NULL`, `DEFAULT` and `''` in the statements.
- DEFAULT in statements: an UPDATE writes `SET c = DEFAULT` on PostgreSQL, MySQL, MariaDB, SQL Server and BigQuery.
  SQLite (and CSV connections, which are SQLite underneath) have no DEFAULT in UPDATE: Niu writes the column's
  default expression instead (`SET c = (CURRENT_TIMESTAMP)`), and offers Set DEFAULT on a saved row only when the
  column has one. A new row's untouched columns are DEFAULT: the INSERT leaves them out (every engine), so the
  server fills them.
- Structure: columns (name, type, nullable, default, primary key, extra, comment), and below them Indexes, Triggers,
  Auto-increment and Definition (see "Structure"). Read from the server when first shown, then kept: switching tabs,
  Data and back, or a new font (the view is made again) reads nothing. It goes stale (`structureChanged`) on a
  reload the person asks for (⌘R, Reload, rows imported), a save of the tab's changes, a save of staged changes, and
  a statement in a query tab that changes objects (or the sidebar's Reload); it is then read again at once when on
  screen, otherwise when next shown. A read still running when it goes stale stops writing what it reads.
- Enum columns (PostgreSQL enum types, MySQL and MariaDB `ENUM(...)`) and boolean columns (PostgreSQL `boolean`,
  MySQL / MariaDB `tinyint(1)` / `BOOL` / `BOOLEAN`, SQL Server `bit`, SQLite a declared type containing BOOL;
  `BoolColumn`) have a value list (`ValueChoices`): in an editable grid their cells show a small ⌃⌄ chevron at the
  right (the column keeps 14 pt for it) and are not typed into in place. A click on the chevron, a double-click,
  Return or ⌥↓ on the focused cell opens the list:
  - enum: a popover with a filter field (typing narrows the list, prefix matches first, case and accents ignored;
    ↑ ↓ Return Escape), the labels in the type's order, NULL (nullable columns), DEFAULT (a column with a default,
    as Set DEFAULT allows it) and "Manage values…": PostgreSQL opens Enum Types with the column's type selected and
    the list filtered to it (the filter field above the types shows its name; clearing it lists them all; the
    selection is scrolled to), also when Enum Types is already open (types of the current schema), MySQL / MariaDB the Structure view with the column's Edit ENUM Values… sheet.
    The current value has a tick. MySQL `SET` columns keep free text (several values at once do not fit a list).
  - boolean: cells read TRUE / FALSE (what the server sends: `t` / `f`, `1` / `0`; anything else is shown as it is);
    the list is a menu TRUE, FALSE, —, NULL, DEFAULT (NULL and DEFAULT only when valid). An edit writes the engine's
    literal (`t` / `f` on PostgreSQL, so choosing the current value stages nothing; `1` / `0` elsewhere). On a
    focused boolean cell space toggles (NULL becomes TRUE), t / f / n choose TRUE / FALSE / NULL.
  The Row panel shows the same lists: an enum field is a dropdown that opens the filtering list, a boolean field a
  menu; with several rows selected the choice is staged for each. The cell's value menu keeps "Set “label”"; the
  filter row's value field has a menu of the labels (IN and NOT IN append ", label"). `values-pg-keys` drives the
  keys and the list with real events. An edit in place no longer loses the grid's selection: reloadData dropped it
  without telling the delegate, so the next key went nowhere; the grid now puts it back.
- Row panel, JSON and long text: a field of a JSON / JSONB column, holding a JSON document, over 120 characters or
  with a line break is the code editor instead of a one-line field. JSON is coloured with the value palette (keys,
  strings, numbers, booleans, null, as in the Tree and JSON views; `JSONHighlight`, a lenient scan that colours even
  invalid JSON and changes nothing). Format (pretty-print, two spaces) and Compact (no spaces) re-space valid JSON
  without parsing values (`JSONFormat`) and stage it; invalid JSON is shown as it is with "Not valid JSON: shown as
  it is", and both buttons are off. The value is staged when the field loses the focus, or with ⌘↩. A grip at the
  bottom edge drags the field taller (up to the height of its content) or shorter (46 pt at least); it starts at its
  content's height, up to 150 pt, and a dragged height is kept per table and column (`ColumnWidths`, key
  `rowpanel|…`). The JSON editors of Redis and the queues use the same palette.
- Grid context menu: Go to Referenced Row and Referenced By (next section; one row selected), Copy, Copy All Column
  Values, Copy Rows as CSV / JSON / INSERT, Filter by This Value (below), the special values above, Delete Row. Copy All Column Values (every grid:
  tables, query results, BigQuery, the Mongo Table view; not on the row-number column) copies the right-clicked
  column's values, one per line, for every row the grid holds (the loaded page, in display order; other pages are not
  fetched), when one row is selected; no header line, NULL as `NULL`, the same text as Copy (a value cut for display,
  such as a Mongo cell past the display cap, is copied as shown). With several rows selected the item is Copy Column
  Values instead and copies that column of the selected rows only (the owner's rule, 2026-12-14). A right-click on a
  row outside the selection first selects that row alone, so the menu is about the row under the pointer; inside the
  selection it keeps it (before, the menu acted on the clicked row while another stayed selected).
- Filtering from the grid (table and view tabs of every SQL engine, CSV and BigQuery; MongoDB has its own Filter by
  This Value, which adds `'path': value` to the find's filter as typed, before its closing brace, a field already
  there taking the new value and a filter that doesn't parse being replaced (`MongoCollectionModel.addingCondition`);
  Redis none): a cell's menu has Filter by This Value, in a group of its own after the copy items. It
  puts one row in the filter bar as a followed link does (`ForeignKeyCatalog.merge`: a row that already says the same
  is reused, every other row is unticked and kept, none removed), shows the bar and runs Apply All, so only that row
  runs; it asks first about unsaved changes, and is remembered as any change of the filter. The row: `=` the cell's
  value as stored (not as drawn); IS NULL for NULL; a boolean as `true` / `false` where the filter reads booleans
  (PostgreSQL, SQL Server's bit, BigQuery) and as its stored 0 / 1 where the filter takes it as a number (SQLite's
  BOOL, MySQL's tinyint(1)). Inside a selection of several rows it reads Filter by These Values: `=` when they hold
  one value, IN their distinct values otherwise (in the bar's list form: a value with a comma, a leading quote,
  spaces around it, or empty, is quoted with its quotes doubled). A NULL among other values is left out and the
  item's tooltip says so: adding IS NULL would need Match any, and Match all / Match any is the bar's one choice,
  kept with the person's rows. The item is shown dimmed, its tooltip saying why, when the value is not saved yet (an
  edited cell, a new row), is longer than a cell shows (300 characters), or the filter cannot compare it with `=`
  (what Apply would refuse: bytes not written in hex, BigQuery arrays and structs). A column title's menu has
  Filter… (a ticked row for that column added at the end, the other rows as they were, the bar shown and the focus in
  its value; nothing runs until Apply), Filter by This Value / These Values for the selected rows when there are any,
  then Sort Ascending, Sort Descending and Clear Sort. `value-filter` checks all of it through a real tab and its
  grid.
- Column titles are bold (11 pt, the header's own text colour, cut at the end); a column's automatic width measures
  its title in that bold font (`GridMetrics.headerFont`).
- Scrolling: the grid tells SwiftUI it takes the size it is offered (`DataGrid.sizeThatFits`), so the hosting view
  never asks the table for its fitting size; without it, every layout pass while rows scrolled in filled the Auto
  Layout engine with every cell of every row (about 80 ms per 3-row step in a 60-column, 500-row grid; about 27 ms
  after). The `grid-scroll` screenshot view measures it: 61 invented columns × 500 rows, horizontal steps of 60 pt
  and vertical steps of 3 rows, there and back, printing median, p95, max and steps over 16.7 ms, and PASS / FAIL
  against the targets: a median step within 4 ms, no step but the first over 16.7 ms, every cell in view present
  after each step (no column or row drawn late).
- What a step costs, and why it is cheap now (27 ms → 1.4 ms a vertical step in that scene; on a real 30-column table
  14.7 → 1.1–1.5 ms, on a real 71-column one 33.8 ms, p95 218 ms → 2.4 ms, p95 2.6 ms):
  - rows are reusable views (`GridRowView`, made once and used again as rows scroll in; a new row view per row was
    most of the cost);
  - above 72 columns the row retains layers for the viewport and an extra viewport on each side. Scrolling moves
    this range and creates layers for entering columns only. Row data remains complete for printing and VoiceOver.
    Set `NIU_GRID_COLUMNS=180` in the grid-scroll scene to exercise this path. The probe checks row layers as well
    as live views. Smaller grids keep all their cells rendered.
  - the row shows cells as its own layers. NSTableView makes a cell for
    every column of every row in view, not only the columns in view: with a view per cell, about 3,000 views (plus
    their buttons) for 60 rows of 50 columns, and each vertical step went through all of them several times in AppKit
    (the window's drag-region walk under the full-size title bar, the layer tree, layout, the scroll's hit test; stack
    samples of the on-screen `window-perf` view). Now the grid has about 60 views. A cell has a view of its own
    (`GridCell`) only while it needs a control: under the pointer when it shows a mark (its buttons, their tooltips),
    or being edited (its text field); the row then leaves that cell to it. A click on a mark the row shows (no view
    there yet) gives the cell its view and clicks the button. VoiceOver gets the row's cells as cell elements with
    their values and the marks as buttons that do what a click does;
  - the row draws nothing on screen: its background (the alternating colours, the selection) is its layer's colour and
    the lines between columns a shape layer, so a horizontal scroll never has a row draw again (a drawn row as wide as
    50 columns was drawn again tile by tile: on screen, a third of the frames of a horizontal scroll were late). The
    table's own grid lines stay off (it sorted their views on every layout);
  - a cell's text is a Core Animation text layer (one line, cut with an ellipsis, in the field's place and font, its
    colours resolved in the row's appearance), set when the row is filled and changed only when the text, the column's
    width or place, the appearance or the screen's scale change; the marks are the symbol images (made once for the
    app) as masks over the marks' colours. Every column's text is rendered, in view or not: rendering only the columns
    near the view (tried) moved the work into the horizontal scroll, one text per row in one frame for each column
    coming into view. Into a context of its own (`cacheDisplay`, printing) the row draws the same cells. When the
    cells drew their text as views, AppKit drew every cell of the table again on each step of a horizontal scroll,
    those out of view too (about 1,600 cells a 60 pt step in a 50-column table; turns p95 50 ms, over 1.5 s in a
    250-column one), and a fast horizontal scroll could show frames with the enum chevrons and foreign-key buttons but
    no text. A text field is put in a cell only while it is edited (`GridCell.beginEditing`). A value is never measured or laid out beyond its
    first 300 characters (`grid_cell_display_cap`); a long one is cut without counting it whole, and before it is
    drawn it is cut again to what the cell's width can show (no glyph is narrower than 0.15 em), marked with "…".
  - the `table-perf` screenshot view (needs the PostgreSQL test server) makes two invented tables and drops them at
    exit: 50 columns (7 enum, 7 foreign-key, varchar, numeric, timestamptz, boolean; the right half mostly NULL),
    12,000 rows at 300 a page, referenced by 4 others; and 250 mixed columns (long text, JSONB of about 1.5 KB,
    arrays, NULL-heavy, numerics, timestamps) at 1,000 a page. It prints step and whole run-loop turn times for
    horizontal and vertical steps and for scroll-wheel flings, the cells in view without their text at the end of a
    turn, selecting a row with the Row panel open, scrolling the panel, and vertical steps with the panel open and
    closed (with how often the panel's views were evaluated meanwhile). `NIU_TABLE_PERF=erp` adds a third: an ERP
    record as an API returns it, 300 columns (dates, long text, booleans, decimals, codes; a foreign key on every other
    one) and 500 rows on one page. `NIU_TABLE_PERF_SAMPLE=1` or `v` repeats the horizontal or vertical steps for about
    8 s, `NIU_TABLE_PERF_SELECTS` the row selections, so that `sample` can be taken meanwhile.
  - a row view makes a cell's content (`GridCellContent`) when it first shows or draws it (`GridRowView.cell(_:)`),
    not all of the row's cells when it is filled: a row of a wide result shows a few dozen of its hundreds of cells,
    and making them all was most of a vertical step (300 columns: 9.8 ms a 3-row step, 3.3 ms made as needed).
  - the tab header's controls (`TabHeader`'s trailing views, a table tab's sections in a `ViewThatFits`) are an
    overlay, and the title leaves them the width they took (measured with `onGeometryChange`). AppKit asks the window's
    hosting view for its minimum size on every layout, a grid scroll step included, and that pass measured each choice
    of the `ViewThatFits`: half of a vertical step in a wide table and a third of a row selection. An overlay is not
    part of its parent's size, so that pass no longer reaches it.
  - the Row panel draws a long text or a JSON value (`TallValueSummary`) with AppKit (`TallValueText`, an
    `NSAttributedString` drawn in a view that takes no clicks, kept in a cache of 400): SwiftUI `Text` resolved every
    colour run of a highlighted JSON value on each selection (40% of selecting a row in the 250-column table).
- The Row panel draws its fields as summaries (`FieldSummary`: SwiftUI text and shapes, no AppKit view) and gives the
  real editor (text field, value list, menus, the code editor) only to a live field (`RowPanelLive`): the one the
  pointer rests on (after 0.08 s, never while the panel scrolls), the one last clicked, focused or reached with Tab,
  one with typed text not staged and one with its value list open. With an editor for every field, each field that
  came into view while the panel scrolled added AppKit views, and the window then went over all of its views for the
  regions it can be dragged by, in the frame (on a 50-column table half the frames were late, some by 100–400 ms).
  A summary is exactly as tall as its editor (self-test, three code-font sizes, ten kinds of value), so a field made
  live does not move the panel. A click on a summary does what it would have done on the editor (focus the text,
  type over NULL or DEFAULT, open the value list); the arrow of a key with one link follows it from the summary.
  A read-only field (a result that can't be edited, a read-only table, Global SQL) gets as its editor its summary's
  text made selectable (`FieldSummary.textBox(selectable:)`), not a disabled text field, which lets nothing be
  selected: its value can be selected and copied (⌘C, the text's menu); same height (self-test).
  Tab and Shift-Tab go from one field with a text to the next, NULL, DEFAULT, value-list and JSON fields skipped;
  Tab in the panel's search goes to the first. VoiceOver reads a summary as a button named by its field, with its
  value (NULL, DEFAULT, empty string, Multiple values). Another row, or another set of rows, leaves no field live;
  a live field takes the new row's value even when it equals the old one, so text typed and not staged never moves
  to another row; the panel starts at the top for each row. Hidden, the panel stays made (`SidePaneSplit.keepsSide`:
  laid out at its width, clipped to nothing, no clicks, hidden from VoiceOver, no live field, its search field
  disabled and ⌥⌘F off) on the rows it had: showing it again makes nothing, and selecting rows while it is hidden
  does no work in it. "Referenced by" shows "…" while a count is read, drawn by SwiftUI: an AppKit spinner added and
  removed at every row made the window go over all of its views for its drag regions twice a click.
- Connections are pinged every 30 s while idle so servers do not drop them. The timer starts with the connect, on the
  connection's own queue; Disconnect stops it even while Connect is still running, and nothing runs on a connection
  after its Disconnect.
- A tab's title and the line under it (`TabHeader`: a table's name and "Table · primary key …", and the same header
  on every other kind of tab) are selectable text: drag or double-click to select, ⌘C copies. Not checked: what is copied
  when the name is cut in the middle for lack of room.

## Foreign keys

- Read for PostgreSQL (`pg_constraint`, column pairs in key order), MySQL and MariaDB
  (`INFORMATION_SCHEMA.KEY_COLUMN_USAGE`), SQL Server (`sys.foreign_keys` / `sys.foreign_key_columns`), SQLite
  (`pragma_foreign_key_list`; a key without columns references the primary key; table names matched without case)
  and BigQuery (the dataset's `INFORMATION_SCHEMA.TABLE_CONSTRAINTS`, `KEY_COLUMN_USAGE` and
  `CONSTRAINT_COLUMN_USAGE`; unenforced keys, only within the project). One catalog query per table gives both
  directions: the table's own keys and those of any table (any schema, any MySQL database) pointing at it. CSV,
  MongoDB and Redis have none. Read after the first page is on screen (before the row count), kept with the tab, read
  again by Reload (⌘R; not by ⌘↩ or a filter); a failure leaves the table without links (the query
  is in the log). SQL Server and BigQuery are not checked against a server (offline tests of the SQL and the mapping).
- The grid: a column of the table's own keys has an arrow (→ in a circle, grey) at the right edge of each
  non-NULL cell; a column other keys point at has the "referenced by" mark (↳, teal) at the left edge of each saved
  row's non-NULL cell. The column keeps room for its mark in every cell, so text never moves. On a selected row both
  keep their colours on a selected row (the selection is a light grey band).
- Click the arrow: one key goes at once; a column in several keys pops up a menu of targets, `schema.table.column` (a composite key: `schema.table.(a, b)`)
  and the constraint name where the engine names it (SQLite does not). Click the mark: one referencing key goes at
  once, several pop up a menu titled "Referenced by". In a menu of several places (the grid's marks, the Row panel's marks, the context menu's Referenced By and Go to Referenced Row submenus) each item is the place, `table.column`, with the constraint's name as the item's second, smaller grey line (`NSMenuItem.subtitle`; nothing where the key has no name), as the Row panel's list shows it. A composite key needs every column non-NULL; any NULL: no arrow.
- Keys: View › Go to Referenced Row (⌘J) and View › Show Referencing Rows (⇧⌘J) act on the selected row's focused
  cell (the column clicked last); when that column has no link, every link of the row is offered as a menu. Disabled
  when the table has no key that way. Context menu on a cell: "Go to Referenced Row" (a submenu when several),
  "Show Referencing Rows in t(c)" or "Referenced By ▸".
- Where it goes: the target table's tab in the same connection, keyed by connection + schema (MySQL: database) +
  table; the one already open is reused and brought to the front (one tab per table, as from the sidebar; there is no
  "open in a new tab"), otherwise a new tab opens. The tab shows only the rows the link finds: one filter row per key
  column, `column = value`, joined with AND and applied. Existing filter rows are never removed: rows that already say
  the same are reused and ticked, every other row is unticked (as Show All leaves them), and a row a previous link
  added is reused for the next one while the person has not changed it (no pile of rows). A link does not change the
  "last used" column or operator. Unsaved changes in the target tab are asked about first, as any filter. The filter
  a link sets is not remembered for the table until the person changes it there (see the filter bar).
- Row panel: a field has the grid's marks for its cell, just left of its value menu (⋯), drawn or live alike and at
  the same place (`FieldLinkMarks`; the value menu is 22 pt wide in both): the teal "referenced by" mark when keys of
  other tables point at the column, then the grey arrow when the column is in one of the table's keys. As in the grid:
  none for a NULL, no "referenced by" on a new row; one place to go: a click goes; several: the grid's menu (incoming
  ones under "Referenced by"). Tooltip and accessibility label are the grid's ("Go to the referenced row (⌘J)",
  "Rows that reference this one (⇧⌘J)"), the tooltip with the place on a second line when there is one. With several
  rows selected no field has marks (the grid offers no link for several rows either). Below the fields, "Referenced by" lists each key pointing
  at the row (`table.column`, constraint name) with how many rows it finds, and opens them on click. Counts are read
  250 ms after the row is shown, one key at a time on the connection's queue (`SELECT COUNT(*)` of at most 1001 rows:
  "1000+"), so moving through rows sends nothing; showing another row stops the rest. BigQuery: no counts (every
  query there is billed). A count that fails shows "—" with the message as tooltip.
- `TableTabModel.database` records the database the tab belongs to; a link from another database (not possible while
  switching database closes table tabs) is refused with a message instead of opening the wrong table.

## Reviewing and saving changes

- Review Changes (⇧⌘S, the "N unsaved" chip, Review… in a table) is a sheet listing every pending change of the
  connection in the order it will run: number, table, statement. Drag to reorder, or select a row and Move Up / Move
  Down (the arrows in the footer, ⌥↑ ⌥↓, or the row's context menu), one place at a time (the first can't go up, the
  last can't go down); the arrow on a row (or its context menu) discards that change and its cells show their
  original values again; Copy Statement; Discard All… (asks); Close; Apply (Return). The footer counts "1 statement",
  "N statements". A statement for several rows ("orders · 3 rows") is one entry: its arrow reverts every row in it.
- The order: changes moved by hand keep the order given; changes made later go after them, in the order they were
  made. A change keeps its identity while it exists, so editing it again does not move it. The order is forgotten
  after a successful save, a switch of database or Discard All.
- Saving runs on the connection's queue in one go. PostgreSQL, MySQL, MariaDB, SQL Server, SQLite and CSV: inside one
  transaction (`BEGIN` / `START TRANSACTION` / `BEGIN TRANSACTION`); the first error rolls it all back, nothing is
  saved, every change stays in its grid, and the message names the failing statement ("Statement 3 of 5 failed
  (orders): …"); in the sheet that row is marked red. While the transaction is open a dropped connection is not
  reopened silently (the next statement fails instead), so nothing runs outside it. MySQL and MariaDB commit by
  themselves before DDL, which table edits never contain. BigQuery has no transaction: statements run one by one, and
  those before a failure stay saved (the sheet says so before Apply, the message after).
- A change that touched more than one row (a table without a primary key) is saved and reported in the table, as
  before.
- Under the statement of a one-row UPDATE the sheet lists the fields it changes, before and after, at most 8 (then
  "and N more"), with the characters that changed highlighted (`TextDiff`, below): removed text on a red background,
  added text on a green one.
- MongoDB collections stage their edits too (see MongoDB › Staged edits): one entry per document ("orders · _id
  …18293a03", a document or trash icon) with its `updateOne` or `deleteOne` in shell syntax, the fields under it as for
  SQL, and the badge "saved on its own". Review Changes is available for every backend except Redis.
- `TextDiff` (Core/TextDiff.swift, a pure function): compares by characters (grapheme clusters: a flag, an accented
  letter or a ZWJ emoji sequence is never cut) for the shared start and end, then word by word in the middle (runs of
  letters, digits and `_`; runs of spaces; any other character alone), with a longest-common-subsequence table of at
  most 40,000 cells (a larger middle is one change). Only the characters that changed are emphasised
  (`customer_entity` → `customee_entity` marks `r` → `e`; `order-1041` → `order-1042` marks `1` → `2`): they get a
  strong red or green background, and the unchanged rest of the value keeps a faint tint of its side. The whole value
  is marked instead when that reads better: either side is NULL, DEFAULT or binary-looking (control characters, the
  replacement character, a hex blob of 16+ digits such as `\x…`, `0x…`, `X'…'`), less than half of it is shared
  (`'shipped'` → `'paid'`), or the change is scattered (more than 3 changed runs with under 80% shared).
  Values longer than 160 characters are cut around the change, keeping 24 characters on each side, the cuts shown as
  "…"; line breaks and tabs show as ↵ and ⇥.
- `PendingChange` (statement, label, how to revert, what to do when saved) is the general unit. Besides the table
  grids, `StagedChanges` (one per connection, kept while tabs close) holds the statements prepared by the Roles /
  Users tab, the slots tab and Drop… of a function: one per thing changed (changing it again replaces the statement
  in place; setting it back to the server's value takes it out), each with a scope: `database` (privileges on the
  current database and its schemas, dropping its functions) or `server` (roles, accounts, memberships, slots).
- Each row shows the icon of what it changes and its label. A change with a password shows `'********'` instead
  (and a key mark); the real statement exists only in memory. Copy Statement copies the masked text; Copy Statement
  with Password, only in the context menu of such a row, copies the real one. When a save fails, the passwords are
  taken out of the server's message before it is shown.
- Statements that cannot be inside a transaction are marked "commits at once": MySQL and MariaDB account statements
  (CREATE / ALTER / RENAME / DROP USER, GRANT, REVOKE, SET PASSWORD) and DROP of a routine commit by themselves, and
  `pg_drop_replication_slot` is not undone by a rollback (checked on PostgreSQL 18). When the list has one, the whole
  save runs one by one, without BEGIN: what ran before a failure stays applied and leaves the list, and the sheet
  says so before Apply. Otherwise the transaction rules above apply (PostgreSQL role, grant and DROP FUNCTION
  statements are transactional).
- After a save that kept staged changes the sidebar, the completion catalog and the open Roles and slots tabs read
  the server again; a function tab whose function is gone closes. Table tabs' structure goes stale (read again at
  once when on screen, else when next shown) and their enum labels are re-read, and the Sequences and Enum Types tabs
  re-read the schema.
- Runs first: a change marked `runsFirst` (today only PostgreSQL `ALTER TYPE … ADD VALUE`) is listed at the top of
  Review Changes with the badge "runs first, outside the transaction", and runs before BEGIN, on its own and committed
  at once; the rest then runs as above. A new enum value has to be committed before a statement can use it: PostgreSQL
  accepts ADD VALUE inside a transaction but refuses to use the value there ("unsafe use of new value", observed on
  the test server). If a later statement fails, the message says the "runs first" statements stay done.

## Exporting rows

- Export Rows…: File › Export Rows… (⌥⌘E) for the table or the result tab on screen, the end of the grid's context
  menu (tables and query results), and the export button of a query tab's bottom bar when the result has columns.
- Rows: in a table, the current filter in the grid's order (re-run, not the page on screen) or the whole table by
  primary key, each with its count. A query result is run again when the query tab ran one statement that Niu
  reads as read-only (`SQLReadOnly`, the check the MCP server's read-only tools use); otherwise the rows on screen are written as
  they are, and the sheet says so.
- Columns: all by default; tick, untick, reorder (arrows or drag); All / None. The sheet shows the query that will
  run (Copy) and the file name; the format picks the extension.
- CSV: delimiter (comma, semicolon, tab, |), quotes when needed or always, NULL as an empty cell or the word NULL (then
  a value that is the text NULL is quoted), LF or CRLF, decimal point or comma (only decimal and floating-point
  columns), header row, line breaks inside values to spaces, optional UTF-8 BOM. A value is quoted when it holds the
  delimiter, a quote, CR or LF, when it is the empty string (`""`, so it differs from NULL's empty cell) and when it is
  the text NULL (so an import that reads unquoted NULL as NULL keeps it).
- "Protect against formulas" (on by default, CSV and TSV, tables and MongoDB exports): a text cell or column name
  starting with `=`, `+`, `-`, `@`, a tab or a CR gets a `'` in front, so a spreadsheet shows it instead of running it
  (`=HYPERLINK(…)`, `=cmd|…`). Numbers stay as they are: an optional sign, digits with one `.` or `,`, an optional
  exponent (`-5`, `+3.2`, `-1,5`, `-2.5E-3`); decimal and floating-point columns are never touched. Turn it off for a
  file meant to be read back by a program.
- JSON: one array of objects, or NDJSON (one object per line, `.ndjson`). Numbers and booleans are JSON numbers and
  booleans, NULL is null, everything else (json columns included) is a string. A repeated column name gets `_2`.
- SQL INSERT: one INSERT per batch (500 rows, editable; at most 1000 on SQL Server), into an editable table name (a
  dotted name is quoted part by part; a name with quotes is used as typed), with the literals backups write.
- Streaming: PostgreSQL and MySQL/MariaDB read the rows as they come (2000 at a time) and the file is flushed every
  1 MB, so memory stays flat; SQL Server, SQLite, CSV and BigQuery drivers read the whole result first, then write.
  SQLite blobs are written as `0x` + hex. The export runs on a session of its own (the grid stays usable), except CSV
  and BigQuery connections, which use the window's.
- The file is written as a hidden `.name.niu-partial` (0644) and renamed over the target only when complete.
  Cancel, an error or a lost connection removes it; a file already at the target stays as it was. Progress shows rows
  (of the count, when known) and bytes.
- Query log: one entry per export (`Export to file: N rows`), not the SELECT batches.

## Importing CSV

- Import Rows…: File › Import Rows into Table… and the end of the table grid's context menu (not views; not on CSV
  connections, whose tables are files).
- The file: encoding (a BOM; else UTF-16 LE/BE when the zero bytes fall on one side; else UTF-8 when the bytes are
  valid UTF-8; else Latin-1, read as Windows-1252), delimiter (`.tsv` is tab; else the one among comma, semicolon,
  tab and | found the same number of times on most of the first ten lines), quote (`'` only when lines and fields
  start with it and never with `"`) and header (a cell of the first row names a table column, or none of them looks
  like a number, date, timestamp or UUID) are guessed from the first 64 KB; each can be changed. "NULL text is NULL" (on): an unquoted NULL cell is NULL. Decimal comma reads `1,5`.
- Preview: the first 20 rows as the import will read them (an empty cell mapped as "empty is NULL" shows NULL).
- Mapping: each CSV column goes to a table column or Skip. Automatic by header: exact name, then case-insensitive,
  then ignoring case, spaces, `_`, `-` and `.`; each table column taken once. Without a header, by position. Per column: "Empty
  is NULL" or "Empty is empty string" (default from the column's nullability; a quoted `""` in a text column is always
  the empty string).
- Modes: Insert; Update by key columns (default the primary key; rows whose key is not in the table are counted as
  not found, never inserted); Upsert: PostgreSQL and SQLite `INSERT … ON CONFLICT (key) DO UPDATE SET c =
  EXCLUDED.c` (DO NOTHING when only the key is mapped), MySQL and MariaDB `INSERT … ON DUPLICATE KEY UPDATE c =
  VALUES(c)`, SQL Server `MERGE … USING (VALUES …)`. BigQuery: Insert only. When no primary key or unique index covers
  exactly the key columns the sheet warns (and says what that engine will do) but does not refuse.
- Conversion: each value is checked against its column's type (integers, decimals, booleans, json…); a value that does
  not read is an error of that row, with its line, column and reason. Dates and times are left to the server.
- Transaction: one transaction for the whole file (the default; any error or Cancel rolls everything back), or "commit
  every N rows (1000) and continue": each chunk commits; a chunk that fails is rolled back and replayed row by row
  without a transaction, so only the failing rows are left out and listed. BigQuery has no transaction: rows go in
  batches, and those before an error stay.
- Dry run (required before Import, and again after any change to the file, settings, mapping or mode): reads the whole
  file, converts every row and asks the server which keys exist, then reports rows read, to insert, to update, not
  found and with errors, without writing. Duplicate keys within the file count as updates in Upsert mode.
- Import: inserts in batches of 200 rows, updates 100 statements at a time; progress and Cancel. The report: inserted,
  updated, not found, errors (the first 100,000 listed), rolled back or not; "Save Error Report…" writes a CSV of line,
  column, value, reason. The grid reloads afterwards.
- On connections tagged Production the sheet shows a red tick naming the connection, table and database ("X is tagged
  Production. I want to import into T of D."); Import is enabled only once it is ticked. Nothing is refused for being
  Production.
- The import (and the dry run) runs on a session of its own with the query log muted; each import then adds one
  entry (`Import file into table (mode): N inserted, N updated[, N failed, N not found, rolled back]`). A dry run adds
  none.

## Query log

- ⇧⌘C (View › Show or Hide Query Log, or the button at the right of the tab row) shows a panel at the bottom of the
  connection's tabs; drag its top edge to resize it (90–900 pt, 220 by default). One log per connection, shared by
  the window and the MCP server, kept while the app runs (also across reconnects) and never written to disk.
- Every statement sent to the server is recorded where the drivers send it (`SQLDriver.execute`, the Redis and
  MongoDB command paths), so nothing reaches a server around it: queries typed by the person, table loads, counts and
  saves, the schema read for completion, keep-alive pings, and MCP tool calls. Each entry: start time, duration,
  database in use, the text, rows returned or affected, or the error (marked red). Origin: the person's (no badge),
  `app` (Niu by itself) or `MCP`. App queries are hidden until "App Queries" is ticked.
- Redis commands are logged one line per round trip (a pipeline up to 200 commands), arguments quoted; MongoDB
  commands as compact JSON (arrays cut at 20 items). Not logged: the connection handshake and authentication of each
  protocol, PostgreSQL's reconnect when switching database (MySQL's switch shows as `USE`), and BigQuery's REST
  calls that list datasets and tables.
- The newest 5000 entries are kept; a statement longer than 10,000 characters is cut. Newest at the bottom; the list
  follows new entries unless a row is selected. Filter matches text, database and error. Copy (⌘C, the button or
  the context menu) copies the selected statements, or all listed ones, each ending in `;`; the context menu also
  opens them in a new query tab. Clear empties it.
- Passwords never reach the log: after `PASSWORD`, `PASSWD`, `…_PASSWORD`, `IDENTIFIED` or `SECRET`, every quoted
  value up to the end of the statement becomes `'********'` (`CREATE/ALTER USER|ROLE … PASSWORD '…'`, `IDENTIFIED BY
  '…'`, `SET PASSWORD … = '…'`, SQL Server `WITH PASSWORD = N'…'`, `OPTIONS (password '…')`, `$$…$$` included), and
  the same values are taken out of the server's error. If such a word sits where the scanner cannot place it, the rest
  of the statement is masked. Redis: the arguments of `AUTH`, `HELLO … AUTH`, `MIGRATE … AUTH/AUTH2`,
  `CONFIG SET requirepass/masterauth`, `ACL SETUSER` password rules. MongoDB: `pwd` fields. Every password statement
  Niu writes itself (below) passes through the same masking; the self-test checks each form.

## Queries

- The query tab's header: Query History (clock, ⌘Y), Saved Queries (bookmark, ⌥⌘Y), Format, Save Query… (⌥⌘S), Run
  All and Run; the first two show or hide the pane described in "Query history and saved queries". The same are in the menus:
  View › Query History, View › Saved Queries, File › Save Query… (enabled for a ready SQL connection).
- ⌘↩ runs the selection or the statement under the cursor; Run All runs every statement. Each statement that
  returns rows gets a result tab; the bottom bar shows rows and time.
  With several statements in the editor and nothing selected, the statement ⌘↩ would run sits on a band (`Theme.
  statementBand`, #EDF2FA light / #2B313A dark) as wide as the text, which follows the cursor; with a selection or a
  single statement there is none. After Format the cursor is left after the formatted text, with nothing selected.
- Format (the header button, or ⌘I in the editor) lays out the selection, else the statement under the cursor; ⇧⌘I
  puts it on one line instead. Reserved keywords are upper-cased; each clause (SELECT, FROM, WHERE, GROUP BY, ORDER
  BY, HAVING, LIMIT, UNION…, WITH, INSERT, UPDATE, SET, VALUES, DELETE, RETURNING) starts a line; the select list,
  SET assignments and VALUES rows go one per line, indented; joins are indented under FROM with their ON on the
  line (its AND / OR a level further); WHERE / HAVING conditions put each top-level AND / OR on its own line (BETWEEN
  … AND stays together); a parenthesis holding a subquery (SELECT, WITH, VALUES) opens a level and closes on its own
  line; CASE puts WHEN / ELSE a level in and END back; CTEs one per line; statements are separated by a blank line.
  Function calls, IN lists, OVER (…) and other parentheses stay on their line.
  What may change is whitespace and the case of reserved words, nothing else: strings (with each engine's escapes,
  E'…', N'…', X'…', BigQuery raw and triple-quoted), dollar-quoted bodies, quoted names ("…", `…` on MySQL, MariaDB,
  BigQuery and SQLite, […] on SQL Server and SQLite), comments (-- always, # on MySQL / MariaDB / BigQuery, nested /*
  */ on PostgreSQL and SQL Server; a MySQL `--` needs a space after it), numbers, parameters ($1, ?, :name, @x, @@x)
  and operators come out character for character; tokens written together stay together except next to ( ) , ;
  or where a clause keyword starts a line. Names keep their case: after a dot, after AS, table names in FROM / JOIN.
  On SQL Server only its reserved words change case (it may compare names case-sensitively); elsewhere also LIMIT,
  OFFSET, OVER, PARTITION, ROWS, FILTER and the like, whose case those engines ignore in names. A line comment still
  ends its line in the one-line form. Before replacing, the result's tokens are compared with the original's
  (`SQLFormatter.sameTokens`): any difference leaves the text alone with a note. The replacement is one edit: one
  Undo (⌘Z) puts the original back, and the new text is selected. Indentation: Settings › Appearance › SQL
  formatting (1–8 spaces, 2 by default, or a tab). ⌘I and ⇧⌘I are the editor's keys (the focus in the editor); in
  table tabs ⌘I stays the filter bar's Add Row, and no menu item uses either. The `format-keys` scene drives the keys
  (Undo through the editor's undo manager); the selftest runs every dialect over a corpus of awkward statements
  (round trip, idempotence, Compact then Format equals Format).
- After a run that succeeded and has a statement starting with CREATE, ALTER, DROP, RENAME or COMMENT ON (comments
  ignored; a cheap keyword check, so a false positive only costs a reload), the sidebar, the database list, the
  completion catalog and the open Roles/Users and slots tabs are read again. Tabs stay open and focus stays in the
  editor.
- Row panel and edits (`QueryResultSource`, `TableTabModel` in query-result mode): each result with rows has the Row
  panel beside its grid, as a table tab has (the bottom bar's sidebar button shows or hides it; shown by default). Its
  fields are editable when the rows are those of one table and the result holds every column of its primary key;
  otherwise they are read-only and the panel's header says why (several tables, no primary key, the key not in the
  result, a row repeated, the table not clear). A column that is not a plain column of that table (an expression, an
  aggregate, the second copy of a column) stays read-only within an editable result, and the header lists it. Where the
  rows come from is what the driver read with them: PostgreSQL's row description (table OID and column number, named
  through `pg_class` / `pg_attribute`), MySQL / MariaDB's column definitions (`schema`, `org_table`, `org_name`, so an
  alias still edits its column) and SQLite's column metadata (the main database only). SQL Server and BigQuery say
  nothing, so the statement is read instead, conservatively (`SelectParse`): one SELECT from one table (SQL Server:
  its schema as the server resolves the name; BigQuery: the tab's dataset), without JOIN, GROUP BY, DISTINCT, UNION,
  WITH, INTO or aggregates, whose `*` and plain columns match the result's columns one for one. The check runs on
  the connection right after the run (the panel says "Checking…" meanwhile). The grid of an editable result is edited
  in place as a table tab's (typing, value lists, Set to NULL / DEFAULT, ⌫ to delete rows; no new rows), its other
  columns staying read-only. An edit is staged as a table tab's: an UPDATE (or DELETE) … WHERE primary key = the value
  read, shown in Review Changes and saved
  with ⌘S or the header's Save Changes with every other change of the window; the header has Discard and Review… too.
  After the save the result keeps its rows with the saved values in place: the query is not run again by itself (it
  may not be a plain SELECT). Running the query again, or moving the tab to another database, with unsaved edits asks
  first; after a move the rows shown are read-only until the query runs again there. Closing the tab asks as a table
  tab does. MongoDB shells are not concerned.
- The statement follows the grid (`QueryRewrite`): a click on a column title writes that column into the statement's
  top-level ORDER BY in the editor (replacing the one there, or added before LIMIT / OFFSET / FETCH / FOR / OPTION or at
  the end; the column by its result name, quoted when needed, or by its position when it has no usable name) and runs
  the query again, asking first about unsaved edits; a run that also holds statements that write is not run again, and
  the sort is refused. A column title dragged elsewhere moves the item in the select list (each item's text as written;
  a lone `*` or `t.*` is written out as the result's column names); the rows are not read again, and the grid keeps
  that order. Only the clause or list changed is rewritten, as one change Undo takes back ("Change Query"); the rest of
  the text stays as written. When the statement can't be found in the editor as it ran (edited since), is not a single
  SELECT, mixes `*` with other items, or uses UNION / INTERSECT / EXCEPT (for a move), nothing is rewritten and the
  tab's note says why; a sort refused this way leaves the rows as they are.

## Query history and saved queries

- Recorded: only SQL the person runs from a query tab (Run, Run All; the text sent, trimmed). Not recorded: table
  loads, saves, MCP calls, the app's own queries (those are in the query log, a different thing). Each entry: the
  text, connection name and id, the database in use (read on the session queue just before the run), the time, the
  duration in ms, the rows (of the last result with columns, else the rows affected) or the error.
- Passwords are masked before anything is kept, on disk and in the panel (`SQLHistoryMask`, a pure function with its
  own tests): after a statement-arming word (`PASSWORD`, `PASSWD`, `SECRET`, `IDENTIFIED`, `PWD`, `…_PWD`, `PWD_…`,
  any word containing PASSWORD / PASSWD / SECRET) the quoted values become `'********'`; `key=value` pairs with such a
  key inside literals and comments (connection strings) and passwords in URLs (`scheme://user:secret@`) are masked;
  when the scanner cannot place the value it cuts the rest of the statement after the word. An error message of such
  a statement has the same values taken out, or is replaced by "(The message is hidden: the statement held a
  password.)" when the statement was cut. Limit: a secret written as a plain value with nothing naming it as one
  (`UPDATE settings SET value = 'x' WHERE key = 'smtp_password'`) is not recognised as the password.
- The newest 2000 entries are kept (the oldest go first). The same statement run again right after itself, on the
  same connection and database, is one entry with its count (×n), time, duration and result updated.
- Settings › General › Keep a query history: off records nothing; what is kept stays until cleared.
- The pane: the clock button in a query tab's header (⌘Y, View › Query History) shows a pane at the right of the
  editor, with History and Saved tabs. History: search (text, connection, database; case and accents ignored), a
  connection filter (this connection, all, each other connection seen), newest first, a warning mark and the error on
  failed runs. Double-click (or Return) inserts into the editor, on a line of its own and ended with `;`, and the editor takes the focus; the selected entry's buttons and the context menu: Insert into
  Editor, Open in New Query Tab, Copy, Save As… (into saved queries), Delete Entry. The trash menu clears this
  connection's history or all of it, after a confirmation that says it cannot be undone and that saved queries stay.
- Saved queries: name, optional group, optional connection (Only for <connection>). Save Query… (⌥⌘S, the button in
  the query tab's header, or the pane's +) saves the selection or the whole editor; it warns when the text looks like
  it holds a password (saved queries are kept as written, unmasked). Names are unique within a group, case ignored
  ("There is already a saved query named “x” in the group “y”."). The Saved pane (⌥⌘Y, View › Saved Queries, the
  bookmark button, the sidebar's Saved Queries row): search (name, group, text), grouped by group, this connection's
  and unbound ones (or every connection's with "Other connections' too"); double-click opens it in a new query tab;
  Insert into Editor, Copy, Rename or Edit… (name, group, binding and text), Duplicate ("name copy", "name copy 2"…),
  Overwrite with Editor Text… (asks), Delete… (asks).

## Structure: triggers, auto-increment, sequences, enum types

Every change here is staged (Review Changes shows the exact SQL); nothing runs until Apply. After Apply the sidebar,
the catalog, the completion and the open structure tabs are read again.

- Triggers (Structure › Triggers): name, timing, events, level (row / statement), enabled, and the definition of the
  selected one. New Trigger…, Edit…, Enable / Disable (PostgreSQL, SQL Server), Drop… (Review Changes), Open in Query
  Tab.
  - PostgreSQL: timing BEFORE / AFTER / INSTEAD OF, any of INSERT / UPDATE [OF columns] / DELETE / TRUNCATE, row or
    statement, WHEN; the function is an existing trigger function of the database (with arguments) or one written in
    the same sheet (`CREATE OR REPLACE FUNCTION … RETURNS trigger LANGUAGE plpgsql`, staged with the trigger). A change
    is saved with `CREATE OR REPLACE TRIGGER` (server 14 or newer; older: DROP and CREATE in the same transaction), a
    new name with `ALTER TRIGGER … RENAME TO`, and a disabled trigger is disabled again after it is replaced.
    Constraint triggers and triggers with transition tables (REFERENCING) are listed but changed only with SQL.
  - MySQL: one event per trigger, BEFORE / AFTER, an inline `BEGIN … END` body; saved as DROP TRIGGER + CREATE TRIGGER
    in one execute, which commit at once: if the CREATE fails the old trigger is gone (the sheet says so; the old
    definition is in the review list). MariaDB: the same, saved with `CREATE OR REPLACE TRIGGER` when the name stays.
    The DEFINER becomes the connected user.
  - SQLite: BEFORE / AFTER / INSTEAD OF, one event, `UPDATE OF`, WHEN and the body; saved as DROP + CREATE in the save's
    transaction.
  - SQL Server: listed (`sys.triggers` with `OBJECTPROPERTY` for the events), enabled, disabled and dropped here
    (`ENABLE / DISABLE TRIGGER … ON …`); creating and changing is left to a query tab, and the section says so.
- Auto-increment (Structure › Auto-increment):
  - MySQL and MariaDB: the column that has AUTO_INCREMENT, the table's next value (`AUTO_INCREMENT=` of SHOW CREATE
    TABLE, which unlike `information_schema` is not cached) and the column's largest value; set the next value
    (`ALTER TABLE … AUTO_INCREMENT = n`); add AUTO_INCREMENT to an integer column or remove it, with `MODIFY COLUMN`
    rebuilt from SHOW CREATE TABLE (type, NOT NULL, comment kept, DEFAULT dropped when adding). These commit at once.
    A next value at or below the largest value is raised by the server silently (observed); the field warns first.
  - PostgreSQL: each integer column with its kind (identity ALWAYS / BY DEFAULT, serial, has a default, none) and its
    sequence (next value, increment). Identity: Add Identity… (SET NOT NULL first when needed, `ADD GENERATED … AS
    IDENTITY (START WITH n)`, n suggested as the largest + 1), switch ALWAYS / BY DEFAULT, change its sequence options
    (`ALTER COLUMN … SET …`, `RESTART WITH`), Drop Identity. Serial: its owned sequence edited with `ALTER SEQUENCE`
    (next value, increment, minimum, maximum, cache, cycle). A column with a default is not offered identity: the
    server refuses it while the default is there (observed).
  - SQLite: whether the table was created with AUTOINCREMENT, and the next value from `sqlite_sequence` (SQLite takes
    the larger of `seq` and the largest rowid, plus one), editable: `UPDATE sqlite_sequence SET seq = n − 1` or, when
    the table has no row there yet, `INSERT`. The keyword cannot be added or removed without rebuilding the table;
    Niu does not rebuild tables and says so.
  - Every next-value field warns, without blocking, when the value is not above the column's current largest value.
- Sequences tab (PostgreSQL, sidebar › Sequences): the schema's sequences with type, next value (`last_value`, plus
  the increment once called), increment, minimum, maximum, cycle and the owning column (or "identity"). New
  Sequence… (`CREATE SEQUENCE … START WITH <next>`; only the options that differ from the server's defaults are
  written), Edit… (`ALTER SEQUENCE` with only what changed; a new next value with `RESTART WITH`, rolled back with
  the save, unlike `setval`; a rename last), Drop… (a sequence a column uses is refused by the server, its message
  shown). An identity column's sequence is changed from its table.
- Enum Types tab (PostgreSQL, sidebar › Enum Types): the schema's enum types, their labels in order and the columns
  that use them. New Type… (`CREATE TYPE … AS ENUM`), Add Value… (at the end, BEFORE or AFTER a label; staged as
  "runs first", above), Rename Value…, Rename Type…, Drop… (`DROP TYPE` without CASCADE: a type in use is refused and
  the server's message, which names the objects, is shown). Values cannot be removed or reordered in PostgreSQL; the
  tab says so. Labels are at most 63 bytes.
- MySQL and MariaDB ENUM columns: Edit ENUM Values… (a column selected in Structure) edits the list, one value per
  line, in order; saved with `MODIFY COLUMN` keeping the rest of the definition. The list's rows are identified by
  their value (an ENUM's values are distinct; a repeat read from the type is shown once), so the selected value stays
  selected when it is dragged or moved with the arrows, and Remove takes out that value. When rows use a value taken out the
  sheet counts them and warns (strict mode refuses the change; otherwise those cells become empty).

## Table information (Info)

A table or view tab has an **Info** mode beside Data and Structure (and Definition); a MongoDB collection's sections
end with **Info** (it replaced Stats); a Redis key has **Value / Info** at the right of its header; a Bull queue
has an ⓘ button in its header that opens its Info in a pop-over. Info is read the first time it is shown, off the
main thread, with a spinner and "Reading the information…" until then; the bar's ↻ (the key header's Reload, the
pop-over each time it opens) reads it again. If it cannot be read at all, the panel says so with the error and Retry.

- **Rows** first, large: the number the catalog keeps, marked "≈" when it is an estimate, with where it comes from
  under it. **Count Exactly** runs `SELECT COUNT(*)` (MongoDB: an aggregate `$count`) only when clicked, never on its
  own; while it runs the panel shows the seconds and **Stop Waiting** (the server may go on counting; the
  connection's next request waits for it, as with a page). The exact number replaces the estimate, with how long it
  took; Reload drops it (it may be old). Where the number is exact already (BigQuery's metadata, a Redis length)
  there is no button. Nothing is ever counted to open the panel.
- Then groups of label / value lines: **Size**, **Structure**, **Storage**, **Activity**. Sizes show as KB/MB/GB with
  the exact bytes in the tooltip; values can be selected and copied.
- Every catalog query or command is separate. One that fails (most often a missing privilege) leaves only its own
  lines as "Not available", with the server's reason in the tooltip; the rest of the panel is still shown.
- Only read-only catalog and statistics calls (a probe run would refuse anything else):
  - PostgreSQL: `pg_class.reltuples` (or `pg_stat_user_tables.n_live_tup` before the first ANALYZE),
    `pg_total_relation_size`, `pg_relation_size`, `pg_indexes_size`, the TOAST size, owner, persistence,
    tablespace, comment, constraints, `pg_get_partkeydef` and the partitions, last (auto)analyze and (auto)vacuum,
    dead rows, sequential and index scans, the database's collation.
  - MySQL / MariaDB: `information_schema.TABLES` (rows as InnoDB samples them, data, index and free size, engine,
    collation, row format, options, next auto-increment, created, updated, checked, comment),
    `TABLE_CONSTRAINTS`, `PARTITIONS`; last analyzed from `mysql.innodb_table_stats` (often not granted: then only
    that line is Not available).
  - SQL Server: rows and sizes from `sys.dm_db_partition_stats` (needs VIEW DATABASE STATE; without it the rows come
    from `sys.partitions` and the sizes are Not available), created, modified, owner, constraints, partition scheme
    and partitions, last statistics update (`STATS_DATE`), the database's collation.
  - SQLite: rows only after ANALYZE (`sqlite_stat1`); sizes per table and its indexes from `dbstat` when SQLite has
    it, else the database file as a whole; foreign keys; WITHOUT ROWID / STRICT.
  - BigQuery: the table's `tables.get` resource, a free metadata call (no query job is ever started for Info, and
    there is no Count Exactly): rows, logical, long-term and physical bytes, the streaming buffer's estimate, columns,
    primary key, foreign keys, time or range partitioning (with expiry), partitions, required partition filter,
    clustering, type, location, collation, labels, description, created, modified, expiry.
  - Every SQL engine: columns, primary key and indexes the way the Structure view reads them.
  - MongoDB: `$collStats` (`collStats` on older servers): documents, total, data, storage, free and index sizes, the
    average document, each index's size, capped with its limits; the type from `listCollections`.
  - Redis key: `TYPE`, `PTTL`, `MEMORY USAGE`, `OBJECT ENCODING`, `OBJECT IDLETIME` and the length command of its
    type (`STRLEN`, `LLEN`, `HLEN`, `SCARD`, `ZCARD`, `XLEN`), in one pipeline; an error reply (managed servers often
    refuse MEMORY or OBJECT) costs only its line.
  - Bull queue: the same for each of the queue's own keys (wait, active, paused, delayed, prioritized,
    waiting-children, completed, failed, stalled, limiter, meta, id, events, repeat…) by name, with no SCAN or KEYS;
    each job's own hash is not included (one key per job).

## View definitions

A view's tab has a mode of its own, Definition, beside Data, Structure and Info: the query of the view in the SQL editor (with
completion, Format ⌘I and one-line ⇧⌘I, as in a query tab), and above it the statement Save puts before the query
(read-only, at most 4 lines shown) with a line saying what Save runs on this engine or why the definition is read-only.
The edited query is a pending change of the tab: the header shows Unsaved changes / Discard / Review… / Save Changes,
⌘S and Review Changes save it with the rest, the tab and the window count it, and closing the tab, closing the database
or quitting asks first. Revert (bottom bar) puts the server's query back; Discard in the header does too. Reload reads
the definition again and keeps an unsaved edit. Open in Query Tab writes the saving statement into a new query tab.

What Save runs, read from the server when the mode is first shown, so that what a plain replace would lose stays:

- PostgreSQL: `CREATE OR REPLACE VIEW <schema.name> WITH (<pg_class.reloptions>) AS <query>`. Owner, grants and
  comments survive CREATE OR REPLACE; the options (`security_barrier`, `check_option`, `security_invoker`) do not
  without the WITH (observed: a plain replace leaves `reloptions` empty), so it carries them. The server accepts new
  columns at the end only: a query that drops, renames or retypes a column is refused, and its error ("cannot drop
  columns from view", "cannot change name of view column …") is shown in the tab. Niu never drops and creates the
  view instead. Materialized views are shown read-only (their query can only change by DROP and CREATE, which loses
  their data, indexes and grants).
- MySQL and MariaDB: `CREATE OR REPLACE <ALGORITHM=… DEFINER=… SQL SECURITY …> VIEW <name> AS <query>`, the clauses
  copied as SHOW CREATE VIEW writes them; the query is SHOW CREATE VIEW's (the server's own rewrite, fully quoted), with
  its `WITH … CHECK OPTION` at the end. Naming a definer other than the connected account needs the server's privilege
  for it (SET_USER_ID / SET_ANY_DEFINER / SUPER); without it the server's error is shown and nothing changes.
- SQL Server: `ALTER VIEW <schema.name> <column list> <WITH options> AS <query>` from `OBJECT_DEFINITION` (comments
  before CREATE kept; `CREATE OR ALTER` read as CREATE). ALTER VIEW keeps the view's permissions. A view with indexes is
  read-only (ALTER VIEW drops them), and so is one whose text the server does not return (encrypted, or not visible to
  the account). Checked offline only: there is no SQL Server test server.
- SQLite (no CREATE OR REPLACE VIEW, no ALTER VIEW): `DROP VIEW`, the view's own CREATE with the new query, `SELECT *
  FROM <view> LIMIT 0`, then each of the view's triggers created again as `sqlite_master` has them (DROP VIEW drops
  them), all in the save's one transaction. The SELECT is there because SQLite accepts a view naming a missing column
  or table and fails only when it is read (observed): with it a broken query fails the save, which rolls back, and the
  view and its triggers stay. Review Changes labels the change "view dropped and created again in one transaction",
  and the Definition mode says so above the editor.
- BigQuery and CSV: the text `ddl(of:)` gives, read-only. MongoDB views open as collections and have no Definition mode.

A whitespace-only difference or a trailing semicolon is no change. A failed save keeps the draft and shows the server's
message in the Definition mode (the window's banner and Review Changes show it too); Revert or a new save clears it.
After a save the definition is read again (the server's normalised text), and so are the view's columns, its rows, its
structure, the sidebar and the completion catalog.

## Completion

- After connecting, switching database and Reload, the tables and views of the current database with their columns
  are read in the background, in one query (PostgreSQL `pg_class`/`pg_attribute`, MySQL and MariaDB
  `information_schema` of `DATABASE()`, SQL Server `sys.objects`/`sys.columns`, SQLite `sqlite_master` +
  `pragma_table_info`; every schema of the current database), plus the schema names. At most 50,000 columns; past
  that the rest is left out. BigQuery: the dataset names and the current dataset's tables, without columns. It runs
  as an app query (in the log); a failure keeps the previous catalog and shows only in the log.
- The SQL editor offers names while typing: a letter, digit, `_` or `.` opens a list when there is something to offer.
  After `schema.`: its tables. After `table.` or `alias.` (aliases from FROM, JOIN, UPDATE, INTO): its columns. After
  FROM, JOIN, INTO, UPDATE, TABLE: tables and views first, then schemas, then keywords. Elsewhere: the columns of the
  statement's tables first (in table order), its aliases, keywords (in the case being typed), other tables, schemas,
  and columns of other tables. Functions and procedures (no system or extension ones; at most 5000, read with the
  catalog) come after the tables once a letter is typed, and after `schema.`. Nothing inside strings and comments,
  except a compared column's values: after `col =`, `col <>`, `col !=`, `col IN (` and `col NOT IN ('a', ` (with or
  without `alias.`), an enum column's labels come first as quoted literals (`'it''s'`), a boolean's TRUE / FALSE
  (1 / 0 on SQL Server), then the usual list; inside the quotes (`status = 'pa`) only the matching labels, replacing
  the whole literal. A date or date-time column offers `today`, `yesterday`, `tomorrow` and `now` there, after `<`, `>`,
  `<=`, `>=` and in BETWEEN, and writes the date as a literal: the day alone, the Mac's local time, or local time with its
  offset, by the column's type (`DateWord`, `SQLDateKind`). The list opens there after a space, without a letter typed. The catalog query reads them with the columns
  (PostgreSQL `pg_enum` and the `bool` type, MySQL / MariaDB `COLUMN_TYPE`, SQL Server `TYPE_NAME`, SQLite the
  declared type). In a query tab, a PostgreSQL error with SQLSTATE 22P02 (invalid_text_representation, read from
  the error's `C` field, whatever the server's language) gets "Valid values of T: a, b, c" appended when an enum
  type's name is one of the message's words outside its quoted parts ("…", «…», “…”: the rejected value is never
  taken for a type), the longest such name winning; the type and its labels come from `pg_type` / `pg_enum` in one
  app query. No match (a 22P02 on an integer, say): nothing is added. Names are quoted as the dialect needs (`"…"`,
  `` `…` ``, `[…]`) when they hold anything but ASCII letters, digits and `_`, start with a digit, are reserved words, or (PostgreSQL)
  have capitals. At most 80 candidates.
- The list is a small window under the word that never takes the focus. ↑ ↓ and page keys move; Return or Tab put
  the highlighted name in place of the word. A name typed in full stays in the list, first and highlighted, when
  longer names contain it (`no` beside `ref_no`): Return or Tab then keep it and only close the list, so a short
  column is never swapped for a longer one; when it is the only name left, the list closes by itself;
  a click does too; Esc closes it; typing on narrows it; a character that cannot be part of a name, ← →, a click
  in the text or a shortcut close it, leaving the text as typed. ⌃Space or F5 opens it by hand. It never inserts
  anything by itself.
- Not NSTextView's own completion list: that list runs its own event loop while open, which holds the main thread
  (query results, the log and every MCP request would wait until it closed), and it inserts the highlighted
  candidate when it closes for most reasons.

- Filter bar and the MongoDB query builder: in a date column the words themselves are a value (`today`, `hoy`, `avui`…,
  typed or from the calendar button) and are read when the filter runs, so a kept filter means that day. In a column of
  another type they are plain text.

## Functions

- A connected PostgreSQL, MySQL or MariaDB connection lists the functions and procedures of the database (and, for
  PostgreSQL and SQL Server, the schema) in use in a Functions folder after Views; aggregates too on PostgreSQL. A row
  shows the name and, in grey, the argument types (PostgreSQL overloads differ only there); its tooltip, the kind,
  signature and result. The sidebar search filters them by name. Drivers that have none (SQLite, CSV, BigQuery)
  show no folder. With Group objects by type off they are in the database's one alphabetical list, and the folder's
  items (Show Functions of Extensions) are in each function's context menu. BigQuery routines are not listed: that
  would take the routines.list call per dataset (read-only), mapped to the same rows.
- PostgreSQL: `pg_proc` of the schema with `pg_get_function_identity_arguments`, `prokind` (11+; before it
  `proisagg` / `proiswindow`). Functions owned by an extension (`pg_depend` deptype `e`) are hidden until "Show
  Functions of Extensions" (context menu of the folder or of a function); system schemas are never listed.
  MySQL / MariaDB: `information_schema.ROUTINES` of `DATABASE()`, parameters from `PARAMETERS`. SQL Server:
  `sys.objects` types FN, IF, TF, P, definition by `OBJECT_DEFINITION` — written to the same interface but not run
  against a server (unverified).
- Opening one shows its definition read-only and highlighted: PostgreSQL `pg_get_functiondef` (an aggregate is
  rebuilt from `pg_aggregate`: SFUNC, STYPE, FINALFUNC, COMBINEFUNC, INITCOND, SORTOP), MySQL / MariaDB
  `SHOW CREATE FUNCTION|PROCEDURE` (MySQL leaves the text out for an account that is neither its definer nor has
  SHOW_ROUTINE: the tab says so). Copy; Open in Query Tab puts a version that replaces it when run with Run All
  (PostgreSQL `CREATE OR REPLACE`, MariaDB `CREATE OR REPLACE`, MySQL `DROP … IF EXISTS` then `CREATE`, which loses
  its grants — a comment in the text says so; SQL Server `CREATE OR ALTER`); Drop… adds `DROP FUNCTION|PROCEDURE|
  AGGREGATE name(arguments)` to Review Changes and opens it.
- Closing a database closes its function tabs, like its table tabs.

## Replication slots (PostgreSQL)

- A "Replication Slots" row appears under a PostgreSQL connection when its role may read
  `pg_catalog.pg_replication_slots` (`has_table_privilege`, checked after connecting). It belongs to the server, not
  to the database in use.
- The tab lists every slot: name, type (and plugin, temporary), database, in use (with the pid), retained WAL,
  `restart_lsn`, `confirmed_flush_lsn`, WAL status (and safe size) and inactive since. The columns read are those the
  server's view has (looked up in `pg_attribute`, so 12 to 18 work: `wal_status` and `safe_wal_size` from 13,
  `inactive_since` and `invalidation_reason` from 17); the footer names those missing.
- Retained WAL is `pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)`; on a standby the current position is
  `pg_last_wal_receive_lsn()` (or the replay position) and the header says so. If that fails, the list is read
  without it and the reason shown. Sizes are binary (1 GiB = 1024³ bytes).
- An inactive slot retaining 1 GiB of WAL or more (`replication_slot_stale_wal`) is flagged: a warning icon and bold
  name, the size in orange, and a banner with how many and how much. The list starts sorted by retained WAL, largest
  first; every column but the LSNs sorts.
- Refresh reads it again. Drop Slot… (also in the context menu) adds `SELECT pg_drop_replication_slot('name')` to
  Review Changes and opens it; it is refused while the slot is in use. It commits at once (see Reviewing and saving
  changes).

## Roles and users

- PostgreSQL connections show "Roles", MySQL and MariaDB "Users", under the tables. One tab per connection: the list
  on the left (filter; predefined `pg_*` roles or the servers' own accounts — `mysql.sys`, `mysql.session`,
  `mysql.infoschema`, `mariadb.sys` @localhost — hidden unless ticked), the selected one on the right. New roles and
  users waiting in Review Changes show in the list, in italics, marked "new"; a role with something waiting shows an
  orange dot. Creating one selects its "new" row, which shows the statement that will run (password masked), that it
  exists only after Apply in Review Changes, Review… and Discard. Once applied, the new role or account is selected.
- The header counts what the list shows: "3 roles", or "3 of 18 roles" when the filter or the hidden predefined
  roles leave some out; MySQL and MariaDB count accounts and roles apart ("2 of 5 accounts · 1 role").
- Nothing runs from the tab: every change becomes a statement in Review Changes, shown there before Apply. A control
  shows the server's value, or the waiting one with its label in orange; setting it back takes the statement out. A
  "Waiting to run" section lists this role's statements (masked) with a button to take each back. While a rename or
  drop of a role waits, nothing else of it can change.
- PostgreSQL reads `pg_roles` (never `pg_authid`) and `pg_auth_members`. Attributes LOGIN, SUPERUSER, CREATEDB,
  CREATEROLE, REPLICATION, BYPASSRLS, INHERIT (ALTER ROLE … WITH), connection limit (empty or -1: none), password
  valid until (empty: never, `'infinity'`), password (set, or remove with `PASSWORD NULL`), member of (add to a role,
  remove; the roles that belong to it are listed). Privileges in the database in use, for the role itself: CONNECT,
  CREATE, TEMPORARY on the database; USAGE and CREATE on each schema; per schema, how many of its tables, views and
  foreign tables have each of SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, with a menu that grants or
  revokes it ON ALL TABLES IN SCHEMA. "Direct" means granted to the role (or held as owner), from `aclexplode` with
  `acldefault` for objects without an ACL; what it gets from PUBLIC or its roles is noted, not ticked. Each schema
  checkbox is labelled with its privilege. By default every database of the server shows, a block each (database,
  schemas, tables); the Database picker above them narrows it to one, and then default privileges, single objects and
  what blocks a drop are read in that database (else in the tab's own; their headers name it). PostgreSQL grants on
  schemas, tables and default privileges only in the database a session is connected to, so each database is read
  through a connection to it, four at a time, each block drawn on its own as it arrives: the tab's own, an open database's, or one the tab makes (`ReaderSessions`: same server,
  sign-in and SSH tunnel, one per database, closed with the tab) — reading never opens a database in the sidebar. A
  change in a database that isn't open opens it beside the others (`openDatabase`) and its statement waits in that
  database's staged changes; attributes, password and membership wait with the tab's database. The Waiting section
  lists the role's statements from every open database, naming the database of those that are not the tab's; a save
  in any database reloads the tab.
- Default privileges (PostgreSQL, the database in use): the `pg_default_acl` rules that give this role something, one
  row per creator ("grantor"), object type and schema (or any schema), each privilege a checkbox (ALTER DEFAULT
  PRIVILEGES FOR ROLE … [IN SCHEMA …] GRANT / REVOKE … ON TABLES | SEQUENCES | FUNCTIONS | TYPES | SCHEMAS | LARGE
  OBJECTS … TO / FROM …). Below, a row adds a rule: type, creator (any role), schema (types and schemas: any schema
  only; large objects only from PostgreSQL 18; MAINTAIN on tables from 17). Existing objects do not change; a
  per-schema rule adds to the any-schema one and cannot take away what that one gives. Only members of the creator
  role (or superusers) can change its rules: the server says so at Apply.
- Single objects (PostgreSQL, the database in use): tables, partitioned tables, views, materialized views, foreign
  tables, sequences, functions, procedures and aggregates, objects of extensions left out, at most
  `pg_object_privileges_cap` (more: a note says the rest are not listed; the filter works on the list read, so an
  object past the cap cannot be found). A filter on schema.name and "Only with privileges"; each row shows what the
  role holds directly, or "owner". Selecting one shows its privileges as checkboxes (GRANT / REVOKE … ON TABLE | SEQUENCE | ROUTINE "s"."f"(args)
  — ROUTINE covers functions, procedures and aggregates, the arguments from `pg_get_function_identity_arguments` pick
  the overload) and, for tables, views and foreign tables, a grid of columns × SELECT, INSERT, UPDATE, REFERENCES
  (`pg_attribute.attacl`; GRANT … (col) ON TABLE). An owner holds every privilege whatever is granted or revoked;
  the editor says so and still stages what is ticked.
- Create (name, attributes, password, connection limit), Rename… (warns that an MD5 password is lost) and Drop… (added
  to Review Changes, the review opens). Before dropping, the tab counts from `pg_shdepend` what the role owns and
  where it holds privileges, per database ("server-wide" for databases and tablespaces); while any remain DROP ROLE
  fails with the server's message. It shows `REASSIGN OWNED BY … TO <you>; DROP OWNED BY …;` to copy, to run in each
  database named; Niu never runs them by itself.
- Without SUPERUSER or CREATEROLE the roles are shown read-only, with a note; SUPERUSER, REPLICATION and BYPASSRLS
  need a superuser and are disabled otherwise.
- MySQL / MariaDB: accounts are `user@host`, from `mysql.user` (MySQL: `account_locked`; MariaDB: `mysql.user` is a
  view without it, read from `mysql.global_priv`'s JSON, where an account never locked has no key = unlocked; MariaDB
  roles are left out). An account that cannot read `mysql.user` sees only its own, with the server's message. The
  detail: Locked (ACCOUNT LOCK / UNLOCK), authentication plugin, password, global privileges (ON *.*) and database
  privileges as checklists, and SHOW GRANTS as text with password hashes masked. As for PostgreSQL, every database of
  the server shows by default, a block each, and the Database picker narrows it to one; SHOW GRANTS already holds every
  database's grants, so nothing more is read and no database is opened, and every change waits with the server's. A database grant is written for that database only (`_` and `%` escaped); a revoke uses the pattern
  the grant has in `information_schema.SCHEMA_PRIVILEGES`; grants on wildcard patterns are listed under SHOW GRANTS
  only. Without CREATE USER only its own password can change.
- Table privileges (MySQL / MariaDB, the database picked above, else the tab's own): its tables and views, at most
  `mysql_table_privileges_cap`, filter and "Only with privileges", plus tables the account holds grants on that no
  longer exist (the server keeps them; marked "gone", can only be revoked). SELECT, INSERT, UPDATE, DELETE, CREATE,
  DROP, ALTER, INDEX, REFERENCES, TRIGGER, CREATE VIEW, SHOW VIEW (GRANT … ON `db`.`table`: the name is literal, no
  wildcard escaping; the server refuses a table that does not exist), read from `information_schema.TABLE_PRIVILEGES`.
- Roles (MySQL 8, MariaDB): listed with the accounts, a two-person icon and "role", counted apart in the subtitle;
  "New Role…" (CREATE ROLE), Drop… (DROP ROLE). MySQL keeps a role as an account: it is shown as a role when it is
  granted to someone (`mysql.role_edges`) or is locked, has no password and an expired one (what CREATE ROLE leaves) —
  a heuristic, an ordinary account in that state shows as a role. MariaDB marks them (`is_role`), with no host: named
  `` `r` ``, never `` `r`@`` ``. A role's detail lists its members; an account's lists its roles with "Default"
  and Revoke, and a menu to grant one (GRANT role TO account). Default roles are active from login: MySQL
  `SET DEFAULT ROLE a, b TO u` (several), MariaDB `SET DEFAULT ROLE r FOR u` (one: ticking another replaces it; NONE
  when none). Only a granted role can be default. MariaDB keeps the default after REVOKE of the role: the tab shows
  what the server says. Read from `mysql.role_edges` / `mysql.default_roles` (MySQL) or `mysql.roles_mapping` and
  `mysql.user.default_role` (MariaDB); without access to them roles are not offered.
- Limits and login rules (MySQL / MariaDB accounts, not roles): queries, updates and connections per hour,
  simultaneous connections (`ALTER USER … WITH MAX_…`; empty or 0 = none). Password lifetime: server default (the
  value of `default_password_lifetime` is shown), never, every N days (1–65535, starts at
  `mysql_password_expiry_days_start`) — `PASSWORD EXPIRE DEFAULT | NEVER | INTERVAL n DAY`; MariaDB reads it from
  `mysql.global_priv`'s JSON. Whether the password has expired, and "Expire the password now" (PASSWORD EXPIRE),
  ended by a new password. Connections must use: anything, TLS, TLS with a client certificate (`REQUIRE NONE | SSL |
  X509`; an account with SUBJECT/ISSUER/CIPHER is shown as such and left alone). Requiring TLS locks out clients that
  connect without it, Niu included: the note under the section says so. Every statement here runs outside a
  transaction, one by one.
- Counts in the tab say "1 role" / "2 roles", "1 account", "1 table", "owns 1 object" and so on in the three
  languages.
- Password change: MySQL `ALTER USER … IDENTIFIED BY` (keeps the plugin, checked on 8.4 with
  caching_sha2_password); MariaDB `SET PASSWORD FOR … = PASSWORD(…)` (keeps the plugin, checked on 11.8 with
  mysql_native_password; MariaDB's ALTER USER … IDENTIFIED BY would switch it). Literals follow the session's
  `NO_BACKSLASH_ESCAPES`. Names are quoted as identifiers (backticks doubled); PostgreSQL names with `"…"`, literals
  with `'…'` or `E'…'` when they hold a backslash.

### Passwords in role and user statements

- Typed in a secure field, kept in it until staged, then cleared; the staged statement is the only copy, in memory,
  until it is applied or discarded. Never written to disk, never shown (Review Changes, the tab and the log show
  `'********'`).
- PostgreSQL: a password of printable ASCII is sent as a SCRAM-SHA-256 verifier made on the Mac
  (`SCRAM-SHA-256$4096:salt$StoredKey:ServerKey`, random 16-byte salt, `pg_scram_iterations`), so the password itself
  never reaches the server, its log or `pg_stat_statements`; the server stores it as given. Other passwords are sent
  as a literal (the server would have to apply SASLprep, which Niu does not reproduce).

## Several databases open

- Opening a database adds it beside the open ones; nothing closes and nothing is asked. Each tab belongs to the
  database it was opened in (its key is `<space id>|<local key>`) and stays there; table tabs, foreign-key
  navigation, functions, sequences, enum types, collections, Redis keys and queues all work inside their database.
  Following a foreign key into another database opens that database first. The tab or sidebar section chosen last is
  the focused database: new query tabs, Back Up/Restore from the File menu, the status bar and the MCP
  "current database" are its.
- Per engine (`DatabaseSpace`, `WorkspaceModel.openDatabase`):

  | Engine | Each open database | Why |
  |---|---|---|
  | PostgreSQL | its own connection (`DBSession`) | a connection is to one database |
  | MySQL, MariaDB, SQL Server | its own connection, `USE`d once | the current database is session state |
  | Redis | its own connection, `SELECT`ed once | the selected index is session state |
  | BigQuery | its own connection whose requests carry `defaultDataset` | unqualified table names resolve there |
  | MongoDB | the window's one connection | every command names its database: no session state |
  | SQLite, CSV | one database only | |

  The first database uses the window's own connection; a MySQL connection made without a database takes the first
  one opened (`USE`). Every connection of one saved connection shares its SSH tunnel (`SharedTunnel`): it starts with
  the first and stops with the last.
- A query tab has a database menu in its header; it starts with the focused database. Its statements run on that
  database's connection. A `USE` (MySQL, SQL Server) inside it runs where it says, then the tab's connection goes back
  to its database and a note says so; a Redis console that `SELECT`s another index goes back the same way. The history
  records the tab's database (BigQuery: its dataset).
- With two or more databases open, tab titles and tooltips start with the database (`shop · orders`) and the vertical
  tab column groups tabs under their database (the server's tabs, Roles and Replication Slots, under "Server").
- Close Database (context menu of its section, or of the tab's database) closes its tabs and its connection. It asks
  first when its tabs or its staged changes (table edits, privileges on it, function drops) hold unsaved changes;
  those are lost. Changes to roles, users, memberships and slots belong to the server: they stay. The first database
  is only hidden (the window's connection stays for the others and for the server's tabs). Disconnecting closes every
  database's connection, then the window's.
- Review Changes lists the changes of every open database. When they span more than one, each row says its database
  and they run database by database, in the order each first appears in the list, each on its own connection and in
  its own transaction where the engine has them; if one database fails, the ones before it stay saved, the ones after
  it are not run, and the message says which.

## Global SQL

One query over several open databases, of any engine Niu reads with SQL (PostgreSQL, MySQL, MariaDB, SQL Server,
SQLite, CSV, BigQuery) and MongoDB; Redis has no tables and is left out. Files: `Core/GlobalSQL.swift` (parser,
aliases, values), `Core/GlobalSQLEngine.swift` (local database, reading each block), `Core/GlobalSQLLinks.swift` (values
of another block), `UI/GlobalSQLTab.swift`.

- **Button.** Before the SQL button of the tab strip, a "Global SQL" button shows while two or more databases are
  open in any connected window (every open, ready database of every connected connection counts). Until it is used
  once (`globalSQL.buttonUsed` in the settings), light flows through it: a gradient slides across its icon, text and
  border every 2.4 s, the border glows on the same beat, and the two small stars of its sparkles twinkle, each on its
  own beat, while the big one stays still (the icon is drawn as three `sparkle` symbols for that); never with Reduce
  Motion. After that it looks like the SQL button, with a coloured icon. It opens a Global SQL tab in that window.
- **Tabs belong to no connection.** The window's tabs are kept per connection (`WorkspaceModel.tabs`), so a Global SQL
  tab is kept in the tabs of the connection on screen: when another connected connection comes to the screen (a
  click on it or on anything of it in the sidebar, ⌃Tab, a tab of it chosen), the Global SQL tabs of every other
  connection move to the end of its tabs (`MainModel.gatherGlobalTabs`); in the row they keep their place. The tab each connection had selected stays
  selected; one with no tab selects the Global SQL tab. A connection that disconnects hands them to the one on screen
  (or the first connected one); with none left they close. In the tab column they are a group of their own, "Global
  SQL", first. With This Connection, choosing a connection that is not connected shows none.
- **Syntax.** A `WITH` whose blocks name the database they run on:

  ```sql
  WITH clients AT @shop AS ( SELECT id, name FROM customers ),
       orders  @erp      AS ( SELECT customer_id, total FROM orders ),
       events  AT @logs  AS ( db.events.find({ kind: "signup" }, { _id: 0, user: 1, at: 1 }) ),
       totals AS ( SELECT customer_id, SUM(total) AS total FROM orders GROUP BY customer_id )
  SELECT c.name, t.total FROM clients c JOIN totals t ON t.customer_id = c.id
  ```

  `name AT @alias AS ( … )` (or `name @alias AS ( … )`) runs its body on that database, in that database's own SQL
  (MongoDB: a `find`, `findOne`, `aggregate`, `countDocuments` or `distinct` in shell syntax). A block without an alias
  is a plain CTE run locally. `name (a, b) AT @alias AS …` renames the columns; `MATERIALIZED` / `NOT MATERIALIZED`
  and `WITH RECURSIVE` are kept for the local blocks. At least one block must name a database; block names are unique
  (case ignored).
- **A MongoDB collection that does not exist.** MongoDB answers it as an empty one. When a block brings no rows its
  database's collections are listed, and a name that is not among them is an error, with the closest one.
- **Values of another block.** A block can filter by the values another one returned, so its database sends only the
  rows that can match (a semi-join):

  ```sql
  WITH signups   AT @logs AS ( db.events.find({ kind: "signup" }, { _id: 0, user_id: 1 }) ),
       customers AT @shop AS ( SELECT id, name FROM customers WHERE id IN (signups.user_id) )
  SELECT c.name FROM customers c JOIN signups s ON s.user_id = c.id
  ```

  - *Where.* `x IN (block.column)` and `x NOT IN (block.column)` in SQL; `[block.column]` in MongoDB
    (`{ $in: [signups.user_id] }`, `$nin`) and in a GraphQL argument (`nodes(ids: [signups.gid])`);
    `field in (block.column)` in a `$filter` of OData and Business Central. The brackets hold nothing else. OpenAPI
    blocks take none: each API has its own way to receive a list. In local blocks and final statements the blocks are
    tables: a `JOIN` or a subquery does it.
  - *Which block.* Any other block of the same `WITH`, before or after it, with a database or local; a local block runs
    with the local blocks it reads once those with a database are in. A name the body has in its own FROM (a table, an
    alias, a CTE of its own) is that table, not the block, so a query written before this existed keeps its meaning.
    Blocks that wait for each other are refused.
  - *Order.* Blocks that use no others start at once, as before; one that does starts as soon as those are in the local
    database ("waiting for signups" beside it until then). Its note then says how many values it took. Run reads it
    again when one of those blocks was read since, or a local block between them changed.
  - *The values* are the column's distinct ones, without the nulls, written once in one statement: never in batches,
    which would give other results with OR, GROUP BY, LIMIT or NOT IN. Literals follow the column's type
    (`GlobalSQLLinks.literal`): an integer goes in quotes where a quoted value takes the type of what it is compared
    with (PostgreSQL, Steampipe, DuckDB, SQL Server), so it also finds a text column's; elsewhere both sides should be
    of one type (a `CAST` in either block). Text with a backslash or a control character goes in hex where a backslash
    may or may not escape. The read-only check reads the statement with the values in it. In MongoDB, text of 24 hex
    digits is looked for as text and as an ObjectId, a UUID as text and as a UUID, an ISO moment as text and as a date.
  - *No values.* `IN` finds nothing and `NOT IN` everything; the query is still sent, so the block has its columns. A
    MongoDB or GraphQL block that returns nothing names no columns: its table has those its projection, its last
    `$project` or `$group`, or its selection asks for.
  - *Inside an array of a MongoDB document.* Each top-level field is a column, so a list of objects is one JSON text: to
    join by a field of its items, `$match`, `$unwind` the list, `$match` again and `$project` the field. The block may
    name the same values twice; the note counts them once.
  - *Limits.* Over them the block fails, saying which column to filter first: 100,000 values (SQL Server and GraphQL
    10,000, OData 1,000) and, with them in, a text of 4 MB (MongoDB 12 MB, GraphQL 1 MB, BigQuery 900 KB, DuckDB,
    Steampipe and Pawrly 200 KB, an OData query 8 KB: some 200 short codes). The row limit is the block's own, after
    the filter.
- **Statements.** The editor holds statements ended by `;`, as the SQL editor (`GlobalSQLParser.script`). A `WITH`
  whose blocks name a database starts a group: the statement after its blocks and every statement after that, up to
  the next such `WITH`, are its final statements and share its blocks (they run on the local database, after the
  group's local blocks). A `WITH` whose blocks name no database is SQLite's own, a final statement like any other;
  text before the first group is refused. A `;` inside a block is read with that block's quoting rules, so it never
  ends the statement. Where the text cannot be read (a block left open), the statements before keep working.
- **Aliases.** Each open database's alias is its connection's name folded to `a–z0-9_` (accents dropped), plus
  `_<database>` when that connection has more than one database open, plus `_2`, `_3`… for a name already taken;
  `db_` goes before one that starts with a digit. The guide at the top of the tab lists them; a block naming one that
  is not open is refused with the list of the open ones.
- **Parsing.** Each block's body is read with the quoting and comment rules of the database it runs on (the MCP
  read-only lexer's options): backticks and `#` comments for MySQL, `$tag$` strings and `E''` for PostgreSQL, `[…]` for
  SQL Server, `//` comments and backslash escapes for MongoDB. A parenthesis inside a string or comment never closes a
  block. Errors say the line.
- **Reading a block.** Each block runs on a connection of its own, opened beside its database's (same settings,
  same SSH tunnel) and closed afterwards; blocks run in parallel, except those that use another's values. SQL is checked by the read-only check first
  (`SQLReadOnly.check`, as for MCP clients) and then runs inside the engine's read-only guard: PostgreSQL
  `BEGIN READ ONLY` … `ROLLBACK`; MySQL/MariaDB `sql_select_limit` and `START TRANSACTION READ ONLY` … `ROLLBACK`;
  SQLite and CSV `PRAGMA query_only = 1`; SQL Server `SET ROWCOUNT` and a transaction that is always rolled back;
  BigQuery the check alone. MongoDB runs through the shell reader in read-only mode (`MongoShell.run(readOnly:)`):
  only the commands above on a collection, and an `aggregate` with `$out` or `$merge` is refused.
- **Row limit.** A block may return at most the tab's row limit (10,000, 100,000, 200,000 — the default — or
  1,000,000); one more stops the run with a message naming the block. Rows are held in memory until the block ends,
  then written to the local database.
- **MongoDB rows.** A block's documents must be flat: each top-level field becomes a column, in the order first met;
  a missing or null field is NULL. A field holding a non-empty document or an array is an error naming the field
  (`$project` or `$unwind` makes them flat). A column's type comes from its first non-null value (int → integer,
  double → float, decimal128 → decimal, bool → boolean, date → timestamp, anything else → text).
- **Local database.** An SQLite database in memory per tab, one table per block (named after the block, its columns
  made unique as CSV headers are). Tables are `STRICT`: numbers and booleans in `ANY` columns, bound as an integer, as
  a real only when the decimal has at most 15 significant digits or is a double as it is written
  (`0.30000000000000004`), else as text, so a long decimal or an unsigned 64-bit number never loses digits. SQLite
  (and so CSV) gives a computed column no type: one whose values are all numbers by SQLite's own storage classes
  (`ColumnInfo.holdsNumbers`: a total, a count, a date kept as a number) is a number too, so the final statement
  sorts and compares it as one; everything else in `TEXT` columns, so `007` stays `007`. Booleans are 1 and 0.
  A time zone offset written `+01` becomes `+01:00` so SQLite's date functions read it. The local blocks and the
  final statement run there, as SQLite. Past 256 MB the database is copied to a file (SQLite's backup API) and goes
  on there: `niu-global-sql/<pid>-<uuid>.sqlite` in the temporary folder, folder 0700 and file 0600; the bottom bar
  says "On disk". Closing the tab or Forget Data removes it; files left by a Niu that is no longer running are removed
  the next time a database moves to disk.
- **Run.** Run (⌘↩) runs, as the SQL editor, the selection, else the statement under the cursor (the one it is in or
  just after; in the blocks, the group's first) (`GlobalSQLParser.target`). A selection that starts with `WITH` runs
  that group with the statements selected after it (one group only, else an error says so). Any other selection is
  final statements: they run with the blocks of the nearest group above them, so a WITH written once serves several
  final queries; the blocks already read are reused. A selection that holds part of a group's blocks, or has no group
  above it, is refused with a message saying so. Run reads the blocks that changed since they were read (body,
  column list, alias or database) or were never read, then runs the final statements (several: one after another,
  the last result with rows shown); the others reuse their table. Run is a split button
  (`SplitActionButton`: one rounded shape in the primary colours, the label, a thin divider and a chevron that opens
  the menu): its menu has Run Again on Every Source, which
  forgets the rows read and reads every block again from its database. ⌘↩ is a window shortcut of the tab (a hidden button), so it
  runs wherever the focus is in the tab. Stop drops the rows being read (the blocks' connections stop at their next
  batch) and interrupts the final statement. Forget Data (bottom bar) forgets every table.
- **Progress.** In the editor, after the line of each block's `(`, a note shows its state: waiting (for which blocks), reading (with the seconds
  so far), read (rows, size of the values read in UTF-8 bytes, time), already read (rows, size), failed (the first
  line of the reason) or stopped; after the final statement's first line, its own (waiting for the blocks, running,
  rows and time), on the statement that ran. The notes are drawn by the text view (`CompletingTextView.lineNotes`) and placed by the text as it
  is now, so a block renamed or removed loses its note. Once the final statement is done, the bottom bar adds the
  totals: rows read, their size and the run's time. A failing block ends the run at once: it is named with its alias
  and database, and the blocks still reading are stopped.
- **Guide.** Its lines are capped (no `fixedSize`): a text that may grow to its full height makes SwiftUI's minimum
  height, measured at no width, thousands of points tall, and the window then lays the editor and the results out
  below its bottom edge.
- **Results** are read-only (no editing back, no foreign-key links), but can be selected and copied as any grid's:
  rows selected by click, ⌘C (the cell, or the selected rows as tab-separated lines) and the cell's menu (Copy, Copy
  All Column Values, Copy Rows as CSV / JSON). A double-click on a cell, or Return on the selected row, opens it
  read-only (`DataGrid.selectableCells`, `Coordinator.look`): a field over it holds the whole value, selected, whose
  text can be selected in part and copied but not changed; Escape, Return or a click elsewhere closes it. In the Row
  panel the values are selectable text too. The Row panel shows the selected row, as in the SQL tab (`RowDetail` on
  a `TableTabModel` given the result, over a session that is never connected); the bottom bar's button shows or hides
  it. A click on a column title puts the column in the final statement's ORDER BY, in the
  editor (`QueryRewrite.orderBy`, one change Undo takes back, in the final statement that gave the result), and runs
  that statement again: the blocks are reused, not read again;
  the header shows the sort once the rows are in. A final statement it cannot rewrite gets a note instead.
- **History.** Runs go to the query history as connection "Global SQL": the group's WITH and the final statements
  that ran.
- **Format** (⌘I, the Format button; ⇧⌘I on one line), as the SQL editor's: the selection, else the statement under
  the cursor (`GlobalSQLFormat`). A group's first statement is laid out `WITH`, then one block per line, each body
  inside its parentheses, indented, in the SQL of the database it runs on (`SQLFormatter` with that dialect; local
  blocks in SQLite's); MongoDB bodies are left as they are. The final statement is formatted in SQLite's SQL. The
  block heads (`name AT @alias AS`) are kept as written, and blank space between the parts is replaced only where
  there is nothing else, so comments there stay. A selection inside one body (or one final statement) formats that
  text in its SQL; one that holds whole statements formats each. Each part is checked as the SQL editor's
  (`SQLFormatter.sameTokens`): one that would change is left as it is, with a note above the editor. One edit Undo
  takes back.
- **Completion.** Only the statement under the cursor is read (the others are blanked). Inside a block that runs on a
  database: after `IN (` (MongoDB and GraphQL: `[`), the other blocks' columns; elsewhere that database's tables and
  columns, in its dialect; a Business Central or OData block, its options
  (`ODataCompletion`); a GraphQL block, the schema's fields (`GraphQLCompletion`); a MongoDB block, the shell's
  completion with that database's collections and each collection's fields (`MongoBlockAssist`, read once each in the
  background, as the shell does). Engines whose catalog lists tables only (Pawrly, BigQuery) read the columns of the
  tables a statement names when completion first meets them (`DatabaseSpace.fillColumns`, at most 8 at a time, once
  each; the next key typed offers them), in query tabs and blocks alike. GraphQL blocks are scanned with their own
  rules (`#` comments, `"…"` strings), so an apostrophe in a comment does not open a string. Elsewhere (a final statement,
  local blocks): SQLite's, with the blocks of the statement's group as tables, on the text with the `AT @alias` parts
  blanked so the `WITH` reads as plain SQL; in a final statement the whole `WITH` before
  it is blanked too, or SQL completion would take the blocks for CTEs and look for their columns in their bodies. A block's columns are the ones it returned when
  last read as it is now; before that, a guess from its select list (`GlobalSQLColumns`: the names and aliases it
  lists, `*` and `t.*` from its database's catalog; an expression without an alias is left out; a GraphQL block, the
  fields of the first list its selection reads, `field.sub` for an object as `GraphQLAPI.flatten` does; a MongoDB
  `db.<c>.find(…)`, the top-level fields of the collection's sample). A column list after
  the block's name wins over both.
- **Joins** (`Core/GlobalSQLJoins.swift`, `UI/GlobalSQLJoinsView.swift`). With the result on screen, the local database
  is asked what each JOIN did, in the final statement, the local blocks and the subqueries of a FROM:
  - *Rows per row.* "1 orders → up to 2 payments", beside the JOIN's table, when a row of one matched several of the
    other. It counts over the statement's own FROM and WHERE, so a condition that leaves one payment says nothing.
  - *Sums that count a row more than once.* `SUM`, `TOTAL`, `AVG`, `COUNT`, `GROUP_CONCAT` and `STRING_AGG`: the rows
    whose columns they read, when one is in a group more than once. `SUM(o.total)` with two payments an order, yes;
    `SUM(p.amount)`, or `SUM(l.qty * p.price)` with a product in many lines, no. `DISTINCT`, windows and `FILTER` are
    left out.
  - *Keys left apart by case, accents or trailing spaces.* SQLite compares text exactly, and many databases do not
    (MySQL's `_ai_ci`): for each `a.x = b.y` between columns, and USING, the values that would match without them. It
    compares the values, so it needs to know nothing of the sources' collations. Match Them adds `COLLATE AI_CI`, a
    collation of the local database (`GlobalSQLCollation`) that can also be written by hand, and runs again without
    reading the blocks.
  - The warnings are also above the result, and the Joins button under it lists everything with examples. At most 3
    seconds, then it says that not every join was looked at; a new run stops it. A FROM of more than 8 tables, or with
    joins in parentheses, is not looked at.
- **Colours.** Each database has a colour (`SourceColour`), given on the first run that reads it (one no other source
  of that query has, from a palette of eight) and kept for the connection and its database, whatever its alias
  (`globalSQL.colours` in the settings). Above the result, "Read from" lists the databases it was read from in their
  colours; a click on one opens the palette, and "Other colour…" the system's colour panel. The result's columns carry
  the colour of the database they come from: a bar at the left of the title, a lighter one on the cells
  (`GridData.columnMarks`), and the title's tooltip names the alias. A colour changed shows at once, without a run.
  Which database a column comes from is asked of SQLite once the final statement has run (`GlobalSQLOrigins`, which
  only prepares statements): its column metadata for a plain column, also through local blocks and subqueries; for an
  expression, the columns the authorizer sees it read beyond what the FROM reads. A column of several databases, or of
  none (`COUNT(*)`, a constant), has no bar; several are named in the tooltip.
  Only in this editor, `AT` before an `@alias` is a keyword and the `@alias` has its database's colour (teal until it
  has one).
- **Saved Global SQL queries** are a list of their own, `global-queries.json` in the app's folder (same format and
  writing rules as `saved-queries.json`), shown in the tab's side pane (the bookmark button). Save Query… saves the
  tab's text under a name; with the name it was opened with, it saves over it. Double-click opens one in the tab.
- **Guide.** A new tab starts with a short explanation and the open databases' aliases, and a query made from the
  first three open databases (a table and up to four columns each; a GraphQL API's block is a root list without
  required arguments, preferring customers, orders, products, users or items, with up to four of its scalar fields,
  `GraphQLAPI.exampleBlock`). Closing the explanation hides it in every later
  tab (`globalSQL.guideHidden` in the settings).
- **Thank-you note.** Every 10th run that read at least one database and succeeded (the 10th, 20th, 30th…) shows a
  note ("An advanced feature of great value") with Make a Donation (opens the project's donation page in the
  browser) and Not Now. Clicking Make a Donation stops it for good, whether or not a donation follows; Not Now, Esc or
  closing it another way does not (`GlobalSQLThanks.due`; `globalSQL.runs` and `globalSQL.donateClicked` in the
  settings; the `thanksShown` of earlier versions, the note seen once, is not read). Never in the self-test,
  screenshot runs or the read-only performance probe.

## MongoDB

- Documents per page: 50 (menu: 20, 50, 100, 200, 500, 1000, 5000, and Custom…, with an offset, as for tables). Filter, projection and sort accept shell syntax
  (`ObjectId('…')`, `ISODate('…')`, unquoted keys, comments).
- Running: while a find, an aggregate or a shell command is on its way, a panel over the result (Tree, JSON, Table,
  a drilled level, the pipeline's result, the shell's) shows what is running, the seconds so far and Cancel (Escape).
  The page shows as soon as it arrives; the count is asked after it ("a–b · counting…", then "a–b of n"), so a slow
  count never holds the page back, and a count that fails just leaves the total out. Cancel stops waiting at once and
  drops the answer when it comes; the driver cannot interrupt a request on the wire, so the server finishes it and the
  next request on that connection starts after it (a notice says so). A newer find or aggregate drops an older one's
  answer the same way.
- Empty and failed results: no document is "No documents match" (with a filter or a pipeline) or "The collection has
  no documents"; a failed request is "The request failed", with its message in the banner above. Neither shows while
  the tab has not run anything yet.
- Tooltips of long values in the tree (over 60 characters, or with line breaks): the value with its real line breaks
  (the row shows them as ↵ on one line), at most 20 lines of 160 characters and 1,500 characters in all, each cut
  marked with "…" (`TooltipText`).
- Views: Tree (with a preview of each field), JSON, Table; a new collection tab opens in the view chosen in Settings ›
  Appearance › MongoDB (Tree by default). JSON and Table are built off the main thread, and only
  while shown. In the tree every object and array row has a disclosure triangle in the primary text colour (the
  system's grey was faint on the grey rows); ⌥-click on one opens or closes everything under it. The bottom bar shows
  Collapse All and Expand All while the tree is on screen (as for JSON), and the tree's context menu ends with them:
  Collapse All leaves one row per document, Expand All opens every document to its last level. The tree is an outline view whose rows are made as they are needed: one per document when the result
  In both views the bar shows one fold button, not two (`FoldAllButton`, with `FoldState` written by the view's controller): the JSON view offers Expand All while some line is folded and Collapse All otherwise; the tree offers Collapse All while some document is open and Expand All otherwise. The context menus keep both commands.
  arrives (its label, a one-line preview, its type), the fields of a row when it is first expanded. A row's preview
  and type are worked out when it is shown, so opening an array of 95,000 elements makes 95,000 light rows (about
  0.2 s) and previews only the screenful drawn (it took 2.6 s). Nothing is built
  in the background, so the tree never shows empty rows while the documents are there. A new result keeps the rows
  that were expanded (row ids come from `_id`; a key repeated inside one document, or an `_id` repeated in the
  result, still gives each row its own id). Double-click or Return on a plain field edits its value, on anything
  else the whole document; ⌘C copies the value (the document on a document row); ⌘V pastes documents.
- Tree columns: Key, then the pinned fields, Value, Type (the BSON type). A collapsed document row shows its `_id` and
  the value of each pinned field (a one-line preview for objects and arrays). Pin "<field>" as a Column (context menu
  of a field row inside a document, nested fields by their dotted path; not array elements) adds the column; Unpin
  (same menu, or the column header's menu) removes it. Pins are kept per collection (connection, database,
  collection) in the settings.
- The document and value editor is a sheet no taller than its window: a long value scrolls inside the editor and the
  buttons stay at its bottom. Cancel, Escape and the close button at its top right leave without saving.
- Sections: Documents, Aggregate (results capped at 1000 documents), Indexes (create with unique option, drop), Info (see "Table information (Info)").
- The header is laid out for narrow windows and longer translations: the title and subtitle truncate first (down to a
  stub), then Import and Export keeps only its icon, then the sections become a pop-up menu. Segmented controls always
  get their natural width (none has a fixed one), so a control is never drawn over its neighbour or cut at the
  window's edge. In the bottom bar, Insert keeps only its icon when short of room; the result count stays on one line.
- Shell tab: the text is a script (`MongoScript`): `//` and `/* */` comments (not inside quotes) and blank lines are
  ignored anywhere; commands are separated by `;` or line breaks, except inside brackets or before a line starting
  with `.` (a chained call), so a find can span lines. Run (⌘↩) runs the commands the selection touches, else the one
  under the cursor (else the nearest before it); Run All runs them all in order. They run one after the other; the
  first error stops the rest and reads "Line 3 · show colections: Unknown “show colections”. Run help for the
  supported commands." (with the column when the parser knows it); the result shown is the last command's ("Ran 3
  commands…" says so). A trailing `;` and `()` after `show …` / `use …` are accepted; `show databases` and
  `show tables` are aliases. `help` lists the supported commands, as does the ? button; errors no longer repeat the
  list. A new tab starts with two comment lines and `show collections`, which runs as it is. Every command run
  together is read first (`MongoShell.parse`, pure) and runs only if they all read, so a mistake in the third leaves
  the first two undone. Its results use the same views.
- Shell errors say what was found and what to write: a command that starts with something other than db, show or use
  names what it starts with ("this one starts with “;”", with "Remove it" for a stray `;`, `,` or bracket; variables
  (`const x = …`), SQL and a line starting with `.` each have their own hint); `db.some-name.find()` (a name with a
  character other than letters, digits, `_` and `$`, or starting with a digit) answers with the command rewritten as
  `db.getCollection('some-name').find()`; an unknown method lists the ones a collection (or `db`, or a find's cursor)
  accepts (`MongoShell.collectionMethods`, `databaseMethods`, `cursorMethods`) and a name at most one or two letters
  off adds "Did you mean .find()?"; a collection with no method says how to add one; two commands on one line without
  `;` name the second.
- Shell completion (`MongoShellAssist`, pure, with a `Catalog` of closures; the shell model's catalog reads what it
  lacks in the background, once): at a command's start `db`, `show`, `use`, `help`; after `show ` its words; after
  `use ` the databases. After `db.` the collections of the database (sorted) and `db`'s methods; a collection whose
  name is not a plain one goes in as `getCollection('some-name')`. Inside `getCollection(`, `db[` and
  `getSiblingDB(` the names (databases for the last), quoted and closed as needed: typing `(` or `'` there opens the
  list. After a collection its methods, put in with their brackets and the cursor inside (`find({ | })`,
  `aggregate([ | ])`, `distinct('|')`, `updateOne({ | }, { $set: {  } })`) and what they take beside them; after a
  find (on the same line or the next) the cursor's methods; after an aggregate `limit`. Inside a method's documents
  `MongoCompletion` (below) on that argument's text with the collection's fields: the filter of find, findOne,
  countDocuments, update, replace, delete and distinct's second; names for find's projection, sort(),
  projection(), createIndex and distinct's field (inside its quotes); a pipeline for aggregate (stages, `'$field'`,
  `$match`'s fields and values); an update's operators (`$set`, `$inc`, `$unset`…) at its first level and the
  fields inside them. The fields of a collection come from its 50 newest documents (by `_id`), read the first time
  the cursor needs them, plus those of every find or aggregate of it run in the tab; the list opens by itself when
  they arrive if the cursor is still where typing asked (`CompletingTextView.completionDataChanged`). The command
  under the cursor is found as Run finds it; nothing is offered inside a string. Global SQL's MongoDB blocks do not
  use it yet.
- Shell results without a limit of their own: a find or an aggregate with no `.limit()` brings `mongoShellLimit`
  documents (Settings › MongoDB documents › Shell documents at first, default 50; also the "At first: N" menu under
  the results). When it brings exactly that many a bar under the results says "Showing the first N documents; there
  may be more" with Load N More (the same command again with `skip` past those shown, or a `$skip` stage added to the
  pipeline; the new documents go after them) and Show All (the same, with no limit: every document left); the count
  in the bottom bar reads "First N documents" meanwhile. A `.limit()` in the command is always followed and never
  offers more. `MongoShell.Window` and `Outcome.capped` carry it; Global SQL's blocks pass their own limit.
- Shell table: a click on a column title sorts the documents of the result on this Mac (`MongoTable.order`, as MongoDB
  orders types: missing, null, numbers by value whatever their type, texts, objects, arrays, binary, ObjectIds,
  booleans, dates, timestamps), stable; the columns keep their place. Only the documents loaded are sorted: while
  more may be on the server a note says so and gives the `.sort({ field: 1 })` to add. Tree, Cards and JSON keep the
  server's order. A new run clears the sort.
- Edits are staged (see Staged edits): nothing is written before Save Changes. A document without `_id` cannot be
  edited, and `_id` cannot change.

### Staged edits

- Editing a value (Tree, JSON's Edit Value…, Table at any drill level, the document editor's Apply) or a whole
  document, Remove Field, and Delete Document are staged in the tab: nothing reaches the server until Save Changes
  (⌘S, as for tables; also the review panel's button and Review Changes' Apply). Insert, Paste Documents, Import and
  Duplicate Document still write at once (they create documents, which have nothing to compare against).
- Edits are by `_id`, never by place on the page: a menu or editor opened for a document finds it again by its `_id`
  when its action runs (a document without `_id` only while the same document is still at that place), so a page read
  again in between never makes it act on the document now at that row.
- Per document, the staged state is the document as read plus the changes; setting a value back to what was read
  takes it out, and a document with no change left leaves the list. A staged deletion shows the whole document in red
  and can be discarded (Discard Deletion); a document marked for deletion cannot be edited.
- The tab has the unsaved dot, and the usual confirmation ("Discard N unsaved changes in …? Reading the documents
  again drops the edits that are not saved yet.") comes before anything that reads the page again: Run, Reload,
  another page, page size, sort, filter, closing the tab or the database. The page shown keeps the staged values.
- Marks, the same in every view, with the table grid's pending colours: a changed value has the yellow background, a
  document to be deleted the red one; a collapsed object or array (Tree row, JSON fold, Table cell) holding a change
  is yellow too, and the Tree's document row has an orange dot.
- Saving: one `updateOne` per document, filtered by `_id`, with one `$set` of every changed field by its dotted path
  (array elements by index, `items.3.sku`) and one `$unset` of the removed ones; a staged deletion is one `deleteOne`
  by `_id`. A field whose name has a dot or starts with `$` cannot be addressed by `$set`: such an edit is refused with
  a message (use the shell). Documents are written one at a time in the order the changes were made, with no
  transaction across documents. If document N fails, documents 1…N-1 stay saved and leave the list, document N and
  the ones after it stay pending, and the message names it ("Document 2 of 3 failed (orders · _id …18293a03): …" and
  "The 1 documents before it were saved …"). An update or deletion that matches no document (deleted since it was
  read) is a failure: "No document with this _id was found …; nothing was written to it." No check is made that the
  document did not change on the server since it was read: the `$set` overwrites only the fields edited.
- After a save with nothing left pending the page is read again; after a partial save it stays as it is.

### Review panel

- At the bottom of the Documents section while something is staged: "Unsaved changes", the count ("3 changes in 2
  documents"), Columns / Inline, Discard All, Review…, Save Changes. The chevron collapses it to that header; collapsed
  or not, and Columns or Inline, are remembered (settings).
- One line per touched field, in the order the changes were made: the short `_id`, the dotted path ("(whole document)"
  for a deletion), then before and after in shell syntax (`'text'`, `Long('120')`), highlighted by `TextDiff`.
  Columns: before and after side by side; Inline: before struck through in red, then after in green. A missing side
  reads "(no field)"; a deletion's after reads "(document deleted)". Up to 6 lines show, then it scrolls.
- Each line's Discard (arrow) puts that value back as it was read. Clicking a line shows the value in the current
  view: the Tree expands to it and selects it, the JSON view unfolds and scrolls to it, the Table selects the cell (or
  opens the drill level that holds it). A document not on the page says "The document … is not on this page."

### Connecting

- Two forms: the connection string (`mongodb://` or `mongodb+srv://`, a secret), or, when it is empty, the server
  fields (one host; port 27017 when empty).
- `mongodb+srv://<name>`: the SRV records `_mongodb._tcp.<name>` give the servers (only those under `<name>`'s parent
  domain; none, or none inside it, is an error), and the name's one TXT record gives options (only `authSource`,
  `replicaSet`, `loadBalanced`; another option, or two TXT records, is an error). The string's own options win over
  TXT. TLS is on unless the string turns it off; `directConnection=true` is refused. The name itself is never
  connected to: a cluster name has no address of its own. DNS is this Mac's (8 s at most per lookup), also through
  SSH (see SSH tunnels).
- Auth database: the string's `authSource`, else the TXT one, else the string's database when it has a user, else the
  editor's Auth database, else `admin`. Server fields: the Auth database field, `admin` when empty (not the Database
  field).
- TLS: "Use TLS" for the fields; for a string `tls=` / `ssl=` (both, with different values, is an error), else "Use
  TLS". With TLS the certificate is checked unless "Don't check the certificate (insecure)" (or the string's
  `tlsInsecure=true` / `tlsAllowInvalidCertificates=true`): its chain must end in the CA file (the editor's, or the
  string's `tlsCAFile=`, which wins; then only that CA counts) or else in a root this Mac trusts, and it must carry the
  server's name (`tlsAllowInvalidHostnames=true` drops only that). The string's options win over the editor's. The
  chain is checked with the basic X.509 policy (signature, dates, CA constraints) and the name by Niu (subject
  alternative names; `*` as a whole left-most label for one label; an IP address only against IP names; the common
  name only when there are none): Apple's TLS server policy is not used, because it also refuses server certificates
  valid for more than 825 days and ones without the serverAuth usage, which a private CA may issue. The name sent
  (SNI) and checked is always the server's own, also through SSH.
- On the first connection Niu tries the seeds in order. A replica-set member can lead to the primary it names
  (`hello.primary`). Once authenticated, Niu remembers the set name and `hello.hosts` so it can reach another member
  even if the only seed goes down. Each new connection checks the set name. Direct connections, including the default
  for a single non-SRV URI host without `replicaSet`, and load-balanced connections skip this discovery.
- After losing a primary, Niu polls for up to 12 seconds while a member reports the old primary or none, subject
  to socket timeouts. A member can advertise a primary address that is unreachable outside Docker. Niu also tries
  the configured seeds, including mapped ports. If the primary is unreachable, reads use `primaryPreferred` on
  the working secondary. The next write after five seconds checks the route again. A new election takes precedence.
- Niu checks the role before a write. If there is no reachable primary, it reports that the write was never sent.
  Once sending starts, a missing reply leaves the result uncertain. Niu warns the user to check the data before
  trying again and never resends the write. A disconnect or reported primary change can trigger one retry of an
  independent read. A read deadline (300 seconds) closes the socket without a retry. Cursor fetches, transaction
  commands and pipelines containing `$out` or `$merge` are also excluded from retries.
- To test a disposable set, run the `drivers` self-test with `NIU_MONGO_TEST=1` and `NIU_MONGO_FAILOVER_URL` naming
  the current primary as the only seed with `replicaSet`. At `READY`, change the primary externally and enter the
  new primary's `host:port` on stdin. The test holds separate read, write and direct connections across the election.
- `python3 tools/test-mongo-faults.py` runs the debug build against a disposable three-member set. Set
  `NIU_MONGO_FAULT_PRIMARY_URL` to the loopback URI with the mapped primary port and `replicaSet`, and
  `NIU_MONGO_FAULT_SECONDARY_PORT` to the secondary's loopback port. The script cuts an update in half, discards
  a completed update's reply and delays a find reply. It counts requests and Niu checks the counter on a separate
  connection. Add `--full-timeout` to exercise the production deadline as well as the short one.
- Errors say which step failed, with what to try (English, Spanish, Catalan): servers not found (SRV/TXT: "Can't find
  the MongoDB servers of …"), TLS ("TLS handshake with … failed:" then the certificate (unknown issuer, name mismatch
  with the names it carries, expired, not yet valid) or the protocol (the TLS status), or the connection closing
  before TLS), sign-in ("Sign-in as … with the auth database … failed:" with the server's words). A server that hangs
  up at once on a plain connection: "closed the connection before answering … If the server requires TLS, turn on
  Use TLS".

### Extended JSON

- Everything Niu writes as JSON (the JSON view, Copy, Copy All, the JSON and NDJSON exports) is relaxed Extended
  JSON v2, which mongosh, Compass and mongoimport read back to the same types: ObjectId `{"$oid"}`, dates
  `{"$date": "…Z"}` for 1970–9999 (else `{"$date": {"$numberLong"}}`), Decimal128 `{"$numberDecimal"}`, binary
  `{"$binary": {"base64", "subType"}}`, NaN and infinities `{"$numberDouble"}`, and timestamps, regexes, code, MinKey,
  MaxKey and undefined in their wrappers. A double keeps a fraction (`2.0`). One deviation from relaxed mode: Int64 stays
  `{"$numberLong"}`, so it never comes back as Int32 or Double.
- Reading (paste, import) takes relaxed and canonical Extended JSON, the legacy `$binary`/`$type` form, and shell syntax.

### JSON view

- The page as one JSON array, coloured (`JSONColors`, close to Xcode's default themes and the same as Falciot
  Vola's; also the cards, the code editors and the MongoDB filter: keys blue, strings red, numbers indigo / gold,
  true / false / null purple / pink, ObjectId teal / green, dates brown / orange, punctuation in the text colour; every
  colour at least 4.5:1 on the content and the fills, light and dark, and each clearly apart from the others), with line numbers
  and fold triangles.
- Large pages (10 MB documents): the JSON text and its tokens, what opens collapsed and the shown text are built off
  the main thread. Documents are laid out each on its own, at once on all cores, and joined (the same layout as one
  pass; a self-test compares them); a key or string that needs no escape is copied as it is. Per line the layout keeps
  only the place of its fold, if any, and its path as the line its container opens on plus a key or index (paths are
  made when asked); the text is kept once, one byte per character when it is ASCII. A page of fifty 11 MB documents
  (a real collection; 17–25 million lines) went from 49 s to 1–2 s, and its peak memory from 4.5 to about 3.6 GB.
  While a page is laid out (or a large fold drawn off the main thread) the view shows "Preparing the JSON view: n of
  m documents…" over it at once when the page holds more than 200,000 values (about 25 ms of layout; counted up to
  that, a few ms), else from 50 ms after the start (nothing shows for what takes less). The layout starts when the
  view is switched to JSON (the model starts it), not when SwiftUI has made the view, so the progress shows on time
  even after a slow render. The work is spread over all cores but two, so the main thread always finds a free one.
  Tree and Table, once shown in a tab, are kept while the tab is open (hidden while another view is shown: no
  drawing, no clicks, out of the key-view loop, gives up the keyboard focus, and not updated at all until shown
  again), so switching back to them makes nothing again: making the outline or the grid of a page of large documents
  took 100–650 ms of the main thread at every switch. The JSON view is not kept (its laid-out text would hold about
  450 MB for a page of fifty 10 MB documents); its controller keeps the layout, so it comes back at once. A Tree or
  Table shown for the first time in a tab shows "Preparing the view…" first, then is made in the next turn of the
  run loop. The text view holds plain text (a few attribute runs: placeholders, counts, staged marks); the
  colours are given by the layout manager's delegate as each part is drawn, so only what is on screen is coloured and
  no size goes uncoloured. (One colour run per token made setting a 10 MB text, or Expand All, take minutes.) A click on a triangle or on a collapsed `…` (or its count) folds or unfolds; Collapse All folds every object
  and array inside the documents (one line per document, with its `_id` and number of fields); Expand All opens
  everything. A page over 100,000 lines opens collapsed. After Collapse All or Expand All the view is scrolled back to
  the line that was at the top: within the first 2,000,000 characters the text above it is laid out first; further in,
  only that line (laying out 45 M characters above it took 4–6 s). Known and open: the view does not always end on
  that line (a line off on 45 M characters; 54 lines off in an off-screen test of 1.1 M characters, the same with the
  code before this change); the self-test prints it as INFO.
- ⌘F opens the find bar (it finds in what is shown, not inside collapsed parts). ⌘C copies the selection with collapsed
  parts written out in full. The context menu has Copy Document (of the line clicked), Copy _id, Copy Field Path, Edit
  Document…, Edit Value… (the value on the line clicked; staged), Copy All, Paste Documents…, Collapse All, Expand All.
  Lines always wrap. Staging an edit keeps the folds and the scroll position.
- The JSON editors (the Row panel's JSON fields, Bull job data) use the same colours, and colour the Extended JSON
  wrappers of ObjectIds, dates and long numbers (`{"$oid": …}`) as the JSON view does. Above 100,000 characters only
  the whole lines around what is shown (a screenful either side, at least 4,000 characters) are coloured, as temporary
  attributes, again when the text scrolls or changes; nothing is left uncoloured above a size.

### Table view

- One row per document, numbered (the number counts across pages: row 1 of page 2 at 50 per page is 51), one column
  per top-level field: `_id` first, then in the order fields first appear in the
  page; at most 500 columns (the rest are counted in the bottom bar). A missing field is an empty cell; null is
  `null` in italics. Numbers, booleans, ObjectIds and dates have their own colour; dates are ISO 8601 in UTC; objects
  and arrays are a short one-line preview.
- A column of objects can be flattened one level from its header's menu (`address` → `address.city`,
  `address.zip`…), again for deeper levels, or all at once; values in it that are not objects keep a column of their
  own. Arrays are never flattened. A row stays one document, so sorting, editing and Copy Document keep working.
- A header click sorts on the server (`sort` becomes `{ field: 1 }` or `-1`, from the first page); the header shows the
  sort when it is on one field. The header menu also has Clear Sort and Copy Field Path.
- Double-click (or Return) on a cell edits that value (staged `$set`); on the row number or `_id`, the whole document. On a
  non-empty object or array it opens that value as a table of its own (drill-down); Edit Value… in the cell's menu
  still edits it whole, and the menu has "Open <field>" too.
- Drill-down, at any depth: an array of documents is a row per element with an `#` column (its index) and a column per
  key of any element, in the order they first appear (elements that are not documents go in a `(value)` column); an
  array of anything else is `#` / `value` rows; a single document (an object field, or the document itself from its
  crumb) is `key` / `value` / `type` rows, one per field, rather than one wide row. Double-click or Return on an
  object or array there goes one level deeper; on anything else edits it with `$set` on the full dotted path from the
  document root, arrays by index (`items.3.sku`). The edit is staged: every open level is rebuilt from the staged
  document, so the new value shows there, marked, and on the way back up; a level whose value is gone closes.
- Above a drilled level: Back, and the breadcrumb `collection › _id=<short> › field › [3] › subfield` (an ObjectId
  shortened to its last 8 hex digits, `_id=…d4e5f607`); each crumb
  goes back to its level (the `_id` crumb shows the document's fields). Crumbs are primary text, set apart by
  chevrons; under the pointer a crumb is underlined and the pointer is a pointing hand; the current level is semibold. ⌘[ goes back one level, and so does Escape
  while the grid has the focus (not while typing in a field). Going back restores the scroll position and selection the level
  was left with.
- Sorting (header click) and the filter field ("Filter these rows": rows with a cell containing the text, case and
  accents ignored) inside a drilled level are local to that level's rows; the server is not asked and the page stays
  as it is. Top-level paging is unchanged: Run, another page, a new sort or filter on the documents, and Reload all
  go back to the documents.

### Copy and paste

- Copy menu (bottom bar): Copy This Page as JSON (N) copies the documents shown. Copy All N Results as JSON… counts
  the query first (filter, projection and sort, no paging): above 1000 documents it asks; above 50,000 it refuses and
  points to Export. Its cursor reads 1000 documents per batch, with progress and Cancel.
- Paste Documents… (menu, or ⌘V in the tree, JSON or table view) reads the clipboard as a JSON array, one document, or
  one document per line (NDJSON, also documents one after another or separated by commas). A sheet shows how it read
  the text, the count, the first 5 documents, how many have an `_id`, how many of those (the first 5,000) are already
  in the collection, and repeated ones. Keep their `_id` (default: a document whose `_id` exists fails and is listed)
  or give every document a new one. Nothing is inserted before Insert.
- Inserts are unordered, in batches of up to 1000 documents or 8 MB of source text; a failing document does not stop
  the others. The result says "Inserted N of M documents" and lists the first 50 failures (document number and `_id`,
  or file line, with the server's message).

- Copy _id (Copia l'_id; with several documents Copy N _ids, Copia els N _id) copies `_id`s one per line: an
  ObjectId as its 24 hex digits, a string as it is, Int32 and Int64 as plain digits, anything else (Double, Decimal128,
  dates, documents, a string with a line break) as one line of relaxed Extended JSON. Tree: the document of the row
  clicked (the tree selects one row). JSON view: the documents the selection touches when the click is inside it,
  else the document of the line clicked. Table view: the selected rows; inside a drilled level, the `_id` of the
  document drilled into. Documents without `_id` are left out; with none, no item. Not in the shell's results table
  (it has no row menu) nor on the array lines of the JSON view.

### Duplicate and copy collections

- Duplicate… (a collection's menu in the sidebar) copies a collection into a new one in the same database. Copy
  Collection (same menu) remembers the collection (connection, database, name; in memory, for this run of the app) and
  puts its name on the clipboard as plain text, so ⌘V elsewhere pastes the name. Paste Collection “name”… (a MongoDB
  connection's menu, a database section's menu, a database row not open) copies it into a database of that
  connection, the same or another one. Paste is greyed, with the reason, while nothing was copied or the copied
  collection's connection is not connected, and absent on other engines. Views and `system.*` collections show the
  two items greyed with the reason.
- The sheet shows, before anything is written: From (connection with its tag, database, collection, about N
  documents, size, indexes besides `_id`, capped or time-series) and To (connection with its tag, database: an
  existing one or a new name, and the new name). Duplicate starts on the first free `name_copy`, `name_copy_2`…; Paste
  on the source's name, with Use “name_copy” when it is taken. The name is checked as typed: not empty, no spaces at
  the ends, no `$`, no null character, no leading dot, not `system.`, database and name together at most 255 bytes,
  and not a name already in the target (collection or view). A new database name: no spaces or `/\. "$*<>:|?`, under
  64 bytes, not admin, local or config. Copy the indexes is on by default.
- A copy always makes a new collection: there is no replace, merge or drop option. The name is looked up again just
  before, and `create` itself fails on a name in use, so a collection made meanwhile by someone else is not touched.
- Into a connection tagged Production the sheet shows the red box and a tick (“I want to create … in … of …, tagged
  Production.”), as restore and CSV import do; Paste stays off until it is ticked, and another database or name takes
  the tick away. Nothing is refused for being Production. Niu has no per-connection read-only setting; a connection
  file Niu can't save (written by a newer Niu) still connects as usual.
- The source is only read. The copy opens its own session on each connection (through the window's SSH tunnel), and
  the source's driver refuses, before sending, every command that is not on the read-only list (insert, update,
  delete, create, drop, createIndexes, collMod, an aggregate with `$out` or `$merge`…): “Refused: … would write, and
  this connection is only read here.” The window's tabs on both connections stay usable while it runs.
- What is copied: every document as BSON, as read (every type, every `_id`, field order); the collection's validator,
  validation level and action, collation, capped size and max, time-series options and `expireAfterSeconds`, and a
  clustered index; with the option on, every index but `_id_` with its options (unique, partial, sparse, TTL, text,
  2dsphere, hidden, collation…), made after the documents. Not copied (the report names the options left out):
  storage engine settings, index option defaults, change stream pre- and post-images, users and roles, search and
  vector search indexes, sharding. With a validator, documents are inserted with `bypassDocumentValidation` so ones
  the validator would refuse (written before it, or under `moderate`) are copied too; that takes the
  bypassDocumentValidation privilege on the target. It is not a snapshot: a document changed during the copy is copied as it is when read.
- Views (no documents of their own), `system.*` collections and collections with Queryable Encryption
  (`encryptedFields`) are refused with the reason, before anything is written. Capped collections are copied capped, in
  natural (insertion) order; time-series collections as time-series (the server rebuilds its buckets); both, and
  clustered collections, are read in natural order; others along the `_id` index (`hint: {_id: 1}`), so each document
  is read once even while others change.
- Running: one cursor on the source (`find`, then `getMore`, 1000 documents per batch; the server also ends a batch at
  16 MB); while a batch is written the next one is read, so at most two batches are held. Ordered inserts of at most
  1000 documents or 8 MB; a document the server refuses stops the copy. Progress: documents copied of the estimate,
  bytes, the phase. The query logs of both connections get one entry each (“Niu copy: …”), not one per batch.
- Cancel stops between batches and kills the source cursor; an error stops the same way. The report then says whether
  the target collection was created and how many documents it holds, and offers Keep It or Drop name. Drop removes only
  the collection this copy created: its UUID, read right after `create`, must still match, else nothing is dropped and
  the report says why. Before the collection is created (a taken name, a view, a lost connection) nothing is written
  and the report says so.
- The report lists documents, size, indexes made (and any the server refused, by name and reason; the copy still
  finishes), options copied and left out, time, and that the source was only read. Copy Report copies it.

### Export and import

- Export… (collection header, or the collection's menu in the sidebar): the current query (filter, projection and
  sort, every page) or the whole collection, each with its count; as a JSON array, NDJSON, or CSV (comma, semicolon or
  tab; UTF-8, optional byte order mark for Excel). A cursor reads 1000 documents per batch (`find`, then `getMore`,
  all in the query log). The file is written next to the target as a hidden `.name.niu-partial` and renamed
  over it only when complete: Cancel, an error or a closed connection deletes it and kills the server cursor, and a
  file that was there stays as it was.
- CSV export: nested fields become dotted columns (`address.city`), in the order they first appear (`_id` first);
  arrays, binary, regexes, timestamps, code, MinKey/MaxKey and dates outside 1600–9999 as compact Extended JSON; dates
  ISO 8601 with milliseconds; ObjectId as 24 hex digits; null as `null`; a missing field as an empty cell; an empty
  string as `""`. Fields are quoted as RFC 4180 says; lines end in CRLF. The columns are only known at the end, so the
  rows go to a hidden side file first and a second, local pass writes the header and pads every row.
- Import… reads JSON (an array or documents one after another), NDJSON and CSV (`.csv`, `.tsv`, `.txt`), 1 MB at a
  time. The sheet previews the first 20 documents as they will be inserted (CSV: per column, with the types found).
  CSV options: delimiter (detected from the first 64 KB), empty cells (left out, the default; `null`; or empty
  string; a quoted `""` is always an empty string), detect types (on by default; off: every cell is a string).
- Type detection for a CSV cell: `true`/`false` (any case) and `null`; integers without a leading zero or `+` → Int32,
  or Int64 beyond it (longer: text); a fraction or exponent, `NaN`, `Infinity`, `-Infinity` → Double; 24 hex digits →
  ObjectId; date and time with `Z` or an offset → Date; text starting with `{` or `[` that reads as Extended JSON → that
  value; anything else stays text (`007`, `+34…`, `2024-01-31`).
- Header: dotted names become nested fields; blank names `field<N>`; a repeated name `_2`, `_3`…; a column that is
  both a value and a parent (`a` and `a.b`) is refused before anything is inserted.
- Rows are never dropped silently: blank lines are skipped and counted; a row with more filled cells than the header,
  a document that does not read, or one the server refuses counts as failed with its line; cells that are not UTF-8
  are read as Windows-1252 and counted. A JSON file cut in the middle stops with a reason after the documents before
  it. The result: inserted N of M, failed K with the first 50 reasons; Cancel stops between batches (what was inserted
  stays).
- Round trip: JSON and NDJSON bring back every type exactly. CSV does not store types: an Int64 that fits in Int32 comes
  back Int32, Decimal128 comes back Double, and a string that reads as another type (`"42"`, `"true"`, `"null"`)
  comes back as that type. CSV cells starting with `=`, `+`, `-` or `@` are written as they are (no spreadsheet-formula
  escaping).

## Redis

- Keys are listed with `SCAN … COUNT 1000`, repeated until at least 500 keys have come or the scan ends; Load More
  continues. Pattern and type filters.
- Values: strings (with Format JSON), hashes, lists, sets, sorted sets and streams (last 200 entries); TTL can be set
  or removed (Persist).
- Console tab: one command per line.
- Valkey: the Redis kind connects to Valkey too (the kind picker says so). What the app sends is RESP2 only (no
  HELLO): AUTH (password, or user and password), SELECT, PING for the keep-alive, CONFIG GET databases and INFO
  keyspace (both optional: a refusal falls back to 16 databases), SCAN with MATCH, COUNT and TYPE, TYPE, PTTL, the
  value commands (GET, HSCAN, LRANGE, SSCAN, ZRANGE … WITHSCORES, XREVRANGE), MEMORY USAGE and OBJECT for Info, and
  EVAL for the queues' Lua scripts (`redis.call`, `cjson`, `bit`, LPOS with a fallback). None of these is known to
  differ on Valkey 7.2 or 8 (Valkey began as a copy of Redis 7.2.4). JSON keys need a JSON module on either, and are
  recognised by the type name `ReJSON-RL`: whether Valkey's own JSON module reports that name was not checked. Not
  tried against a Valkey server.

## Bull and BullMQ queues

- Queues are found under the prefixes of the connection (default `bull`): keys
  `<prefix>:<queue>:<wait|active|delayed|completed|failed|paused|id|meta|events|marker|prioritized|waiting-children>`,
  a job's logs `<prefix>:<queue>:<id>:logs`, or a numbered job hash `<prefix>:<queue>:<n>` (TYPE checked once per
  queue), so a queue whose jobs left every list (removeOnComplete, only completed or failed jobs kept as hashes) or
  that has no `meta` still shows. Every key under the prefix is looked at, a SCAN page (COUNT 1000) at a time, keeping
  only queue names; discovery is read-only (SCAN, TYPE, HMGET, EXISTS, LLEN, ZCARD) and runs on the connection's queue,
  never on the main thread. BullMQ when `meta` has a version or one of `events`, `marker`, `prioritized`,
  `waiting-children` exists.
- In the sidebar, under the database's Keys and Console: "Loading…" while the queues are being found, the error with
  Retry when that failed (it used to leave the queues out without a word), nothing when there are none. The queues
  are under one row, grouped by type or not: "Bull", or "BullMQ" when every queue found is BullMQ
  (`QueueBoard.title`), with the stack symbol (`SidebarSymbol.queues`, `rectangle.stack`, in the tools' neutral grey;
  its ink is the median's, so the icon slot is unchanged), its chevron and the count; the queues under it as before
  (pink tray, paused circle, waiting / active / failed counts). Its open state is kept under the key the Queues
  folder had (`f:<connection>:[<database>:]queues`), as every folder's; a search opens it and shows the queues whose
  name matches. Its menu: Open, Reload Queues. Choosing it opens the board.
- The board (`QueueBoardView`, one tab per database, titled as the row): a card per queue in a grid of as many
  columns as fit, each 300–330 pt wide. A card: the queue's name on one line (cut in the middle, whole in the
  tooltip) and "Paused" when it is; a 5 pt bar of its jobs in four parts, left to right and in proportion: completed
  (green), active (orange), pending (blue: waiting, prioritized, waiting children, delayed and paused) and failed
  (red); parts without jobs are left out, with a 1 pt gap between parts and at least 3 pt a part, taken from the
  widest (`QueueBoard.bar`), the grey track alone when it has none. A job that comes in is seen as a blue part that
  turns orange while it runs and joins the green (or red) one; widths animate over 0.35 s between reads; under it "● FAILED n" in red when it has failed jobs and "n Jobs" at the right, counts in the app's
  language with thousands separated. A click opens the queue, as its row does; its menu: Open, Reload Queues.
  Above the grid, filters: All, then Active, Waiting, Waiting children, Prioritized, Completed, Failed, Delayed,
  Paused (only the states the driver counts for one of the queues: a board of Bull queues only has no Waiting
  children or Prioritized), each with the queue view's state colour and, when not zero, the jobs in it across the
  queues; one lists the queues with jobs in that state. Not offered: stalled jobs (a worker's bookkeeping set, not a
  state a job is listed in) and repeatable jobs (schedules, not jobs).
  Colours: green and red (completed, failed) are a vivid pair chosen by eye, the same in light and dark, `#65C728`
  and `#FF4D4D`; orange and blue (active, waiting) are the shades the system gives with Increase Contrast (`#C93400` /
  `#FFB340`, `#0040DD` / `#409CFF`), on a card `#F7F7F8` / `#262628` with a track `#E3E3E6` / `#3E3E42`. Each part is
  at least 3:1 on the card and the track and the red text at least 4.5:1 on the card, except, knowingly, on a light
  card: the green is 2.0:1 (1.7:1 on the track) and the red 3.05:1 (2.55:1 on the track; its "FAILED n" text too).
  The bar repeats the card's own text (the self-test computes all of it). The bar is 8 pt with or without glass.
  Counts: `BullService.counts` (one LLEN or ZCARD per state, pipelined), one read per queue on the database's session
  queue, never on the main thread: when the board appears, with Reload (⌘R) and its Refresh button, and every 3 s
  while its Auto refresh is on (as a queue's tab: on by default, a tick skipped while a read is still running;
  the timer runs only while the board is on screen, and leaving for another tab keeps the choice). It is polling:
  nothing is subscribed to, so a change is seen at most 3 s late and a job quicker than that may never show as
  blue or orange. Each card changes when its own read comes back; a queue whose read fails shows "–"
  with the error in its tooltip, one that takes long keeps its last counts meanwhile (reads on one connection still
  run one after the other: a very slow one delays the ones queued after it).
  Checked offline by the `SelfTestQueueBoard` self-test (the parent's name, filters, cards, totals, bar, colours,
  column widths, reads that fail or take long, the real sidebar's rows) and the `queue-board` and `bull-jobs`
  screenshot views (twenty invented queues, `QueueBoardDemo`, no server).
- Jobs per page: 50, by state (waiting, active, delayed, prioritized, waiting children, completed, failed, paused).
  The job table (every state's): ID, Name, Created and Attempts as wide as their content and no wider
  (`BullJobColumns`, measured on their fonts and the titles of the app's language: ID a 7-digit id, Name a typical
  job name of about 24 characters, cut in the middle beyond with the whole name in its tooltip, Created a whole
  timestamp, Attempts its title), so every point of a wider window goes to the last column (Reason, Runs at or
  Progress; a failure's whole text in its tooltip): SwiftUI's table spreads its room over the columns that can still
  grow, and only that one can. A drag still narrows a column, and narrowing the window shrinks every column down to
  its minimum, as before; widths are kept while the tab's table lives, as before (the job table never used
  `ColumnWidths`, which the data grids have).
- Actions: retry, retry all failed, promote, remove, clean (all, or older than 1 hour), pause, resume, add job, edit
  job data. Each runs as one Lua script, so it is atomic.
- Auto refresh every 3 s, on by default (polling, no subscription); a tick is skipped while the previous refresh is
  still running. The timer runs only while the view is on screen: leaving for another tab stops it and coming back
  starts it again unless it was switched off. Closing the tab (or anything else that removes it) or disconnecting
  stops it.

- The sidebar's row of a queue shows the counts its open tab last read: each refresh of the tab (and so each job
  removed, retried, promoted, cleaned or added there, and the 3 s auto refresh) and Pause/Resume pass the queue's
  counts and paused state to the sidebar's copy (`BullQueueModel.onQueueChange` → `DatabaseSpace.updateQueue`).
  The board's reads do the same for every queue.
  Before, the row kept the numbers read when the queues were listed until Reload Queues. A queue without an open
  tab is still only read when the queues are listed.

## CSV

- A CSV connection is one file or a folder of `.csv`, `.tsv` and `.txt` files; each file becomes a table of an
  in-memory SQLite database.
- Delimiter: detected among `,` `;` tab `|` from the first lines (`.tsv` is tab), or set in the editor. The first row
  holds the column names unless the editor says otherwise. Text is read as UTF-8, or Latin-1 when it is not UTF-8.
  An empty value is read as NULL. A column is a number only when every value in it, in every row, can be written
  back as it was: INTEGER (whole numbers), REAL (decimals as the table gives them back, "12.5" or "3.0", or all with
  the same number of decimals, "84.80" and "59.00", which are written with that many decimals again, unless a value
  has more, which is never rounded) or NUMERIC (whole numbers beside decimals that are not whole, "3" and "4.5").
  "007", "+5", "1e3", "4.0" beside "5", or decimals of different lengths leave the column TEXT, so the file keeps them
  as they were (they sort as text). Before, a column was INTEGER or REAL when its first 5,000 values parsed as numbers,
  and a saved file got "84.8" for "84.80".
- Numbers written another way ("1.234,50", "1,234.50", "1 234,5", "1'234.5", "+275,00") are numbers too: the table holds
  them plain (1234.50), so they sort, add up and chart, and the file gets them back with the column's separators, signs
  and decimals, new ones included (`CSVNumberStyle`; `Core/CSVColumns.swift`). The rule is the same: every value of the
  column must be written back as it was. "1,234" or "1.234.567" alone may be read two ways or be a code, so such a
  column takes the decimal separator from the columns of its file that leave no doubt ("12,50"); when they do not
  agree, or there is none, it stays text ("1.234" stays a decimal, as ever). In a file with decimal commas "1.234" is
  1234. Always text when detected: whole numbers parted by spaces, and whole numbers with a plus sign and no negative
  value in the column (telephones).
- Text beside the numbers: a currency (a symbol, or an ISO code in capitals) or a percent sign that is the same in every
  value ("615,40 EUR", "-€5", "12,5 %") is let through when detected, and written again around each number. Any other
  word ("3 kg", "A1"), or two currencies in one column, leaves it text. A column chosen as Number takes the number of
  each cell whatever the text around it; a cell changed keeps its own text ("10 USD" stays in dollars) and a new one
  gets the most common. Not read, since the sign could be lost: brackets or a sign after the number ("(5,00)", "5,00-"),
  nor a cell with two numbers in it.
- The editor's Numbers card sets the separators for every file of the connection: `csv.decimal` (Detect, comma, point)
  and `csv.thousands` (Detect, none, point, comma, space, apostrophe). With one set, a value written another way is not
  a number. The same character for both counts as the decimal one; a point or a comma set for the thousands leaves the
  other for the decimals.
- Its Columns card lists the file's columns (a menu chooses the file of a folder), each with its first value, how the
  table holds it ("-1.346,20 → -1346.20"), and what it is read as: Detect (it says number or text, when the file is
  under 4 MB; of a longer one only the start is read here), Text, Number, or Date with the day or the month first.
  Saved in `csv.columns` as JSON, file name → column → kind; for a connection to one file the name is empty, so
  choosing next month's file keeps them. Columns are known by name. Connect in the editor of an open CSV connection
  whose settings or path changed connects again, so they apply at once (unsaved changes are asked about first); Save
  alone leaves it as it is until it is connected again.
- A column chosen as Number or Date takes what reads so and leaves the other cells as they are ("n/a", 29/2/2027).
  Dates are held as 2026-12-14 (type DATE), with their time after them, so they sort and chart by date; the file gets
  them back in its order, separator, padding and two- or four-digit year. Dates are never detected: the table would show
  them otherwise than the file. Cells the column's format would write another way ("007", " 3 ") are kept by row id
  (`CSVColumnFormat.originals`) and go back as they were unless their value changes.
- A column renamed keeps how it is written, and so do the others when one is added or removed
  (`CSVFileFormat.columns(for:)`). A number typed in SQL or in the grid with the file's own comma ("12,50") is stored as
  typed: right in the file, text in the table until it is read again. Tested by `SelfTestCSVColumns` (with csvwrite).
- A change to a table that came from a file reaches the file in the same operation, whatever made it: Save Changes in
  a table tab (edits, inserted and deleted rows), Structure (columns added, renamed or removed), Truncate, and any
  statement in a query tab. Which tables a statement writes is told by SQLite as it prepares it (an authorizer: INSERT,
  UPDATE, DELETE, ALTER, CREATE and DROP TABLE), not read from the SQL; a statement that changed no row and no
  structure writes nothing. A statement outside a transaction runs in a savepoint and the files are written before it
  is released; in a transaction (Save Changes, or BEGIN … COMMIT typed in a query tab) they are written just before
  COMMIT; a rollback writes nothing. A transaction ended other than by COMMIT or END (RELEASE of its outermost
  savepoint) is rolled back when it changed a file's table (`CSVDriver.run`).
- Memory and file are one operation: a file that cannot be written undoes the change in the table too, and the save
  (or the statement) fails saying why; a table tab keeps its unsaved changes. Why: changed on disk since Niu read or
  last wrote it (its modification time or size differ), no longer there (it is not made again), read-only, or a value
  Latin-1 cannot hold (the character is named; the file is not switched to UTF-8). Saving in a table tab over a file
  changed on disk asks: Overwrite (the file becomes the table with the changes) or Reload from File (the table is read
  again and its unsaved changes are discarded); elsewhere the message says to connect again. A file that already holds
  exactly what would be written is left alone. With several files in one transaction every file is checked and its
  temporary copy written before the first is replaced; should a rename fail after another succeeded, the message names
  the files written.
- The file is written as it was read: the same delimiter, header row (as it was in the file, spaces and repeated names
  included, while the columns are unchanged; the column names after a column is added, renamed or removed), encoding,
  byte order mark, line breaks (those of its first line) and final line break; a value is quoted only when it holds the
  delimiter, a quote or a line break, and a row of one empty value is written `""` (an empty line is not a row). NULL
  and an empty string are both written empty (both read back as NULL). A file in that form is written back byte for
  byte; otherwise what changes is: quotes around values that do not need them go, a value with a quote inside that
  was not quoted gets quoted, a row shorter than the others gets its empty fields, blank lines go, and every line
  break becomes the first line's. Rows are written in the table's order (`NOT INDEXED`: an index does not reorder the
  file).
- It is replaced atomically: a temporary file beside it (`.<name>.niu-<id>.tmp`), with the file's permissions,
  extended attributes (Finder tags) and ACL, then renamed over it; a symbolic link is followed and the file it points
  to replaced. A table dropped or renamed by SQL is no longer tied to its file, which stays as it was; a table created
  by SQL has no file. Indexes and triggers live only in the app (a CSV file cannot hold them); rows a trigger changes
  in a file's table reach that file. Importing into a CSV table is not offered. Tested by `SelfTestCSVWrite`.
- Before, changes stayed in memory until "Save Back to CSV File" (sidebar) wrote a table back, always as UTF-8 with LF
  line breaks, no byte order mark and the column names as header; that command is gone.

## BigQuery

- Datasets and tables are listed per project; a query returns at most 10,000 rows. Without a key file the gcloud
  sign-in of the Mac is used.
- Foreign keys (unenforced in BigQuery) are read from the dataset's INFORMATION_SCHEMA and followed like any other
  (see "Foreign keys"); keys pointing into another dataset are followed, into another project left out. The Row
  panel's "Referenced by" shows no counts on BigQuery, and only keys of the same dataset are found pointing at a table.
- Datasets open side by side like databases (see "Several databases open"). Each open dataset has a connection of its
  own whose queries carry `defaultDataset` (`bigquery.dataset` option), so `SELECT * FROM orders` in a dataset's
  query tab reads that dataset's `orders`; a qualified `other.orders` still reads `other`. The project's own
  connection sends no default dataset, unless the connection has a Default dataset (editor field, option
  `bigquery.defaultDataset`): that dataset opens on connect (the first listed when it is empty or not listed) and is
  the project connection's default dataset too.
- Location: before, the connection's Location was sent on every job, and a query on a dataset in another location
  failed with "Not found: Dataset p:ds was not found in location EU". Now a query job carries no location when there
  is no default dataset (BigQuery runs it where the datasets it names are); with one, that dataset's own location
  (`datasets.get`, read once per dataset and session), the Location field only when it cannot be read. If the
  "Dataset … was not found in location …" error still comes back, the job is sent once more in that dataset's own
  location. Results are then read with the job's own location (from its reference). Table browsing reads its
  metadata through tables.get / tables.list, which take no location.
- Checked offline only (the request bodies, paths, the location choice and the error recognition), not against
  BigQuery.

## Read-only connectors

- Steampipe uses the PostgreSQL driver with read-only transactions by default, foreign tables and plugin schemas.
  Steampipe and Pawrly skip the automatic COUNT after fetching a page. A full page enables Next.
- DuckDB uses the pinned C API through NiuDuck. The packaged library is opened only from the app's Frameworks
  folder. Each session has a database handle and a connection. Global SQL reads batches from a materialised result.
  The connection locks the external-access setting on open. The in-memory connection is independent per block.
- DuckDB results are read as text in chunks (`DuckDriver.streamAsText`): the statement is prepared for its column
  names and types (nothing runs), then runs once as `SELECT COLUMNS(*)::VARCHAR FROM (…) AS niu_rows`, DuckDB casting
  every column to text, and each chunk of up to 2,048 rows is read straight from its VARCHAR vectors (`duckdb_string_t`,
  NULLs from the validity mask). Reading value by value (`duckdb_value_varchar`) made DuckDB build a value and a C
  string per cell (a million rows: 0.52 s, now 0.31 s); it also crashed on a UUID and gave NULL for TIMESTAMPTZ,
  TIMESTAMP_S/_MS/_NS, lists, structs, maps, unions, enums, bits and arrays. A statement that can't be prepared or
  wrapped (SHOW, DESCRIBE, PRAGMA, a trailing comment after `;`, one that fails) is read value by value as before, in a
  new read-only transaction so its own error is the one shown; there, columns of other types are read through the
  same cast, or left empty when it can't be done.
- tools/duckdb.sh compiles the library from DuckDB's pinned source tarball (SHA-256 checked) without CMake:
  DuckDB's package_build.py lists the sources and unity files, as its language packages use it, and clang builds
  them in parallel. One architecture (`ARCH`: this Mac's own, in `.build/duckdb`, or the other one, in
  `.build/duckdb-<arch>`), -Os, with core_functions, parquet, json and httpfs linked in and
  DUCKDB_DISABLE_EXTENSION_LOAD, so INSTALL, LOAD and autoloading fail and nothing is downloaded. httpfs comes from
  duckdb-httpfs at the commit DuckDB 1.5.3 pins (its httpfs.cmake), described to package_build.py by a config the
  script writes (the repository's own lacks the curl client). Its TLS is OpenSSL 3.5 LTS and libcurl (HTTP only),
  both built from pinned tarballs and linked statically, so the hardened runtime never has to load a foreign
  library; curl checks servers against /etc/ssl/cert.pem, and OVERRIDE_ENCRYPTION_UTILS gives DuckDB OpenSSL's AES as
  DuckDB's own builds do. httpfs options (ca_cert_file, s3_*) are settings for SET, not open-time config: the driver
  locks the configuration on open, so S3 credentials come only from AWS_* variables or public objects. Only the
  duckdb_* functions load.c binds are exported (the list is read from its BIND lines), so -dead_strip drops the
  rest: about 28 MB stripped, against 107 MB for the official universal library, and some 5-10% slower on large
  scans. A stamp (the script, load.c and the clang version) skips the build; CI caches the result by the same files.
  Binding a new duckdb_* function in load.c rebuilds the library with that function exported.
- Pawrly reads JSON over HTTP, or invokes the local CLI for a named workspace. The CLI describes the projection
  and adds a null flag per field because its JSON output represents NULL as an empty string. Both modes cap each
  result at 100,000 rows and refuse partial results. The CLI receives SQL via standard input.
  HTTP results must explicitly report a boolean truncation flag and match the declared columns in every row.
  An omitted column is an invalid response, distinct from an explicit JSON null.
- OData shares the BC metadata, table and paging code. Its service root is the entity container, with no company
  or API family prefix. Authentication is anonymous or bearer. Only GET is supported.
- GraphQL: see "GraphQL" below.
- OpenAPI (`.openapi`): the connection's URL is a Swagger 2 or OpenAPI 3 document (JSON or YAML, at most 16 MB and
  5,000 operations, local `$ref` only), read with falciot-core's `FalciotOpenAPI`. Each GET operation is a table
  (`OpenAPIService`, named from its path: `/orders/{id}/lines` is `orders_by_id_lines`), in a folder per first tag when
  objects are grouped by type; its columns are the success response's properties, unwrapped from an `items`, `value`,
  `data` or `results` array. A table tab shows the operation's path and query parameters instead of the filter bar
  and sends one GET (bearer token if set); pages follow `next` / `@odata.nextLink`, a cursor, `offset`+`limit` or
  `page`+`pageSize`, same origin only. The API is at the document's first server, resolved against the document's
  address (OpenAPI's rule; no server is the address's root, and a NestJS `…/api/docs-json` without servers whose paths
  all start with `/api` keeps the prefix before `/api`); the connection's API base URL (`openapi.base`) replaces it.
  An answer that is not 2xx names the address asked without its query, and a 404 adds that setting.
  `OpenAPICatalog` downloads the document once per run and keeps its projection in the profile (never the document,
  tokens or examples): operations that left the document are kept until Remove in the alert, a document that cannot
  be read falls back to the last projection with a message, and Reload reads it again.
- The four connectors are available to Global SQL. MCP run_query stays disabled for them. The BC self-test
  covers the connectors too. Optional local fixtures use NIU_TEST_PAWRLY (workspace with data.demo),
  NIU_TEST_STEAMPIPE_PASSWORD (localhost port 29193 with csv.demo) and NIU_TEST_DUCKDB (fixture directory).
  `docker compose run --rm duckdb` (tools/connectors) also writes out/store.duckdb, a small invented store with keys,
  foreign keys and a view to try DuckDB by hand, and the same orders and customers as orders.parquet and customers.csv.

## GraphQL

In the sidebar an API connection (Business Central, OData, GraphQL) lists its company picker, its Console (GraphQL)
and its tables; with Group objects by type on the tables are in a Tables folder with their count, as a database's are,
else one list with the count beside the connection or database (`SpaceItems.api`).

A `.graphql` connection goes through the API backend (`BusinessCentralDriver`, as OData does), which hands every read
and write to `GraphQLAPI` (Drivers/GraphQLAPI.swift). No companies, one database (`graphql`). Read-only unless the
connection's `graphql.mutations` is "1" (Allow mutations) and it is not tagged production (`mutationsAllowed`).
- Schema: one introspection query per connection (`GraphQLAPI.introspection`, types, fields with their arguments,
  enum values, interfaces; descriptions left out to keep large schemas small). A server that limits query depth (an
  error whose message says "depth", as an HTTP error or in a 200 answer without a schema) is read with two shallower
  queries instead: the types with three levels of type references (`introspectionTypes`) and the fields' arguments
  with two (`introspectionArgs`), merged by `Type.field` (`mergeArguments`).
- Tables: each query-root field without required arguments that lists objects: a Relay connection (an object with
  `pageInfo` and `nodes`, or `edges { node }`, taking `first`) or a plain list. A list is read whole and paged in the
  app; a connection by `first`/`after`. The app rejects malformed rows and requires a nonempty cursor
  different from the current cursor when the server reports another page.
- Columns: the row type's non-deprecated fields without required arguments: scalars and enums as they are (lists of
  them as JSON), an object field with an `ID` `id` as `<field>.id` (a foreign key when a table lists its type and a
  root field reads it by id, `product(id:)`, or `node(id:)` with a fragment), any other object one level flattened
  (`price.amount`). Connections and lists of objects are not columns; they are the "Referenced by" side.
- A page's request lives in its address: the endpoint with `#niu-page:<base64 JSON State>` (table, columns, query,
  order, cursor), so `TableTab.reloadAPI`'s page links work unchanged. `Page.statement` carries the GraphQL document
  for the query log and the tab. Only the shown columns (plus `id`) are selected; `first` is the tab's page size, at
  most 250 (`GraphQLAPI.maxPageSize`). A table tab starts at the connection's Rows per page (default 50,
  `BusinessCentralDriver.tablePageSize`); its page menu offers 25, 50, 100, 250 and that size
  (`TableTabModel.pagePresets`), and a custom size is held to 250 (`tablePageMax`).
- Filters (`FilterGraphQL`) become the list's `query: String` in the common search syntax: `field:value` (snake
  case), `-`, `<`, `>`, `<=`, `>=`, `value*`, `field:*`, `OR`. Without a `query` argument any filter is refused.
  `id:"x"` is read by id instead, and `<field>.id:"x"` lists the parent's own field of this type
  (`customer(id:) { orders(first:, after:) }`): that is how a link and "Referenced by" open. Counts are not offered
  (GraphQL has no standard count), so "Referenced by" shows the links without a number.
- Sort: the list's `sortKey` enum value named like the column (`CREATED_AT`), else the value with the same words in
  another order, else the one value whose words are all in the column's; descending needs `reverse`. The columns it
  can't sort (`GraphQLAPI.canSort`) are known before asking: shown in `GridData.unsortable`, their title's tooltip
  says so and the header menu's Sort items are disabled; a click on such a title shows a notice ("This GraphQL API
  can't sort …") and keeps the rows and the sort as they were; a remembered sort it can't do is dropped on open.
- Errors: a field named in an error's path under the rows is remembered as refused for the table and the page is
  asked again without it (permission-scoped fields); `MAX_COST_EXCEEDED` halves `first` and retries; `THROTTLED`
  and HTTP 429 say to wait. HTTPS only (or http to this Mac), redirects not followed, the token in `Authorization`
  (`Bearer` added to a bare token) or in the header the connection names.
- Global SQL: a block is a GraphQL query sent as it is (a mutation is refused); its rows are the first list of
  objects in the answer, one level flattened; each column is typed from its values (`GraphQLAPI.jsonType`: Int when
  every value that is not null is a whole number, Float with a fraction, Boolean, otherwise String), so the final
  statement compares and sorts numbers as numbers.
- Console (`GraphQLConsoleTab.swift`, ⌘T or the sidebar's Console row): the selection or the whole document with its
  variables (a JSON object). `GraphQLAPI.operations` reads which operations the document defines (comments, strings and
  fragments skipped, by `GraphQLAPI.code`: Unicode scalars as a server lexes them, backslash escapes and `"""` block
  strings included, so `{ a(s: "\\") } mutation { … }` can't hide its mutation); a subscription is refused, a mutation only runs where allowed and after a confirmation showing
  what is sent. The answer shows as rows (its first list of objects) or as JSON; `errors` and any `userErrors` in a
  mutation's data show as the failure.
- Completion (`GraphQLCompletion`, pure, on the schema the connection has read, `GraphQLAPI.loadedSchema`; the console
  reads it once in the background when no read has): the document before the cursor is read as a stack of places
  (comments and strings skipped). In a selection: its type's fields (deprecated ones left out) and `__typename`; after
  `... on`, the types it may be. Inside a field's `(`: its arguments, then after `:` what the argument's type takes
  (enum values, `true`/`false`, the operation's `$variables`, `null` unless required); an input object's fields the
  same way, also inside lists. In the variable definitions, after `:`, the input types. At the top: `query`,
  `fragment`, and `mutation` where mutations are allowed (never in a Global SQL block). Choosing a field writes what
  it needs (`GraphQLCompletion.snippet`), the caret left where to type next (`|`): its required arguments
  `order(id: |) { id name }`, an object's braces `shop { name | }`, a connection taking `first` without required
  arguments `products(first: 10) { nodes { id title | } }` (or `edges { node { } }`), never an empty selection (up to
  two of the row's scalar fields, `GraphQLAPI.leafFields`), and opens the list again inside; nothing is added when `(`
  or `{` already follows. A document with an empty selection (`nodes { }`) is refused before it is sent, naming the
  field (`GraphQLAPI.emptySelection`), in the Console and in Global SQL blocks.
- Return in a code editor (`EditorNewline.plan`, every `CodeEditor` that does not run on Return): the new line keeps
  the line's indent, two spaces more when the line leaves a `{`, `(` or `[` open before the cursor; a closing one
  right after the cursor goes to a line of its own (`shop { | }` becomes three lines, the cursor indented between).
- Writes: `GraphQLAPI.mutation(verb, type:)` finds `<type>Update`/`Create`/`Delete` (or `update<Type>`, …) on the
  mutation root by name and shape: the id as an `id: ID` argument or a field of its one input-object argument, no
  other required argument; its payload selects `userErrors`/`errors` (with `field` when it has one) and the row's
  `id`. A column is editable when the update input takes it (`inputPath`: its own field, a nested input object's field
  for `seo.title`, `<field>Id` for a link `<field>.id`); the others stay read only (`ColumnDef.extra`). The table tab
  keeps `graphWrites` (update, create, delete) and is editable only with one of them. A row's change is a `Write` whose
  `graphql` is the mutation and `body` its variables (typed by the input: Int, Float, Boolean, lists and JSON parsed,
  the rest as text), shown in Review Changes. `GraphQLAPI.save` sends them one by one: no transaction, so a failure
  keeps those before it (`SaveOutcome.saved`, marked saved by `WorkspaceModel.applyPending`). A missing or null
  `data.result` cannot confirm a generated mutation. A created row's id is read back for Change History, whose restore sends the inverse mutation (`ChangeHistoryTabModel.graphRevert`)
  without checking the row first (GraphQL rows carry no version).
- Self-test: `SelfTestGraphQL.pure` always; `.live` and `.writes` against tools/connectors/graphql (graphql-core 3.2.5
  server with invented store data kept in memory, port 28081, token header X-Access-Token; its mutations take the id
  inside the input for products and orders and as its own argument for customers) when NIU_TEST_GRAPHQL is set
  (tools/connectors/test.sh). The write checks put every value back.

## Business Central

An API read as a database: the connection is under "SQL over API" in the connection editor (a second row of kinds, below
the databases; `DBKind.apiKinds`), and the sidebar shows it with the shapes of a database. Code:
`Drivers/BusinessCentralDriver.swift`, `UI/TableTab.swift` (`TableTabModel.api`), `Core/TableFilter.swift`
(`FilterOData`); the OData and catalogue pieces it shares with Falciot
Vola come from falciot-core (`FalciotBusinessCentral`: `OData`, `CSDL`, `BusinessCentral`).

- The shapes: each API family is a database (the standard API `api/v2.0` and its other versions, each extension's API
  `api/<publisher>/<group>/<version>` as `apiRoutes` lists them, and the web services `ODataV4`); each company of the
  environment is a schema (the sidebar's schema picker, which reads the same in every family); each entity set of the
  family's `$metadata` is a table (in the web services: the published pages and queries under `Company`). The
  family's columns are the entity type's properties, its key marked; navigation properties are not columns but
  foreign keys (below). `$metadata` and the companies are read once per connection.
- Sign-in: OAuth 2.0 client credentials of a Microsoft Entra app registration (client id in the User field, client
  secret in the Password field, kept as every password is). Token from
  `https://login.microsoftonline.com/<tenant>/oauth2/v2.0/token` with the scope
  `https://api.businesscentral.dynamics.com/.default`, kept until a minute before it expires. Advanced: another root
  (`bc.root`, for an on-premises server), the API opened first (the Database field, `config.database`, e.g.
  `api/<publisher>/<group>/v2.0`; one the environment does not list falls back to the first, the standard API; the
  arrow beside it lists the environment's APIs, read with the fields as they are, or by Test, or when an existing
  connection opens), token URL (`bc.tokenURL`), scope (`bc.scope`) and rows per page
  (`bc.pageSize`, 500), the read-only replica (`bc.readReplica`, "1"), extra headers (`bc.headers`, one `Name: value`
  a line) and extra query parameters (`bc.params`, one `name=value` a line, e.g. `$schemaversion=2.1`). The extra
  headers and parameters go with every request; a header Niu sets itself (Authorization, Accept, Content-Type,
  Prefer, If-Match, Isolation, Data-Access-Intent, Host…) is left out, and a parameter already in the address is not
  added again. Other options: `bc.tenant`, `bc.environment` (`production`), `bc.company` (the company shown
  first). The token and the secret only go over https, or plain http to this Mac (`BusinessCentralDriver.secure`: a
  local test server); a root or token URL elsewhere over http is refused before any request. A failed sign-in shows
  Entra's own `error_description` (its first line), never the body sent.
- Every read is a GET with the bearer token, and `Data-Access-Intent: ReadOnly` when the replica is on (writes never
  carry it); redirects are not followed (the token would go with them). Failed answers are worded by status (401, 403, 404, a redirect) with the server's OData
  `error.message`. The query log has a line per request (the path after the root; the token request as `POST` and its
  address without query).
- A table opens as a table tab, the one of a PostgreSQL table (Data mode only, so the header has no section picker):
  the same
  filter bar, grid, Row panel, Review Changes and footer.
  - Filters: the rows of the bar (column, operator, value) are compiled to `$filter` (`FilterOData.build`), each value
    written as its column's Edm literal (`OData.literal`: text quoted with `''`, numbers, booleans, guids and dates
    bare; an enum's member quoted); a value that does not read as its type is refused under its row. IN is an `or` of
    `eq`, BETWEEN `ge … and le`, NULL `eq null`, Contains / Has prefix / Has suffix `contains` / `startswith` /
    `endswith` (text columns only), Not contains `not contains`. LIKE is not offered (OData has none). A raw row is
    an OData expression (as after `$filter=`). The filter button's tooltip and the bar show the `$filter`.
  - The query: `$filter`, `$orderby` from the clicked column, `$select` when columns are hidden (the key always
    read), and `$count=true`, whose `@odata.count` is the total in the footer.
  - Pages are the server's: the first read asks `Prefer: odata.maxpagesize=<rows per page of the footer>`, the next
    page is the one `@odata.nextLink` names. The links read are kept per query (page number → link), so the arrows go
    forward by the next link and back by a kept one; `$skip`/`$top` are not used (OData recommends following the
    server's links). A next link is followed only on the server of the first read, without credentials in it, not read
    before, and at most 2,000 pages (`OData.nextPage`). Changing the filter, the order, the columns read, the page
    size or the company starts again at the first page.
  - While a page loads the grid is emptied (unless there are unsaved changes), so the old rows are not taken for the
    new ones. The footer shows the time and the bytes read.
  - Editing: the key and read-only properties cannot be edited. An edited row is a `PATCH` of the changed cells, a
    deleted row a `DELETE`, a new row a `POST` of the cells set (values typed by the column's Edm type,
    `BusinessCentralDriver.jsonValue`). `PATCH` and `DELETE` carry `If-Match` with the row's `@odata.etag` as read (or
    `*` when the row had none), so a row someone changed meanwhile is refused with 412 instead of overwritten. One
    change is one request; several go in one JSON `$batch` (`POST <family>/$batch`, `Isolation: snapshot`, relative
    URLs), which Business Central keeps all or none of; the first failed answer is shown with its statement. Saved
    changes read the page again (new etags). Review Changes lists them as `METHOD path body`.
  - Change History keeps the saved changes like a SQL table's, under the company as the schema: the key, the fields
    before and after; an inserted row's key is the one the server answered with (the POST's body, or the `$batch`
    answer's), and without it the row cannot be found again. A restore reads each row by its key
    (`BusinessCentralDriver.row`), says what changed since, and stages the opposite request (`ChangeRevert.odata`): a
    `PATCH` of the old values or a `DELETE`, with the etag just read, or a `POST` of a deleted row's values without the
    computed properties. Copy gives them as `METHOD table(key) {values}`.
  - Numbers: a decimal JSON reads as a double is shown as written (`75.6`, not `75.59999999999999`:
    `BusinessCentralDriver.number`).
  - Enum columns: Business Central names members with the characters an identifier may not hold escaped as
    `_xHHHH_` (the blank member is `_x0020_`). The grid, its value menu and the Row panel show them decoded
    (`BusinessCentralDriver.decodeName`); a filter or a write sends the member of the `$metadata`'s list that reads as
    the value typed, or the same escapes when none does (`encodeName`). Other text is shown as it comes.
  - Relations: a single-valued navigation property is a foreign key, its columns from its `ReferentialConstraint` or,
    without one, the `<navigation>Id` property of a one-column key (`BusinessCentralDriver.link`); outgoing keys are
    the table's own, incoming ones the other entity types' navigations to it. The Row panel's arrows follow them
    either way (the target tab opens filtered), and "Referenced by" counts with `$top=0&$count=true`. In the grid the
    incoming mark also sits in the row's key (`TableTabModel.apiRowKey`), whose menu lists every relation pointing at
    the row: they often point at another column (a document number) while the key is the first column.
- Choosing another company in the sidebar reads the open tabs' first page again in that company.
- Global SQL reads it: a block is `GET <table>?<options>` (`WITH c AT @bc AS (GET customers?$filter=balance gt 0)`),
  read in the open family and company, every page up to the row limit; any other method is refused before a request.
  The options are percent-encoded once (what is already encoded stays so). Column types come from `$metadata`
  (`BusinessCentralDriver.typeClass`). Completion in a block (`ODataCompletion`) comes from the space's catalog, read
  from `$metadata` (`BusinessCentralDriver.schemaCatalog`): the tables before the `?`; then the options; the columns in
  `$select`, `$orderby` (then `asc`/`desc`) and `$filter` (then the operators, a boolean's or an enum's values as the
  `$metadata` names them, then `and`/`or`); the relations in `$expand`. The list opens after `?`, `&`, `=` and `,` too.
  In the final statement a block's columns are those its `$select` names, else its table's.
- The MCP server's `list_tables` lists the families, companies and tables, `describe_table` an entity's columns, key
  and relations; `run_query` does not read it.
- Not offered: query tabs, Export and Import of rows, backups, SSH tunnels.
- Checked against a fake server on a loopback port (the self-test: invented companies, `$metadata` and rows), not
  against a Business Central environment. Taken from Microsoft's documentation and not verified here: the
  `apiRoutes` endpoint (`api/microsoft/runtime/beta/companies(<id>)/apiRoutes`; when it cannot be read, the standard
  API and the web services are listed alone), the `Data-Access-Intent` header, the web services' `Company('<name>')`
  addresses, `$count` on every entity set, and the `$batch` answer's `responses` shape (Microsoft Learn's
  "Using OData transactional $batch requests").

## Backup and restore

- PostgreSQL, MySQL, MariaDB, SQLite and MongoDB. SQL Server, BigQuery and Redis say "Backups are not available for
  …"; a CSV connection says to copy its files. Where: the connection's menu in the sidebar (Back Up…, Restore…), the
  database switcher's menu (for that database) and File ▸ Back Up Database… / Restore Database… (for the selected
  connection; a disabled item says why in its tooltip). Only on a connected connection.
- Restore on a connection tagged Production is allowed after a confirmation: the sheet shows a red box ("X is tagged
  Production. Restoring writes into Y on it.") with the tick "I want to restore into Y of X, tagged Production.", and
  Restore… is enabled only while it is ticked; choosing another target database takes the tick away. MCP stays
  read-only there.
- Two engines, chosen in the sheet:
  - Built-in (default): Niu's own, over a dedicated session with the connection's settings, so SSH tunnels and
    TLS work and nothing needs installing.
  - Official tool: pg_dump / pg_restore / psql, mysqldump / mysql, mariadb-dump / mariadb (falling back to the
    mysql-named ones), mongodump / mongorestore. Offered only when found; Niu never installs anything. Searched
    in: the executable chosen for that tool (below), the folder chosen in the sheet (kept in settings as
    `dumpToolFolder`; it may also name the executable), then PATH, then `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/homebrew/opt/libpq/bin`,
    `/opt/homebrew/opt/mysql-client/bin`, `/Applications/Postgres.app/Contents/Versions/latest/bin`. The sheet shows
    the tool's `--version` and warns when its major version is older than the server's (pg_dump refuses a newer
    server) or when a MySQL tool meets a MariaDB server or the other way round.
  - Each tool's executable can be set on its own (pg_dump, pg_restore, psql, mysqldump, mysql, mariadb-dump, mariadb,
    mongodump, mongorestore): a text field that takes a pasted path (Return), Choose…, and Clear. Kept in settings as
    `dumpToolPaths`. An explicit path wins over the folder and the search, and a wrong one is an error, not a
    fallback: it must exist, not be a folder, be executable, and answer `--version` with its own name first and a
    version (`/x/y says “…”: it is not pg_dump.`). A renamed copy of a tool is therefore refused. The row shows "Using <path> · <version>" or the error in red. Passwords
    never go in the arguments (below).
- Destination: a save panel; default name `<connection>-<database>-<yyyyMMdd-HHmm>.<ext>`. Extensions: `.sql[.gz]`
  (built-in SQL, mysqldump), `.dump` (pg_dump custom format, compressed by pg_dump), `.mongo.ndjson[.gz]` (built-in
  MongoDB), `.archive[.gz]` (mongodump), `.sqlite` (SQLite). "Compress the file (gzip)" is on by default where it
  applies; tools never compress themselves (mongodump runs without `--gzip`): Niu gzips their output stream.
- Files are written as a hidden `.name.niu-partial` (0600) next to the target and renamed over it only when
  complete. Cancel, an error or a lost connection deletes the partial file; a file that was there stays as it was.
- Progress: phase, current object (n of total), rows, bytes, elapsed; tool output (stderr) streams into the sheet. The
  report: what was written or restored, size and time, what was not carried, and for a failed restore the error and
  the line of the file where the failing statement starts. Copy Report, Show in Finder.
- Query log: one summary entry per phase (`-- Niu backup: N tables, N rows… → file`, `-- Niu restore: N
  statements from file`, `… with pg_dump …: exit N`), not every statement.

### What each backup carries

- PostgreSQL, built-in: plain SQL with the DDL rebuilt from the catalogs (it is not pg_dump), read in one
  `REPEATABLE READ READ ONLY` transaction, rows streamed 1000 at a time and written as multi-row INSERTs (at most 500
  rows or 1 MB each). Carried: schemas, extensions (`CREATE EXTENSION IF NOT EXISTS`, version not pinned), enum,
  domain and composite types, sequences (options, owner column, current value), tables (columns, types, collations,
  defaults, NOT NULL, identity, generated columns, UNLOGGED, storage parameters, comments), CHECK, PRIMARY KEY,
  UNIQUE, EXCLUDE and FOREIGN KEY constraints (added after the rows), indexes, views and materialized views (with
  data), functions and procedures, triggers (and whether they are disabled). Not carried (named in the file's
  `-- Not carried:` lines and the report when the database has them): owners and privileges, row-level security
  policies and the RLS switch, large objects, event triggers, publications, aggregates, operators, range types, rules
  other than views', foreign tables, extended statistics. Partitioned tables and table inheritance make it stop with
  a reason (use pg_dump).
- MySQL and MariaDB, built-in: `SHOW CREATE TABLE / VIEW / TRIGGER / FUNCTION / PROCEDURE` (and MariaDB's `SHOW CREATE
  SEQUENCE`), rows as INSERTs, read inside `START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY` (consistent for
  InnoDB; tables of engines without transactions are read as they are and listed in the file). The file runs with
  FOREIGN_KEY_CHECKS off. DEFINER clauses are removed (objects belong to the account that restores). Not carried:
  events, accounts and privileges, history rows of MariaDB system-versioned tables.
- Values are written as the server returns them as text: quoted and cast by the server for most types (dates, JSON,
  arrays, PostgreSQL bytea as `\x…`), numbers bare unless they are not plain digits (NaN, Infinity, money and `-0`
  are quoted, so `-0` is not turned into 0), PostgreSQL booleans as TRUE/FALSE, MySQL binary strings, BIT and
  geometry as `X'…'`. The live self-test checks every column type round trip, row by row.
- SQLite: `VACUUM INTO` a copy of the database file (everything in it, at one moment).
- MongoDB, built-in: one file per database, one line each, gzip optional:
  `# niu-mongo-backup v1`, `# niu:source {…}`, `# niu:objects {…}`, then per collection
  `#collection {"name":…,"type":…,"options":{…},"indexes":[…]}`, its documents as relaxed Extended JSON (every BSON
  type comes back as it was), `#end {"name":…,"documents":N}`. Options (validators, capped size, collation, time
  series) and indexes (all but `_id_`) are carried; views carry `viewOn` and `pipeline` and are created last. Each
  collection is read when its turn comes (not one snapshot of the database). Not carried: users and roles,
  `system.*` collections.
- Official tools: pg_dump `--format=custom` (everything pg_dump carries); mysqldump / mariadb-dump
  `--single-transaction --routines --triggers --events --hex-blob --default-character-set=utf8mb4` (plus
  `--set-gtid-purged=OFF` for MySQL's own mysqldump); mongodump `--db=<db> --archive`. Known tool limit: mysqldump
  writes a DOUBLE `-0` as `0` (seen with MySQL 8.4's tools); the built-in engine keeps it.
- A SQL file Niu writes starts with `-- Niu backup v1 dialect=<postgres|mysql>`, `-- niu:source
  {connection, database, server, created}` and `-- niu:objects {tables, views, …}`; the restore sheet reads these
  (up to the first 1 MB) to say what the file is. Its DROP statements sit between `-- niu:drops-begin` and
  `-- niu:drops-end`.
- These files are recognised by their shape, not by the app's name: a first line `-- <Name> backup v1 dialect=…` or
  `# <name>-mongo-backup v1` with one word as the name, and directives `<word>:` with one lowercase word. Files this
  app wrote under another name are therefore described and restored the same way.

### Restore

- The sheet recognises: Niu SQL (by its first line), a pg_dump archive (`PGDMP`), a mongodump archive, a Niu
  MongoDB file, a SQLite database file, and any other `.sql` (run best effort, with a warning that it was not written
  by Niu). gzip is detected by its bytes, not the name.
- Target: the connection's database (or another one of the server) or a new database, created first. Before running,
  the target is inspected: an empty one restores at once. A non-empty one gets a confirmation inside the sheet that
  says what is there (tables, views, other objects) and which objects of the file already exist. Nothing is dropped
  unless "Drop them first" is ticked; then only the file's objects that exist are dropped (its DROP section), nothing
  else.
- Built-in: the file is read and split a block at a time (quotes, dollar quotes, comments, `DELIMITER` for MySQL files,
  `BEGIN … END` trigger bodies for SQLite), never held whole. PostgreSQL and SQLite run everything in one
  transaction: the first error or Cancel rolls it all back. MySQL and MariaDB commit each CREATE, ALTER and DROP at
  once, so what ran before an error stays (the sheet says so before starting). MongoDB inserts in batches; what was
  restored before an error stays. SQLite database files are copied over the connection's database with SQLite's
  backup API, in one step.
- Official tools (only for files they made, or foreign `.sql`; Niu's own files always use the built-in engine,
  which runs their DROP section only when asked): pg_restore `--single-transaction --exit-on-error` (with `--clean
  --if-exists` when dropping; owners in the archive are kept), psql `--single-transaction --set=ON_ERROR_STOP=1 --no-psqlrc`, mysql
  / mariadb `--binary-mode --local-infile=0`, mongorestore `--archive` with `--nsFrom/--nsTo` into another database (`--drop` when
  dropping). A non-zero exit is a failure, with the tool's last lines.
- Client commands in a foreign file. psql runs the backslash commands of a file on this Mac (`\!` runs a program,
  `\copy`, `\o`, `\w`, `\g file`, `\lo_export` write files, `\i`, `\lo_import` read them, a back-quoted argument
  runs a program, `\connect host=…` would send the password elsewhere). Before psql runs, the file is read
  (`PsqlScan`, streamed, gzip too, nothing done yet): an allow-list lets through only what pg_dump and pg_dumpall
  write and that touches nothing outside the database (`\restrict`, `\unrestrict`, `\connect` to a database of the
  same server by name, `\set`, `\unset`, `\echo`, `\qecho`, `\warn`, `\encoding`, `\pset`, `\timing`, `\x`, `\q`,
  none with a back-quoted argument). The reading follows psql's lexer (quotes, E'' strings, $tag$ bodies, nested
  comments, `\\`, statements that end only outside parentheses and BEGIN ATOMIC bodies, COPY … FROM stdin data up to
  `\.`) and also reports what would make psql read the file differently from it: a change of
  standard_conforming_strings other than `SET … = on`, a client encoding whose bytes can be a backslash (SJIS, BIG5,
  GBK, UHC, GB18030, JOHAB…), text after `COPY … FROM stdin;` on its line, a backslash in COPY data that is not a COPY
  escape. If anything is found the restore stops before connecting, and the sheet lists the first five (line and
  command) with "Cancel" as the default button and "Run Them and Restore" beside it; that runs the file unchanged.
- A file found clean whose only backslash commands are its own whole-line `\restrict`/`\unrestrict` (every pg_dump plain
  file; restricted psql would refuse even a harmless `\set` or `\connect`, so a file with those runs with the reading
  alone) runs restricted when the psql has `\restrict` (17.6, 16.10, 15.14, 14.19, 13.22 and later): the
  first line psql reads is `\restrict niu<random> \\ ` followed by the file's own first line (so psql's line numbers
  stay the file's), and the file's own `\restrict`/`\unrestrict` lines (pg_dump 17.6+ writes them; psql refuses a
  second restriction) become empty lines. psql then refuses every backslash command itself, whatever the reading
  missed (checked with psql 18.7: `\!` after it fails with "backslash commands are restricted", exit 3, the
  transaction rolled back; COPY data still loads). An older psql has only the reading.
- mysql and mariadb read a restore from standard input with `--binary-mode`, which turns their own commands off
  (`system`, `\!`, `source`, `tee`, `pager`, `connect` fail as SQL errors; `delimiter` keeps working; checked with
  mysql 8.4 and mariadb 11.8), and `--local-infile=0` refuses `LOAD DATA LOCAL` (both clients refuse it with that
  flag; checked). No reading is needed for them.
- Secrets never go in an argument list or the sheet: `PGPASSWORD` in the tool's environment (and `--no-password`);
  for MySQL and MariaDB a temporary 0600 option file given as `--defaults-extra-file`; for mongodump/mongorestore a
  0600 YAML given as `--config` (with the password, or the whole connection string). Temporary files live in a 0700
  folder of their own and are removed afterwards. Tool output is shown with the password (and its URL-encoded form)
  taken out. The tool's environment is the app's without the SSH helper's variables and any inherited `PGPASSWORD`,
  `PGPASSFILE` or `MYSQL_PWD`.
- Through SSH the tool connects to the tunnel's local port (`-L`). A MongoDB connection string through SSH is refused
  for the tools ("use the built-in engine, or host and port"): the tool would connect to the string's hosts itself,
  round the tunnel. TLS: the tools get the connection's decision (see TLS certificates). Checked:
  `PGSSLMODE=verify-full` with `PGSSLROOTCERT=system` (libpq 16+; older libpq uses its own root file) and, through a
  tunnel, `--host=<real host>` with `PGHOSTADDR=127.0.0.1` so the name checked is the real one; mysql
  `--ssl-mode=VERIFY_IDENTITY --ssl-ca=/etc/ssl/cert.pem` (`VERIFY_CA` through a tunnel: the tool only knows
  127.0.0.1); mariadb `--ssl --ssl-verify-server-cert --ssl-ca=/etc/ssl/cert.pem` (it checks the name, so through a
  tunnel it fails unless the option is on); mongodump/mongorestore `--ssl` plus the connection's CA file. "Don't
  check": `PGSSLMODE=require`, `--ssl-mode=REQUIRED`, `--ssl --skip-ssl-verify-server-cert`, `--ssl --tlsInsecure`.
  Without TLS as before (`prefer`, `PREFERRED`, `--skip-ssl`).
- The tool is run and waited for (`ToolRunner`, which polls for Cancel every 50 ms) on a GCD thread of its own
  (`onBlockingThread`), never on Swift's concurrency pool: that pool has one thread per core and also serves MCP
  requests, the JSON view's layout and exports, so a backup of an hour must not hold one of them. The same goes for
  each tool's `--version` when the sheet looks for the tools, and for `ssh -G` in the connection editor; `offMain`
  stays for CPU and file work.
- Cancel stops the tool's whole process group (SIGTERM, then SIGKILL) and removes the partial file. After a restore,
  the sidebar and catalog of the connection are refreshed; open tabs are left alone.

## SSH tunnels

- One tunnel per connected saved connection: every database opened beside the first (each on a connection of its
  own) reaches the server through the same tunnel (`SharedTunnel`, counted): it starts with the first and stops when
  the last of them closes.
- PostgreSQL, MySQL, MariaDB, SQL Server, MongoDB and Redis can go through SSH; SQLite, CSV and BigQuery ignore the
  SSH settings. MongoDB goes through SSH in both forms (server fields, connection string `mongodb://` or
  `mongodb+srv://`).
- The tunnel is the Mac's own `/usr/bin/ssh`, so `~/.ssh/config` (aliases, ProxyJump, IdentityFile, Include,
  Match…), the agent, `known_hosts` and the keys work as in Terminal. The SSH host is passed to ssh as typed, so a
  `Host` alias alone is enough; only what the person filled in is added. Command: `ssh -N -L 127.0.0.1:<local
  port>:<db host>:<db port> -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ConnectTimeout=15
  [-o StrictHostKeyChecking=accept-new] -o ControlMaster=no -o ControlPath=none [-l user] [-p port] -- <ssh host>`.
  An empty user, an empty key and port 0 or 22 are left to ssh (new connections start with port 0, shown as 22 or the
  config's `Port`); so 22 can't override a `Port` from the config. A ControlMaster from the config is never reused:
  the tunnel is always its own. Options given with `-o` don't reach the ProxyJump hops: those follow the config only.
- MongoDB adds `-D 127.0.0.1:<second local port>` to the same ssh: a SOCKS5 proxy. The driver reaches every server
  through it by name (SOCKS5 CONNECT with the name, address type 3), so the SSH server resolves and connects each one:
  the field's host, the hosts of a `mongodb://` string, the servers of a `mongodb+srv://` name, and the primary a
  replica-set member names. Member names are never resolved on the Mac. A `-D` channel is the same `direct-tcpip`
  channel as `-L`, so the SSH server needs nothing more than for `-L` (`AllowTcpForwarding`). The `-L` port stays,
  pointing at the field's host (or the string's first host), for the official backup tools (see Backup and restore).
- DNS with a tunnel: the SRV and TXT records of a `mongodb+srv://` name are looked up on this Mac (ssh forwards
  connections, it answers no DNS questions), so the name must be public DNS (or resolvable here); only the member
  names go to the SSH server. A name that only the SSH server's network knows can be given as a `mongodb://` string
  listing the members.
- Before starting, `ssh -G` (with the same `-F`, `-l`, `-p` and host; 5 s at most) gives the effective settings. They
  decide host-key checking and word the errors; they are never passed back to ssh. `-G` evaluates `Match exec`
  lines, as ssh itself would a moment later. If `-G` fails (a broken config), connecting fails with its message.
- Host keys: when the config leaves `StrictHostKeyChecking` at ssh's default (`ask`), a host not yet in
  `known_hosts` is accepted and recorded; a `yes`, `no` or `accept-new` from the config is kept (`yes` refuses an
  unknown host, and the error says how to add it). A host whose key changed is refused, for the server or a jump host,
  and the error names it and gives `ssh-keygen -R '<host>'` and the offending `known_hosts` line.
- Nothing to type (no SSH password, no passphrase): `BatchMode=yes` (agent and keys only, never a prompt). With
  either: `NumberOfPasswordPrompts=1`, and with a password and no key file the password is tried first
  (`PreferredAuthentications=password,keyboard-interactive,publickey,…`) so a full agent doesn't hit MaxAuthTries.
  Both reach ssh through `SSH_ASKPASS` (`SSH_ASKPASS_REQUIRE=force`) pointing at Niu's own binary: a prompt
  for a passphrase gets the passphrase; a password prompt gets the password only when it names the server's
  `user@host` (from `-G`, `HostKeyAlias` first) as a whole (after the start, a space or `(`, before `'`, `)`, `:`, a
  space or the end), so a jump host asking for its own password is refused instead of being given the server's, also
  when its account contains the server's (`u@10.0.0.10` for `u@10.0.0.1`, `xu@h` for `u@h`). Anything else is refused. The secrets are never in an argument list or on disk, only in
  the environment of the supervisor, ssh and the askpass child.
- Authentication in the editor: "Key or agent" (key file optional; empty means the config's `IdentityFile` and the
  agent) or "Password" (asked when connecting if empty). A private key goes as `-i <key> -o IdentitiesOnly=yes`.
  Accepted: `~/…`, an absolute path, or a bare name found in `~/.ssh`; a key file that doesn't exist here falls back
  to the agent and the `~/.ssh` defaults.
- When the server refuses the login and something can be typed, a sheet asks for it and connects again: the SSH
  password (password mode, none given, and the server offers `password` or `keyboard-interactive`) and/or the
  passphrase of an encrypted key (the key file, or the config's `IdentityFile` lines). Only what wasn't already typed
  in this run is asked. The passphrase lives in memory until the app quits and is never saved; the sheet gives the
  `ssh-add --apple-use-keychain <key>` line that stops the question for good.
- SSH host, SSH user and database host may not start with `-` or contain spaces or control characters. An IPv6
  database host is bracketed in `-L`.
- Local port: a free `127.0.0.1` port the kernel picks when the session is created (MongoDB: two, the SOCKS one
  different); the SQL and Redis drivers connect there, and the connection keeps showing the real host. TLS keeps
  working: the drivers send the real host as the TLS server name (SNI) and check the certificate against it
  (`ConnectionConfig.tlsHost`, set on the copy the drivers get, never saved); SQL Server's login server name is the
  real host too. MongoDB keeps the
  real names: SNI and the certificate check use the server's own name, and a member that points to its primary is
  followed through a new connection over the same tunnel.
- Opening waits up to 30 s for the local port to accept (ssh listens only after logging in); otherwise "didn't open
  in 30 s" with ssh's last lines. If ssh exits first, its error is shown with a hint where one applies: host key
  changed, unknown host with strict checking, a name that doesn't resolve (an alias not in the ssh config, with the
  file named; a `HostName` that doesn't resolve; the jump host's name), the jump host refusing the login or failing,
  password or passphrase refused, key file not found, the server dropping the connection before the login
  (OpenSSH 9.8+ `PerSourcePenalties` after failed logins, or MaxStartups: wait and retry), local port taken. The check opens and closes one forwarded
  connection, which some servers log as aborted.
- When the database connection fails after the tunnel opened, ssh is stopped (a retry starts a fresh one); if the SSH
  server couldn't reach the database, the error starts with "Through SSH, <ssh host> couldn't reach <host>:<port>: …"
  (ssh's own reason), then the driver's error (which only saw the connection close, often in the TLS handshake). When
  the SSH server couldn't resolve the name, a hint follows; for MongoDB it says that the host of a `mongodb+srv://`
  address names a cluster with no address of its own and that the whole string should be pasted instead. OpenSSH's
  `-D` sends no SOCKS reply when the SSH server can't connect, so the MongoDB driver watches ssh's stderr while it
  waits (every 0.2 s) and fails as soon as the forwarding error appears; forwarding errors are forgotten before each
  server is tried.
- Process layout: the app starts itself with the hidden `--ssh-supervise <app pid> -- /usr/bin/ssh …`, which runs ssh
  in a session of its own (no terminal, only stdin/stdout/stderr inherited). The supervisor watches the app's pid with
  kqueue and ends ssh however the app ends (quit, crash, kill): SIGTERM, then SIGKILL after 2 s. Only a SIGKILL of
  the supervisor itself would leave ssh behind. The askpass helper is the other hidden mode of the binary.
- A dead link: ssh exits after 3 unanswered keep-alives, 30 s apart. The next call on that connection starts the
  tunnel again on the same local port before it runs.
- Closing (disconnect, quit) closes the drivers first so their goodbye goes through, then stops the supervisor and
  waits up to 3 s for it. Quitting closes every connection (the window's and MCP's) and waits for them 1 s at most in
  all; whatever is still running then is ended by the supervisor when the app is gone. Verified: PostgreSQL 18, MySQL 8.4 and MariaDB 11 through an OpenSSH bastion with a key; the
  supervisor and the local port go away on close.
- Tests: `NIU_SSH_KNOWN_HOSTS` (`-o UserKnownHostsFile=`) and `NIU_SSH_CONFIG` (`-F`, and the file the
  editor reads aliases from) replace the person's files; the hidden `--ssh-tunnel-check` opens a tunnelled connection
  described by `NIU_TC_*` variables. The live selftest (`NIU_SSH_TEST=1`) runs against a fixture config:
  alias only, Include, Match, password, encrypted key, ProxyJump, a broken jump host, an unknown alias, strict
  checking and a changed host key. `--ssh-tunnel-check` also takes `NIU_TC_TLS=1`, `_AUTH_SOURCE`,
  `_TLS_CA_FILE`, `_TLS_INSECURE`, and for MongoDB prints the server it ended on.
- MongoDB live selftest (`NIU_MONGO_SRV_TEST=1`, variables in `SelfTestMongoSRV`): a three-member TLS replica set
  with a CA of its own, reachable only from the SSH server, its names unknown to this Mac's DNS, user in `admin`.
  Checked: server fields naming a secondary (the primary is reached through the tunnel and a write lands), a
  `mongodb://` string, `mongodb+srv://` as a managed service gives it (database in the path, `ssl=true`; SRV and TXT
  from a resolver of the test, so `authSource=admin` comes from TXT), `tlsCAFile` in the string, and each failure:
  no CA file, a name the certificate lacks, TLS off, the cluster name as host (under 5 s), a wrong password, no SRV
  record. Verified against MongoDB 7.0 through an OpenSSH bastion (linuxserver/openssh-server).

## Pivot and Chart views

A table tab, a query tab's result and Global SQL's result have three views of the same rows, chosen in the bar under
them: Grid, Pivot and Chart (`ResultView`, `SummaryModel`, kept by the tab).

- `Summary.make` (Core/Summary.swift) works on the rows the grid already holds, never on the server: one or two
  to four columns down, none to two across, and one to four values (the row count, or Count / Count distinct / Sum /
  Average / Minimum / Maximum of a column). A table tab's summary is of its page; the pane says so when the page is not everything.
- More than `SummaryModel.inline` rows are summarised off the main thread: the pane keeps the last summary under a
  `RunningOverlay` (Cancel goes back to the grid), and a summary no longer wanted is cancelled.
  Those rows are told apart by where they are kept, not by the grid's version (`SummaryModel.held` keeps them
  there, so a change to the grid's rows goes to a copy): a query's result shown through another model, once it is
  known whether it can be edited, is not summarised again.
- A column is treated as dates only when every value in it starts `yyyy-mm-dd`; then it is grouped by year, quarter,
  month or day. Numbers are plain decimal texts, summed as `Decimal`. Nothing here depends on the driver's types.
- Until the person chooses, `SummarySpec.suggested` picks the first date column (else the text column with the fewest
  values) and the sum of the first number column that is not a key (else the row count).
- The pivot is drawn by `DataGrid` (`SummaryFormat.grid`): with several columns down, a group's name is written on
  its first row only; totals are the last row and the last columns (one per value).
- A click on a pivot's column title orders its rows by that column (`SummaryModel.pivotSort`, applied in
  `SummaryFormat.grid`): names or values, rows with no value last, the totals row always last, and every row then
  carries its group's names. Without a click the arrow sits on the title the Order pop-up follows. Changing the
  summary or the Order pop-up clears the click. The chart draws its groups in the same order (`SummaryPlot(sort:)`);
  a stretch marked on it is then a list of groups, not a range.
- Colours (a button at the right end of the pivot's bar, on by default; `pivotTinted` in the settings, for every
  pivot; the `pivotColours` of 0.7.0 and 0.7.1, off by default, is not read, since it was saved without being chosen) tints each value's cell: the larger, the stronger, blue above zero and orange below, nothing at zero
  (`GridData.heat`, `HeatColours`). Each value summed is measured with the largest of its own; the totals have none.
- The pane asks its window for no room of its own (a fixed ideal size, no minimum, its note two lines at most): a
  window grows to its content's smallest size and then cannot be made smaller (`SelfTestSummary.sizes`). Across, at most `Summary.maxColumns` groups.
- The chart (Swift Charts, `SummaryChart`) draws the same summary: bars (lying down for names, standing for dates),
  lines, areas or a pie; it keeps the largest groups (`SummaryPlot.limit`) and says how many it left out.
  Resting the pointer on a group shows its values in a card; on a pie's slice (`SummaryChart.sector`), its value
  and its percentage of what is drawn.
- A chart's series and a pie's slices have twelve colours of their own (`SeriesColours`), as many as are ever drawn, so
  none comes twice; Charts' own seven started again at the eighth. Any two are at least 14 apart (OKLab, times 100).
- Bars that lie down: a line of 30 points per group (`SummaryChart.line`), the plot with a height of its own, so a
  legend of any height takes none from the bars. The names are drawn beside the bars by the chart's overlay, in a
  column as wide as the longest (`namesWidth`, up to a third of the pane, then cut in the middle): the axis's own
  labels are off, because Charts on macOS 27 puts them over the bars, inside each group's height.
- A drag over the chart (not the pie) marks a stretch of its groups (`SummaryModel.marked`); a click marks one, a
  click on it again clears it. `SummaryFilter.condition` turns the marked groups into a condition on the columns
  down: grouped dates as `col >= first day AND col < first day after` (so times on the last day are kept), numbers
  and single dates in order as `BETWEEN`, names as `IN (…)`, NULL as `IS NULL`; several columns down, one `AND`
  group per marked group. Open as SQL puts `SELECT * FROM table WHERE (its filter) AND (…)` in a new query tab for a
  table, and the result's statement wrapped as a derived table for a query tab; Global SQL only copies the condition.
  Nothing runs until the person runs it. In a table tab, Filter makes the stretch the table's filter and reloads
  (`TableTabModel.filterByMarked`): `SummaryFilter.rules` gives rows for the bar when one column's single stretch
  says it (`>=` and `<` for dates, BETWEEN, `=`, IS NULL); ticked rows on the same column are unticked, not removed;
  anything else goes in as one SQL row. A bar joined with OR that has rows ticked gets one SQL row instead, the filter
  in use AND the stretch, and its other rows unticked: joined with OR the stretch would add rows, not narrow them.
- Run as Pivot (a query tab's header; one statement that only reads) never loads the statement's rows: it reads
  its first `SummarySQL.sample` rows (`SELECT * FROM (statement) AS src LIMIT n`, TOP on SQL Server), which give the
  columns and what each holds, and shows the Pivot. The summary is then the server's (`SummaryModel.remote`,
  `SummarySQL.make`): the statement as a derived table with one GROUP BY (three more, by row, by column and of
  everything, when a Count distinct is asked, since those totals can't be added up), put in order by
  `Summary.assemble` as a local one. Dates are grouped by the start of the column's text (`SummarySQL.group`), the
  way `SummaryDates.label` names them. Nothing is asked of the server until Summarise is pressed: a change of
  what is chosen keeps the last summary and says so. A failure shows the server's message. Run reads every row
  again and the summaries are local. On SQL Server a statement can't hold a WITH or a bare ORDER BY inside another:
  `QueryRewrite.nested` puts the WITH's definitions first and the statement after them as one more (`niu_src`), and
  ends an ORDER BY that no TOP or OFFSET allows with `OFFSET 0 ROWS`. Inside another statement a column is known by
  its name alone: when the first rows show columns of the same name or without one, the tab names them and asks
  for an AS (`SummarySQL.unusable`); when the engine refuses the statement for it (MySQL, SQL Server), the same is
  said under the server's message. Verified on SQLite only; the text casts for PostgreSQL, MySQL, SQL Server and
  BigQuery, and what `nested` writes for SQL Server, are untested against those engines.
- A table tab whose page is not every row (and that is read with SQL) has the server's summary too: of
  `SELECT * FROM table WHERE its filter` (`TableTabView.summarySource`), asked with Summarise; a table whose page
  holds everything is summarised from the page at once, as before. Its Pivot bar has Open as SQL as well.
- Open as SQL in a query tab's Pivot bar opens the summary as a GROUP BY statement to read and change
  (`SummarySQL.readable`: one row per group down and across), for a server's summary and for a local one.
- Checks: `NIU_SELFTEST_ONLY=summary`; scenes `table-pivot`, `table-pivot-two`, `table-chart`, `table-chart-lines`,
  `table-chart-pie`, `table-chart-marked`, `table-chart-series`, `table-chart-names`; `table-pivot-year` and `table-chart-year` (a year of invented orders, the
  sidebar hidden) are the website's, as `schema-map-orders` and `schema-map-join` are the Schema Map's.
- A query tab shows `RunningOverlay` over its results while a run is under way; Cancel stops waiting (the run's
  results are dropped when they arrive). `NIU_SELFTEST_ONLY=bigresult` runs a two-million-row query on a temporary
  SQLite file and measures how long the main thread is held.

## Schema Map

A database's tables and the relations between them, drawn (`SchemaMapTab.swift`, `SchemaMapCanvas.swift`); one tab per
database, from the sidebar's Schema Map row or a table's Show in Schema Map. PostgreSQL, MySQL, MariaDB, SQL Server,
SQLite and BigQuery (the engines whose foreign keys are read, `ForeignKeyCatalog.supported`), and Business Central,
OData and GraphQL connections (`SchemaMapSource.available`); not OpenAPI, whose document does not relate its tables.

- An API's map comes from the metadata the connection already holds, with no further request
  (`SchemaMapSource.api`): a `$metadata`'s single-valued navigation properties that name the property holding the
  target's key (`BusinessCentralDriver.foreignKeys(in:webServices:)`), a GraphQL schema's `<field>.id` columns whose
  type a table lists (`GraphQLAPI.foreignKeys`). Its tables are the ones the sidebar lists. A path is listed and
  drawn, with no SQL.
- A `$metadata`'s relations (`BusinessCentralDriver.relations(in:webServices:)`), between each type's first entity
  set: a single-valued navigation property references its target on the properties its `ReferentialConstraint`
  names (`Property` is the declaring type's, `ReferencedProperty` the target's), or on `<navigation>Id`. A collection
  with a constraint is read the same way, unless `Property` is the declaring type's own key and the other is not the
  target's: then the target holds the key. A collection that names no property (an order's lines) is a relation
  from the target, without columns unless one from the target is already known; so is a single-valued one that
  names none. A relation whose columns are part of its own table's key is owned (the row is a part of the one it
  references); so are the relations to a type that contains the table (`ContainsTarget`) when none is so marked.

- `ForeignKeyCatalog.loadAll` reads every foreign key of the database in one catalog query (SQLite two; BigQuery the
  dataset on screen); `SchemaGraph` (Core/SchemaGraph.swift) makes the graph: a relation per key, each followed in both
  directions, a self-reference kept apart. Only declared keys: a relation has an `origin` so that guessed or
  hand-drawn ones can be told apart later.
- The map is focus first: one table in the middle and the tables at most Reach (1, 2 or 3) relations away
  (`neighbourhood`), the tables it references at its left, the ones that reference it at its right, one column of
  tables per level (`SchemaLayout.place`; a tall level folds into several columns). A table with more than
  `SchemaGraph.hubDegree` relations is shown but not opened by itself; a table with relations off the map shows "+N",
  which brings them. At most `SchemaMapModel.tableCap` tables at once. A table moved by hand stays where it was put
  until the focus, the reach or the view changes.
- Whole Schema (the switch beside Focus) puts every table on the map instead (`SchemaGraph.layers`,
  `SchemaLayout.placeAll`): a table that references no other at the left and every other one a column past the
  furthest table it references, so every key points left (a key that closes a cycle aside); the tables with no
  relation in rows underneath. The same cap of tables. A database of at most `SchemaMapModel.wholeUpTo` tables opens
  whole when the map is opened without a table; focusing a table goes back to the focus view.
- Zoom to Fit (and every fit the map does by itself) does not go below `detailScale` while tables show columns: the
  map then starts at its top-left corner and the rest is a scroll away. With Columns at None it fits everything; so
  does a path on show. Below `detailScale` the map is `compact`: every table is its name alone in a box as tall as a
  name, and the map is laid out for that (again when the zoom crosses the scale).
  The canvas clips to its own bounds (`clipsToBounds`: a view draws past them by default).
  Closing the paths, or clearing both ends (the ✕ beside To, `clearPath`), fits the map again, so a path that was
  seen as names alone does not leave the map too small for its columns. Asking for Keys or All on a map below
  `detailScale` zooms it to that scale, and the status bar says when a map is too small for columns.
- The selected table's relations are drawn in the action colour; it and the tables at their other end keep their
  colours, and the rest of the map, tables and relations, is left in grey. With a path on show it is the path's tables
  and relations that are marked and the rest in grey. A click on the background brings everything back.
- The marked relations move (`SchemaMapFlow.swift`): each line draws itself when it is marked (a path one relation
  after another, in a second and a half at most) with a dot (a ring of the line's colour round the map's background) at
  its tip, and the line's other dots come out of the table behind it. When the line joins its two tables they are
  spread along it and go on the same way at their own pace, without a stop: on a path from its first table to its last,
  on the selected table's relations from the column that holds the key to the one it references. A dot comes out from
  under a table and goes in under the other, never appearing half way. It all goes on while a table is dragged:
  each line keeps its dots (`SchemaMapFlow.Motion`), as far along it as they were and at the same pace whatever its
  length is now. On a line that comes to the map later they leave one after another. They are Core Animation layers
  over the canvas, masked where a table is, so the map is not drawn again at every frame; at most
  `SchemaMapFlow.dotCap` dots.
  With Reduce Motion the lines are marked and nothing moves. Exports have no dots.
- Export (`SchemaMapExport.swift`, the header's menu): a PDF, a PNG (also copied as an image) and four texts (also
  copied), all of what is on the map and of all of it, not of the part the window shows.
  PDF and PNG are drawn by a canvas of their own at scale 1 (`SchemaMapCanvas.fixed`), which writes nothing back to
  the model, in the light appearance, with the selected table and its relations marked as on screen; the PNG is two pixels a point, fewer when its
  longest side would pass `pixelCap`. The map is exported as it is laid out: one that is `compact` gives names alone.
  Mermaid has the tables with the columns of the Columns setting and the relations between tables on the map, the
  key's table as the "many" end (`}o--||`). A name Mermaid cannot take as a word (a space, a dot, a leading digit)
  goes as a word of its own with the real name beside it, a table's as its alias and a column's as its comment; a
  type keeps only letters, digits and "_". Not checked: that every Mermaid renderer in use accepts entity aliases.
  The other texts (`SchemaExportFormat`): PlantUML, an entity per table with its real name and a word as alias, the
  primary key above the line; DBML, a `Table` per table, a primary key of several columns as an index marked `pk`
  and a `Ref` (`>`) per relation; SQL, a `CREATE TABLE` per table with the source's own types and standard quoting
  whatever the source, then an `ALTER TABLE … ADD FOREIGN KEY` per relation, a description to read or to bring into
  another tool and not a backup. All take every column of the Columns setting (`exportRows`, not the drawing's
  `rowCap`); with None, DBML and SQL still take the key columns, which their relations name. Only relations between
  tables on the map are written. A table whose columns are not read yet has its relations' columns alone, with no
  type: "unknown" in Mermaid and DBML, `TEXT` in SQL; one with no column at all is a comment in SQL. None of the
  three was opened in its own tool: their syntax is as their documentation was remembered, checked as text only.
- Find Path's From and To lists offer first the table the map is on (the focused one; in the whole view the
  selected one).
- A table shows its key columns (primary and foreign), all of them or none; columns are read when a table first
  comes on the map. Below `SchemaMapModel.detailScale` every table draws its name alone. A relation leaves the key's
  column with a crow's foot and arrives at the referenced column with a bar.
- Find Path: `SchemaGraph.paths` lists the simple paths between two tables, at most six relations long: the shortest
  length first, then up to two relations more, twelve at most, cheapest first (`SchemaGraph.cost`): the length; half
  a relation more per audit column such as `created_by`; a quarter per hub; 0.2 plus 0.04 per table that references
  it (up to 20) for every table the path only turns round at, reached by a key and left by another table's key to it
  (two tables that merely share a salesperson), while a table that holds both keys (an order's lines between the
  order and the item) costs nothing; 0.3 less per owned relation. From and To offer each other's reach
  (`SchemaGraph.reachable`, the same six relations): the map's table first, a line, the tables in reach by name, and
  under a second line, dimmed, the ones no path joins; picking one of those clears the other end. The Focus list
  offers first the tables of the path on show, in the path's order (without one, the two ends picked), then a line
  and every table by name. The one picked is drawn on the map and `SchemaJoin.sql`
  writes its SELECT in the connection's dialect: a composite key joins on every column, a key that may be NULL is a
  LEFT JOIN and so is every join after it.
- Checks: `NIU_SELFTEST_ONLY=schemamap`; scenes `schema-map`, `schema-map-path`, `schema-map-far`,
  `schema-map-whole`, `schema-map-wide`, `schema-map-pan`.

## Local MCP server

- Off by default (Settings › MCP). When on, it listens on `127.0.0.1` only, port 7398 by default (1024–65535), at
  `http://127.0.0.1:<port>/mcp`. Switching it on makes a token if there is none: 32 random bytes as 64 hex
  characters. New Token replaces it, and clients lose access until they get the new one. Settings shows the address,
  the token, a `claude mcp add --transport http …` command and the JSON client configuration, and sets the server up
  in Claude Code or Codex in one click (Client setup, below).
- The server announces itself as `niu` (title Niu). Its URL, port and token are in `settings.json`, so a client set up
  before the rename keeps working; the name a client gives the server is the client's own.
- The listener restarts only when the switch, the port or the token change; a port still held (an instance that is
  quitting) is retried 6 times, 0.7 s apart, before the error shows. Screenshot runs never start it.
- Transport: MCP Streamable HTTP answered with plain JSON (no SSE stream, no MCP sessions), HTTP/1.1, one request per
  connection. Protocol versions 2025-06-18, 2025-03-26 and 2024-11-05. JSON-RPC batches are accepted; notifications
  get 202.
- Checked before any JSON is read, in this order: a path other than `/mcp` → 404; `Host` other than
  `127.0.0.1:<port>` or `localhost:<port>` → 403 (DNS rebinding); an `Origin` other than `http://` + one of those →
  403; no or wrong `Authorization: Bearer <token>` → 401 (compared in constant time); any method but POST → 405.
  Repeated `Host`, `Origin`, `Authorization` or `Content-Length`, or any `Transfer-Encoding` → 400; a request over 16 MB
  is refused (413, or 400 when its `Content-Length` already says so).
- These checks run as soon as the headers have arrived (at most 64 KB; longer headers → 400), before any of the body
  is read: a client without the token gets its 401 (or 403/404/405) at once and the connection closes, so nobody
  without the token can make the server hold a 16 MB body. The token and port are those the listener started with (a
  new token restarts it); the full check runs again with the whole request.
- What MCP calls run shows in the connection's query log with the `MCP` badge.
- Window › Query Log of All Connections (⌥⇧⌘C, `ActivityLog.swift`): one small window with the statements of every connection in one list (`QueryActivity.shared`, fed by each connection's `QueryRecorder` with the entry it kept, so already masked and cut; in memory only, the newest 5000). It is how to see what a client runs through MCP on a connection that is not open in the main window, where the log panel (⇧⌘C) does not exist. Each row carries the connection's name; filters: one connection, Everything / MCP / Mine, text (also the connection's name), App Queries. Clearing it does not clear the connections' own logs, nor the other way. Nothing about it is stored: the query history still holds only what a query tab ran.
- MCP calls use sessions of their own (never the window's): one per connection, opened on first use, reused, closed
  after 5 minutes unused (checked every minute) and when the server stops. A connection edited since it was opened
  gets a new one. Same drivers and SSH tunnels as the app; calls on one connection run one at a time.
- A request reads the server's state (port, token, connections, writes switch) on the main thread once; parsing,
  the tool call and the JSON answer happen off it, so a large request or answer never stalls the window. When the
  client closes the connection before the answer, the request is cancelled: the rest of a batch and a call still
  waiting for its connection to open are not run; a query already running finishes and its answer is dropped.
- Tools. `connection` is the id or the exact name (case-insensitive; a name shared by several is refused); `database`
  switches database (BigQuery: project; Redis: database number) for that call.
  - `list_connections`: id, name, kind, tag, group, `ssh`, `read_only`; host, port and database, or the file path
    (SQLite, CSV), project and location (BigQuery), the hosts and database read from a MongoDB connection string;
    `ssh_host` when tunnelled.
  - `list_tables`: SQL: tables and views without system tables (PostgreSQL schema `public` unless another is given)
    and the schemas. MongoDB: the collections and the databases. Redis: databases with keys, and up to 200 keys (SCAN
    pattern, default `*`) with type and TTL.
  - `describe_table`: SQL: columns, primary key, indexes, foreign keys both ways (`foreign_keys`: name, columns,
    `references` {schema, table, columns}; `referenced_by`: schema, table, name, columns, referenced_columns; left
    out when there are none or the catalog query fails) and the CREATE statement when the database gives it.
    MongoDB: indexes, estimated count, and the fields and types seen in the first 50 documents. Redis: a key's type,
    length and TTL.
  - `run_query`: SQL connections only. Columns, rows as text (null for NULL), `row_count`, `truncated`,
    `elapsed_ms`, `read_only`, and in read-only mode `protection` (what guards it besides the parser).
  - `mongo_find`: filter, projection and sort as JSON or shell syntax; documents as JSON (`{"$oid"}`, `{"$date"}`,
    other types as shell text). There is no MongoDB tool that writes and no Redis command tool.
- Limits: `limit` 100 by default, at most 1000 rows or documents; a cell over 2,000 characters is cut and marked; an
  answer stops at 4,000,000 characters of cell text (`truncated`). A read-only statement may be at most 200,000
  bytes. In read-only mode only `limit + 1` rows leave the server on PostgreSQL (SELECT, WITH, VALUES and TABLE, through
  a cursor), MySQL/MariaDB (`sql_select_limit`) and SQL Server (`SET ROWCOUNT`); otherwise the driver reads the whole
  result and the answer is cut.
- Read-only unless "Allow statements that change data" is on, and always on connections tagged production. With
  writes on, `run_query` runs the text as given, several statements included.
- Read-only, first the parser: exactly one statement, starting with SELECT, WITH, VALUES, TABLE, SHOW, EXPLAIN,
  DESCRIBE/DESC or a read-only PRAGMA; no word anywhere that writes, changes the session or starts another statement,
  and no well-known function with side effects (a column with such a name must be quoted). Comments and strings are
  removed first, and the text must pass under every combination of quoting and comment rules, so server settings
  that change how quotes work can't hide a second statement. Unterminated strings or comments, MySQL `/*! */`
  comments and NUL characters are refused; on BigQuery also backslashes and triple-quoted strings.
- Then, per engine:
  - PostgreSQL: `BEGIN READ ONLY` with `SET LOCAL statement_timeout = '300s'`, the statement, `ROLLBACK`, all in one
    message.
  - MySQL and MariaDB: `START TRANSACTION READ ONLY`, the statement, `ROLLBACK`, in one packet. TEMPORARY tables can
    still be written inside it.
  - SQLite and CSV: `PRAGMA query_only = 1` on the MCP session's connection.
  - SQL Server: there is no read-only transaction. The statement runs inside `BEGIN TRANSACTION`, which is always
    rolled back; what a rollback doesn't undo (sequences, identity values) stays. The parser is the main protection.
  - BigQuery: parser only.
- Functions with side effects that a read-only transaction does not undo are refused by name. Checked on PostgreSQL
  18 as superuser inside the exact wrapper: `pg_stat_reset*` (all of them), `pg_stat_statements_reset`,
  `pg_replication_slot_advance`, `pg_copy_physical_replication_slot` (the copy stays), `pg_backup_start` (a backup
  left open in the session) and `pg_log_backend_memory_contexts` (writes the server log) all ran and left their effect;
  `pg_copy_logical_replication_slot`, `pg_logical_slot_get_changes`/`_binary_changes`, `pg_sync_replication_slots`,
  `pg_replication_origin_advance`/`_session_setup`/`_session_reset`/`_xact_setup`/`_xact_reset`, `pg_wal_replay_pause`/
  `_resume`, `pg_backup_stop` and the old `pg_start_backup`/`pg_stop_backup` (and `pg_xlog_*`) are refused with them.
  `pg_replication_origin_create`, `pg_import_system_collations` and `pg_notify` were undone by the rollback;
  `lo_truncate`/`lowrite` are refused by the server in a read-only transaction. MySQL/MariaDB `GET_LOCK` survives the
  rollback and was refused already.
- Residual limits of read-only mode: `txid_current()`/`pg_current_xact_id()` use up a transaction id;
  `LAST_INSERT_ID(n)` and `@var :=` change values of the MCP session; `SLEEP`/`BENCHMARK`/`pg_sleep` cost time (the
  300 s statement timeout bounds PostgreSQL); `pg_read_file`, `pg_ls_dir`, `LOAD_FILE` read the server's files for an
  account allowed to (reads, not changes); functions of extensions or of the database itself are not known by name, and
  one that writes outside the transaction (dblink-like, `COMMIT` inside a procedure is refused by the parser) is only
  stopped by the transaction. On SQL Server and BigQuery the parser is the main protection. The account given to MCP
  should have only the rights it needs.
- Secrets are never returned: `list_connections` is built field by field, without the password, the SSH password or
  key path, the MongoDB connection string or the BigQuery key file. Query results and database error messages go to
  the client as the database gives them.
- Verified: the live MCP tests pass against PostgreSQL 18, MySQL 8.4 and MariaDB 11 (MySQL needs
  `log_bin_trust_function_creators=1` only for the test fixture function).

### Client setup (Settings › MCP)

- A card under the server switch with one row per coding agent that Niu can set up in one click (Claude Code, Codex),
  an "Others…" row whose "Manual Setup…" shows the generic JSON configuration (token as dots; "Copy JSON" copies it
  with the token), and the footer "Adds Niu to a coding agent installed on this Mac. Restart the agent after adding
  it." The existing Connection card (address, token, the `claude mcp add` command, JSON) is unchanged. While the
  server is off the card says so with a Turn On button, and Add / Update are disabled. `MCPClients.swift` (logic),
  `MCPClientsSection.swift` (rows), `TOMLDocument.swift` (TOML reader that keeps byte offsets).
- The entry is called `niu` in every client and points at what the server listens on: Streamable HTTP at
  `http://127.0.0.1:<port>/mcp` with the header `Authorization: Bearer <token>`.
- Nothing is run unless the person clicks. When the page appears each client is only looked for as an executable
  file (`claude`, `codex`) in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.npm-global/bin`, `~/.bun/bin`,
  `~/.volta/bin`, `~/bin`, then the app's own `PATH`; not found → "Not installed" with Check Again. Codex's state is
  read from its `config.toml` (a file read). Claude Code's state lives in `~/.claude.json`, which Claude Code owns, so
  the row shows "Check Status" and "Add to Claude Code" until a click runs `claude mcp get niu`. A click (Add, Check
  Status, Check Again, Update, Remove) also asks the login shell (`$SHELL -l -c 'command -v -- "$1"'`, the name passed
  as an argument; only sh-like shells) when the folders did not have it. What a click read is kept while the page comes
  and goes for the same address and token; a new port or token goes back to the file-only look.
- States: Added (check mark, "Remove from …"), Needs update (the entry has another URL or token, or is switched off
  in Codex: Update, Remove), Add, Not installed, and a failed check (the tool's message, Check Again). Add on an entry
  that is already current does nothing; on a stale one it updates it.
- Claude Code, through its own commands at user scope (every project): add `claude mcp add-json --scope user niu -`
  with the JSON on standard input (Claude Code 2.1.327 and later), so the token is not on a command line; an older
  version gets `claude mcp add --transport http --scope user niu <url> --header "Authorization: Bearer <token>"`,
  where the token is visible in the process list while the command runs. Remove `claude mcp remove niu --scope user`;
  Update is remove then add. State: `claude mcp get niu` read for `Scope: User…`, `URL:` and the `Authorization`
  header; an entry of a project's local scope is not Niu's.
- Claude Code prints the header's value hidden in `claude mcp get` (seen in 2.1.347: a bracketed word, not `Bearer …`), so the token it holds cannot be read back and every entry read as "Needs Update" for ever (Niu 0.3.2). Since 0.3.3: `add` keeps the SHA-256 of address + token it wrote (`MCPClientTarget.fingerprint`, in the user's defaults under `mcpClientReceipt.<client id>`, never the token) and `remove` clears it; when the value read is not `Bearer …`, the entry is current when the URL is and that fingerprint is the current one's. An entry written by an older Niu or by hand has no fingerprint: it reads as needing an update once, and Update settles it. A token changed by hand in Claude Code's own file is not noticed. Where the value is printed (older versions), it is compared as before.
- Codex: `codex mcp add --url` has no way to set a fixed header (only `--bearer-token-env-var`, a variable Codex would
  have to be started with), so Add / Update write `[mcp_servers.niu]` with `url` and
  `http_headers = { Authorization = "Bearer …" }` into `$CODEX_HOME/config.toml` (default `~/.codex/config.toml`), the
  form Codex documents. The file is parsed first and refused, untouched, if it does not parse, is not UTF-8, or writes
  `mcp_servers` as an inline table or an array of tables. Only Niu's lines change: a single `[mcp_servers.niu]` table is
  replaced where it stands; otherwise every line that defined it (dotted keys, sub-tables) is taken out and the table
  added at the end. The result must read back as current. Written to a temporary file in the same folder and renamed
  over the old one, with the old one's permissions (0600 for a new file), through a symbolic link to its target, and
  refused if the file changed meanwhile; the first change leaves `config.toml.niu-backup` next to it. Remove runs
  `codex mcp remove niu`.
- Every tool runs through `Process` with an argument array (never a shell string built from data), `HOME` set, a
  `PATH` that starts with the tool's own folder, `NO_COLOR=1`, from the home folder, off the main thread, at most 30 s
  (5 s for the login shell), output read as it arrives, standard input written from another thread. A failure shows
  the tool's own standard error (else standard output), at most 600 characters, with the token replaced by dots.
- Cursor, Gemini CLI, VS Code and Claude Desktop are left to "Others…": their setup is by configuration file, edited
  in their own app or with their own commands, and is not done for them.
- Screenshot runs show invented states and run nothing (`NIU_MCP_CLIENTS_DEMO=added,stale,notAdded,notInstalled,
  unchecked,failed` picks the rows' states in order; default Added, Add); read-only probe runs show the rows and run
  nothing.
- Self-test (`SelfTestMCPClients.swift`, also alone with `NIU_SELFTEST_ONLY=mcpclients`): a temporary home and fake
  `claude` / `codex` / login-shell scripts that record their arguments, standard input and `HOME`; never a real client
  or the person's files. Covers add, already added, stale and update, remove, not installed, a failing tool, a
  `config.toml` that does not parse or uses an inline `mcp_servers`, byte-for-byte keeping of the rest of the file,
  backup, permissions, symbolic link, `CODEX_HOME`, the token never on a command line nor in a message, the time limit,
  and that the page appearing runs nothing. Checked against the real tools: Claude Code 2.1.345 run once with a
  temporary `HOME` (`add-json --scope user niu -` from standard input, `get`, `remove` of an entry there and not there;
  the fake reproduces those outputs); Codex only from its documentation and its `mcp` command's source.

## Speed of the CPU-bound paths

`NIU_SELFTEST_ONLY=bench` (`SelfTestBench.swift`) times them on large invented inputs and prints `BENCH <name> <ms>`
(the best of three; `NIU_BENCH_ONLY=<part of a name>`, `NIU_BENCH_RUNS=<n>` to profile one with `sample`;
`NIU_BENCH_PG_URL` adds PostgreSQL). Run it from a release build. What was changed for it, each checked against the
code it replaced on thousands of random inputs before that code was removed:
- SQL completion keeps only the first 80 texts as items come (a sorted buffer, each text's best item) instead of
  sorting every item, and compares names as UTF-8 bytes when the typed word is ASCII (`asciiTier`, `needsQuote`).
- GraphQL rows (`GraphQLAPI.flatten`) look at values as the Foundation objects JSONSerialization gives (casting each
  `Any` to a Swift type cost most of the time), read each cell and its column's type in one pass, and look an object's
  fields up by name once the page's first objects have named the columns.
- CSV (`CSVParser.parse`) and JSON pretty-print and minify (`JSONFormat`) read UTF-8 bytes; the scalar and character
  versions remain for a delimiter outside ASCII and for JSON where a letter outside ASCII outside a string, or one that
  joins a quote or backslash into one character, could read differently.
- `ByteReader` reads numbers and PostgreSQL's cells in place instead of copying their bytes into an array each.
- Bounded by what is outside Niu: PostgreSQL's 200,000-row bench query takes the server 0.23 s of the 0.31 s; Global
  SQL's loading is SQLite's inserts; DuckDB's cast to text is DuckDB's.

## Read-only performance probe

- `--perf-probe` (debug): opens the person's own profile read-only and measures what they see, for timings on their
  real data without touching it. Every write to the app's folder (settings, connections, secrets, key, history, saved
  queries, column widths, migrations, the demo database) is skipped and counted (`ReadOnlyRun.blocksWrite`); window
  positions are not saved; the app's preferences are compared before and after. Every statement the drivers send is
  checked first: SQL only when it reads (`SQLReadOnly`) or sets the session up, MongoDB and Redis commands only from a
  list of reads (never KEYS, never a write, never a blocking command), BigQuery query jobs at most 3 a run (each is
  billed; what each scanned is printed). A refused one is counted and named by its first word. A temp-profile test
  checks that a run leaves the profile byte for byte as it was.
- The plan (`NIU_PROBE_PLAN`, steps `table|connection|table`, `mongo|connection|collection`,
  `redis|connection|`, `bigquery|connection|table`) names connections and objects; a name is matched without case,
  exactly or as the only connection containing it. It connects, opens the object as a sidebar click does, scrolls the
  grid both ways, selects rows with the Row panel open and scrolls it, switches a collection between Tree, JSON and
  Table. It prints only timings, counts, types, byte lengths and sizes, never values or names. A password sheet or a
  system dialog makes it abandon that step without answering; a host on the local network (MongoDB, Redis) is
  skipped, as connecting would make the system ask for the Local Network permission.
- `MainStallWatch` times each stretch the main thread works without handling an event, from run-loop observers placed
  first and last. Measuring (the probe and screenshot views only): stretches over 100 ms are kept with a symbolic
  label, with how much of it the thread ran (the rest it waited: memory paged back in, a lock), and named sections of
  work (`MainStallWatch.section`) say where a stretch went. Recording (every run, from launch): only the stretches over
  50 ms of the last 120 s, at most 400, each with when it ended, its length, its CPU time and its label; nothing else
  is kept and no section is timed. A background thread (`StallSampler`) samples the main thread's call stack while a
  stretch lasts over 40 ms: every 10 ms, at most 12 samples a stretch, 48 frames deep (the thread suspended for the
  read, `thread_get_state` and a walk of its frame pointers within its stack); the samples are kept as addresses with
  the stretch, and named only when a report is made (`dladdr`: the image's file name and the symbol, never a path).
- The grid's scroll view (`GridScrollView`) times each scroll-wheel event it handles and notes each move of its
  visible area (`ScrollPerf`): while it moves, a display link records each frame's interval, and row views made, cell
  texts set and selection changes are counted; the last 30 s are kept (at most 6000 events and frames). A press on a
  scroller always goes to the scroller, also while an overlay scroller is faded out (AppKit gives such a press to the
  rows under it, so a drag meant for the scroller selected rows instead, one more at each step); the price is that
  the 17 pt strip of the last row or column in view under a scroller takes no click of its own until scrolled.
  With several rows selected the Row panel shows the same summaries ("Multiple values" where the rows differ); another
  selection resets a live field to its value. The Row panel's own scrolling is measured the same way, in its own
  block ("row panel scrolling": frames only, its events are not ours to time).
- Help › Copy Performance Report puts plain text on the clipboard, numbers only, for a report about a slow grid: the
  app's version and build, the macOS version; for the front tab when it shows a grid (a table, or a query's result) the
  engine kind, the column count, the rows loaded, how many columns draw a foreign-key arrow, a referenced-by mark or a
  value-list chevron, and per column, named col1…colN, a type class from a fixed list (text, integer, decimal,
  date/time, boolean, json, array, uuid, binary, enum, …; "other" for anything else, so a user-defined type's name is
  never written), its marks, its NULL share and the longest and average length of what the grid shows of its values;
  then the main thread's recorded stretches of the last two minutes (how long ago, length, CPU time, the static
  label (the stretch in which the window's SwiftUI root is made, at launch and when the language changes, is labelled
  so), how many call stacks were sampled, and the app's own function that is innermost while on at least half of
  that stretch's samples: what it was doing, since the stacks below pool every stretch, a launch's beside a
  scroll's) with the longest, median and total; the executable's build id and the
  sampled stacks aggregated (innermost frames, innermost frames of the app's own code, the 25 functions most often on
  the stack and the 10 most frequent innermost paths of 6 frames, both without the run loop and event scaffolding
  (from NSApplication run down to the run loop's call into an observer, source, timer or the main queue), with
  counts. A frame is its image's file name, its symbol and the offset from it; past 8 KB from the symbol
  (`stall_far_symbol_offset`) it is marked "far: nearest exported symbol" with its offset in the image, since
  `dladdr` names a private function, such as a Swift closure, after the nearest exported symbol before it); and the grid's scrolling of the last 30 s, horizontal and vertical
  apart: frame intervals and scroll-event handling times (count, median, p95, max, over 16.7 ms, over 33 ms), rows ×
  columns in view, row views made and cell texts set per second, selection changes during the scroll. No table, column, connection, host, type or value text: a self-test
  builds the report from a fixture of recognisable names and values and checks that none of them appears.
- The `mongo-huge` screenshot view with `NIU_HUGE_SHAPE=stock` builds fifty invented documents of the shape the
  probe measured on a real collection (one array of about 24,500 small objects each, mostly integers and short
  strings, about 10 MB of BSON each) and switches views as the probe does, with PASS / FAIL on stretches over 100 ms.

## Import connections (TablePlus, DBeaver, Studio 3T)

- File › Import…, the sidebar + menu and Settings › General open the import sheet: one list of sources, a row each
  with what it reads and its button. TablePlus is read from its own folder on this Mac (Import All, with an Installed
  capsule when its files are there); DBeaver and Studio 3T from a file the person picks (Choose File…, a standard open
  panel that starts wherever the system puts it: no path is written in or looked up). Only that file is read, and
  nothing in it or in the other app is changed. The sheet says which passwords come along.
- Passwords: TablePlus and DBeaver bring none (each connection asks for its password the first time). A Studio 3T
  file exported with passwords brings them: the password written in a connection string goes to the connection's
  password field and is kept encrypted by the store like one typed in the editor (whoever exported the file with
  passwords chose to). Importing again updates the connections with the same id; a password typed here is kept unless
  the file brings one (`Secrets.filled`: a value present always wins). The result appears in the banner:
  added, updated, how many passwords came in the file, connection strings with a password among their options (left out), connections that came without a user name, how many
  go through SSH, what was skipped (the other app's name for the kind, with a count) and what could not be read (a line
  number or a DBeaver id, never the text, which may hold a password).
- A picked file must be a regular local file of at most 5 MB (`connection_import_file_max`); it is read once, nothing
  is fetched from the network, and paths named inside it (SSH keys, SQLite files) are copied as text, never opened.
  A file of the wrong kind gives a message that says what was expected; nothing in a file can crash the import:
  unknown keys are ignored, missing ones take the defaults, a value of another type counts as missing.

### TablePlus

- Reads `~/Library/Application Support/com.tinyapp.TablePlus/Data/Connections.plist` and `ConnectionGroups.plist`.
- Mapped: id, name, group, environment tag, kind (PostgreSQL, MySQL, MariaDB, SQL Server, SQLite, BigQuery, Redis,
  MongoDB), host (127.0.0.1 when empty), port (the kind's default when empty), user, database, file path, TLS, and
  the SSH settings (host, port, user, private key) of connections that go through SSH. Passwords are not in those
  files. Other kinds are skipped and counted.

### DBeaver (`data-sources.json`)

- The workspace file DBeaver keeps in each project's `.dbeaver` folder, in the shape its serializer writes
  (`DataSourceSerializerModern` in DBeaver's open-source repository): `connections` keyed by DBeaver's connection id,
  `folders` keyed by full path. `credentials-config.json`, where DBeaver keeps passwords and (in current versions) user
  names encrypted, is never read; nor is it decrypted. A project saved encrypted is not JSON: refused, with that said.
- Kind from `provider` and `driver`: postgresql with the plain PostgreSQL driver (`postgres-jdbc`) → PostgreSQL (its
  Redshift, CockroachDB and other drivers are skipped); mysql → MySQL, or MariaDB when the driver is MariaDB's;
  sqlserver (microsoft, azure, jtds) and the older mssql → SQL Server; sqlite → SQLite; bigquery → BigQuery; a
  provider whose id names MongoDB or Redis (DBeaver's paid editions; their ids are not public) → MongoDB / Redis.
  Anything else is skipped and listed as `provider (driver)`.
- Mapped: the id (a UUID made from DBeaver's id, so importing again updates), name, `folder` → group (the full path,
  "Shop/EU"), `configuration.type` dev / test / prod → Development / Testing / Production (the person's own types →
  Local), host (127.0.0.1 when empty), port (a string or a number; the kind's default when missing or out of range),
  database, and for a connection saved as a JDBC URL only, host, port and database read from that URL (never its user
  and password). SQLite: `database` (or the `jdbc:sqlite:` URL) as the file path. BigQuery: `database` as the project
  (DBeaver hands that field to its driver as the project id).
- User: `configuration.user` when the file has it (older versions wrote it there); otherwise empty, counted in the
  banner. A password in the file (older versions) is never read.
- SSH: an enabled `ssh_tunnel` handler → SSH on, its host and port, key authentication for `PUBLIC_KEY` (with
  `keyPath`) and `AGENT`; the SSH user only when the file has it. Its password is never read.
- TLS only where it is unambiguous: an enabled SSL handler (`postgre_ssl`, `mysql_ssl`, `mssql_ssl`…) whose mode is not
  one that may go without TLS (disable, allow, prefer), or the driver properties `ssl=true`, `encrypt=true`, `sslmode`
  require / verify-*. The certificate is checked: "Don't check the certificate" is never set by an import.

### Studio 3T (URI file)

- What Studio 3T's Connection Manager exports with Export › To File: MongoDB connection strings, `mongodb://` or
  `mongodb+srv://`, one per line. Blank lines and lines starting with `#` or `//` are skipped; a name may come before
  the string (separated by `:`, `=`, `|`, a tab or ` - `), else the string's `3t.connection.name` (its `+` read as a
  space), else its `appName`, else its first host. A line with no connection string, or one the parser refuses, is
  reported by number. A JSON or XML file is refused with a message that asks for the URI export (no JSON export of
  Studio 3T's is publicly described).
- Each string is read by the app's own parser (`MongoURI.parse`). Stored as the connection's connection string, without
  the user and password (everything up to the last `@` before the path and options, as the parser reads it), without
  Studio 3T's own options (`3t.*`, which may carry SSH settings and passwords), without any option whose name holds
  "password", and without `authMechanismProperties` when it carries a token. The other options keep their spelling.
  The user goes to the connection's user field and the string's password, when it has one, to the password field
  (never kept inside the stored string).
- A connection string without a user of its own signs in with the user field and the password asked for: the login
  sheet appears for such a MongoDB connection as for any other (`MainModel.asksForLogin`); one that names its user
  still connects with the string alone, as before.
- The id is a UUID made from the name, the user and the stored string: the same file imported again updates; the same
  connection twice in one file is one.

## Apple silicon and Intel

Two apps, one for each processor, never a universal one (it would be about twice the size: 70 MB for each processor).

- `ARCH=arm64` or `ARCH=x86_64` tells `build-app.sh` and `tools/duckdb.sh` which; unset, it is this Mac's own. The other
  one is cross-compiled in folders of its own (`.build/<arch>`, `.build/duckdb-<arch>`, `build/<arch>/Niu.app`), so the
  two never mix, and the build stops if the program or DuckDB's library holds any other architecture. Sparkle's
  framework is copied as published, with both.
- The release workflow builds the two at once, both on Apple silicon runners, and publishes them together only when both
  built: `Niu-<version>-macos-arm64` and `Niu-<version>-macos-x86_64`, `.dmg` and `.zip`.
- The code is the same. The one difference: on Intel the report of a stall of the main thread (`StallSampler`) names no
  functions, as reading the thread's frames is written for arm64 only.
- On Apple silicon the Intel app runs through Rosetta, its self-tests too (`build/x86_64/Niu.app/Contents/MacOS/Niu --selftest`).

## Updates

Niu updates itself with [Sparkle](https://sparkle-project.org) 2.10.1 (SwiftPM, pinned exactly in `Package.swift`) and
Sparkle's standard windows. Code: `Sources/Niu/App/Updates.swift`; build: `build-app.sh`; release:
`.github/workflows/build.yml`, `tools/make-appcast.py`, `tools/release-notes.py`.

### Where it looks, and what it sends

- Feed: `SUFeedURL` = `https://github.com/xjrcode/falciot-niu/releases/latest/download/appcast.xml`. GitHub answers
  that address with a 302 to `/releases/download/v<version>/appcast.xml` of the release marked latest, which answers
  with a 302 to a signed, short-lived address on `release-assets.githubusercontent.com`; the zip of an update comes
  the same way. Checked with `curl -IL` (December 2026): those are the only hosts. While the latest release has no
  `appcast.xml`, the first address answers 404 and no update is found.
- The Intel app has a feed of its own, `appcast-x86_64.xml` in the same release, so each copy only ever finds the app of
  its own architecture. `appcast.xml` stayed Apple silicon's: the copies published before the Intel app read it, and its
  item also carries `sparkle:hardwareRequirements` `arm64` (Sparkle has no such value for Intel). An Intel copy run on
  Apple silicon through Rosetta keeps updating to the Intel app.
- Each check starts with a `GET` of the feed and follows redirects. The request carries `User-Agent: Niu/<version> Sparkle/2.10.1` and the
  system's `Accept-Language` (seen in the end-to-end test below); GitHub also sees the address it comes
  from. `SUEnableSystemProfiling` is false: no system profile, no query string.
- When: `SUEnableAutomaticChecks` is left out of Info.plist, so Sparkle asks on the second launch whether to check
  automatically (its own question; per its documentation nothing is checked before that answer or Niu › Check for
  Updates…). The choice is the person's; Settings › General › Updates changes it later. Update checks are separate
  from connections to databases, APIs and authentication services. Automatic checks run once a day (Sparkle's default interval, 86 400 s).
- "Automatically download and install" (`SUAutomaticallyUpdate`, off unless turned on there): a new version is
  downloaded in the background and installed when Niu quits; otherwise Sparkle's window offers it.

### Versions: only a new version is offered

- Sparkle compares the appcast item's `sparkle:version` with the running copy's `CFBundleVersion`
  (`SUStandardVersionComparator`: numbers part by part, so 1.10 is newer than 1.9) and offers the item only when it
  is newer.
- `CFBundleVersion` is therefore the version (`VERSION` in `build-app.sh`, also `CFBundleShortVersionString`), never
  the build number. The build number (`BUILD`, the workflow's run number) is `NiuBuildNumber`, shown in About as
  "Version 0.2 (57)". `build-app.sh` accepts only `1.2` or `1.2.3` as `VERSION`, and `tools/make-appcast.py` refuses
  a zip whose `CFBundleVersion` is not that version.
- A push to main that keeps the version rebuilds the same release (`v<version>`): its zip is replaced and so is its
  appcast, whose `sparkle:version` is still the version already installed. Not newer, not offered. Changing `VERSION`
  makes a new release, which becomes the latest, and its appcast is what every copy reads next.
- Only the commit at the head of main is published: the Release step of an older run stops with a notice, so re-running
  it cannot make its version the latest again. A re-run uses the workflow of its own commit, so runs from before this
  check was added still publish; GitHub allows a re-run for 30 days.
- The same release's zip is replaced in place (`gh release upload --clobber`, then `appcast.xml`, uploaded last).
  For the few seconds between the two uploads the old appcast describes the new zip: a copy of an older version that
  downloads it then finds the signature does not match, refuses it ("improperly signed") and gets it on a later
  check. A copy of the same version never downloads anything. No combination installs a file the key did not sign.
- Self-tests: `UpdatePolicy.isOffered` (same version with a higher build not offered, 0.3 over 0.2, 1.10 over 1.9,
  older not offered) and the bundle's Info.plist (`--selftest`, "updates:" lines); `tools/test-appcast.py` (in
  `make test`) runs the appcast script on sample zips; `tools/test-release-notes.py` (`make test-notes`, in `make test`)
  the release notes.

### Release notes in the update window

- Sparkle's update window shows notes when the appcast item has a `<description>` (or a `sparkle:releaseNotesLink`)
  and the running copy's Info.plist does not say otherwise. `SUShowReleaseNotes` is read from the installed copy's
  Info.plist only (`SUHost.m`; no user default changes it), and set to false it hides the notes whatever the feed holds.
  Up to 0.3.3 `build-app.sh` set it to false; since 0.3.4 it is left out (`tools/test-release-notes.py` checks this). So
  the window of the update to 0.3.4 still shows no notes (the 0.3.3 copy decides); from a 0.3.4 copy on, it does.
- The notes travel inside the appcast: nothing else is hosted or downloaded. The release workflow runs
  `tools/make-appcast.py --changelog CHANGELOG.md`, and `tools/release-notes.py` turns every `## <version>` section up
  to the release's version into HTML (`###` headings, lists, paragraphs, `code`, bold, italic, http/https/mailto
  links; all text HTML-escaped, so no raw HTML from the CHANGELOG reaches the window), each section in a
  `<div data-sparkle-version="<version>">` headed by its version, newest first, inside `<![CDATA[…]]>`. Sections that
  are not a version (`## Unreleased`) or newer than the release are left out; a release whose version has no section
  gets no description (no notes rather than only older ones). Its text is the release page's "What's new", plus history.
- Skipped versions: the feed only ever carries the latest release (`releases/latest/download/appcast.xml`), so the
  history goes inside that one item. Sparkle (2.5 and later, HTML notes) adds the class `sparkle-installed-version` to
  the element whose `data-sparkle-version` equals the running copy's `CFBundleVersion` (`SUWKWebView.m`; Sparkle's
  documentation, "Publishing an update"), and the description's own `<style>` hides that div and every div after it
  (`div.sparkle-installed-version ~ div`). A 0.3.1 copy offered 0.3.4 sees the notes of 0.3.4, 0.3.3 and 0.3.2. A
  copy whose version has no section in `CHANGELOG.md` sees the whole history (a few kB).
- What the window does with it (Sparkle 2.10.1 source, `SUUpdateAlert.m`, `SUWKWebView.m`): a WKWebView with
  JavaScript off (`SUEnableJavaScript` is not set; Sparkle's own scripts still run, which is how the class, the system
  font and the dark-mode colours get in), no base URL, `file:` links refused, a clicked link opened in the default
  browser. The feed itself is not signed, so the view would load external images or styles; the generator writes none.
- Preview: `python3 tools/release-notes.py CHANGELOG.md 0.3.4` prints the HTML. Checks: `make test-notes` (invented
  CHANGELOG: sections chosen, escaping, links, CDATA, `build-app.sh`) and `tools/test-appcast.py` (the description in
  the appcast written with `--changelog`, none without).
- Not tried: the notes in a real update window (no end-to-end update run since this change). Read in the source, not
  seen: the WKWebView is used because Niu's Info.plist does not set `SUEnableDownloaderService` (with Sparkle's
  Downloader XPC service a legacy web view is used, which ignores the class and so shows the whole history).

### Signing the update

- EdDSA (ed25519). The public key is one line in `Resources/sparkle-public-key.txt` (the base64 of 32 bytes), written
  by `build-app.sh` as `SUPublicEDKey`. The private key is the repository secret `SPARKLE_PRIVATE_KEY`.
- While the file holds the placeholder (or anything that is not a key) the copy is built with updates off: the updater
  is not started, Niu › Check for Updates… is disabled and says why (also in Settings), and the build says so. The
  release workflow sets `UPDATES_RELEASE=1` when the secret exists and this is a push to main; then `build-app.sh`
  fails while the placeholder is there.
- Making the pair (no Keychain; Sparkle's own `generate_keys` keeps the key in the login Keychain):

  ```bash
  swift tools/update-key.swift new ~/niu-update-key.txt   # a new file, mode 0600; prints the public key
  ```

  Put the printed line in `Resources/sparkle-public-key.txt`, and the file's single line (the base64 of the 32-byte
  seed, the format Sparkle's `sign_update --ed-key-file` reads) in the `SPARKLE_PRIVATE_KEY` secret. Keep the file
  somewhere safe: a lost key means copies already installed can never accept another update.
- The workflow signs the zip with Sparkle's `sign_update` (from the SwiftPM artifact the build resolved), the key on
  standard input only, and checks the signature against the public key inside the zip's app before publishing
  (`tools/update-key.swift verify`). Without the secret (forks, pull requests, a repository without it) the app is
  built and published as before, with no appcast, and an `appcast.xml` an earlier run left on that release is removed.
- In the app: `SUVerifyUpdateBeforeExtraction` makes Sparkle check the EdDSA signature of the zip before unzipping
  it. A zip changed after signing, or signed with another key, is refused (end-to-end test below). From Sparkle's
  source (`SUUpdateValidator.m`), a valid EdDSA signature is required and the new app's own code signature must be
  valid; releases are signed with a Developer ID and notarised by CI ("Signing and notarization"), a local or fork
  build ad hoc.
- The Sparkle framework is copied by `build-app.sh` from the SwiftPM artifact into `Contents/Frameworks` with
  `ditto` (symlinks kept), without its XPC services (only sandboxed apps need them, per Sparkle's documentation),
  and signed (ad hoc, or with `SIGN_IDENTITY`) from the inside out as that documentation shows (`Autoupdate`, `Updater.app`, the framework,
  then the app; `codesign --verify --deep --strict` must pass). The rpath `@executable_path/../Frameworks` comes from
  `Package.swift`. Sparkle's English, Spanish and Catalan texts ship with it (`CFBundleLocalizations` lists all three).

### Never in tests

`UpdatePolicy.off` keeps the updater from being created (no Sparkle object, no network) with `--selftest`,
`--screenshot`, `--ui-demo`, `--perf-probe`, `--ssh-tunnel-check` or `--profile`, and without a key or a feed. The
self-test checks this and that its own run started nothing.

### Testing an update end to end

Only a build made for it can point anywhere else: `UPDATE_TEST=1` with `UPDATE_FEED_URL`, `UPDATE_PUBLIC_KEY_FILE`
and `UPDATE_BUNDLE_ID` builds a copy whose Info.plist carries that feed, that key and that bundle id, plus
`NiuUpdateTest`; such a copy runs its updater with a throwaway `--profile` and never relaunches itself (Sparkle's
relaunch would drop the arguments and open the real data). `UPDATES_RELEASE=1` refuses these variables. There is no
argument, environment variable or setting that changes the key, and changing the feed alone gets nothing past the
signature. (Sparkle itself also reads `SUFeedURL` from the app's defaults; anyone who can write those can also replace
the app.)

What was run (December 2026, macOS 27.2, on 127.0.0.1 with throwaway keys; the script is not kept here): copies
0.2 (build 101), 0.3 (build 102) and 0.2 (build 103), appcasts written by `tools/make-appcast.py`, copy 0.2 started
with `-SUEnableAutomaticChecks YES -SUAutomaticallyUpdate YES`. Seen: the 0.2/103 feed → "no update"; a 0.3 zip with
one byte changed → refused before unzipping (Sparkle error 4005); the 0.3 zip signed with another key → refused
(4005); the real 0.3 → downloaded, "installed on quit"; after quitting, the copy in place was 0.3 (build 102), passed
`codesign --verify --deep --strict`, and started again reporting 0.3.

### What a person sees

- First install: a release is signed with a Developer ID and notarised with its ticket stapled, so Gatekeeper opens
  it after the usual first-launch question. A build signed ad hoc (a fork, a local build) is blocked until
  "Open Anyway" (or `xattr -dr com.apple.quarantine`).
- An update: Sparkle downloads the zip itself and removes the quarantine attribute from the new app before moving it
  into place (`SUPlainInstaller.m`, `releaseItemFromQuarantineAtRootURL`), so the updated app opens without that
  prompt. Seen in the test: the installed copy had no quarantine attribute (the copy it replaced had none either, so
  the test does not show the removal). Not tried: opening the updated copy from Finder on a Mac where the first copy
  was approved with "Open Anyway".
- Run from where it was downloaded (macOS moves a quarantined app it opens to a random read-only place: translocation)
  or from the disk image, Niu cannot update: Sparkle says it "can't be updated if it's running from the location it was
  downloaded to" and asks to move it to Applications (`SPUBasicUpdateDriver.m`). Read in the source, not tried.
- Updating needs write access to the folder holding Niu; in /Applications an administrator's account normally has it.
  When the account does not, Sparkle asks for an administrator's password (it submits its installer to the system
  launchd domain with an authorization; `SUInstallerLauncher.m`). Read in the source, not tried.

## Security notes and known limits

- PostgreSQL literals: a value with a backslash is written as `E'…'` with the backslashes doubled, so it reads the same
  whether `standard_conforming_strings` is on or off (a session can `SET` it off: then `'\'; SELECT 42; --'` ran a
  second statement; checked on PostgreSQL 18). Values without a backslash stay `'…'`. SQLite literals are unchanged.
- SQLite connections open with `SQLITE_DBCONFIG_DEFENSIVE` on (no SQL can corrupt the file: `writable_schema`,
  `sqlite_dbpage`) and `SQLITE_DBCONFIG_TRUSTED_SCHEMA` off (a file's own views and triggers can't call functions with
  side effects). `sqlite3_db_config` is variadic, which Swift can't call: a small C target (`NiuSQLiteShim`) does it.
- The MongoDB JSON/shell reader refuses values nested more than 200 levels ("Nested more than 200 levels deep at line …")
  instead of running out of stack. The GraphQL selection tree (`GraphQLCompletion.tree`, a Global SQL block's columns)
  reads 64 levels and skips deeper ones whole.
- Hostile input (`SelfTestRobustness.swift`, alone with `NIU_SELFTEST_ONLY=robust`; each case prints its name before it
  runs, so a crash names it): malformed text at every cursor of every editor's completion, parser and formatter;
  20,000 nested brackets; writes hidden from the read-only checks (SQL, MongoDB shell, the probe's Redis list,
  GraphQL); filter values that try to close their literal; a GraphQL schema and answers of the wrong shapes; a loopback
  GraphQL server answering HTML, 500, 401, 429, a redirect, garbage errors, endless cost limits, the same cursor
  again, 3,000 types, and headers with line breaks; DuckDB statements that write or read files with external access
  off, and values of every type; connection files built to hang the launch.
- Left as they are, by decision:
  - The encryption key is a file, `secrets.key` (0600) in the app's folder, not in the Keychain: anyone who can read
    files as this user can read it, and with it every saved secret.
  - Sealing is deterministic (the nonce comes from a keyed hash of the place and the value): the same value in the same
    place gives the same text, so someone who sees two versions of a file can tell whether a password changed, never
    what it is.
  - Releases are signed with a Developer ID and notarised, but the key and connections are files open to any binary
    run as this user, signed or not.
  - Sparkle trusts an update by its EdDSA signature (and the new app's valid code signature): whoever holds the
    `SPARKLE_PRIVATE_KEY` secret can publish a version every copy with automatic updates installs ("Updates").

## Identifier

The bundle identifier is `xjrcode.niu` (it was `local.niu.app` before the first signed release). The app's files do not depend on it: they are in `Application Support/Niu`. The saved preferences do, so on the first ordinary launch under the new identifier `DefaultsMigration` copies the old ones over once (keys already set win; the old ones are left in place; never in a run with a `--flag`). The interface language chosen in Settings is read by the system before the app starts, so it applies from the second launch.

## Signing and notarization

`build-app.sh` signs ad hoc by default. With `SIGN_IDENTITY="Developer ID Application: …"` (an identity in the keychain) the app and the embedded Sparkle code are signed with it, with the hardened runtime and a secure timestamp. With `NOTARY_PROFILE=<name>` as well (a profile saved with `xcrun notarytool store-credentials <name>`), the app is sent to the notary service, the ticket is stapled and `spctl` must accept it. `make test` rebuilds and re-signs the app it is given, so pass the same `SIGN_IDENTITY` to test a signed build. The app needs no entitlements under the hardened runtime.
