import AppKit
import ApplicationServices
import func Carbon.HIToolbox.IsSecureEventInputEnabled
import Foundation

public struct CaptureConfiguration {
    public let bundleIdentifiers: Set<String>
    /// Observe whichever application is in front, which is the default for
    /// daily use. The listed applications no longer limit the session.
    public let everyApplication: Bool
    /// Never observed, in either mode.
    public let excludedBundleIdentifiers: Set<String>
    public let recordContent: Bool
    public let recordActions: Bool
    /// Named keyboard commands. Visible AX edit information additionally
    /// requires recordContent.
    public let recordKeyboard: Bool
    /// Characters typed into the selected applications. These are the keys
    /// as delivered, so a composed input-method result appears only through
    /// the visible editor.
    public let recordKeyboardText: Bool
    /// Opt in only with readers that understand selection.localRowIndices.
    /// Zero-based table positions are structural metadata, not stable row IDs.
    public let recordTableRowIndices: Bool
    /// Store trees as `CompactTree` does. Only for readers that know
    /// `rowEdits`. Off keeps the standard layout.
    public let compactTrees: Bool
    /// Private-window titles count only in a known browser, and a page in an untitled window is kept. Off also
    /// withholds such a title in other apps, and every untitled page.
    public let privateTitlesInBrowsersOnly: Bool
    /// Keep a window that merely contains a password field. The field appears by name and its value is never read.
    /// Unless unreadable parts are skipped too, a frame with the focus or an
    /// action in that field stays withheld.
    public let labelsPasswordFields: Bool
    /// Leave out the part of a window that cannot be read, instead of the whole window. Also follows sheets and
    /// views that another process draws inside the window. Password fields,
    /// excluded apps, titles and sites keep their own rules.
    public let skipsUnreadableParts: Bool
    /// Write a dragged text selection once it settles and a streaming page
    /// every few seconds.
    public let settlesBursts: Bool
    /// Mark the rows of a stored tree that were confirmed to be on the
    /// screen. Needs compactTrees.
    public let marksShown: Bool
    /// Case-insensitive regular expressions. Invalid patterns prevent start.
    public let excludedWindowTitlePatterns: [String]
    /// An app with an entry needs a verifiable HTTP(S) document and
    /// every exposed frame must match an allowed host. Empty
    /// allows none. Apps without an entry retain their normal scope.
    public let websiteHostsByBundle: [String: Set<String>]
    private let websiteDomainsByBundle: [String: Set<String>]
    private let websitePolicy: WebsitePolicy?
    /// The session-wide cap for applications that were not listed up front.
    private let websiteCap: Set<String>?

    /// While a password is typed only the keys and the field are left out. The
    /// window around it is recorded as usual.
    var readsDuringSecureInput: Bool { labelsPasswordFields && skipsUnreadableParts }
    var restrictsWebsites: Bool { websitePolicy != nil || websiteCap != nil || !websiteHostsByBundle.isEmpty }
    /// Asks an application as little as possible while it is used. It answers
    /// on the thread that also takes the keys and draws, so every question is
    /// a moment in which it does nothing else.
    let readsLightly: Bool
    /// Either kind of key needs the same permission and the same ports.
    var observesKeys: Bool { recordKeyboard || recordKeyboardText }
    var observesNothing: Bool { !everyApplication && bundleIdentifiers.isEmpty }

    package func observes(_ bundle: String) -> Bool {
        !bundle.isEmpty && !excludedBundleIdentifiers.containsBundle(bundle) &&
            (everyApplication || bundleIdentifiers.containsBundle(bundle))
    }

    func websites(for bundle: String) -> WebsiteScope? {
        let hosts = websiteHostsByBundle[bundle] ?? websiteCap
        guard hosts != nil || websitePolicy != nil else { return nil }
        return WebsiteScope(hosts: hosts, domains: websiteDomainsByBundle[bundle] ?? [], policy: websitePolicy)
    }

    public init(bundleIdentifiers: Set<String>, recordContent: Bool = false,
                recordActions: Bool = false, excludedWindowTitlePatterns: [String] = [],
                recordTableRowIndices: Bool = false, recordKeyboard: Bool = false,
                recordKeyboardText: Bool = false,
                allowedWebsiteHosts: Set<String>? = nil, websiteHostsByBundle: [String: Set<String>] = [:],
                websiteDomainsByBundle: [String: Set<String>] = [:], websitePolicy: WebsitePolicy? = nil,
                everyApplication: Bool = false, excludedBundleIdentifiers: Set<String> = [],
                compactTrees: Bool = false, privateTitlesInBrowsersOnly: Bool = false,
                labelsPasswordFields: Bool = false, skipsUnreadableParts: Bool = false, settlesBursts: Bool = false,
                marksShown: Bool = false, readsLightly: Bool = false) {
        self.readsLightly = readsLightly && skipsUnreadableParts && labelsPasswordFields
        self.marksShown = marksShown && compactTrees
        self.skipsUnreadableParts = skipsUnreadableParts
        self.settlesBursts = settlesBursts
        self.labelsPasswordFields = labelsPasswordFields
        self.privateTitlesInBrowsersOnly = privateTitlesInBrowsersOnly
        self.compactTrees = compactTrees
        self.websitePolicy = websitePolicy
        self.everyApplication = everyApplication
        self.excludedBundleIdentifiers = excludedBundleIdentifiers
        self.bundleIdentifiers = bundleIdentifiers
        self.recordContent = recordContent
        self.recordActions = recordActions
        self.recordKeyboard = recordKeyboard
        self.recordKeyboardText = recordKeyboardText
        self.recordTableRowIndices = recordTableRowIndices
        self.excludedWindowTitlePatterns = excludedWindowTitlePatterns
        var hosts = websiteHostsByBundle.mapValues { Set($0.map { $0.lowercased() }) }
        let domains = websiteDomainsByBundle.mapValues { Set($0.map { $0.lowercased() }) }
        for (id, names) in domains { hosts[id, default: []].formUnion(names) }
        // A session-wide constraint also applies to per-app selections.
        if let allowedWebsiteHosts {
            let all = Set(allowedWebsiteHosts.map { $0.lowercased() })
            for id in bundleIdentifiers {
                if let local = hosts[id] {
                    let rule = WebsiteScope(hosts: local, domains: domains[id] ?? [], policy: nil)
                    hosts[id] = all.filter(rule.contains)
                } else { hosts[id] = all }
            }
        }
        self.websiteHostsByBundle = hosts
        websiteCap = everyApplication ? allowedWebsiteHosts.map { Set($0.map { $0.lowercased() }) } : nil
        // The session-wide cap is always exact, even inside an allowed domain.
        self.websiteDomainsByBundle = allowedWebsiteHosts == nil ? domains : [:]
    }
}

/// Optional session rule within the caller's selected applications.
/// A per-app site restriction remains a separate, stricter requirement.
public struct WebsitePolicy {
    public enum DefaultBehavior: String { case allow, deny }
    let behavior: DefaultBehavior
    let allowed: Set<String>
    let excluded: Set<String>

    public init(defaultBehavior: DefaultBehavior, allowedDomains: Set<String> = [], excludedDomains: Set<String> = []) throws {
        guard allowedDomains.union(excludedDomains).allSatisfy(Self.validDomain) else {
            throw CaptureError.invalidWebsiteScope
        }
        behavior = defaultBehavior
        allowed = Set(allowedDomains.map { $0.lowercased() })
        excluded = Set(excludedDomains.map { $0.lowercased() })
    }

    package static func validHost(_ name: String) -> Bool {
        (1...253).contains(name.utf8.count) &&
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                $0.wholeMatch(of: #/[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?/#) != nil
            }
    }

    package static func validDomain(_ name: String) -> Bool {
        validHost(name) && name.contains(".") && name.last?.isNumber == false
    }

    func permits(_ host: String) -> Bool {
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard Self.validHost(name) else { return false }
        func matches(_ domain: String) -> Bool { name == domain || name.hasSuffix("." + domain) }
        return !excluded.contains(where: matches) && (behavior == .allow || allowed.contains(where: matches))
    }
}

struct WebsiteScope {
    let hosts: Set<String>?
    let domains: Set<String>
    let policy: WebsitePolicy?
    /// Only a list of hosts for one application insists on a page whose
    /// address can be read. The session's rule reaches no further than the
    /// addresses that can be.
    var requiresPage: Bool { hosts != nil }

    func contains(_ host: String) -> Bool {
        if let hosts, !hosts.contains(host) && !domains.contains(where: { host.hasSuffix("." + $0) }) { return false }
        return policy?.permits(host) ?? true
    }

    /// Whether a window may be recorded: by the address of its page, or by what
    /// the window itself names where no page does. A file is no site.
    func permits(page: URL?, window: [URL?]) -> Bool {
        if requiresPage, page == nil, window.isEmpty { return false }
        if let page { return permits(page) }
        return window.allSatisfy { !requiresPage && $0?.isFileURL == true || permits($0) }
    }

    func permits(_ address: URL?) -> Bool {
        guard let address else { return !requiresPage }
        if let host = WebPage.host(address) { return contains(host) }
        guard !requiresPage, let policy else { return false }
        // Another scheme, or a login in the address. A site named in it still
        // counts. Without any, as in about:blank, the default decides.
        return WebPage.site(address).map(policy.permits) ?? (policy.behavior == .allow)
    }
}

public struct CapturePermissions: Equatable, Sendable {
    public let accessibilityTrusted: Bool
    /// nil when no keyboard observation was requested.
    public let inputMonitoring: Bool?
    /// nil means that the secure input state is unknown. Capture fails closed.
    public let secureInput: Bool?

    public init(accessibilityTrusted: Bool, secureInput: Bool?, inputMonitoring: Bool? = nil) {
        self.accessibilityTrusted = accessibilityTrusted
        self.secureInput = secureInput
        self.inputMonitoring = inputMonitoring
    }

    /// Read-only queries. HIToolbox's query is not thread-safe, so we
    /// call it only on the main thread and report unknown elsewhere.
    public static func current(includingKeyboard: Bool = false) -> Self {
        Self(accessibilityTrusted: AXIsProcessTrusted(), secureInput: secureInputState,
             inputMonitoring: includingKeyboard ? CGPreflightListenEventAccess() : nil)
    }

    static var secureInputState: Bool? {
        Thread.isMainThread ? IsSecureEventInputEnabled() : nil
    }
}

public enum CaptureSource {
    case system
    /// Host-owned AppKit controls and synthetic fixtures. PID is always this process.
    /// An injected provider also simulates the system source's AX permission requirement.
    case inProcess(bundleIdentifier: String, name: String = "Synthetic",
                   permissionProvider: (() -> CapturePermissions)? = nil)
}

public enum CaptureState: String {
    case stopped, running, paused, degraded
}

/// Why nothing of the window in front is read, although it may be.
public enum Unread: String {
    /// The application in front has none, as after its last one was minimized or closed.
    case noWindow
    /// It does not answer, or not in a way that can be used.
    case failing
}

public enum CaptureDegradation: String {
    case accessibilityDenied, secureInputActive, secureInputUnknown, accessibilityUnavailable, treeLimit, sinkFailure
    case notificationUnavailable
}

/// A partial failure here leaves authorized AX and mouse collection alone.
public enum KeyboardStatus: String, Codable {
    case off, suspended, waitingForFocus, inputMonitoringDenied, registrationFailed, listening
}

public struct CaptureStatus: Equatable {
    public internal(set) var state: CaptureState = .stopped
    public internal(set) var reason: CaptureDegradation?
    public internal(set) var permissions: CapturePermissions
    public internal(set) var keyboard: KeyboardStatus = .off
    /// Includes the two session markers. Suppressed attempts are counted separately.
    public internal(set) var eventCount = 0
    public internal(set) var suppressedEventCount = 0
}

public enum CaptureError: Error {
    case invalidExclusionPattern, invalidPollingInterval, invalidWebsiteScope, wrongSource
}

/// Explicit action callbacks from the host. No system observation is needed.
public enum CaptureAction {
    public enum Button: String, Sendable { case left, right, middle }
    public enum Modifier: String { case command, option, control, shift, function }
    public enum Shortcut: String { case returnKey = "return", escape, tab }

    case shortcut(Shortcut, modifiers: [Modifier] = [])
    /// A host-confirmed Return submission, separate from the shortcut.
    case submit
    /// A committed fragment reported by the host's own editor. The control
    /// may already have changed again. Requires both content and actions.
    case textInput(_ confirmedText: String)
    case click(button: Button = .left, clickCount: Int = 1, modifiers: [Modifier] = [])
    case contextMenu(button: Button = .right, modifiers: [Modifier] = [])
    case drag(origin: NSView, button: Button = .left, modifiers: [Modifier] = [])
}
