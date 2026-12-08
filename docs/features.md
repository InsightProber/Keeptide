# Feature scope

The table below describes the planned first release. Development builds
currently save new copies whenever Keeptide is open, with no pause switch, while
ignored applications and privacy filters decide what is skipped. They include
exact capture deduplication, a recent-clips list, original-format and plain-text
copying, and a quick-access panel that says why when new copies cannot be saved.
The panel shows clips as a row of cards on an opaque band, the latest first: the
clip copied, or copied or pasted from Keeptide, last, each card showing that
time; a use made while the panel is open counts the next time it opens, and a
type filter lists the clips it keeps by their copies. Cards come in small,
medium or large sizes as set in a minimal Settings window, which also sets how
much larger the selected card is drawn and whether the band's ends fade where
more cards continue. Each card's header is washed in its accent, the colour of
its collection or of the app it came from, and a soft light in the same colour
lies behind the selected card. The panel steps through them with
the arrow keys or a trackpad swipe, one clip per detent with a haptic tick on a
Force Touch trackpad. The recent cards use the later of a clip's last capture
and its last copy or paste from Keeptide. Using an older clip brings it back
to the front. Clips used from Keeptide more than once in total and at least
once in the last 90 days also qualify for the frequent section on the left.
Settings can turn that section off. The panel switches between all content, snippets and each
collection with the All | Snippets switch and the collection chips at its top
left, or with ⌘[ and ⌘]. It searches all content in the All list, and within the
chosen list otherwise, with a local full-text index, from a search that folds
into an icon at the band's right end until you type; a filter button beside it
narrows the list to favorites or to types. A link, copied as one or as text that
is one web address and nothing else (text links the history held before Keeptide
counted them stay text until copied again), has a card that shows the title and
picture of its page, which Keeptide loads as the link is copied or its card is
shown, unless Settings › Privacy turns this off; a link whose address names
this Mac or a local-network address, or has a parameter that may carry a
password, key or token, is never loaded. It previews text and images, and can
paste the selected clip, with Return or a double click, directly into the app
window it was opened from; Settings shows whether direct paste is on. Its
actions menu, or ⌘⌫, moves the selected clip or snippet to Recently Deleted, and
⌘Z puts it back while the panel stays open; in a collection's list the menu can
also take a snippet out of that collection. The native
library supports editable snippets; iCloud saving remains planned. There is no
application release yet.

### Named snippets, templates and the paste queue

Choose **Save and Name Snippet…** on a clip or **Rename Snippet…** on a saved
snippet. The title appears in the snippet list and is searchable. Changing it
preserves the original clip and its clipboard formats. Clear the title to use
the content preview again.

Type a field such as `{{ticket number}}` in a text snippet, then choose **Enable Template**.
Recognized fields are highlighted in the editor. You can also choose **Prompt Template**
in the inspector. For example, `Summarize {{material}} in {{language}}.` asks for two values at
use time. Repeating a field name uses the same value throughout the text. Open
the template directly from Quick Access to fill it for the target app, or use
**Fill and Copy…** in the library. Enter the values in the compact form and
expand **Preview** to read the completed text before copying or pasting. A template
added to the paste queue asks for its values when you use that row.

Press ⇧⌘C to open the floating queue and add the current selection. The source
app keeps keyboard focus. Press the shortcut again on the same selection to add
another queue entry. This shortcut uses the same send-keys permission as
direct paste and can be changed in Settings. In Quick Access the shortcut opens
the queue and adds the selected card. Choosing **Add to Paste Queue** from
the card’s hover button or action menu also opens the queue.

While the floating queue is open, each new ⌘C in the source app adds an item.
Drag the window by its header to keep it next to your work. It stays open
independently of Quick Access and fits within the available screen area.
Long entries show a shortened preview in the compact window and paste in full.
Pause collection to copy without adding items.

Choose first-added-first or last-added-first to set the order. The highlighted
row is next. Double-click any row to paste it immediately. Each paste removes that
row, and the window closes when the last row leaves the queue. When Keeptide
can only copy, the row stays available for a manual paste. Closing the window
ends collection, clears the remaining entries and cancels pending queue actions.
With the queue window closed, ordinary ⌘V pastes the current system clipboard.

Space opens a preview over the stationary quick-access band, with a brief zoom
that respects Reduce Motion. Text recognition and translation share the same
preview size and position. The close button or a click on the exposed band
dismisses the preview and preserves the current search and selection. Escape
closes an open result column first, then the preview.
Escape continues through the existing search layers before closing quick access.

A link's preview shows its page under its address and Open in Browser, in a web
view that keeps no cookies, cache or history. While the page loads, or when it
can't, its picture and title stand in. The page moves on by itself only to
addresses Keeptide would load, and the address shown changes to another site
only once that site's page shows. A link you click there, or a form you send,
opens in the default browser, and nothing is downloaded; a form that would send
what you typed other than in its address isn't sent. A link opened with
VoiceOver comes with no click or key press, so it counts as the page's own move;
Open in Browser takes the page shown to the browser. Once you click into the
page, Space scrolls it, and ⌘Y or Escape closes the preview. A link Keeptide
never loads, or any link while Load link previews is off, shows its address
alone.

⇧⌘T, or **Text** in the preview's bar, shows the text in a selected image
beside its preview: the image on the left and, on the right, its text recognized
on this Mac with Apple's Vision, line by line or joined into paragraphs. A tall
image, such as a long screenshot, is read in strips so that its small text is
found. Nothing is recognized until it is asked for, unless Extract text
automatically is on in Settings › AI, which it is not at first: then the text in
a new image is recognized on this Mac as it is copied, giving way to anything the
person asks for, its card shows nothing until it is done, and an image of more
than 16 million pixels is read scaled down to about that many, unless it is more
than twice as tall as it is wide, as a long screenshot is, which keeps its size so
that its small text is found. While the text column is open, so is an image card
moved to with nothing kept of its text, once it has shown a moment: it is read
whole, ahead of new copies, and shown being read in the column, though not on its
card, which then says when there is no text in it; it stops, keeping nothing, as
the person moves on, the list changes or the column closes. An image already
waiting to be read for its copy keeps its place, and one whose text the person
asked for or stopped is left to them while it shows. The recognized text is kept
beside its image on this Mac, not in iCloud or in exports, and so is finding that
an image has none: the column says so in later sessions too, nothing reads that
image again in the background, and Try Again, or ⇧⌘T once more, reads it again.
⌘. stops a recognition, and Escape closes the text before the preview. While the
text shows, Return pastes it instead of the image, through the same checks as a
clip; in a terminal it is a command, reviewed first when it has several lines
or control or invisible characters. ⌘C copies it, or the part selected, and
leaves quick access open; ⌘S saves it as a snippet of its own. A double-click
on a card, or a right-click on another card, still acts on that clip. An
image's card in quick access carries a small mark while its text is recognized
or waits its turn, once it has text, or when recognizing it failed; its help
tag and VoiceOver say which. Once an image's text is recognized, search finds the
image by it, under the same rules as other text; a clip and the snippet saved
from it are found by the text recognized in either. In quick access, the card of
an image found that way, and not by its title, says Text in image in place of its
size.

⌘T, or **Translation** in the preview's bar, shows a translation of the selected
text beside its preview: the text on the left and, on the right, a translation
made on this Mac with Apple's Translation into the language fixed in Settings ›
AI, or else the one chosen last, at first the first one in the person's language
list that Translation offers, each paragraph as it is done. The language's name
above the translation is a menu of the languages Translation offers, the
person's own first; ⌥⌘T opens it too, and **Translate To** in the actions menu
lists the same languages. Choosing one translates into it, and every translation
after, in this and later sessions; where Settings › AI fixes a language, it
translates that clip into it once and is kept for when Settings goes back to
Last Used. Once quick access shows the
text and its language can be told, the menu marks the languages it can't be
translated into yet: **Not Downloaded** where a language must be downloaded
first, and **Not Available on This Mac** where this Mac can't translate between
the two. A language Translation offers in more than one region, as it does
English, is listed once, in the region the person's language list names for it,
else its usual one. Code, links and parts already in that language stay as they
are. Both languages must be downloaded on this Mac, and Keeptide names any that
is missing before it translates, beside **Download…**, which asks macOS to
download them in its own sheet. Where they are downloaded when the sheet closes,
the translation is made; otherwise Try Again translates it once they are. A text
already in that language offers the next one. Nothing is translated until it is
asked for, unless Translate automatically is on in Settings › AI, and the
translation is kept
beside its text on this Mac, one per item, not in iCloud or in exports. ⌘. stops
a translation and shows what was made, marked incomplete, which is kept unless a
whole translation was kept before. Escape closes the translation before the
preview. For an image, ⌘T, or **Translation** beside **Text** in the bar,
translates the text recognized in it, with the image on the left: text
recognized or kept from before is translated as it is, and otherwise the image's
text is recognized first, which ⌘. stops too; an image with no text in it says
so. When translating again fails, the earlier translation stays and the column
says why; the same holds for the text in an image. While a whole translation
that was kept shows, Return pastes it instead of the clip, through the same
checks as a clip; ⌘C copies a whole translation, or the part selected, and
leaves quick access open, and ⌘S saves it as a snippet of its own. A card in
quick access carries a "文A" mark while its translation is made or waits its
turn, once it is translated, when the translation was stopped part way, or when
translating it failed; its help tag and VoiceOver say which, with the language
of a translation or why it failed.

The reusable-library service foundation also supports saving captures, creating
plain text, prompt, code and Markdown content, preserving originals during
edits, recoverable local drafts, and independent conflict copies. The native
library provides text editing, document-local find, explicit capture saving and
safe undo of a newly saved capture, saving a capture straight into a collection,
flat collections, each snippet in as many as it is added to, and favorites,
library-wide search from the list, a details panel for a snippet's type,
collections, favorite and note, sidebar counts from the search index, and a
filter for favorites, content kinds and source apps. Markdown reading mode keeps
source editing separate from rendering and never fetches embedded images. Typed
previews show stored URLs, bounded image resolutions and locally authorized
files. A link's row shows the title it was copied with over its address, or,
while Load link previews is on, the title its page gave, and its preview shows
the page's picture and title. They come from the previews quick access keeps,
and a page is loaded for the library once its row or preview has stayed in view
a moment. Item › Extract Text (⇧⌘T), or Extract Text in the menu of an image's
row, shows the text in the open image beside it, side by side where the detail
is wide enough and under the image where it isn't: the same text quick access
shows, recognized and kept the same way, with the engine Settings › AI chooses,
or the one Extract Text With, in the Item menu or a row's menu, chooses for the
item, which Extract Text, in the Item menu or a row's menu, then names, asking
first as it sets, with Copy, Save as Snippet and Close, which Item › Copy Text
and Save Text as Snippet repeat for the keyboard; Escape closes it, and ⌘. stops
a recognition. While it asks before a clip goes to a cloud model, Item › Send to
the provider and Don't Send, or Escape, answer it, and ⌘Return answers as its
default button does. An image in the library also carries Live Text: its text
can be selected on the image, looked up and translated, and Copy, from the Edit
menu, ⌘C or the image's menu, copies what is selected as Keeptide copies text,
though what the system's own panels copy, such as Translate's, comes back as a
clip; the image is analyzed on this Mac once it has shown a moment, and nothing
is kept of the analysis. Pointing at a line of the text beside an image, or a
paragraph where line breaks are joined, marks the same text on the image, where
Live Text finds it; Copy still takes what the person selected. Item › Translate
(⌘T) and Translate To, the toolbar's Translate, or the same in a row's menu show
the translation of a text, or of the text in an image, beside it in the same
way, Translate With, in the Item menu or a row's menu, choosing the engine for
the item as Extract Text With does: the language's name above it is the menu of
languages to translate into, marked, once the text's language is known, for what
each needs, and the language chosen is the one quick access translates into too,
unless Settings fixes one. A snippet is saved before it is translated, and once
edited, its translation is to be made again. A link or a file is not translated.
A row in the library is marked, as its card in quick access is, while the text
in its image or its translation is being made, once it has been, and when making
it failed, on a selected row too. Full input-method and accessibility acceptance
remains a release gate. History now has configurable retention, a seven-day
Recently Deleted window and explicit permanent removal. Settings report
allocated storage and let users configure or disable advisory warnings. Saved
snippets protect referenced content; permanent retention has no hidden count or
size quota. Local export creates a new directory containing portable originals,
readable derivatives and an independently verified manifest. It preserves exact
selected versions, supports cancellation before publication, and never
overwrites an existing destination. File references carry relocation metadata
without local paths or permissions. Archives are local snapshots; cloud recovery
remains planned.

## First release

| Area | Planned capability |
| --- | --- |
| Clipboard history | Capture supported text, rich content, images, URLs and file references, preserving original representations |
| Reusable snippets | Save a capture or create a short note, command, prompt or code fragment directly |
| Editing | Native text editing, recoverable drafts, light Markdown and preservation of the original capture |
| Quick access | A global shortcut, a band of clip cards, lists of snippets and collections, filters for favorites and types, keyboard navigation and explicit actions |
| Search | Fast literal full-text search, mixed-language content, short Chinese queries and useful filters |
| Organization | Flat collections; a snippet can belong to any number of them, plus independent favorites |
| Previews | Text, image, URL and file previews, link cards with their page's title and picture, and library rows with their page's title; Space opens a preview when results have focus |
| Text in images | Text recognized on this Mac in a copied image, shown beside its preview, kept locally and searched |
| Translation | A text clip, or the text in an image, translated on this Mac into the language chosen, shown beside its preview and kept locally |
| Reuse | Original-format copying, plain-text copying and permission-aware automatic insertion |
| Retention | Configurable history duration, including permanent retention; saved snippets remain independent of history cleanup |
| Recovery | Recently deleted content, clear storage errors and protection against partial writes |
| iCloud | Background saving of portable content and recovery after reinstalling |
| Export | Readable text/Markdown and a content archive with a verifiable manifest |
| Privacy controls | Ignored applications and privacy filters decide what is skipped, with no pause switch; a visible notice while new copies cannot be saved; local handling of file permissions |
| Accessibility | Keyboard access, native text composition, VoiceOver and system appearance preferences |

## Product boundaries

- The application is Mac-only. The first release does not include mobile apps,
  collaboration or a dedicated multi-device workflow.
- A file reference is not a backup of the file's contents.
- iCloud mirrors current data, including deletions. It does not provide an
  unlimited version history or guarantee immediate delivery of offline changes.
- Permanent retention avoids automatic age, count or capacity eviction. If the
  disk cannot safely accept new content, new copies are not saved, and Keeptide
  says so until there is room.
- Saved commands are content. Reusing them must not automatically execute them.
- Text recognition reads only images that were copied, when asked, and
  translation only the text of clips; Live Text reads the image open in the
  library once it has shown a moment, and keeps nothing of it. Keeptide does not
  read the screen or other apps' windows.
- Keeptide's own connections go only through two modules. The link preview
  module loads the pages of web links a person copies, or that quick access or
  the library shows, while Settings › Privacy's Load link previews is on; it
  never loads a link whose address names this Mac or a local-network address, or
  has a parameter that may carry a password, key or token. The cloud-model
  module connects over HTTPS to the model providers' API hosts, only after a
  person adds an API key in Settings › AI: to check the key by listing the
  provider's models, when the person checks it again, and when Settings › AI
  opens with a list a day old, and to send a clip a person asks quick access or
  the library to read or translate with a cloud model chosen for the task, or
  for the clip, after asking as Settings › AI says; what Keeptide does on its
  own stays on this Mac. iCloud mirroring uses the system's CloudKit service.
  The helper that reads the clipboard never connects.
- Direct paste needs permission to send keystrokes, granted in System Settings
  › Privacy & Security: in Accessibility up to macOS 26, Device Control and Data
  Access on 27.0 to 27.2, and System & App Protection Override from 27.3 (not
  27.3's Accessibility list, which is only for assistive apps). Without it,
  Return copies. Keeptide refreshes the system permission when the user returns
  from Settings. Opening Settings or restarting the app does not grant access.
  Keeptide checks the front app
  and window before it sends the paste and again after the panel hides. When
  they changed, or anything else is uncertain, it copies instead and says so. It
  sends the paste and does not confirm that the app received it.
- Keeptide uses this access to paste with ⌘V and to copy a selection with ⌘C when
  you invoke Copy Selection to Queue. Keeptide and its clipboard reader never
  read other apps' interfaces or the screen, and never monitor the keyboard;
  the setup guide says so where macOS warns about what such access could
  allow.
- When the target is a terminal, text is pasted as plain text only, and its
  trailing newline is removed. A multi-line command, or one with control or
  invisible characters, needs confirmation first, and **Copy As-Is** in the
  actions menu copies a clip complete. Keeptide never runs commands.
- Detailed implementation notes and internal delivery checklists are maintained
  separately from these public product documents.

## Later exploration

Semantic search and contextual suggestions are potential second-phase features.
They require separate decisions about model execution, privacy, consent, quality
and performance. They are not first-release promises.

## Application preferences and welcome

The native Settings window groups appearance, keyboard shortcuts, privacy, AI
and cloud availability. Settings › Privacy's Load link previews, on at first,
turns off loading the pages of links for their cards, the preview and the
library, and removes the previews kept. Settings › AI sets whether recognized
text keeps its
line breaks, can recognize the text in new images automatically, and in the
image card moved to while the text column is open, says how many images have no
extracted text, and sets the language translations are made in: Last Used, the
one last chosen in quick access, or one fixed there. It lists what translating
from each of the person's languages into that one needs on this Mac, with
Download… where a language isn't downloaded, opens Language & Region in System
Settings to manage them, and can translate new
text automatically: with Translate automatically on, which it is not at first,
text in another language is translated on this Mac as it is copied, giving way
to anything the person asks for, and its card shows nothing until it is done.
While the translation column is open, so is a text card moved to that has no
translation, once it has shown a moment, ahead of new copies, and that stops,
keeping nothing, as the person moves on, the list changes or the column closes;
one whose translation the person asked for or stopped is left to them while it
shows. Recognize Existing Images…, once confirmed, reads the images that have no
extracted text on this Mac, one at a time, newest first, giving way to anything
the person asks for; a clip and the snippet saved from it are counted and read
apart, as each shows its own text. The page shows how far it has got, with Pause
or Resume and Stop, and it waits by itself, saying why, while the Mac runs on
its battery and that is low or in Low Power Mode; what was read is kept, the
count says what is left, and a run that couldn't read the library says so.
Clear Saved Results…, once confirmed, removes the text read from images and the
translations kept on this Mac, leaving clips and snippets as they are; what is
under way goes on, and quick access and the library show only what is kept. Only
text of up to 5,000 characters is translated, if it isn't mostly code, links or
numbers and this Mac translates its main language without a download. The page
also says whether Apple Intelligence is available, which Keeptide doesn't use
yet. Its Cloud Models section adds an Anthropic or OpenAI API key, kept in the
keychain and checked by listing the provider's models, says how each provider's
connection stands, and lets the person choose each task's model and whether to
use the provider by default, check the key again, replace it or remove it. Once
a provider has a key, Text Recognition and Translation each offer it as their
engine beside this Mac, named with the model it would use. Prompts… lets the
person rewrite the prompt cloud models are given for each task, says what
Keeptide fills in it and the line it adds after it, and shows the request a
made-up clip would be sent as, by the code that makes real ones: the model
chosen for each task and how it is asked, the instructions and the message,
or why a request can't go there now; the prompts stay in this Mac's
preferences, outside exports and iCloud. Privacy & Usage sets whether Keeptide
will ask before a clip goes to a cloud model the first time for each provider or
every time, forgets the answers given, and says what this month's requests came
to, as an estimate from Keeptide's own price list. Quick access and the library
send a clip to the cloud model chosen for a task, or the one Extract Text With
or Translate With in the actions menu, or the library's Item menu or a row's
menu, or a result column's subtitle, chose for the clip, which quick access's
actions menu and the library's Extract Text and Translate, in the Item menu or a
row's menu, name, only when a person asks for its text or its translation,
asking first in the result column as this page says, and count each request a
model answers; the column says what each text or translation it shows took and
about what it cost, and where a request failed for a reason trying again won't
fix, or a model declined it, offers Settings › AI or to make it on this Mac
instead, or, where the account ran out of credit or reached its spending limit,
the provider's billing or spending-limits page in a browser; where a provider
asked to wait before trying again, the request isn't sent to it again until
then, however it is asked for, and the column says why and counts down, while
this Mac, another provider or another language goes at once. Keeptide saves new
copies from first launch, with no switch to turn that off; the welcome says
what it saves and what it skips, and how to turn on direct paste. Shortcut
changes preserve the last working registration if a new choice fails. Login-item
controls reflect the operating system status. iCloud is explicitly unavailable
in the current build.
