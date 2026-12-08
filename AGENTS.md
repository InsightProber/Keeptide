# Keeptide contributor and agent instructions

This is the canonical project contract for coding agents. Codex discovers this
root `AGENTS.md`; Claude Code reads the root `CLAUDE.md`, which imports it.
Maintain one set of rules. Do not duplicate them in tool-specific files.

The repository uses Apache-2.0. Preserve the license, copyright notices and any
required third-party attribution when changing or adding material.

## Project and current state

Keeptide is a native macOS clipboard history and reusable snippet library.
The first release targets macOS 26+ with Swift 6, SwiftUI and AppKit, Core Data
backed by SQLite, a rebuildable full-text search index, and private CloudKit
storage. Native interaction quality and data reliability are release criteria.

The repository contains an early native foundation: the `Keeptide` application,
unit and UI test targets, a separate `KeeptideSystemTestHost`, and a shared Xcode
scheme. The storage foundation includes two local Core Data stores, typed
transactions, content validation, consistent snapshots, and persistent change
consumption. Local capture saves new copies whenever Keeptide is open, with no
pause switch: ignored applications and privacy filters decide what is skipped,
and it includes exact deduplication, recent clips, and original-format
copy-back. A rebuildable local full-text index consumes
persistent history, and the quick-access panel is a
centered band of large clip cards (small, medium or large, with trackpad ticks
and a minimal Settings window) that browses recent clips, the latest copied or
used from Keeptide first, searches all content, previews text and images, and
copies the selected item. Clips copied or pasted
from Keeptide more than once, and used in the last 90 days, form a frequent
wing to the left of the latest card, the most used beside it; Settings can turn
it off. With the Accessibility (send keys) permission it can paste the selected
clip directly into the app window it was opened from, and it copies instead,
saying so, when that window changed or anything is uncertain. The welcome window and
Settings show how to grant access on the current version of macOS. Text pasted into
a terminal is plain text without its trailing newline, and a multi-line command,
or one with control or invisible characters, is confirmed first. Keeptide never
runs commands, and it does not confirm that the app received a paste. The snippet
service foundation preserves capture identity during saving and body edits,
retains conflicting edits separately, and recovers local drafts. Its native editor
supports recoverable editing, document find, search, and explicit saving. Persistent
file authorization is local and explicit. ⇧⌘T shows the text recognized on this Mac
in a copied image beside its preview, and keeps it locally beside the image, where
search finds the image by it; Return, ⌘C and ⌘S then paste, copy or save that text
instead of the image. In the library, Item › Extract Text and Translate show the
same text and translations beside the open item, and an image carries Live Text:
copying from it goes through Keeptide, apart from the system's own panels, such
as Translate.
⌘T shows a translation of a text clip, or of the text in an image, recognized
first when needed, beside its preview, made on this Mac with Apple's Translation
into the language fixed in Settings › AI, or else the one last chosen from the
menu its title and ⌥⌘T open, which marks the languages not downloaded, and kept
locally; Return, ⌘C and ⌘S then take it in the same way; Download…
beside a translation that needs languages, and in Settings › AI, asks macOS
to download them in its own sheet; translating or recognizing again that
fails leaves the earlier result. Settings › AI sets the
line breaks and the language to translate into, Last Used or a fixed one, can
recognize the text in new images automatically in the background on this Mac, and
in the image card moved to while the text column is open, reads the library's
existing images when asked, with progress, pause and stop, can translate new text
in other languages automatically in the background on this Mac, and the text card
moved to while the translation column is open, lists what
each preferred language needs to be translated into it, and says whether Apple
Intelligence is available; nothing uses Apple Intelligence yet.
Settings › AI's Clear Saved Results… removes the text read from images and the
translations kept on this Mac, leaving clips and snippets as they are.
Lifecycle maintenance includes configurable retention, Recently Deleted, durable
cleanup and disk-pressure recovery; iCloud integration remains planned.
A network boundary is in place: only two modules may connect.
`Keeptide/CloudModels/` connects over HTTPS to the model providers' API hosts.
`Keeptide/LinkPreviews/` loads the pages of copied web links through
LinkPresentation for the titles and pictures their cards and the library show,
and shows a link's page in quick access's preview in a web view that keeps
nothing, unless Settings › Privacy's Load link previews is off.
Settings › AI adds an
Anthropic or OpenAI API key, kept in the keychain and checked by listing the
provider's models, and records each task's model, whether to use that
provider by default, the prompts the models will be given, kept on this Mac,
and when to ask before sending. Quick access and the library send a clip a
person asks them to read or translate to the model Settings › AI chose for the
task, or to the one, or this Mac, chosen for the clip with Extract Text With,
Translate With or the result column's subtitle, after asking as Settings says;
what Keeptide does on its own stays on this Mac.
Planned capabilities must stay labelled until implemented and verified.

## Start here

- Read `README.md`, `docs/architecture.md`, `docs/features.md`, and
  `docs/roadmap.md` for the public product contract.
- If `.local/README.md` exists, read it to find the current Chinese design and
  implementation plan. Load only the detailed documents relevant to the task.
  Local material is optional on a fresh clone; do not invent missing decisions.
- Inspect the actual files and Git state before editing. Follow the latest
  explicit user decision and the applicable project instructions.
- Keep changes bounded and reviewable. Continue authorized, reversible work
  without repeated confirmation. Escalate destructive actions, missing authority,
  or genuinely unresolved product decisions.
- Delegate independent, bounded work when useful. Assign file ownership and do
  not revert another contributor's changes. Do not require a specific agent
  runtime, personal plugin, or model for ordinary project work.

## Documentation and publication boundary

| Material | Location | Language | Git policy |
| --- | --- | --- | --- |
| Product overview | `README.md` | English | Tracked and public |
| Overall architecture, feature scope, milestones | `docs/` | English | Tracked and public |
| Shared contributor and agent rules | `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md` | English | Tracked and public |
| Detailed designs, module contracts, PR plans, research, QA evidence, prototypes | `.local/docs/` | Chinese prose; original technical evidence may retain its language | Ignored; local only |
| Local indexes, tooling notes and session artifacts | `.local/` | Chinese prose | Ignored; local only |

- Public product documents describe Keeptide on its own terms and cover stable,
  high-level decisions. Keep module schemas, execution checklists, exact internal
  interfaces, detailed PR breakdowns and private investigation records local.
- Never copy private documents or evidence into a public issue, PR description,
  commit message, release, screenshot, or CI artifact. Publish a concise English
  summary of the relevant change and validation instead.
- Public documents must not link to ignored documents or personal filesystem
  locations. An inline path explaining the documentation policy is fine; a link
  requiring unpublished local content is not.
- Keep comparative research and third-party implementation observations local.
  Do not fabricate claims of novelty or provenance. Preserve any required license
  notices and attribution for code or assets that are actually reused.
- Workflow and skill defaults do not override this boundary: save detailed plans
  under `.local/docs/`, even if a workflow normally commits them under `docs/`.
- `.gitignore` does not untrack files already committed. Before every commit,
  inspect `git diff --cached --name-only` and `git diff --cached`; ensure
  `git ls-files -- .local` is empty. Never force-add private material.
- If private material was already committed, stop publication and report it;
  adding an ignore rule alone does not repair published history.

## Native macOS engineering

- Use Apple system frameworks and public APIs. Do not add dependencies or change
  the minimum OS without a concrete need and explicit authorization.
- Prefer native controls and text editing. Use AppKit where window focus, global
  shortcuts, text composition, or system integration requires it.
- Use system appearance, typography and semantic colors. Apply Liquid Glass to
  suitable navigation and controls; keep reading and editing surfaces legible.
- Every important action must work with keyboard and pointer input. Respect
  marked text, selection, undo/redo, VoiceOver, increased contrast, reduced
  transparency and reduced motion. Avoid global shortcuts that override editing.
- Keep UI state on `MainActor`. Use structured concurrency, cancellation and
  explicit isolation. Do not move managed objects across actors or perform
  large image decoding, indexing or storage maintenance on the main thread.
- Keep file membership, shared schemes and deployment settings correct when
  adding Xcode files. Check API availability on the minimum supported macOS.
- Prefer a small, clear implementation over speculative abstractions.
- On-device model inference uses only Apple's frameworks: Vision for text
  recognition, VisionKit for Live Text on the library's images, Natural Language
  to tell languages apart, and Translation; Apple Intelligence on Macs that have
  it is planned. Cloud models a person chooses explicitly, with their own API
  key, are reached only through `Keeptide/CloudModels/`. The first release does
  not include embeddings, vector storage or input monitoring.

## Storage and privacy invariants

- Core Data owns persisted content. Search indexes and preview caches are derived
  and rebuildable; never edit Core Data's private SQLite schema or support files.
- Original clipboard captures remain immutable. Editing a saved snippet must not
  alter the original capture or another independently created snippet.
- Exact capture deduplication must preserve all representations and ordering.
  Identical visible text alone does not establish identical content or identity.
- Expiration, manual deletion and permanent removal have distinct semantics.
  Retained snippets protect referenced content. Permanent retention is not a
  hidden count or storage quota; storage pressure must not silently discard it.
- CloudKit provides background mirroring and recovery. Container events do not
  prove individual records are remotely complete. Validate imported content
  before use, isolate account changes, and suspend destructive maintenance
  during initial recovery.
- Keep file permissions, bookmarks, local paths used as file references, drafts,
  indexes and usage summaries local. Do not log clipboard bodies or credentials.
  Preserve user-authored text as data; do not rewrite paths inside commands.
- Only `Keeptide/CloudModels/` and `Keeptide/LinkPreviews/` may use the
  network. The cloud module connects over HTTPS to the hosts it is given, with no
  redirects, no cache, cookie or credential storage, and no logging of what it
  sends or receives. The link preview module loads only http and https links a
  person copied, through LinkPresentation and WebKit alone, and any web view in
  it keeps no data. It refuses a link whose address leads to this Mac or the
  local network, names a user or a password, or may carry a secret, and a page
  it shows moves on only to addresses it would load itself; a link the person
  clicks there goes to the default browser, and a page's click counts as theirs
  only right after their own input. What the address can't show (a name that
  resolves locally, where the metadata fetch redirects, what a page loads for
  itself) is not checked. It keeps what it loads only as a rebuildable cache and
  logs no address or page.
  The pasteboard reader inherits the sandbox's outgoing connections and never
  uses them. Source-boundary tests keep URL loading, sockets, web views, link
  previews and the HTML importer out of everything else; they can't tell a
  remote URL from a file, so never give a URL that may be remote to a
  `contentsOf:` initializer. Tests give every model client a stand-in for the
  network and never build the system's link loader, and only the app delegate
  gives quick access pages from the web. iCloud mirroring goes through the
  system's CloudKit service and does not belong in either folder.
- Tests use synthetic content, temporary stores and isolated cloud resources.
  Never inspect or modify personal clipboard history to populate tests.
- Automatic insertion requires current target, permission, identity and content
  checks. Keep an explicit copy fallback; never execute commands automatically.

## Verification and evidence

- Verify links, publication boundaries and `git diff --check` for documentation.
- Use full Xcode with the macOS 26 SDK or later. `DEVELOPER_DIR` may select a
  specific installation. Command Line Tools alone cannot run native tests.
- Run `./scripts/verify.sh unit`, `integration`, or `ui` for complete XCTest
  targets; append a class name for focused runs. Use `release-build`,
  `warnings-build`, `analyze`, or `all` for broader checks. The shared project/scheme is `Keeptide`; results stay in `.local/`.
  A test run that passes keeps its summary only; its result bundle, about 150 MB,
  stays when the run fails or with `KEEPTIDE_KEEP_RESULT_BUNDLE=1`.
- Use `./scripts/benchmark.sh` for the fixed 10k oracle and 100k Release search
  benchmark. `--million` explicitly selects the larger stress dataset. Its
  service-level latency evidence does not establish UI presentation latency.
- Run `python3 -m unittest discover -s scripts/tests -v` when changing the
  verification script. These checks do not substitute for native XCTest.
- Package an ad-hoc Release DMG with `python3 scripts/package_dmg.py --version VERSION --build-number NUMBER --output NEW_DIRECTORY`.
  The workflow tests disk-image integrity and mounted app signatures; this does
  not establish Developer ID or notarization readiness.
- Test behavior and failure boundaries. For meaningful changes, run focused
  tests first, then the relevant integration/build checks. Do not add tests that
  merely mirror formatting or implementation details.
- Storage changes need real temporary-disk tests and reopen/migration coverage.
  Search changes need literal input, short Chinese queries, cancellation and
  stale-result checks. Preserve stable synthetic migration fixtures.
- Native UI, text composition, focus, permissions and cross-application actions
  require signed native-app evidence. A web mockup cannot establish these claims.
- Cloud recovery requires a real isolated-account round trip. Mocks establish
  application rules, not cloud-service behavior. Performance claims require a
  recorded Release build, dataset and machine.
- Report what changed, why, what actually ran, and remaining gaps. Keep detailed
  logs and captures local; public summaries must be sanitized and truthful.

## Review and delivery

- Each PR must build and validate on its already-merged dependencies. Do not
  count passing tests on a future dependency as integration evidence.
- Flag content loss, wrong-target insertion, stale content execution, broken
  IME/focus, private-data publication and cross-account writes as release blockers.
- Treat signing, notarization and production cloud-schema deployment as explicit
  release operations, separate from ordinary builds and merges.
- GitHub publication must be within the user's requested scope. Recheck the
  destination account, repository and staged content before sending it.
- Keep public milestones at capability level. Track detailed progress, failures
  and implementation decisions in the local Chinese plan.
