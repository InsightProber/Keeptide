#!/usr/bin/env python3

from pathlib import Path
import plistlib
import re
import unittest


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
SHELL_DIRECTORIES = (
    REPOSITORY_ROOT / "Keeptide" / "App",
    REPOSITORY_ROOT / "Keeptide" / "QuickAccess",
    REPOSITORY_ROOT / "Keeptide" / "Library",
)
FORBIDDEN_CLIPBOARD_ACCESS = re.compile(r"\bNSPasteboard\b|\bUIPasteboard\b")

APP_SOURCES = REPOSITORY_ROOT / "Keeptide"
CLOUD_MODULE = APP_SOURCES / "CloudModels"
LINK_PREVIEW_MODULE = APP_SOURCES / "LinkPreviews"
NETWORK_MODULES = (CLOUD_MODULE, LINK_PREVIEW_MODULE)
PASTEBOARD_READER = REPOSITORY_ROOT / "KeeptidePasteboardReader"
UNIT_TESTS = REPOSITORY_ROOT / "KeeptideTests"
UI_TESTS = REPOSITORY_ROOT / "KeeptideUITests"
APP_ENTITLEMENTS = REPOSITORY_ROOT / "Config" / "Keeptide.entitlements"
PROJECT = REPOSITORY_ROOT / "Keeptide.xcodeproj" / "project.pbxproj"
APP_SOURCES_PHASE = "A07000000000000000000001"
READER_ENTITLEMENTS = REPOSITORY_ROOT / "Config" / "PasteboardReader.entitlements"
ACCESSIBILITY_GATE = "Keeptide/Paste/AccessibilityGate.swift"
APP_DELEGATE = "Keeptide/App/KeeptideApp.swift"
# Reading another app's interface, or the screen, needs Accessibility or Screen Recording access; direct paste asks
# only to post events.
ACCESSIBILITY_ELEMENT_OR_SCREEN_CAPTURE = re.compile(
    r"\bAXUIElement\w*|\bAXIsProcessTrusted\w*|\bCGWindowListCreateImage\w*|\bCGDisplayCreateImage\w*"
    r"|\bCGDisplayStream\w*|\bScreenCaptureKit\b|\bSCStream\w*|\bSCShareableContent\b"
    r"|\bCG(?:Preflight|Request)ScreenCaptureAccess\b"
)
# The patterns match across line breaks, and Swift allows white space on either side of a call's opening parenthesis.
KEYBOARD_EVENT_POSTING = re.compile(r"\.post\s*\(\s*tap\s*:|\bCGEventPost\w*|\bpostToPid\b|\bpostToPSN\b")
KEYBOARD_EVENT_CREATION_OR_POSTING = re.compile(
    r"\bCGEvent\s*\(\s*keyboardEventSource\b|" + KEYBOARD_EVENT_POSTING.pattern
)
APPLICATION_ACTIVATION = re.compile(
    r"\b(?:NSApp|NSApplication\.shared)\??\.activate\b|\.activate\s*\(\s*(?:\)|options\b|from\b)"
    r"|\bactivate\s*\(\s*ignoringOtherApps\b|\bactivateIgnoringOtherApps\b|\.unhide\s*\("
)
LIVE_SYSTEM = re.compile(r"\.live\b")
# Only the app delegate may give the capture session access to the live keystroke service.
LIVE_WIRING = re.compile(
    r"CaptureSession\s*\(\s*preferences\s*:\s*capturePreferences\s*,"
    r"\s*directPaste\s*:\s*\.live\s*\)"
)
# Reaching the network: URL loading, the Network framework, CFNetwork's sockets and HTTP messages, looking a host up,
# and opening a socket; and loading what a page links to, as web views, link previews, AsyncImage and the HTML importer
# do. `contentsOf:` initializers also read files, so they can't be told apart here; AGENTS.md rules them out instead.
NETWORK_ACCESS = re.compile(
    r"\b(?:NS)?URLSession\w*|\b(?:NS|NSMutable)?URLRequest\b|\bNSURLConnection\b|\bimport\s+Network\b"
    r"|\bNW(?:Connection|Listener|Browser|PathMonitor|Endpoint|Parameters|ProtocolFramer)\w*"
    r"|\bCFSocket\w*|\bCFStreamCreatePairWithSocket\w*|\bCFHTTPMessage\w*|\bCFReadStreamCreateForHTTPRequest\b"
    r"|\bgetaddrinfo\b|\bgethostbyname\w*|\bCFHost\w*|\b(?:NS)?NetService\w*|\bgetStreamsToHost\b"
    r"|\bsocket\s*\(\s*(?:AF|PF)_"
    r"|\bimport\s+(?:WebKit|LinkPresentation)\b|\bWKWebView\b|\bLPMetadataProvider\b|\bAsyncImage\b"
    r"|\bresourceBytes\b|\bNSAttributedString\s*\(\s*html\b|\bDocumentType\.(?:html|webArchive)\b"
    r"|\bdocumentType\s*:\s*\.(?:html|webArchive)\b"
)
# How the link preview module may reach the network: the system's LinkPresentation and WebKit, and a request it hands a
# web view, nothing of its own.
LINK_PREVIEW_NETWORK = re.compile(
    r"\bimport\s+(?:WebKit|LinkPresentation)\b|\bWKWebView\b|\bLPMetadataProvider\b|\bURLRequest\b"
)
# The system's link loader named in a test, other than to ask how it reads a failure: a test that built one would load
# a real website, however it built it.
TEST_LINK_LOADER = re.compile(r"\bSystemLinkMetadataLoader\b(?!\.reason\b)")
# A web view class of the link preview module's own.
WEB_VIEW_SUBCLASS = re.compile(r"\bclass\s+(\w+)\s*:\s*WKWebView\b")
# Quick access's preview given the pages links lead to, from the web, rather than text that loads nothing.
WEB_PAGES = re.compile(r"\bpages\s*:\s*[\w.\s]*?\.\s*web\b|\bPageSource\b[^\n;]*?\.\s*web\b")
# Writing to the log, which must never carry what the network modules send or receive.
LOGGING = re.compile(r"\b(?:print|debugPrint|dump|NSLog|os_log)\s*\(|\bLogger\s*\(|\bimport\s+(?:os|OSLog)\b")
# A model client built in a test: it must be given a stand-in for the network.
TEST_CLIENT = re.compile(r"\bModelClient\s*\(((?:[^()]|\([^()]*\))*)\)")
# Calling the keychain, through SecItem or the older SecKeychain functions.
KEYCHAIN_CALLS = re.compile(r"\bSecItem(?:Add|CopyMatching|Update|Delete|Export|Import)\b|\bSecKeychain\w*")
# The keychain itself, which is how a credential store reaches the real one.
REAL_KEYCHAIN = re.compile(KEYCHAIN_CALLS.pattern + r"|\bSystemKeychain\b")
CREDENTIAL_STORE = "Keeptide/CloudModels/Credentials.swift"
# The Mac's keychain and the client that reaches the providers, which only the cloud module names.
LIVE_CLOUD_SERVICES = re.compile(r"\bSystemKeychain\b|\bModelClient\b")
# A call making cloud model connections, with its arguments.
CONNECTIONS_MADE = re.compile(r"\bProviderConnections\s*\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)")
# Services in memory, written out as such.
IN_MEMORY_SERVICES = re.compile(r"\bservices:\s*(?:CloudServices)?\.inMemory\s*\(")
# Driving the connections an environment made, rather than ones a test made with stand-ins.
ENVIRONMENT_CONNECTIONS_DRIVEN = re.compile(
    r"(?:\.cloudConnections|\.cloudModels[?!]?\s*\.\s*connections)\s*\.\s*"
    r"(?:keep|refresh|refreshStale|connect|remove)\b"
    r"|\.cloudModels[?!]?\s*\.\s*(?:refreshStale|addingKey|editing|showAddingKey|showEditing)\b"
)
PROVIDER_CONNECTIONS = "Keeptide/CloudModels/ProviderConnections.swift"
CLOUD_SERVICES = "Keeptide/CloudModels/CloudServices.swift"
MODEL_CLIENT = "Keeptide/CloudModels/ModelClient.swift"
# The two ways connections are made for a launch, each exactly as it must be.
SYSTEM_WIRING = re.compile(
    r"case\s+\.system:\s*(?://[^\n]*\s*)*let\s+client\s*=\s*ModelClient\(\)\s*self\.init\(defaults:\s*defaults,\s*"
    r"keys:\s*KeychainCredentialStore\(keychain:\s*SystemKeychain\(\)\),\s*list:\s*Self\.lister\(client:\s*client\),"
    r"\s*requests:\s*client\)"
)
IN_MEMORY_WIRING = re.compile(
    r"case\s+\.inMemory\(let synthetic\):\s*self\.init\(defaults:\s*defaults,\s*keys:\s*"
    r"KeychainCredentialStore\(keychain:\s*MemoryKeychain\(\)\),\s*list:\s*Self\.inMemoryLister\(synthetic:\s*"
    r"synthetic\),\s*requests:\s*Self\.inMemoryRequests\(synthetic:\s*synthetic\)\)"
)
# What sends a person's requests from connections in memory: nothing, or in a Debug build synthetic providers on this
# Mac, and only when asked for.
IN_MEMORY_REQUESTS = re.compile(
    r"static\s+func\s+inMemoryRequests\(synthetic:\s*Bool\)\s*->\s*ModelClient\?\s*\{\s*#if\s+DEBUG\s+"
    r"if\s+synthetic\s*\{\s*return\s+ModelClient\(\s*protocolClasses:\s*\[\s*SyntheticModelService\.self\s*\]\s*\)"
    r"\s*\}\s*#endif\s+return\s+nil\s*\}"
)
# Stand-ins for the network that a client is given: the app gives them only to the synthetic providers' client.
STAND_IN_PROTOCOLS = re.compile(r"\bprotocolClasses\b")
SYNTHETIC_SERVICE = "Keeptide/CloudModels/SyntheticModelService.swift"

TEST_RUN_REFUSAL = re.compile(r"\bTestRun\.refuse\s*\(")
# A keychain call that refuses a test run before anything else.
KEYCHAIN_CALL_REFUSING_FIRST = re.compile(r"\bfunc\s+(?:add|copyData|delete)\s*\([^{]*\{\s*TestRun\.refuse\s*\(")
# Reading the keyboard's state or watching other apps' events needs Input Monitoring access.
INPUT_MONITORING = re.compile(
    r"\bCGEventSource\.keyState\b|\bCGEventSourceKeyState\b|\bCGEvent\.tapCreate\w*|\bCGEventTapCreate\w*"
    r"|\baddGlobalMonitorForEvents\b|\bCG(?:Request|Preflight)ListenEventAccess\b|\bIOHID(?:Request|Check)Access\b"
    r"|\bIOHIDManager\w*|\bIOHIDDevice\w*|\bGetKeys\b"
)


def matching_lines(pattern: re.Pattern[str], directories: tuple[Path, ...],
                   allowed: frozenset[str] = frozenset()) -> list[str]:
    """Each `path:line` under `directories`, other than the allowed files, where `pattern` matches the Swift source.
    A match may run over several lines; it is reported at the line where it starts. Every directory must exist, so
    that a moved or renamed folder fails instead of passing with nothing to check."""
    matches: list[str] = []
    for directory in directories:
        if not directory.is_dir():
            raise AssertionError(f"{directory} is not a directory")
        for source_file in sorted(directory.rglob("*.swift")):
            path = source_file.relative_to(REPOSITORY_ROOT).as_posix()
            if path in allowed:
                continue
            text = source_file.read_text(encoding="utf-8")
            for match in pattern.finditer(text):
                matches.append(f"{path}:{text.count(chr(10), 0, match.start()) + 1}")
    return matches


def call_arguments(code: str, opening: int) -> str:
    """The text between the parenthesis at `opening` and the one that closes it."""
    depth = 0
    for index in range(opening, len(code)):
        if code[index] == "(":
            depth += 1
        elif code[index] == ")":
            depth -= 1
            if depth == 0:
                return code[opening + 1:index]
    raise AssertionError("A parenthesis is never closed")


def braced_span(code: str, start: int) -> tuple[int, int]:
    """Where the first brace from `start` opens, and just past the one that closes it."""
    opening = code.index("{", start)
    depth = 0
    for index in range(opening, len(code)):
        if code[index] == "{":
            depth += 1
        elif code[index] == "}":
            depth -= 1
            if depth == 0:
                return opening, index + 1
    raise AssertionError("A brace is never closed")


def code_only(source: str) -> str:
    """`source` with its comments and the contents of its string literals blanked out, keeping line breaks. Block
    comments may nest, as in Swift, and a `//` inside a string is not a comment."""
    def blank(text: str) -> str:
        return "".join(character if character == "\n" else " " for character in text)

    kept: list[str] = []
    depth = 0  # nested block comments
    in_string = False
    index = 0
    while index < len(source):
        character, pair = source[index], source[index:index + 2]
        if depth and pair in ("/*", "*/"):
            depth += 1 if pair == "/*" else -1
            kept.append("  ")
            index += 2
        elif depth:
            kept.append(blank(character))
            index += 1
        elif in_string and character == "\\":
            kept.append(blank(pair))
            index += 2
        elif in_string:
            in_string = character != '"'
            kept.append(character if character == '"' else blank(character))
            index += 1
        elif pair == "//":
            end = source.find("\n", index)
            end = len(source) if end == -1 else end
            kept.append(blank(source[index:end]))
            index = end
        elif pair == "/*":
            depth = 1
            kept.append("  ")
            index += 2
        else:
            in_string = character == '"'
            kept.append(character)
            index += 1
    return "".join(kept)


def synthetic_service_problems(code: str) -> list[str]:
    """What keeps `code`, the synthetic providers' source as `code_only` gives it, from being one Debug-only block that
    reaches nothing: answered on this Mac, it may name a request, but nothing that sends one or reads the keychain."""
    problems: list[str] = []
    code = code.strip()
    if not re.match(r"#if[ \t]+DEBUG[ \t]*\n", code):
        problems.append("it doesn't begin with #if DEBUG alone")
    if not code.endswith("#endif") or len(re.findall(r"^\s*#endif\b", code, re.M)) != 1:
        problems.append("it isn't one block that ends with the file")
    if re.search(r"^\s*#(?:else|elseif)\b", code, re.M):
        problems.append("a branch of it is built without DEBUG")
    reaching = {match.group(0) for match in NETWORK_ACCESS.finditer(code)} - {"URLRequest"}
    # It reads no file and makes no address either, which a remote one could be.
    if reaching or re.search(r"\bModelClient\b|\bcontentsOf:|\bURL\s*\(\s*string:|" + REAL_KEYCHAIN.pattern, code):
        problems.append("it names something that reaches out")
    return problems


class ProductionShellBoundaryTests(unittest.TestCase):
    def test_views_do_not_access_clipboard_outside_capture_composition(self) -> None:
        violations: list[str] = []
        for directory in SHELL_DIRECTORIES:
            for source_file in sorted(directory.rglob("*.swift")):
                text = source_file.read_text(encoding="utf-8")
                if source_file == REPOSITORY_ROOT / "Keeptide/App/CaptureSession.swift":
                    # Permit only handle injection and named-board composition;
                    # this file must still delegate every body read and write.
                    permitted = {
                        "@ObservationIgnored private var pasteboard: NSPasteboard?",
                        "pasteboard: NSPasteboard? = nil,",
                        "let board: NSPasteboard",
                        "board = NSPasteboard(name: .init(configuration.pasteboardName))",
                    }
                    text = "\n".join(line for line in text.splitlines() if line.strip() not in permitted)
                    self.assertIsNone(re.search(
                        r"\b(?:board|pasteboard)\??\.(?:pasteboardItems|data|string|readObjects|writeObjects|clearContents|setData|setString)\b", text
                    ), "CaptureSession must delegate clipboard bodies to its reader/writer")
                if FORBIDDEN_CLIPBOARD_ACCESS.search(text):
                    violations.append(str(source_file.relative_to(REPOSITORY_ROOT)))

        self.assertEqual(
            violations,
            [],
            "Views and window controllers must use CaptureSession rather than access clipboard APIs",
        )


class DirectPasteBoundaryTests(unittest.TestCase):
    def test_live_wiring_pattern_allows_only_the_capture_session_entry_point(self) -> None:
        for accepted in (
            "CaptureSession(preferences: capturePreferences, directPaste: .live)",
            "CaptureSession(preferences: capturePreferences,\n                        directPaste: .live)",
        ):
            self.assertIsNotNone(LIVE_WIRING.fullmatch(accepted), accepted)
        for rejected in (
            "CaptureSession(directPaste: .live)",
            "CaptureSession(preferences: otherPreferences, directPaste: .live)",
            "CaptureSession(preferences: capturePreferences, pasteboard: board, directPaste: .live)",
            "CaptureSession(preferences: capturePreferences, directPaste: .live(defaults: .standard))",
        ):
            self.assertIsNone(LIVE_WIRING.fullmatch(rejected), rejected)

    def test_no_accessibility_element_or_screen_capture_apis(self) -> None:
        self.assertEqual(
            # The clipboard reader runs as Keeptide's helper, so it would have Keeptide's access: what the setup guide
            # says Keeptide never does, it never does either.
            matching_lines(ACCESSIBILITY_ELEMENT_OR_SCREEN_CAPTURE, (APP_SOURCES, PASTEBOARD_READER)),
            [],
            "Keeptide and its clipboard reader must not read other apps' interfaces or the screen",
        )

    def test_keyboard_events_are_posted_only_by_the_accessibility_gate(self) -> None:
        self.assertEqual(
            matching_lines(KEYBOARD_EVENT_CREATION_OR_POSTING, (APP_SOURCES, PASTEBOARD_READER),
                           frozenset({ACCESSIBILITY_GATE})),
            [],
            "Only the accessibility gate makes and posts keyboard events",
        )
        # Tests may build events, but a posted ⌘V would paste the general clipboard into the app in front.
        self.assertEqual(
            matching_lines(KEYBOARD_EVENT_POSTING, (UNIT_TESTS, UI_TESTS)),
            [],
            "Tests must never post events",
        )

    def test_quick_access_and_paste_never_activate_apps(self) -> None:
        self.assertEqual(
            matching_lines(APPLICATION_ACTIVATION, (APP_SOURCES / "QuickAccess", APP_SOURCES / "Paste")),
            [],
            "The panel and direct paste must not activate Keeptide or the app they paste into",
        )

    def test_live_direct_paste_is_wired_only_by_the_app_delegate(self) -> None:
        self.assertEqual(
            matching_lines(LIVE_SYSTEM, (APP_SOURCES, UNIT_TESTS), frozenset({ACCESSIBILITY_GATE, APP_DELEGATE})),
            [],
            "Only the app delegate may use the live direct paste system; tests use a fake or .unavailable",
        )
        # The app delegate's one `.live`, outside comments and strings, gives the capture session the live system.
        # Without it nothing pastes, and no test could tell: none may use the live system.
        code = code_only((REPOSITORY_ROOT / APP_DELEGATE).read_text(encoding="utf-8"))
        self.assertEqual(
            (len(LIVE_SYSTEM.findall(code)), len(LIVE_WIRING.findall(code))),
            (1, 1),
            "The app delegate must use .live once, in the explicit capturePreferences CaptureSession wiring",
        )

    def test_the_input_monitoring_pattern_finds_each_way_to_watch_the_keyboard(self) -> None:
        for code in ("CGEventSource.keyState(.combinedSessionState, key: 9)", "CGEvent.tapCreate(tap: .cgSessionEventTap",
                     "NSEvent.addGlobalMonitorForEvents(matching: .keyDown)", "CGPreflightListenEventAccess()",
                     "IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)", "IOHIDManagerCreate(kCFAllocatorDefault, 0)",
                     "IOHIDDeviceRegisterInputValueCallback(device, callback, nil)", "GetKeys(&keys)"):
            self.assertIsNotNone(INPUT_MONITORING.search(code), code)
        for code in ("keyStateDescription", "GetKeysFromTheMenu()"):
            self.assertIsNone(INPUT_MONITORING.search(code), code)

    def test_no_input_monitoring_apis(self) -> None:
        self.assertEqual(
            matching_lines(INPUT_MONITORING, (APP_SOURCES, PASTEBOARD_READER)),
            [],
            "Keeptide and its clipboard reader must not read the keyboard's state or watch other apps' events",
        )


class NetworkBoundaryTests(unittest.TestCase):
    def test_the_network_pattern_finds_each_way_to_reach_the_network(self) -> None:
        for code in ("URLSession.shared", "URLSessionConfiguration.ephemeral", "let request = URLRequest(url: url)",
                     "NSMutableURLRequest(url: url)", "NSURLConnection", "import Network", "NWConnection(host: h",
                     "NWPathMonitor()", "CFSocketCreate(nil", "CFStreamCreatePairWithSocketToHost(nil",
                     "CFHTTPMessageCreateRequest(nil", "getaddrinfo(name",
                     # Web content and link previews load what pages link to, and so does the HTML importer.
                     "import WebKit", "WKWebView(frame: .zero)", "import LinkPresentation", "LPMetadataProvider()",
                     "AsyncImage(url: url)", "for try await byte in url.resourceBytes",
                     "NSAttributedString(html: data, documentAttributes: nil)",
                     "[.documentType: NSAttributedString.DocumentType.html]", "options: [.documentType: .html]",
                     ".documentType: .webArchive",
                     # Finding a host, or opening a socket, without URL loading.
                     "Stream.getStreamsToHost(withName: h", "CFHostCreateWithName(nil", "NetService(domain: d",
                     "NSNetService", "gethostbyname(name", "socket(AF_INET, SOCK_STREAM, 0)"):
            self.assertIsNotNone(NETWORK_ACCESS.search(code), code)
        for code in ("connect()", "requestedURL", "let urlRequestCount = 0", "import NetworkExtras",
                     "[.documentType: NSAttributedString.DocumentType.rtf]", "socketCount"):
            self.assertIsNone(NETWORK_ACCESS.search(code), code)

    def test_only_the_cloud_and_link_preview_modules_reach_the_network(self) -> None:
        for module in NETWORK_MODULES:
            self.assertTrue(any(module.rglob("*.swift")), f"{module} has no sources")
        module_sources = frozenset(
            path.relative_to(REPOSITORY_ROOT).as_posix() for module in NETWORK_MODULES for path in module.rglob("*.swift")
        )
        self.assertEqual(
            matching_lines(NETWORK_ACCESS, (APP_SOURCES,), module_sources),
            [],
            "Only Keeptide/CloudModels/ and Keeptide/LinkPreviews/ may reach the network",
        )
        # The reader inherits Keeptide's sandbox, outgoing connections included; its code never uses them.
        self.assertEqual(
            matching_lines(NETWORK_ACCESS, (PASTEBOARD_READER,)),
            [],
            "The pasteboard reader never reaches the network",
        )

    def test_link_previews_reach_the_network_only_through_the_system(self) -> None:
        # Pages are loaded through LinkPresentation and WebKit alone, never through URL loading or sockets of the
        # module's own.
        offenders: list[str] = []
        for source_file in sorted(LINK_PREVIEW_MODULE.rglob("*.swift")):
            code = code_only(source_file.read_text(encoding="utf-8"))
            for match in NETWORK_ACCESS.finditer(code):
                if not LINK_PREVIEW_NETWORK.fullmatch(match.group(0)):
                    line = code.count("\n", 0, match.start()) + 1
                    offenders.append(f"{source_file.relative_to(REPOSITORY_ROOT).as_posix()}:{line} {match.group(0)}")
        self.assertEqual(offenders, [], "Keeptide/LinkPreviews/ loads pages only through LinkPresentation and WebKit")

    def test_link_preview_web_views_keep_nothing(self) -> None:
        # A page shown in the preview leaves no cookies, cache or history: each web view has a store of its own.
        configured = False
        for source_file in sorted(LINK_PREVIEW_MODULE.rglob("*.swift")):
            code = code_only(source_file.read_text(encoding="utf-8"))
            if "WKWebViewConfiguration()" in code:
                configured = True
                self.assertRegex(code, r"websiteDataStore\s*=\s*\.nonPersistent\(\)", source_file.name)
            self.assertNotRegex(code, r"\bWKWebsiteDataStore\.default\b|websiteDataStore\s*=\s*\.default\b",
                                source_file.name)
        self.assertTrue(configured, "The link preview module configures the web views it shows pages in")

    def test_link_preview_web_views_are_built_with_a_configuration_of_their_own(self) -> None:
        # Built without one, a web view uses the default store, which keeps cookies, caches and history; so does a
        # class of the module's own that starts its web view without one.
        sources = {path: code_only(path.read_text(encoding="utf-8")) for path in sorted(LINK_PREVIEW_MODULE.rglob("*.swift"))}
        classes = {"WKWebView"} | {name for code in sources.values() for name in WEB_VIEW_SUBCLASS.findall(code)}
        self.assertIn("LinkPageWebView", classes)
        built = re.compile(r"\b(?:" + "|".join(sorted(classes)) + r")\s*(?:\.\s*init\s*)?\(")
        started = re.compile(r"\bsuper\s*\.\s*init\s*\(")
        for code, made in (("WKWebView()", True), ("WKWebView(frame: .zero)", True), ("WKWebView.init(frame: f)", True),
                           ("WKWebView(frame: .zero, configuration: c)", False), ("WKWebViewConfiguration()", None),
                           ("func webView(_ webView: WKWebView, didCommit: X)", None)):
            match = built.search(code)
            self.assertEqual(match is not None and "configuration:" not in call_arguments(code, match.end() - 1),
                             bool(made), code)
        offenders: list[str] = []
        count = 0
        for path, code in sources.items():
            bodies = [braced_span(code, match.end()) for match in WEB_VIEW_SUBCLASS.finditer(code)]
            calls = list(built.finditer(code))
            calls += [match for match in started.finditer(code)
                      if any(start < match.start() < end for start, end in bodies)]
            for match in calls:
                count += 1
                if "configuration:" not in call_arguments(code, match.end() - 1):
                    line = code.count("\n", 0, match.start()) + 1
                    offenders.append(f"{path.relative_to(REPOSITORY_ROOT).as_posix()}:{line}")
        self.assertGreater(count, 0, "The link preview module builds the web views it shows pages in")
        self.assertEqual(offenders, [], "Each web view is built with a configuration that keeps nothing")

    def test_only_the_app_delegate_asks_for_pages_from_the_web(self) -> None:
        # A center made anywhere else, a test session's among them, shows text that loads nothing in place of a page.
        for code in ("pages: .web", "pages:.web", "pages: LinkPreviewCenter.PageSource.web",
                     "let source = LinkPreviewCenter.PageSource.web", "let source: LinkPreviewCenter.PageSource = .web"):
            self.assertIsNotNone(WEB_PAGES.search(code), code)
        for code in ("pages: .synthetic", "case .web:", "linkPreviewSource == .web", "enum PageSource: Sendable {",
                     "pages: PageSource = .synthetic) {"):
            self.assertIsNone(WEB_PAGES.search(code), code)
        self.assertEqual(matching_lines(WEB_PAGES, (APP_SOURCES,), frozenset({APP_DELEGATE})), [],
                         "Only the app delegate gives quick access pages from the web")
        delegate = code_only((REPOSITORY_ROOT / APP_DELEGATE).read_text(encoding="utf-8"))
        self.assertEqual(len(WEB_PAGES.findall(delegate)), 1, "The app delegate asks for them once")
        start = delegate.index("private static func makeLinkPreviews")
        self.assertIsNotNone(WEB_PAGES.search(delegate, start, start + delegate[start:].index("\n    }\n")),
                             "It asks for them where it builds the system's link loader")

    def test_the_network_modules_reach_nothing_but_the_network_and_log_nothing(self) -> None:
        for module in NETWORK_MODULES:
            for pattern, why in (
                (FORBIDDEN_CLIPBOARD_ACCESS, "reads or writes the clipboard"),
                (KEYBOARD_EVENT_CREATION_OR_POSTING, "makes or posts keyboard events"),
                (APPLICATION_ACTIVATION, "activates an app"),
                (LOGGING, "writes to the log"),
            ):
                self.assertEqual(matching_lines(pattern, (module,)), [], f"Keeptide/{module.name}/ {why}")

    def test_the_network_modules_are_compiled_into_the_app_alone(self) -> None:
        # The reader may compile shared sources; never a network module's.
        project = PROJECT.read_text(encoding="utf-8")
        phases = dict(re.findall(
            r"(\w{24}) /\* Sources \*/ = \{isa = PBXSourcesBuildPhase;[^\n]*?files = \(([^)]*)\)", project
        ))
        self.assertIn(APP_SOURCES_PHASE, phases)
        compiled = {phase: set(re.findall(r"/\* (\S+) in Sources \*/", files)) for phase, files in phases.items()}
        for module in NETWORK_MODULES:
            module_files = {path.name for path in module.rglob("*.swift")}
            self.assertTrue(module_files <= compiled[APP_SOURCES_PHASE], f"The app compiles Keeptide/{module.name}/")
            for phase, names in compiled.items():
                if phase != APP_SOURCES_PHASE:
                    self.assertEqual(names & module_files, set(), f"Sources phase {phase} compiles Keeptide/{module.name}/")

    def test_tests_build_a_model_client_only_with_a_stand_in_for_the_network(self) -> None:
        # The test host may connect out; a test that reached a provider would make a real, billed request.
        for pattern_case in ("ModelClient(protocolClasses: [StubService.self])",
                             "ModelClient(hosts: Set([\"h\"]), protocolClasses: [StubService.self])"):
            self.assertIn("protocolClasses:", TEST_CLIENT.search(pattern_case).group(1), pattern_case)
        clients: list[str] = []
        for directory in (UNIT_TESTS, UI_TESTS):
            for source_file in sorted(directory.rglob("*.swift")):
                code = code_only(source_file.read_text(encoding="utf-8"))
                for match in TEST_CLIENT.finditer(code):
                    if "protocolClasses:" not in match.group(1):
                        line = code.count("\n", 0, match.start()) + 1
                        clients.append(f"{source_file.relative_to(REPOSITORY_ROOT).as_posix()}:{line}")
        self.assertEqual(clients, [], "Tests must give each ModelClient a stand-in for the network")

    def test_only_the_app_delegate_builds_the_system_link_loader(self) -> None:
        # A test session, a manual check and a UI test get no loader, or one that loads nothing; the app delegate builds
        # the one that loads real pages, once, in a function tests can't call.
        named = re.compile(r"\bSystemLinkMetadataLoader\b")
        own = (LINK_PREVIEW_MODULE / "SystemLinkMetadataLoader.swift").relative_to(REPOSITORY_ROOT).as_posix()
        self.assertEqual(matching_lines(named, (APP_SOURCES,), frozenset({APP_DELEGATE, own})), [],
                         "Only the app delegate names the system's link loader")
        delegate = code_only((REPOSITORY_ROOT / APP_DELEGATE).read_text(encoding="utf-8"))
        self.assertEqual(len(named.findall(delegate)), 1, "The app delegate builds it once")
        self.assertIn("SystemLinkMetadataLoader()", delegate)
        self.assertRegex(delegate, r"private static func makeLinkPreviews\b")

    def test_tests_never_build_the_system_link_loader(self) -> None:
        # The test host may connect out; a test that built the system's loader would load a real website.
        for code in ("SystemLinkMetadataLoader()", "SystemLinkMetadataLoader (timeout: 1)", "SystemLinkMetadataLoader.init()",
                     "let loader: SystemLinkMetadataLoader = .init()", "[SystemLinkMetadataLoader]()"):
            self.assertIsNotNone(TEST_LINK_LOADER.search(code), code)
        for code in ("SystemLinkMetadataLoader.reason(for: error)", "SystemLinkMetadataLoaderTests"):
            self.assertIsNone(TEST_LINK_LOADER.search(code), code)
        builds: list[str] = []
        for directory in (UNIT_TESTS, UI_TESTS):
            for source_file in sorted(directory.rglob("*.swift")):
                code = code_only(source_file.read_text(encoding="utf-8"))
                for match in TEST_LINK_LOADER.finditer(code):
                    line = code.count("\n", 0, match.start()) + 1
                    builds.append(f"{source_file.relative_to(REPOSITORY_ROOT).as_posix()}:{line}")
        self.assertEqual(builds, [], "Tests must never build the system's link loader")


class KeychainBoundaryTests(unittest.TestCase):
    def test_the_keychain_patterns_find_each_way_to_reach_the_keychain(self) -> None:
        for code in ("SecItemAdd(item as CFDictionary, nil)", "SecItemCopyMatching(query, &result)",
                     "SecItemUpdate(query, changes)", "SecItemDelete(query)", "SecItemExport(item, .formatPEMSequence",
                     "SecKeychainFindGenericPassword(nil", "SecKeychainItemDelete(item)"):
            self.assertIsNotNone(KEYCHAIN_CALLS.search(code), code)
        self.assertIsNotNone(REAL_KEYCHAIN.search("KeychainCredentialStore(keychain: SystemKeychain())"))
        for code in ("KeychainCredentialStore(keychain: KeychainStandIn())", "kSecClassGenericPassword",
                     "kSecAttrAccessibleWhenUnlockedThisDeviceOnly", "errSecItemNotFound", "SecItemCount"):
            self.assertIsNone(REAL_KEYCHAIN.search(code), code)

    def test_only_the_credential_store_calls_the_keychain(self) -> None:
        self.assertTrue((REPOSITORY_ROOT / CREDENTIAL_STORE).is_file(), CREDENTIAL_STORE)
        self.assertEqual(
            matching_lines(KEYCHAIN_CALLS, (APP_SOURCES, PASTEBOARD_READER), frozenset({CREDENTIAL_STORE})),
            [],
            "Only the credential store calls the keychain",
        )

    def test_tests_never_reach_the_real_keychain(self) -> None:
        # Unit tests run inside Keeptide: a test that reached the keychain would read or change the real one, and its
        # prompt could hold up the run.
        self.assertEqual(
            matching_lines(REAL_KEYCHAIN, (UNIT_TESTS, UI_TESTS)),
            [],
            "Tests give each credential store a stand-in for the keychain",
        )

    def test_the_patterns_find_the_ways_to_reach_the_macs_cloud_services(self) -> None:
        for code in ("KeychainCredentialStore(keychain: SystemKeychain())", "ModelClient()", "ModelClient.init()"):
            self.assertIsNotNone(LIVE_CLOUD_SERVICES.search(code), code)
        made = CONNECTIONS_MADE.search("ProviderConnections(defaults: d, services: launch([]).cloudServices)")
        self.assertIsNone(IN_MEMORY_SERVICES.search(made.group(1)))
        made = CONNECTIONS_MADE.search("ProviderConnections(defaults: d,\n services: .inMemory(syntheticProviders: s))")
        self.assertIsNotNone(IN_MEMORY_SERVICES.search(made.group(1)))
        for code in ("environment.cloudConnections.keep(key, for: .anthropic)", "e.cloudConnections .refresh(.openAI)",
                     "environment.settingsModel.cloudModels?.connections.keep(key, for: .openAI)",
                     "environment.settingsModel.cloudModels!.connections.remove(.anthropic)",
                     "settingsModel.cloudModels?.refreshStale()", "model.cloudModels?.addingKey(for: .openAI)",
                     "settingsModel.cloudModels!.editing(.anthropic).remove()", "m.cloudModels?.showEditing(.openAI)"):
            self.assertIsNotNone(ENVIRONMENT_CONNECTIONS_DRIVEN.search(code), code)
        for code in ("environment.cloudConnections.services", "MemoryKeychain()", "ModelClients",
                     "settingsModel(cloudModels: fixture.settings)", "fixture.settings.addingKey()",
                     "fixture.settings.editing(.anthropic)"):
            self.assertIsNone(LIVE_CLOUD_SERVICES.search(code) or ENVIRONMENT_CONNECTIONS_DRIVEN.search(code), code)

    def test_only_the_cloud_module_names_the_macs_keychain_or_a_model_client(self) -> None:
        # Anything else that made one could reach the keychain or a provider whatever services a launch chose.
        outside = [line for line in matching_lines(LIVE_CLOUD_SERVICES, (APP_SOURCES, PASTEBOARD_READER))
                   if not line.startswith("Keeptide/CloudModels/")]
        self.assertEqual(outside, [], "Only the cloud module names the Mac's keychain or a model client")

    def test_a_launchs_services_are_wired_once_and_in_memory_reaches_nothing(self) -> None:
        # Tests never build connections from the system's services, so nothing else would notice either case changed.
        code = code_only((REPOSITORY_ROOT / PROVIDER_CONNECTIONS).read_text(encoding="utf-8"))
        self.assertEqual((len(SYSTEM_WIRING.findall(code)), len(IN_MEMORY_WIRING.findall(code))), (1, 1),
                         "Each launch's services make the connections exactly as they must")
        made = [line for line in matching_lines(re.compile(r"\bSystemKeychain\(\)|\bModelClient\(\)"),
                                                (APP_SOURCES,))]
        self.assertEqual(len(made), 2, made)
        self.assertTrue(all(line.startswith(PROVIDER_CONNECTIONS + ":") for line in made), made)
        stand_ins = code_only((REPOSITORY_ROOT / CLOUD_SERVICES).read_text(encoding="utf-8"))
        self.assertIsNone(re.search(r"\bModelClient\b|lister\(client:|\bSystemKeychain\b|\bURLSession\b", stand_ins),
                          "The stand-ins name nothing that reaches a provider or the Mac's keychain")

    def test_only_a_debug_builds_ui_tests_send_requests_to_synthetic_providers(self) -> None:
        # Connections in memory send a person's requests nowhere, or in a Debug build's UI tests to synthetic providers
        # answered on this Mac; the app gives no other client stand-ins for the network.
        code = code_only((REPOSITORY_ROOT / PROVIDER_CONNECTIONS).read_text(encoding="utf-8"))
        self.assertEqual(len(IN_MEMORY_REQUESTS.findall(code)), 1,
                         "In memory, requests reach nothing but synthetic providers")
        given: list[str] = []
        for source_file in sorted(APP_SOURCES.rglob("*.swift")):
            path = source_file.relative_to(REPOSITORY_ROOT).as_posix()
            text = code_only(source_file.read_text(encoding="utf-8"))
            given += [f"{path}:{text.count(chr(10), 0, match.start()) + 1}"
                      for match in STAND_IN_PROTOCOLS.finditer(text) if path != MODEL_CLIENT]
        self.assertEqual(len(given), 1, given)
        self.assertTrue(given[0].startswith(PROVIDER_CONNECTIONS + ":"), given)
        synthetic = code_only((REPOSITORY_ROOT / SYNTHETIC_SERVICE).read_text(encoding="utf-8"))
        self.assertEqual(synthetic_service_problems(synthetic), [], "The synthetic providers reach nothing")

    def test_the_synthetic_provider_patterns_hold_only_a_debug_only_service_that_reaches_nothing(self) -> None:
        wired = ("nonisolated private static func inMemoryRequests(synthetic: Bool) -> ModelClient? {\n"
                 "    #if DEBUG\n"
                 "    if synthetic { return ModelClient(protocolClasses: [SyntheticModelService.self]) }\n"
                 "    #endif\n    return nil\n}")
        self.assertIsNotNone(IN_MEMORY_REQUESTS.search(wired))
        self.assertIsNotNone(IN_MEMORY_REQUESTS.search(wired.replace("ModelClient(protocolClasses: [", "ModelClient(\n"
                                                                     "        protocolClasses: [")))
        for wrong in (wired.replace("    #if DEBUG\n", ""), wired.replace("if synthetic", "if true"),
                      wired.replace("ModelClient(protocolClasses: [SyntheticModelService.self])", "ModelClient()"),
                      wired.replace("return nil", "return ModelClient()")):
            self.assertIsNone(IN_MEMORY_REQUESTS.search(wrong), wrong)
        for code in ("ModelClient(protocolClasses: [S.self])", "ModelClient.init(protocolClasses: [S.self])",
                     ".init(protocolClasses: [S.self])", "ModelClient(hosts: Set([\"h\"]), protocolClasses: [S.self])"):
            self.assertIsNotNone(STAND_IN_PROTOCOLS.search(code), code)
        service = ("#if DEBUG\nimport Foundation\nfinal class S: URLProtocol {\n"
                   "    func f(_ request: URLRequest) {}\n}\n#endif\n")
        self.assertEqual(synthetic_service_problems(service), [])
        for wrong in (service.replace("#if DEBUG", "#if DEBUG || true"), service.replace("#endif", "#else\n#endif"),
                      service.replace("final class", "#endif\n#if DEBUG\nfinal class"),
                      "import Foundation\n" + service, service.replace("import Foundation", "import Network"),
                      service.replace("{}", "{ NWConnection(host: h, port: p, using: .tcp) }"),
                      service.replace("{}", "{ URLSession.shared.dataTask(with: request) }"),
                      service.replace("{}", "{ _ = ModelClient() }"), service.replace("{}", "{ SecItemAdd(q, nil) }"),
                      service.replace("{}", "{ _ = try? Data(contentsOf: request.url!) }"),
                      service.replace("{}", "{ _ = URL(string: s) }")):
            self.assertNotEqual(synthetic_service_problems(wrong), [], wrong)

    def test_a_debug_build_that_runs_tests_refuses_the_macs_keychain_and_providers(self) -> None:
        # Whatever a test was given, the Mac's keychain and a client without a stand-in stop it before reaching out.
        keychain = code_only((REPOSITORY_ROOT / CREDENTIAL_STORE).read_text(encoding="utf-8"))
        system = keychain[keychain.index("struct SystemKeychain"):keychain.index("struct KeychainCredentialStore")]
        self.assertEqual(len(TEST_RUN_REFUSAL.findall(system)), 3, "Each of the keychain's calls refuses")
        self.assertEqual(len(KEYCHAIN_CALL_REFUSING_FIRST.findall(system)), 3,
                         "Each of the keychain's calls refuses before it reaches the keychain")
        client = code_only((REPOSITORY_ROOT / MODEL_CLIENT).read_text(encoding="utf-8"))
        send = client[client.index("func send("):client.index("session.bytes")]
        self.assertEqual(len(TEST_RUN_REFUSAL.findall(send)), 1, "A client without a stand-in refuses to send")

    def test_tests_drive_only_in_memory_connections_they_make(self) -> None:
        # Unit tests run inside Keeptide: connections from the system's services would keep keys in the Mac's keychain
        # and send them to the providers, and an environment's own connections are only as safe as its default.
        made: list[str] = []
        for directory in (UNIT_TESTS, UI_TESTS):
            for source_file in sorted(directory.rglob("*.swift")):
                code = code_only(source_file.read_text(encoding="utf-8"))
                for match in CONNECTIONS_MADE.finditer(code):
                    if "services:" in match.group(1) and not IN_MEMORY_SERVICES.search(match.group(1)):
                        line = code.count("\n", 0, match.start()) + 1
                        made.append(f"{source_file.relative_to(REPOSITORY_ROOT).as_posix()}:{line}")
        self.assertEqual(made, [], "Tests make cloud model connections only from services in memory, written out")
        self.assertEqual(matching_lines(ENVIRONMENT_CONNECTIONS_DRIVEN, (UNIT_TESTS, UI_TESTS)), [],
                         "Tests drive only connections they made with stand-ins")


class EntitlementTests(unittest.TestCase):
    def test_keeptide_may_connect_out_and_do_nothing_more(self) -> None:
        with APP_ENTITLEMENTS.open("rb") as file:
            self.assertEqual(plistlib.load(file), {
                "com.apple.security.app-sandbox": True,
                "com.apple.security.files.user-selected.read-write": True,
                "com.apple.security.files.bookmarks.app-scope": True,
                # Outgoing connections only, for the cloud and link preview modules; nothing listens.
                "com.apple.security.network.client": True,
            })

    def test_the_pasteboard_reader_only_inherits_keeptides_sandbox(self) -> None:
        with READER_ENTITLEMENTS.open("rb") as file:
            self.assertEqual(plistlib.load(file), {
                "com.apple.security.app-sandbox": True,
                "com.apple.security.inherit": True,
            })


if __name__ == "__main__":
    unittest.main()
