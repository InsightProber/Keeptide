# Architecture overview

Keeptide is designed as a local-first native macOS application. This document
describes the overall architecture. The native shell, local storage foundation,
local clipboard capture, a rebuildable local search index, and quick-access
browsing on a band of clip cards, search, text and image preview, copying, and
direct paste into the app window quick access was opened from are implemented.
The snippet service foundation, including recoverable drafts and conflict copies,
the native snippet editor, and local export UI are implemented. Cloud integration
remains planned.

## Native interfaces

Two interfaces serve different tasks:

- **Quick access** is a compact, temporary panel for searching, previewing, and
  reusing clips and saved snippets while working in another application.
- **The library** is a persistent workspace for creating snippets, editing short
  notes, organizing collections, and managing retained content.

SwiftUI provides the interface structure. AppKit supplies native window, focus,
text editing and system integration where those behaviors need precise control.
Both interfaces use the same application services and content model.

## System overview

```mermaid
flowchart TB
    Quick[Quick-access panel] --> Services[Content and application services]
    Library[Library window] --> Services
    Capture[Clipboard capture] --> Services
    Services --> Store[Core Data / SQLite content store]
    Store --> Search[Rebuildable full-text index]
    Store --> Preview[Derived previews and thumbnails]
    Store <--> Cloud[Private CloudKit storage]
    Services --> Reuse[Validated copy and insertion]
```

## Content and persistence

Core Data, backed by SQLite, is the authoritative content store. Metadata and
large content are handled separately so browsing the library does not require
loading every image or rich representation into memory. Portable content and
local-only usage and file access information use separate stores. Atomic content
transactions validate versions and references before committing. Snapshot reads
retain a consistent view while later edits proceed; an unavailable old payload
terminates the snapshot instead of mixing versions. Persistent changes identify
records for downstream consumers without duplicating their bodies.

Clipboard body reads run in a short-lived helper process with the application's
inherited sandbox. The main process observes clipboard versions, applies capture
policy, and admits only the matching read result. Cancellation and shutdown drain
pending capture work before closing storage. Foreground-app attribution remains
observational; permission and source-identity limitations must remain visible.

An original capture preserves the clipboard content and its representations.
A saved snippet can initially reference that capture. Its first body edit creates
independent editable content, preserving the original. Independently created
snippets keep their identity even when their text happens to match.

Repeated captures are deduplicated only when their complete content matches.
Search normalization does not alter stored content or determine content identity.
History retention and saved-snippet lifetime are independent. Content is reclaimed
only when its retention and references permit it.

The snippet service layer now performs capture saving, independent creation,
copy-on-write edits, and conflict preservation through the same transactional
store. Display types survive reopening and older stores migrate without changing
capture bytes. Local drafts are isolated by library and editing session, written
atomically, and retained when saving fails. Composition and asynchronous saves
are coordinated before changes reach the content store. The native editor uses
those contracts for recoverable editing, document find, search, and explicit saves.

## Retention and safe maintenance

History expiration, recoverable removal and permanent removal are separate
operations. Saved snippets retain the content they reference. Permanent cleanup
records its progress durably across the content and local stores, checks exact
identities and references, and resumes after interruption. Active snapshots
protect payloads they still need, and unknown recovery formats remain preserved.

Storage warnings do not impose quotas. If a write fails for lack of disk space,
Keeptide says so and tries each new copy only as it arrives, and only the
rebuildable search index is eligible for automatic cache removal. Primary
content and drafts remain intact.

## Search and previews

Full-text search is a derived SQLite index, rebuilt from the content store when
necessary. It supports literal queries, mixed languages, and complete progressive
matching for short queries. Results carry enough identity and version information
to reject obsolete content before an action is performed. Text recognized in an
image is indexed as part of the image's text. It is kept in the local store,
which keeps no change history the index reads, so each indexing pass checks
whether the recognized text changed and indexes those images again.

Previews and thumbnails are also derived. Expensive work runs away from the UI
thread and can be cancelled when the user changes selection. Markdown previews
do not fetch remote resources, and a link's preview loads its page only through
the link preview module described below.

## iCloud and local boundaries

`NSPersistentCloudKitContainer` mirrors portable content into the user's private
CloudKit database. Local edits remain usable offline. Initial recovery validates
content before making it actionable and protects partially restored data from
destructive maintenance.

Cloud activity is reported at the level the platform can establish. A successful
container event is not a receipt for every individual item. Account transitions
must isolate stores and avoid mixing libraries.

Indexes, thumbnails, drafts, usage summaries and local file access permissions
stay on the Mac. File references do not imply that the referenced file itself has
been uploaded. Recovered references may require the user to locate a file again.

## Permissions and reuse

Keeptide saves new copies whenever it is open, with no pause switch; ignored
applications and privacy filters decide what is skipped. While new copies cannot
be saved, quick access, the menu bar and the library say why. Direct paste uses
the system's permission to send keystrokes, which the user grants in System
Settings (Accessibility up to macOS 26, then Device Control and Data Access,
and System & App Protection Override from 27.3). Without it, quick access
copies. Opening the setup guide or returning from System Settings triggers
a fresh permission check. Quick access notes the app
window it was opened from. It checks the front app and window before it sends a
paste and again after the panel hides. If they changed, or anything is
uncertain, it copies the clip instead and says so. Keeptide sends the paste and
does not confirm that the app received it.

When the target is a terminal, text is pasted as plain text only, and its
trailing newline is removed. A multi-line command, or one with control or
invisible characters, needs confirmation first, because a terminal can run each
line, or act on such a character, as soon as it arrives. **Copy As-Is** in the
actions menu copies the clip complete. The application does not execute saved
commands: the paste is the only keystroke it sends.

## Text recognition and translation

Text in an image is recognized on this Mac with Apple's Vision framework, from
the image's full-size original rather than a card's thumbnail, and off the main
thread. Engines are grouped in three tiers: Apple's frameworks on this Mac;
cloud models a person chooses, which quick access and the library send the
person's requests to; and, planned, Apple Intelligence on Macs that have it. A
tall image is read in strips, because Vision only finds text that is large
enough against the region it reads; each paragraph comes whole from one strip. A
shared streaming module runs each request as one job per item and action, which
a newer request replaces, and saves its result once. Work on this Mac runs one
job at a time, in order: what a person asks for, then what is made for the card
a result column shows, then what is made for new copies; a running job that
comes later in that order gives way, and is asked for again behind. Recognized
text is derived data, kept beside its item in the local store: it follows the
item into Recently Deleted and back, is removed with it, is bound to the item's
exact content, and is never mirrored to iCloud or exported.

Translation runs on this Mac with Apple's Translation framework. Natural
Language tells each paragraph's language first, after code, links and numbers,
which it misreads, are set aside; paragraphs already in the target language stay
as they are. Every language pair is checked before any text is translated, so a
language to download is named at the start, and the paragraphs in one language
are translated in one session, each sent as it is done. Download… hands the pair
to a SwiftUI translation task in the window that asks, where macOS asks the
person in its own sheet and downloads the languages itself; its answer doesn't
say whether they were downloaded, so the pair is checked again after. A
translation is kept as recognized text is, one per item whatever its language. A
whole result replaces the one before, even one with nothing in it; a job that
fails, or whose result the store turns away, leaves the earlier one, and so does
a stopped one when the earlier one is whole.

## Extension boundary

Stable content identities, versions, change consumption and a shared search
interface allow future semantic retrieval to be added as a derived capability.
On-device model inference uses only Apple's frameworks, for text recognition,
Live Text on the library's images, language identification and translation today. The first release does not include embeddings or background input
monitoring. Future suggestions must preserve the same permission and
content-validation boundaries.

Keeptide's own network access is confined to two modules, the only code that may
reach the network: the cloud-model module in `Keeptide/CloudModels/`, which uses
URL loading, and the link preview module in `Keeptide/LinkPreviews/`, which may
use only the system's LinkPresentation and WebKit. The clipboard reader, which
inherits the app sandbox and its outgoing connections, never uses them. The
cloud-model module connects only over HTTPS, on HTTPS's port, to the hosts it is
given, Anthropic's and OpenAI's APIs by default. It follows no redirect, so that
a request and the key in its headers go nowhere else, keeps no cache, cookies or
credentials, and logs nothing it sends or receives. An answer's body streams in
as each line ends, and stopping reading it cancels the request. Settings › AI
uses it to check an API key a person adds, by listing the provider's models,
and to list them again when the person checks the key again or opens Settings ›
AI with a list a day old; the key is kept in the keychain. A person's request
in quick access or the library, to read an image's text or translate a clip,
goes through it too, to the model Settings › AI chose for the task or the one
the person chose for the clip, once the person agrees as Settings says; work
Keeptide does on its own stays on this Mac.
The link preview module loads the page
of a web link a person copied, to show its title and picture, through the
system's LinkPresentation, and shows the page itself in quick access's preview
in a WebKit view that keeps no data: each has a store of its own, and nothing is
downloaded. It refuses a link whose address leads to this Mac or the local
network, including any IP address and any name written with escapes; one that
names a user or a password; and one with a parameter that may carry a token,
key, password, session, signature or a code that isn't plainly a country's, a
postal one or the like, or that holds a JSON Web Token, escaped or not. A link
another carries in a parameter, as a click tracker's does, is held to the same
rules. A page in the preview moves on by itself, through redirects or its own
script, only to addresses held to these rules, and a link within it moves within
it. The address shown follows the page within its origin, and to another origin
only once that origin's page shows. A link the person clicks there, or a form
they send, goes to the default browser, also when it asks for a new window; a
form that would send its data other than in its address isn't sent, since the
browser is given an address alone. A click the page makes counts as theirs only
right after a click or key press of their own, once, and never while one of the
page's navigations is on its way. A window its script asks for opens nowhere.
The module can't check what an address doesn't show: a public name that resolves
to a local address, where LinkPresentation's fetch redirects, and what a page
loads for itself, its pictures, scripts and frames among them. What it loads is
a cache it can rebuild, kept under a hash of each address: previews unused for
30 days go, and the least recently used ones beyond 64 MB, checked as a preview
is asked for, at most once a day, and after every 50 pages loaded. Quick
access's link cards and the library's link rows and previews use it while
Settings › Privacy's Load link previews is on: a link's page is loaded as it is
copied, as its card is framed, and once its row or preview in the library has
stayed in view a moment; at most 32 wait to be loaded, the latest asked for
first, and turning the switch off removes what was kept. A test session loads no
page: it has no previews, or synthetic ones a UI test asks for, with text in
place of each page. Source-boundary tests keep those APIs, and the HTML
importer, which loads what a page links to, out of the rest of the app and the
reader, keep tests from naming the system's link loader, and let only the app
delegate give quick access pages from the web. iCloud mirroring goes through the
system's CloudKit service instead.

## Local export

Export reads a fixed local snapshot and keeps its source content protected until
publication finishes. Portable originals and readable derivatives are written
to a new directory, then independently checked against the declared content
identities and file digests. Publication uses an exclusive atomic rename and
never replaces an existing directory. This provides verified, atomic publication
while the system is running; it is not a guarantee against sudden power loss.
Local file permissions, bookmarks and reference paths are excluded. Exports do
not claim remote completeness and are separate from future cloud recovery.
