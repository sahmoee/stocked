//
//  UnifiedWorker.swift
//  Stocked
//
//  One place that knows where the backend is.
//
//  The four apps' Workers were merged into a single Cloudflare Worker
//  (`sowens-worker`, in Documents/worker). Nothing about that merge requires an
//  app change: Stocked reaches it at https://api.sowensstudios.com exactly as
//  before, because that is a custom domain and it now points at the merged
//  script.
//
//  This file exists for what comes next. The unified Worker also answers on a
//  per-app path prefix — https://api.sowensstudios.com/stocked/... — and moving
//  to that is what eventually lets the legacy hostnames retire. Today Stocked
//  builds URLs ad hoc in about eleven files (StockedSession, StockedRemoteConfig,
//  WorkerBarcodeResolver, RemoteContentClient, HouseholdSync, the QA uploaders,
//  SmartWorkerClient…), each doing its own `appendingPathComponent`. Converting
//  those in one sweep would be a needless risk.
//
//  So: point them at `StockedUnifiedWorker.url(_:)` one at a time, at whatever
//  pace is comfortable. When they all go through here, flipping to the prefix is
//  changing `pathPrefix` from "" to "/stocked" — one line, one build, one test.
//
//  Until then this is a no-op wrapper around exactly what BuildConfig already
//  returns, which is the point: adopting it can't break anything.
//

import Foundation

nonisolated enum StockedUnifiedWorker {

    /// The merged Worker's base. Unchanged from `BuildConfig.receiptWorkerURL` —
    /// the custom domain moved to the new script, so the app didn't have to.
    static var baseURLString: String { BuildConfig.receiptWorkerURL }

    /// Set to "/stocked" once every call site goes through `url(_:)`.
    ///
    /// Both addressing modes are live on the Worker simultaneously, so this can
    /// be flipped and reverted freely — there is no coordinated cutover and no
    /// window where one is right and the other is wrong.
    ///
    /// One caveat before flipping: `StockedWorkerClient` POSTs the AI routes to
    /// the BARE base URL and names the route in the body. The Worker handles a
    /// bare "/stocked" as "/" for exactly this reason, but it is the first thing
    /// to smoke-test.
    static let pathPrefix = ""

    /// Base URL including the prefix, if any.
    static var baseURL: URL? {
        URL(string: baseURLString + pathPrefix)
    }

    /// Build a URL for a Worker path.
    ///
    ///     StockedUnifiedWorker.url("household/push")
    ///     StockedUnifiedWorker.url("/content/recipes")     // leading slash is fine
    static func url(_ path: String) -> URL? {
        guard let base = baseURL else { return nil }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard !trimmed.isEmpty else { return base }
        return base.appendingPathComponent(trimmed)
    }

    /// True when the Worker looks configured. Mirrors the existing
    /// `REPLACE-WITH-YOUR-WORKER` sentinel check so behaviour is identical.
    static var isConfigured: Bool {
        guard let url = URL(string: baseURLString), let host = url.host else { return false }
        return url.scheme == "https" && !host.contains("REPLACE-WITH-YOUR-WORKER")
    }

    /// Private AI payloads use the explicit app namespace and pinned origin.
    static func aiURL(_ component: String? = nil) -> URL? {
        guard let parts = URLComponents(string: baseURLString),
              parts.scheme == "https", parts.host == "api.sowensstudios.com",
              parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.query == nil, parts.fragment == nil,
              let origin = parts.url else { return nil }
        let base = origin.appendingPathComponent("stocked")
        return component.map { base.appendingPathComponent($0) } ?? base
    }

    /// Diagnostics: the merged Worker's cross-app status page. Every response
    /// from the Worker also carries `X-Worker-App`, which says which app's module
    /// answered — the fastest way to confirm a request landed where you meant.
    static var unifiedHealthURL: URL? {
        guard let base = URL(string: baseURLString) else { return nil }
        return base.appendingPathComponent("_unified/health")
    }
}

// Per-install preferences, independent of household sync and Apple Intelligence.
// A saved consent toggle is not a provider subscription or billing grant.
nonisolated enum StockedAIPrivacy {
    static let kitchenKey = "stocked.cloudAI.kitchen.enabled"
    static let receiptTextKey = "stocked.cloudAI.receiptText.enabled"

    enum Scope: Sendable { case kitchen, receiptText, disabled }
    enum Availability: Equatable, Sendable { case onDevice, unavailable }

    /// No independent user-owned cloud enrollment exists in this build.
    /// Never use the developer's Worker credentials or imply a provider connection.
    static var hasUserOwnedCloudConnection: Bool { false }

    static func deviceAvailability(modelAvailable: Bool) -> Availability {
        modelAvailable ? .onDevice : .unavailable
    }

    static func allows(_ scope: Scope, defaults: UserDefaults = .standard) -> Bool {
        guard hasUserOwnedCloudConnection else { return false }
        switch scope {
        case .kitchen: return defaults.bool(forKey: kitchenKey)
        case .receiptText: return defaults.bool(forKey: receiptTextKey)
        case .disabled: return false
        }
    }

    // Only priced item-like OCR rows are candidates. Keep full OCR and the
    // photo on-device; omit common identity, receipt and payment rows.
    private static let sensitiveReceiptText = try! NSRegularExpression(
        pattern: #"\b(?:approval|auth(?:orization)?|balance|card|cash|change|credit|debit|email|loyalty|member(?:ship)?|payment|phone|receipt|reference|refund|register|subtotal|tax|tender|terminal|total|transaction|visa|mastercard|amex|[a-z]{2}\s+[0-9]{5})\b|@|https?://|(?:[0-9][\s-]?){7,}"#,
        options: .caseInsensitive
    )
    private static let receiptPrice = try! NSRegularExpression(
        pattern: #"\s\$?[0-9]{1,4}[.,][0-9]{2}(?:\s*[A-Z*])?\s*$"#, options: .caseInsensitive
    )
    private static let streetAddress = try! NSRegularExpression(
        pattern: #"^\s*[0-9]{1,6}\s+.+\b(?:ave(?:nue)?|blvd|boulevard|drive|hwy|highway|lane|road|rd|street|st|suite|way)\b"#,
        options: .caseInsensitive
    )

    static func receiptTextForCloud(_ text: String) -> String {
        var kept: [String] = []
        var bytes = 0
        for raw in text.split(whereSeparator: \.isNewline).prefix(250) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.utf8.count <= 160, line.contains(where: \.isLetter) else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard receiptPrice.firstMatch(in: line, range: range) != nil,
                  sensitiveReceiptText.firstMatch(in: line, range: range) == nil,
                  streetAddress.firstMatch(in: line, range: range) == nil else { continue }
            bytes += line.utf8.count + 1
            if bytes > 12_000 || kept.count == 90 { break }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }
}

/// AI and session credentials must not follow redirects to another origin.
nonisolated final class StockedAIHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = StockedAIHTTP()
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
