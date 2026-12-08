<p align="center">
  <img src="Keeptide/Resources/InstallerIcon.png" width="128" height="128" alt="Keeptide app icon">
</p>

<h1 align="center">Keeptide</h1>

<p align="center">
  <strong>Keep useful content close.</strong><br>
  A native clipboard history and snippet library for macOS.
</p>

<p align="center">
  <a href="https://github.com/InsightProber/Keeptide/actions/workflows/macos.yml"><img src="https://github.com/InsightProber/Keeptide/actions/workflows/macos.yml/badge.svg?branch=main" alt="macOS build status"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-111111?logo=apple&logoColor=white" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-2F80ED" alt="Apache License 2.0"></a>
</p>

<p align="center">
  <img src="docs/images/quick-access.jpg" alt="Keeptide quick access: an opaque dark band of snippet cards, including a review prompt, Swift code, a landscape image, a Git command, a link and an email reply, each washed in its collection's colour from the top, with the newest selected and a soft yellow light behind it. Along the top are the All | Snippets switch with Snippets chosen, chips for six collections, and the filter button and the folded search at the right">
</p>

Keeptide remembers what you copy, such as commands, code, links, images and
notes, and brings it back with one shortcut. Press ⇧⌘V, pick a card, and press
Return to paste it where you were working. Keep the things you reuse as
snippets in a native library.

> [!NOTE]
> Keeptide is in early development. There is no notarized release yet, and test
> builds are ad-hoc signed. [Status](#status) lists what works today and what is
> still planned.

## Features

- **Remembers what you copy.** From first launch, Keeptide saves new copies
  whenever it is running: plain and rich text, images, links and file
  references, in their original formats. Copying exactly the same content
  again does not create a duplicate. There is no pause switch; quitting
  Keeptide stops it.
- **One shortcut away.** ⇧⌘V opens quick access. A new copy goes to the front
  of the recent cards. Copying or pasting an older clip from Keeptide also
  brings it back to the front. Frequently used clips sit to the left. Click
  **Snippets** at the band's top left to use what you keep on purpose; your
  collections appear beside it.
- **Links with their pages.** A link's card shows the title and picture of its
  page, and its row in the library the title, with the picture in its preview.
  Keeptide loads them as you copy the link or as its card or row shows, and the
  larger preview shows the page itself. Turn off **Load link previews** in
  Settings › Privacy and no page is loaded. Text you copy that is one web
  address and nothing else counts as a link too; text links already in your
  history stay text until you copy them again.
- **Fast local search.** Start typing to search your clips and snippets,
  including one- and two-character Chinese queries. The filter button beside
  the search, at the band's right end, narrows the list to your favorites or to
  text, links, images or files.
- **Paste where you were.** Return, or a double click, pastes the clip into
  the window you came from, or copies it when direct paste is off. ⇧Return uses
  plain text. When that window changed, or anything is uncertain, Keeptide
  copies instead and says so. On macOS 27.3 and later, when you allow Keeptide
  only in apps you choose, Keeptide can't see which: it sends the paste, says
  so before you choose, and macOS lets it through only in those apps.
- **Careful with terminals.** Text pasted into a terminal is plain text without
  its trailing newline. A multi-line command, or one with control or invisible
  characters, is confirmed first. Keeptide never runs commands.
- **Snippets you keep.** Save any clip as a snippet or write a new one, edit
  text and Markdown natively, add a snippet to as many collections as you like,
  and mark favorites. Editing a snippet never changes the original copy.
- **Text in images.** ⇧⌘T shows the text in a copied image beside its
  preview, recognized on this Mac with Apple's Vision, line by line or joined
  into paragraphs. Tall screenshots are read in strips, so their small text is
  found. Nothing is recognized until you ask, unless **Extract text
  automatically** is on in **Settings › AI**: then new images are read on this
  Mac as you copy them, and so is an image card you move to while the text
  column is open. **Recognize Existing Images…** there reads the images you
  already have whose text was never extracted, one at a time, and can be
  paused or stopped; **Clear Saved Results…** removes the text read from
  images, and the translations, kept on this Mac. An image's card shows when
  text you asked for is being recognized, and once it has been found. Search
  finds an image by the text found in it, and its card then says **Text in
  image**.
- **Translation.** ⌘T shows a translation of the selected text, or of the text
  in an image, beside its preview, made on this Mac with Apple's Translation
  into the language fixed in **Settings › AI**, or else the one you chose last,
  at first the first one in your language list that it offers. The language's
  name above the translation, or ⌥⌘T, opens a menu of languages that marks the
  ones to download first. Where a translation needs languages that aren't
  downloaded, **Download…** beside the reason asks macOS to download them; if
  they are downloaded when you close its sheet, the translation is made, and
  otherwise Try Again makes it once they are. An image's text is recognized
  first when it hasn't been. Code, links and parts already in that language
  stay as they are. Nothing is translated until you ask, unless **Translate
  automatically** is on in **Settings › AI**: then new text in another
  language is translated on this Mac as you copy it, and so is a text card you
  move to while the translation column is open. A card shows when a
  translation you asked for is under way, and once a text has been translated;
  when translating again fails, the earlier translation stays.
- **Cloud models, when you choose them.** With your own Anthropic or OpenAI
  API key in **Settings › AI**, either task can use a cloud model instead, and
  **Extract Text With** and **Translate With** in the actions menu (⌘K), and in
  the library's Item menu or a row's menu, or a click on a result column's
  subtitle, choose one, or this Mac, for a single clip. Then quick access, or
  the library, sends the text, or the image, you ask it to translate or read to
  that model, directly from your Mac, asking first as **Settings › AI** sets,
  and shows the answer in the same column, with the tokens each text or
  translation took and about what they cost. When a request fails, or a model
  declines it, the column says why and, where trying again won't help, offers
  Settings › AI or to make it on this Mac instead, or, where the account ran
  out of credit or reached its spending limit, the provider's billing or
  spending-limits page. What Keeptide does on its own, as you copy, always
  stays on this Mac.
- **You decide what stays.** Ignore specific apps, keep history for a day or
  forever, restore from Recently Deleted, and export your library to a folder.
- **Stays on your Mac.** Nothing you copy leaves your Mac, unless you ask quick
  access or the library to read or translate it with a cloud model you set up.
  Content that apps mark as private or transient, such as passwords from a
  password manager, is skipped.

## Install

Keeptide needs **macOS 26 or later** on **Apple silicon**.

1. Download `Keeptide-<version>-macOS-arm64.dmg` from
   [Releases](https://github.com/InsightProber/Keeptide/releases) once a test
   build is published, or [build it yourself](#build-from-source).
2. Open the disk image and drag **Keeptide** to **Applications**.
3. Open Keeptide from Applications. Test builds are not notarized, so macOS may
   block a downloaded copy the first time. If it does, click **Open Anyway** in
   **System Settings › Privacy & Security**.

## Getting started

1. **Launch Keeptide.** It runs from the menu bar. The welcome window explains
   what Keeptide saves and what it skips, and how to turn on direct paste. From
   then on, new copies are kept while Keeptide is running; what the clipboard
   already held is not imported.
2. **Copy as usual.** If macOS asks whether Keeptide may read what you copy in
   other apps, allow it. While new copies cannot be saved, quick access and the
   menu-bar menu say why.
3. **Press ⇧⌘V** to open quick access, or choose **Open Quick Access** from the
   menu-bar menu.
4. **Pick a clip.** Press ← or →, swipe on the trackpad, or type to search.
   To use a snippet, click **Snippets** at the top left, then a collection if
   you like, or press ⌘].
5. **Press Return**, or double-click the clip, to paste it into the app you
   came from. Without direct paste, Return copies the clip; press ⌘V to paste
   it yourself.
6. **Optional: turn on direct paste.** Choose **Enable Direct Paste…** from the
   actions menu (⌘K), or **Turn On Direct Paste…** in the welcome window or
   **Settings › General**. On macOS 27.3 or later, select Keeptide under
   **System & App Protection Override** and follow the system prompt. If macOS grants access
   only for selected apps and Keeptide cannot verify it, Return copies the clip
   for you to paste with ⌘V. On macOS 27.0–27.2, use **Device Control
   and Data Access**; on earlier versions, use **Accessibility**. When you
   return to Keeptide, **Settings › General** checks the permission again.
   If it still shows **Off** after you grant access, quit and reopen Keeptide.
   Keeptide sends the paste; it cannot confirm that the app
   received it.

### Quick access keys

| Key | Action |
| --- | --- |
| ⇧⌘V | Open or close quick access (change it in **Settings › Shortcuts**) |
| ← → | Move to the previous or next clip |
| ⌘[ ⌘] | Previous or next list: All, Snippets and your collections |
| ⌘L | Go to the list switch |
| Typing | Search the current list; All searches clips and snippets |
| Return | Paste into the app you came from, or copy |
| Double-click | Paste or copy the clip you double-click, as Return does with a clip |
| ⇧Return | Paste or copy as plain text |
| Space or ⌘Y | Show or hide a larger preview; a link's shows its page |
| ⇧⌘T | Show the text in the selected image beside its preview |
| ⌘T | Show the translation of the selected text, or of the text in the selected image, beside its preview |
| ⌥⌘T | Choose the language to translate into |
| ⌘. | Stop recognizing the text in an image, or translating |
| Return, ⌘C, ⌘S beside the text in an image or a translation | Paste it, copy it (or the part you selected), or save it as a snippet |
| ⌘K or right-click | Show every action for the selected clip |
| ⌘S | Save the clip as a snippet |
| ⇧⌘M | Save the clip into a collection, or add a snippet to one; choosing a checked collection takes the snippet out |
| ⌘D | Mark a snippet as a favorite, or unmark it; a clip is saved as a snippet first |
| ⌘⌫ | Move the clip or snippet to Recently Deleted; ⌘Z puts it back. With text in the search field, ⌘⌫ edits the text |
| ⌘E | Show the clip, or its snippet, in the library |
| ⌘N | Write a new snippet, in the collection you are browsing |
| Esc | Step back: close the text beside the preview, then the preview, clear the search and return to All, then close quick access |

### Library

Choose **Open Library** from the menu-bar menu, or press ⌘E in quick access to
show the selected clip, or its snippet, there.

- **Recent Clips** lists everything Keeptide kept. The toolbar copies the
  selected clip or saves it as a snippet, straight into a collection if you
  like; the Info button shows a snippet's type, collections, favorite and note.
  Images open fitted or at actual size, links show their page's picture and
  title and open only when you ask, and files use Quick Look.
- For an image, **Item › Extract Text** (⇧⌘T), or **Extract Text** when you
  right-click its row, shows its text beside it, recognized where Settings › AI
  says, or where **Extract Text With**, in the Item menu or the row's, chooses
  for the item, asking first as it sets; **Extract Text**, in either menu, names
  the cloud model it would send the image to. Copy, Save as Snippet and Close
  are beside the text and in the Item menu; Escape closes it too, and ⌘. stops a
  recognition. While the column asks before a clip goes to a cloud model, **Item
  › Send to** the provider sends it and **Don't Send**, or Escape, doesn't;
  ⌘Return answers as the column's default button does. Pointing at a line of the
  text, or a paragraph where line breaks are joined, marks the same text on the
  image, where Live Text finds it.
- With **Live Text**, text in an image can be selected on the image itself,
  looked up or translated from its menu. Copy, from the Edit menu, ⌘C or the
  image's menu, copies it as Keeptide copies text, so it doesn't come back as
  a clip; what the system's own panels copy, such as Translate's, does. The
  image is analyzed on this Mac once it has shown a moment, and nothing is kept
  of it.
- For a text or an image, **Item › Translate** (⌘T), **Translate To**, the
  toolbar's **Translate** or the same in its row's right-click menu shows its
  translation beside it, made where Settings › AI says, or where **Translate
  With**, in the Item menu or the row's, chooses for the item, asking first as
  it sets, the text in an image recognized first; **Translate**, in either menu,
  names the cloud models it would send to, and the Item menu, Escape and ⌘Return
  answer its question as they answer the text's. The language's name above the
  translation is the menu of languages to translate into, marked, once the
  text's language is known, for what each needs; the language chosen is the one
  quick access translates into too, unless Settings fixes one. A snippet is
  saved before it is translated, and once edited, its translation is to be made
  again. A row is marked, as its card in quick access is, while the text in its
  image or its translation is being made, once it has been, and when making it
  failed.
- **All Snippets** and **Favorites** hold what you keep on purpose; your
  **collections** sort them, a snippet can be in several at once, and
  **Unfiled** shows snippets that are in no collection. In a collection, ⌫
  takes a snippet out of it and nothing is deleted. Snippets have native text
  editing, find, a Markdown reading mode, and drafts that survive a restart.
- **Recently Deleted** keeps deleted items for seven days before they are
  removed for good, and you can restore them until then.
- The sidebar shows how many items each list holds. The **Filter** button over
  the list narrows it to favorites, to one kind of content or to the app it
  came from.
- **File › Export Library…** and **Export Selected…** copy the visible list or
  the selected items into a new folder. An export is a local snapshot, not a
  backup you can import.

<p align="center">
  <img src="docs/images/library.jpg" width="900" alt="The Keeptide library: a sidebar with Recent Clips, All Snippets, Favorites, two collections, Unfiled and Recently Deleted, each list with its count; a list of recent clips under New Snippet and Filter, each with the time it was copied and the app it came from; and the selected landscape image under its title and one line of details, with Copy, Save as Snippet, Favorite, Collection and Info in the toolbar">
</p>

### Settings

Choose **Settings…** from the menu-bar menu.

| Tab | What you can change |
| --- | --- |
| General | Card size, how much the selected card grows, faded strip ends, frequent clips, trackpad ticks, whether direct paste is on, opening at login, the welcome window and library export |
| Shortcuts | The quick access shortcut: ⇧⌘V, ⌥⌘V, ⌃⌘V or off |
| Privacy | Ignored apps, how long to keep clipboard history (from one day to forever), storage warnings, and whether links load their pages |
| AI | Whether recognized text keeps its line breaks, the language to translate into (the last one chosen, or one you fix), whether new text in other languages is translated as you copy it, what translating from each of your languages into it needs on this Mac, with **Download…** for languages not downloaded, whether Apple Intelligence is available (Keeptide doesn't use it yet), and the cloud models you add with your own Anthropic or OpenAI API key, which you can then choose as the engine for text recognition and translation, the prompts they are given, when to ask before a clip goes to one, and this month's estimated cost |
| iCloud | Shows that iCloud saving is not available in this build |

## Privacy

- Your history lives in a local library on this Mac, and iCloud saving is not
  available yet.
- Keeptide's app sandbox allows outgoing connections, for previews of the links
  you copy and for the cloud models you add with your own API key. Only two
  parts of Keeptide may use them.
  - The one for link previews loads the page of a web link you copy, or whose
    card or library row shows, for its title and picture, and keeps them on this
    Mac. It never loads a link whose address names this Mac or an address on
    your local network, or has a parameter that may carry a password, key or
    token. Loading a page tells its website the link and your IP address, as
    opening it would. The larger preview shows the page itself, in a view that
    keeps no cookies, cache or history, and a link you click there opens in your
    browser. Turn off **Load link previews** in Settings › Privacy and no page is
    loaded, and the previews kept are removed.
  - The one for cloud models connects only to Anthropic's and OpenAI's API hosts
    over HTTPS, follows no redirect, and keeps no cache or cookies. It connects
    when you add a key, to check the key by listing the provider's models, when
    you check it again, and when Settings › AI opens with a list a day old; and
    it sends a clip only when you ask quick access or the library to read or
    translate it with a cloud model, the one chosen for that task or one you
    choose for the clip, asking first as Settings › AI sets. Your key is kept in
    your keychain.
  - The helper that reads the clipboard never connects.
- Ignored apps, and content that apps mark as private or transient, are
  skipped. A copy larger than 50 MiB, or one whose formats cannot all be read,
  is not kept, and Keeptide says why until a later copy is kept.
- Text in images is recognized, and translations are made, on this Mac,
  unless you ask quick access or the library to use a cloud model you set up.
  Both are kept beside their item in the local library, and are not saved to
  iCloud or exported. The languages translating on this Mac needs are
  downloaded by macOS itself, when you agree in its own sheet.
- Clipboard contents are read in a separate sandboxed helper process, so a slow
  or faulty app cannot freeze Keeptide.
- When the disk is full, Keeptide stops saving new copies and says so. It never
  discards what you kept to make room.
- Keeptide never runs commands, and it does not log clipboard contents.

## Status

Development builds include local capture, quick access with lists for
snippets, favorites and collections, search, direct paste, links shown with
their pages' titles and pictures, text in images recognized and text
translated on this Mac, the snippet library with
collections (a snippet can be in several), favorites, list counts and filters,
history retention, Recently Deleted, local export, and cloud models in Settings
› AI, which quick access and the library can translate and read images with.

Planned:

- background iCloud saving and recovery after reinstalling;
- Developer ID signing, notarization and a public release.

Known limits:

- Source app attribution is best effort; it cannot prove which app wrote the
  clipboard. Clipboard contents replaced very quickly may be missed.
- A file reference points to a file on this Mac; it is not a backup of the file.
- The system's Allow / Ask / Deny clipboard permission flow still needs
  dedicated acceptance testing. Automated tests use isolated named pasteboards
  and temporary libraries.

The first release focuses on one Mac; a dedicated multi-device experience is
out of scope. See [Feature scope](docs/features.md) and the
[Roadmap](docs/roadmap.md) for details.

## Build from source

You need full Xcode with the macOS 26 SDK or later. Command Line Tools alone
cannot run the test suite.

```sh
git clone https://github.com/InsightProber/Keeptide.git
cd Keeptide
open Keeptide.xcodeproj
```

Select the shared **Keeptide** scheme and run. The project uses Swift 6 and
Apple frameworks only.

The main developer checks are:

```sh
./scripts/verify.sh all        # native tests, a Release build, warnings as errors
./scripts/verify.sh analyze    # Xcode static analyzer
./scripts/benchmark.sh         # 10,000-item search oracle, 100,000-item benchmark
./scripts/benchmark.sh --million
```

The benchmarks measure the search service in a Release test build with
synthetic items. They do not measure quick access rendering, input latency or
first-frame time. Logs, result bundles and reports stay in the ignored
`.local/` directory. [Contributing](CONTRIBUTING.md) covers focused runs and
validation boundaries.

### Test disk images

```sh
python3 scripts/package_dmg.py --version 0.1.0-rc.1 --build-number 1 --output .local/packages/0.1.0-rc.1
```

The output folder must not exist yet. The disk image holds the app, an
Applications shortcut, installation notes, and the project license and
notices. **These are ad-hoc-signed test builds, not Developer ID-signed or
notarized releases.** Packaging does not enable iCloud. macOS treats each newly
installed test build as a different app, so an earlier build's Accessibility
access does not carry over: if **Settings › General** says direct paste is off
for a newly installed build, use **Turn On Direct Paste…** again and follow the
permission prompt for that build.

- Publishing a GitHub Release, tagged like `v0.1.0` or `v0.1.0-rc.1` on a
  commit already in `main`, makes the **Release DMG** workflow attach the disk
  image, its SHA-256 checksum and build metadata. A tag alone publishes
  nothing.
- Pull requests also build the disk image and check it mounted read-only.
  **Run workflow** makes a downloadable Actions artifact, kept for 14 days,
  without publishing a release.
- Uploading again keeps matching assets and rejects a different file with the
  same name. Retrying only the publication job reuses the verified artifact; a
  different build needs a new version.
- The mounted volume shows the Keeptide icon. The downloaded `.dmg` file itself
  may keep macOS's standard disk-image icon.

## Principles

- Content stays available offline.
- Keeping a snippet protects it from history cleanup, and editing it preserves
  the original capture.
- Storage warnings are visible, and keeping history forever means no automatic
  eviction.
- iCloud, once available, will mirror current content in the background and
  help restore the library after reinstalling. It is not a version history:
  deletions propagate, and unsent local changes cannot be recovered from the
  cloud.
- AI-assisted retrieval and contextual suggestions are a possible future
  direction. The first release concentrates on a reliable, responsive native
  foundation.

## Project documents

| Document | Contents |
| --- | --- |
| [Feature scope](docs/features.md) | Planned first-release capabilities and boundaries |
| [Architecture](docs/architecture.md) | Native interfaces, content storage, search and cloud boundaries |
| [Roadmap](docs/roadmap.md) | Capability milestones and future direction |
| [Contributing](CONTRIBUTING.md) | Contribution workflow, verification and documentation policy |
| [Agent instructions](AGENTS.md) | Shared project guidance for Codex and Claude Code |

## License

Keeptide is licensed under the [Apache License 2.0](LICENSE).
See [NOTICE](NOTICE) for the project copyright notice.
