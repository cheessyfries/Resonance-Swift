import Foundation
import JavaScriptCore
import UniformTypeIdentifiers
import Combine

// ============================================================================
// Resonance Module System (8spine-style JavaScript modules)
// ============================================================================
//
// Storage folder: Application Support/ResonanceModules/
//
// A module is a JavaScript file (.js, or a custom .module / .resonancemodule
// file). Its manifest is either:
//   1. A JSON header at the top of the JS file:
//        // @manifest {"name":"My Lyrics","version":"1.0","author":"Me","description":"...","type":"lyrics"}
//      or the same JSON inside a /* @manifest {...} */ block comment.
//   2. A companion JSON file with the same base name in the same folder
//      (for example "mylyrics.js" + "mylyrics.json"). Companion fields win
//      over header fields.
//
// Manifest fields:
//   name        String  Display name (default: file base name)
//   version     String  Module version (default: "1.0")
//   author      String  Optional author
//   description String  Optional description
//   type        String  "lyrics" (default) or "source"
//   enabled     Bool    Initial enabled state (default: true). The user's
//                       toggle in Settings is saved separately and wins.
//
// JavaScript API available to a module (no filesystem, no native modules,
// and no other privileged APIs are exposed):
//   fetch(url, options) -> Promise<Response>
//       options: { method, headers, body, timeoutMs }
//       Response: { ok, status, statusText, url, headers, text(), json() }
//       Only http and https URLs are allowed. Default timeout is 10 seconds
//       (maximum 20 seconds). Responses are capped at 2 MB.
//   manifest -> the parsed manifest object
//   module.exports / exports -> CommonJS-style export object (optional)
//
// Hooks (global functions, or properties on module.exports / exports).
// Each hook may return a value directly or a Promise:
//   search(query) -> [{ title, artist, id, url, ... }]
//   getStream(trackId) -> "https://stream-url" or { url, headers?, mime? }
//   getLyrics(title, artist, duration) -> LRC / TTML / plain lyrics string,
//       or { lyrics: "...", format: "lrc" | "ttml" | "plain" }, or null.
//
// Example:
//   // @manifest {"name":"Example Lyrics","version":"1.0","type":"lyrics"}
//   async function getLyrics(title, artist, duration) {
//     var res = await fetch("https://example.com/api/lyrics?q=" + encodeURIComponent(title + " " + artist));
//     if (!res.ok) return null;
//     var data = await res.json();
//     return data.lyrics || null;
//   }
// ============================================================================

struct ModuleInfo: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var version: String
    var author: String?
    var description: String?
    var type: String
    var filename: String
    var manifestFilename: String?
    var enabled: Bool
    var error: String?

    var isLyricsModule: Bool {
        let t = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t.isEmpty || t == "lyrics"
    }
}

struct ModuleLyricsResult {
    let moduleID: String
    let moduleName: String
    let lyrics: String
    let format: String?
}

private struct ModuleCandidate {
    let id: String
    let name: String
    let type: String
    let isLyricsModule: Bool
}

private struct ModuleFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private final class ModuleRuntime {
    let moduleID: String
    var context: JSContext?

    init(moduleID: String, context: JSContext) {
        self.moduleID = moduleID
        self.context = context
    }

    func invalidate() {
        context = nil
    }
}

private final class FetchCall {
    let moduleID: String
    var task: URLSessionDataTask?
    var finished = false

    init(moduleID: String) {
        self.moduleID = moduleID
    }
}

private final class HookCall {
    let moduleID: String
    private var continuation: CheckedContinuation<Any?, Error>?
    private var finished = false

    init(moduleID: String, continuation: CheckedContinuation<Any?, Error>) {
        self.moduleID = moduleID
        self.continuation = continuation
    }

    func finish(_ result: Result<Any?, Error>) {
        guard !finished else { return }
        finished = true
        let c = continuation
        continuation = nil
        c?.resume(with: result)
    }
}

final class ModuleManager: ObservableObject {
    static let shared = ModuleManager()

    @Published private(set) var modules: [ModuleInfo] = []
    @Published var statusMessage: String?

    let modulesDirectory: URL
    private let stateURL: URL
    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "com.cheessyfries.resonance.modules")
    private let stateQueue = DispatchQueue(label: "com.cheessyfries.resonance.modules.state")

    private var enabledState: [String: Bool] = [:]
    private var stateLoaded = false
    private var installed: [String: ModuleInfo] = [:]
    private var runtimes: [String: ModuleRuntime] = [:]
    private var fetchCalls: [Int: FetchCall] = [:]
    private var hookCalls: [Int: HookCall] = [:]
    private var nextRequestID = 1

    static let supportedScriptExtensions: Set<String> = ["js", "module", "resonancemodule"]
    static let supportedImportExtensions: Set<String> = ["js", "json", "module", "resonancemodule"]

    private static let defaultFetchTimeoutMs = 10_000
    private static let maxFetchTimeoutMs = 20_000
    private static let maxResponseBytes = 2_000_000
    private static let hookTimeout: TimeInterval = 25

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = appSupport.appendingPathComponent("Resonance", isDirectory: true)
        modulesDirectory = base.appendingPathComponent("ResonanceModules", isDirectory: true)
        stateURL = base.appendingPathComponent("module-state.json")
        try? FileManager.default.createDirectory(at: modulesDirectory, withIntermediateDirectories: true)
        stateQueue.sync { loadStateLocked() }
        reloadModules()
    }

    // MARK: - Module state

    private func loadStateLocked() {
        guard !stateLoaded else { return }
        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) {
            enabledState = decoded
        }
        stateLoaded = true
    }

    private func writeStateLocked() {
        if let data = try? JSONEncoder().encode(enabledState) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    private func ensureDirectory() {
        try? fm.createDirectory(at: modulesDirectory, withIntermediateDirectories: true)
    }

    var enabledLyricsModuleIDs: [String] {
        modules.filter { $0.enabled && $0.error == nil && $0.isLyricsModule }.map { $0.id }
    }

    // MARK: - Reloading and scanning

    func reloadModules() {
        ensureDirectory()
        let infos = scanModules()
        apply(infos: infos)
        DispatchQueue.main.async { [weak self] in
            self?.modules = infos
        }
    }

    private func apply(infos: [ModuleInfo]) {
        let installedMap = Dictionary(infos.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        queue.async { [weak self] in
            guard let self else { return }
            self.installed = installedMap
            for id in Array(self.runtimes.keys) {
                self.invalidateRuntime(for: id)
            }
        }
    }

    private static func moduleID(forFilename filename: String) -> String {
        (filename as NSString).deletingPathExtension
    }

    private func scanModules() -> [ModuleInfo] {
        ensureDirectory()
        let urls = (try? fm.contentsOfDirectory(
            at: modulesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var scriptURLs: [URL] = []
        var jsonByName: [String: URL] = [:]
        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == false { continue }
            let ext = url.pathExtension.lowercased()
            if Self.supportedScriptExtensions.contains(ext) {
                scriptURLs.append(url)
            } else if ext == "json" {
                let base = url.deletingPathExtension().lastPathComponent.lowercased()
                jsonByName[base] = url
            }
        }

        var infos: [ModuleInfo] = []
        let sorted = scriptURLs.sorted {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        for url in sorted {
            let filename = url.lastPathComponent
            let id = Self.moduleID(forFilename: filename)
            let source = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let companion = jsonByName[url.deletingPathExtension().lastPathComponent.lowercased()]
            let read = readManifest(source: source, companionURL: companion)
            let manifest = read.manifest
            var error = read.error

            if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                error = error ?? "Module file is empty."
            } else if let syntax = ModuleManifest.syntaxError(in: source) {
                error = error ?? "JavaScript syntax error: \(syntax)"
            }

            let storedEnabled = stateQueue.sync { () -> Bool? in
                loadStateLocked()
                return enabledState[id]
            }
            let manifestEnabled: Bool
            if let b = manifest["enabled"] as? Bool {
                manifestEnabled = b
            } else if let n = manifest["enabled"] as? NSNumber {
                manifestEnabled = n.boolValue
            } else {
                manifestEnabled = true
            }

            let rawName = (manifest["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawVersion = (manifest["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawAuthor = (manifest["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawDescription = (manifest["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawType = (manifest["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            infos.append(ModuleInfo(
                id: id,
                name: rawName.isEmpty ? id : rawName,
                version: rawVersion.isEmpty ? "1.0" : rawVersion,
                author: rawAuthor.isEmpty ? nil : rawAuthor,
                description: rawDescription.isEmpty ? nil : rawDescription,
                type: rawType.isEmpty ? "lyrics" : rawType,
                filename: filename,
                manifestFilename: companion?.lastPathComponent,
                enabled: storedEnabled ?? manifestEnabled,
                error: error
            ))
        }
        return infos
    }

    private func readManifest(source: String, companionURL: URL?) -> (manifest: [String: Any], error: String?) {
        var manifest = ModuleManifest.parse(source: source)
        guard let companionURL else { return (manifest, nil) }
        do {
            let data = try Data(contentsOf: companionURL)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return (manifest, "Manifest \(companionURL.lastPathComponent) is not a JSON object.")
            }
            for (key, value) in obj { manifest[key] = value }
            return (manifest, nil)
        } catch {
            return (manifest, "Manifest error: \(error.localizedDescription)")
        }
    }

    private func companionURL(forScript scriptURL: URL) -> URL? {
        let base = scriptURL.deletingPathExtension().lastPathComponent.lowercased()
        let urls = (try? fm.contentsOfDirectory(at: modulesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return urls.first {
            $0.pathExtension.lowercased() == "json" &&
            $0.deletingPathExtension().lastPathComponent.lowercased() == base
        }
    }

    // MARK: - Enable, delete, import

    func setEnabled(_ enabled: Bool, for id: String) {
        stateQueue.sync {
            loadStateLocked()
            enabledState[id] = enabled
            writeStateLocked()
        }
        if let idx = modules.firstIndex(where: { $0.id == id }) {
            modules[idx].enabled = enabled
        }
        if !enabled {
            queue.async { [weak self] in
                self?.invalidateRuntime(for: id)
            }
        }
    }

    func deleteModule(_ id: String) {
        guard let info = modules.first(where: { $0.id == id }) else { return }
        ensureDirectory()
        let base = (info.filename as NSString).deletingPathExtension.lowercased()
        let all = (try? fm.contentsOfDirectory(at: modulesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for url in all {
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let matchesScript = name == info.filename
            let matchesCompanion = ext == "json" && url.deletingPathExtension().lastPathComponent.lowercased() == base
            if matchesScript || matchesCompanion {
                try? fm.removeItem(at: url)
            }
        }
        stateQueue.sync {
            loadStateLocked()
            enabledState[id] = nil
            writeStateLocked()
        }
        let infos = scanModules()
        apply(infos: infos)
        DispatchQueue.main.async { [weak self] in
            self?.modules = infos
            self?.publishStatus("Removed \(info.name).")
        }
    }

    func importModuleFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        ensureDirectory()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var importedNames: [String] = []
            var failures: [String] = []
            var copiedFiles: [URL] = []
            for url in urls {
                let didStart = url.startAccessingSecurityScopedResource()
                let name = url.lastPathComponent
                let ext = url.pathExtension.lowercased()
                if !Self.supportedImportExtensions.contains(ext) {
                    if didStart { url.stopAccessingSecurityScopedResource() }
                    failures.append("\(name): unsupported file type. Use .js, .module or .json.")
                    continue
                }
                if name.isEmpty || name.hasPrefix(".") {
                    if didStart { url.stopAccessingSecurityScopedResource() }
                    failures.append("Invalid module file name.")
                    continue
                }
                let destination = self.modulesDirectory.appendingPathComponent(name)
                do {
                    let data = try Data(contentsOf: url)
                    guard data.count <= 2_000_000 else {
                        if didStart { url.stopAccessingSecurityScopedResource() }
                        failures.append("\(name): file is too large (maximum 2 MB).")
                        continue
                    }
                    try data.write(to: destination, options: .atomic)
                    copiedFiles.append(destination)
                    importedNames.append(name)
                } catch {
                    failures.append("\(name): \(error.localizedDescription)")
                }
                if didStart { url.stopAccessingSecurityScopedResource() }
            }

            let existingNames = Set(((try? self.fm.contentsOfDirectory(atPath: self.modulesDirectory.path)) ?? []).map { $0.lowercased() })
            for file in copiedFiles where file.pathExtension.lowercased() == "json" {
                let base = file.deletingPathExtension().lastPathComponent.lowercased()
                let hasScript = Self.supportedScriptExtensions.contains { existingNames.contains("\(base).\($0)") }
                if !hasScript {
                    try? self.fm.removeItem(at: file)
                    importedNames.removeAll { $0 == file.lastPathComponent }
                    failures.append("\(file.lastPathComponent): no matching .js module file found.")
                }
            }

            let infos = self.scanModules()
            self.apply(infos: infos)

            let importedScriptIDs = Set(copiedFiles.compactMap { file -> String? in
                guard Self.supportedScriptExtensions.contains(file.pathExtension.lowercased()) else { return nil }
                return Self.moduleID(forFilename: file.lastPathComponent)
            })
            let okNames = infos.filter { importedScriptIDs.contains($0.id) && $0.error == nil }.map { $0.name }
            let broken = infos.filter { importedScriptIDs.contains($0.id) && $0.error != nil }

            var parts: [String] = []
            if !okNames.isEmpty {
                parts.append("Imported \(okNames.count == 1 ? "module" : "modules"): \(okNames.joined(separator: ", ")).")
            }
            for module in broken {
                if let err = module.error { parts.append("\(module.name): \(err)") }
            }
            parts.append(contentsOf: failures)
            if parts.isEmpty {
                parts.append(importedNames.isEmpty ? "No modules imported." : "Imported \(importedNames.joined(separator: ", ")).")
            }
            let message = parts.joined(separator: " ")

            DispatchQueue.main.async {
                self.modules = infos
                self.publishStatus(message)
            }
        }
    }

    private func publishStatus(_ message: String) {
        let show: () -> Void = { [weak self] in
            guard let self else { return }
            self.statusMessage = message
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                if self?.statusMessage == message { self?.statusMessage = nil }
            }
        }
        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
    }

    static var importContentTypes: [UTType] {
        var types: [UTType] = []
        func add(_ type: UTType?) {
            guard let type, !types.contains(type) else { return }
            types.append(type)
        }
        add(UTType(filenameExtension: "js"))
        add(.json)
        add(.plainText)
        add(UTType(filenameExtension: "module"))
        add(UTType(filenameExtension: "resonancemodule"))
        return types
    }

    // MARK: - Module execution

    private func enabledCandidates(lyricsOnly: Bool) async -> [ModuleCandidate] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[ModuleCandidate], Never>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let list = self.installed.values
                    .filter { $0.enabled && $0.error == nil && (!lyricsOnly || $0.isLyricsModule) }
                    .sorted { $0.id < $1.id }
                    .map { ModuleCandidate(id: $0.id, name: $0.name, type: $0.type, isLyricsModule: $0.isLyricsModule) }
                continuation.resume(returning: list)
            }
        }
    }

    func lyrics(title: String, artist: String, duration: Double) async -> ModuleLyricsResult? {
        let candidates = await enabledCandidates(lyricsOnly: true)
        for candidate in candidates {
            do {
                let value = try await callHook(moduleID: candidate.id, hook: "getLyrics", arguments: [title, artist, duration])
                if let parsed = Self.parseLyricsValue(value) {
                    return ModuleLyricsResult(moduleID: candidate.id, moduleName: candidate.name, lyrics: parsed.lyrics, format: parsed.format)
                }
            } catch {
                NSLog("[ModuleManager] %@ getLyrics failed: %@", candidate.name, error.localizedDescription)
            }
        }
        return nil
    }

    func search(query: String) async -> [Any] {
        let candidates = await enabledCandidates(lyricsOnly: false)
        var results: [Any] = []
        for candidate in candidates {
            do {
                let value = try await callHook(moduleID: candidate.id, hook: "search", arguments: [query])
                if let array = value as? [Any] {
                    results.append(contentsOf: array)
                } else if let dict = value as? [String: Any] {
                    results.append(dict)
                }
            } catch {
                NSLog("[ModuleManager] %@ search failed: %@", candidate.name, error.localizedDescription)
            }
        }
        return results
    }

    func getStream(trackId: String) async -> [String: Any]? {
        let candidates = await enabledCandidates(lyricsOnly: false)
        for candidate in candidates {
            do {
                let value = try await callHook(moduleID: candidate.id, hook: "getStream", arguments: [trackId])
                if let string = value as? String, !string.isEmpty {
                    return ["url": string, "module": candidate.name]
                }
                if let dict = value as? [String: Any], !dict.isEmpty {
                    var out = dict
                    out["module"] = candidate.name
                    return out
                }
            } catch {
                NSLog("[ModuleManager] %@ getStream failed: %@", candidate.name, error.localizedDescription)
            }
        }
        return nil
    }

    private static func parseLyricsValue(_ value: Any?) -> (lyrics: String, format: String?)? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            return (lyrics: trimmed, format: nil)
        }
        if let dict = value as? [String: Any] {
            var text: String?
            for key in ["lyrics", "lrc", "ttml", "text", "raw"] {
                if let s = dict[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = s
                    break
                }
            }
            if text == nil, let lines = dict["lines"] as? [Any] {
                let joined = lines.compactMap { $0 as? String }.joined(separator: "\n")
                if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = joined }
            }
            guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            let format = (dict["format"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (lyrics: trimmed, format: (format?.isEmpty == false) ? format : nil)
        }
        if let array = value as? [Any] {
            let strings = array.compactMap { item -> String? in
                if let s = item as? String { return s }
                if let d = item as? [String: Any] { return (d["text"] as? String) ?? (d["line"] as? String) }
                return nil
            }
            let joined = strings.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if joined.isEmpty { return nil }
            return (lyrics: joined, format: nil)
        }
        return nil
    }

    private func ensureRuntime(moduleID: String) throws -> ModuleRuntime {
        if let existing = runtimes[moduleID] { return existing }
        guard let info = installed[moduleID] else {
            throw ModuleFailure("Module \(moduleID) is not installed.")
        }
        if let error = info.error, !error.isEmpty {
            throw ModuleFailure("Module \(info.name) has an error: \(error)")
        }
        let scriptURL = modulesDirectory.appendingPathComponent(info.filename)
        let source: String
        do {
            source = try String(contentsOf: scriptURL, encoding: .utf8)
        } catch {
            throw ModuleFailure("Could not read \(info.filename): \(error.localizedDescription)")
        }
        guard let context = JSContext() else {
            throw ModuleFailure("Could not create a JavaScript context.")
        }
        context.exceptionHandler = { _, exception in
            if let exception, let message = exception.toString() {
                NSLog("[ModuleManager] JS exception in %@: %@", info.id, message)
            }
        }
        let runtime = ModuleRuntime(moduleID: moduleID, context: context)
        let fetchBlock: @convention(block) (NSNumber, String, String) -> Void = { [weak self] callID, urlString, optionsJSON in
            self?.handleFetchRequest(id: callID.intValue, moduleID: moduleID, urlString: urlString, optionsJSON: optionsJSON)
        }
        let hookBlock: @convention(block) (NSNumber, NSNumber, String) -> Void = { [weak self] callID, okFlag, payload in
            self?.handleHookDone(callID: callID.intValue, ok: okFlag.boolValue, payload: payload)
        }
        context.setObject(fetchBlock, forKeyedSubscript: "__resonanceFetch" as NSString)
        context.setObject(hookBlock, forKeyedSubscript: "__resonanceHookDone" as NSString)
        context.evaluateScript(Self.bootstrapScript)

        let read = readManifest(source: source, companionURL: companionURL(forScript: scriptURL))
        var manifestObject = read.manifest
        manifestObject["name"] = info.name
        manifestObject["version"] = info.version
        manifestObject["type"] = info.type
        if manifestObject["author"] == nil, let author = info.author { manifestObject["author"] = author }
        if manifestObject["description"] == nil, let description = info.description { manifestObject["description"] = description }
        context.setObject(manifestObject as NSDictionary, forKeyedSubscript: "manifest" as NSString)
        context.evaluateScript("var module = { exports: {} }; var exports = module.exports;")
        context.evaluateScript(source, withSourceURL: scriptURL)
        if let exception = context.exception, let message = exception.toString(), !message.isEmpty {
            throw ModuleFailure("JavaScript error: \(message)")
        }
        runtimes[moduleID] = runtime
        return runtime
    }

    private func invalidateRuntime(for moduleID: String) {
        if let runtime = runtimes.removeValue(forKey: moduleID) {
            runtime.invalidate()
        }
        let fetchIDs = fetchCalls.filter { $0.value.moduleID == moduleID }.map { $0.key }
        for id in fetchIDs {
            if let pending = fetchCalls.removeValue(forKey: id), !pending.finished {
                pending.finished = true
                pending.task?.cancel()
            }
        }
        let hookIDs = hookCalls.filter { $0.value.moduleID == moduleID }.map { $0.key }
        for id in hookIDs {
            if let call = hookCalls.removeValue(forKey: id) {
                call.finish(.failure(ModuleFailure("Module was disabled, reloaded, or removed.")))
            }
        }
    }

    private func callHook(moduleID: String, hook: String, arguments: [Any]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let callID = self.nextRequestID
                self.nextRequestID += 1
                let call = HookCall(moduleID: moduleID, continuation: continuation)
                self.hookCalls[callID] = call
                do {
                    let runtime = try self.ensureRuntime(moduleID: moduleID)
                    self.queue.asyncAfter(deadline: .now() + Self.hookTimeout) { [weak self] in
                        guard let self, let pending = self.hookCalls.removeValue(forKey: callID) else { return }
                        pending.finish(.failure(ModuleFailure("Module \(hook) timed out.")))
                    }
                    self.startHook(runtime: runtime, callID: callID, hook: hook, arguments: arguments)
                } catch {
                    self.hookCalls.removeValue(forKey: callID)
                    call.finish(.failure(error))
                }
            }
        }
    }

    private func startHook(runtime: ModuleRuntime, callID: Int, hook: String, arguments: [Any]) {
        guard let context = runtime.context else {
            if let call = hookCalls.removeValue(forKey: callID) {
                call.finish(.failure(ModuleFailure("Module context is not available.")))
            }
            return
        }
        let hookLiteral = jsStringLiteral(hook)
        let argsJSON = jsJSONLiteral(arguments)
        let script = """
        (function(){
            try {
                var hookName = \(hookLiteral);
                var target = null;
                if (typeof globalThis[hookName] === 'function') {
                    target = globalThis[hookName];
                } else {
                    try {
                        if (typeof eval(hookName) === 'function') { target = eval(hookName); }
                    } catch (lookupError) {}
                }
                if (!target && typeof module !== 'undefined' && module && module.exports && typeof module.exports[hookName] === 'function') {
                    target = module.exports[hookName];
                }
                if (!target && typeof exports !== 'undefined' && exports && typeof exports[hookName] === 'function') {
                    target = exports[hookName];
                }
                if (!target) {
                    __resonanceHookDone(\(callID), 0, "Hook " + hookName + " is not defined.");
                    return;
                }
                var result = target.apply(null, \(argsJSON));
                if (result && typeof result.then === 'function') {
                    result.then(
                        function(v){ __resonanceHookDone(\(callID), 1, __resonanceSafeJSON(v)); },
                        function(e){ __resonanceHookDone(\(callID), 0, String((e && e.message) ? e.message : e)); }
                    );
                } else {
                    __resonanceHookDone(\(callID), 1, __resonanceSafeJSON(result));
                }
            } catch (e) {
                __resonanceHookDone(\(callID), 0, String((e && e.message) ? e.message : e));
            }
        })();
        """
        context.evaluateScript(script)
    }

    private func handleHookDone(callID: Int, ok: Bool, payload: String) {
        guard let call = hookCalls.removeValue(forKey: callID) else { return }
        if ok {
            call.finish(.success(Self.parseJSONValue(payload)))
        } else {
            call.finish(.failure(ModuleFailure(payload.isEmpty ? "Module hook failed." : payload)))
        }
    }

    private static func parseJSONValue(_ json: String) -> Any? {
        guard let data = json.data(using: .utf8) else { return json }
        return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) ?? json
    }

    // MARK: - Fetch bridge

    private func handleFetchRequest(id: Int, moduleID: String, urlString: String, optionsJSON: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            queue.async { [weak self] in
                self?.rejectFetch(id: id, moduleID: moduleID, message: "Only http and https URLs are allowed.")
            }
            return
        }

        var method = "GET"
        var headers: [String: String] = [:]
        var bodyString: String?
        var timeoutMs = Self.defaultFetchTimeoutMs
        if let data = optionsJSON.data(using: .utf8),
           let options = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let m = options["method"] as? String, !m.isEmpty { method = m.uppercased() }
            if let h = options["headers"] as? [String: Any] {
                for (key, value) in h {
                    if let s = value as? String { headers[key] = s }
                }
            }
            if let b = options["body"] as? String {
                bodyString = b
            } else if let b = options["body"], !(b is NSNull),
                      let encoded = try? JSONSerialization.data(withJSONObject: b, options: [.fragmentsAllowed]),
                      let s = String(data: encoded, encoding: .utf8) {
                bodyString = s
                if headers.keys.first(where: { $0.lowercased() == "content-type" }) == nil {
                    headers["Content-Type"] = "application/json"
                }
            }
            if let t = options["timeoutMs"] as? NSNumber { timeoutMs = t.intValue }
        }

        let clamped = max(1000, min(Self.maxFetchTimeoutMs, timeoutMs))
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: TimeInterval(clamped) / 1000.0
        )
        request.httpMethod = method
        request.httpBody = bodyString?.data(using: .utf8)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let call = FetchCall(moduleID: moduleID)
        fetchCalls[id] = call
        let task = Self.urlSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                guard let pending = self.fetchCalls.removeValue(forKey: id), !pending.finished else { return }
                pending.finished = true
                if let error = error {
                    let ns = error as NSError
                    let message = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut)
                        ? "Request timed out."
                        : error.localizedDescription
                    self.rejectFetch(id: id, moduleID: pending.moduleID, message: message)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    self.rejectFetch(id: id, moduleID: pending.moduleID, message: "Invalid network response.")
                    return
                }
                let payloadData = data ?? Data()
                guard payloadData.count <= Self.maxResponseBytes else {
                    self.rejectFetch(id: id, moduleID: pending.moduleID, message: "Response is too large.")
                    return
                }
                let body = String(data: payloadData, encoding: .utf8)
                    ?? String(data: payloadData, encoding: .isoLatin1)
                    ?? ""
                var headerMap: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    headerMap[String(describing: key)] = String(describing: value)
                }
                let payload: [String: Any] = [
                    "status": http.statusCode,
                    "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                    "url": http.url?.absoluteString ?? url.absoluteString,
                    "headers": headerMap,
                    "body": body
                ]
                self.resolveFetch(id: id, moduleID: pending.moduleID, payload: payload)
            }
        }
        call.task = task
        queue.asyncAfter(deadline: .now() + TimeInterval(clamped) / 1000.0 + 0.25) { [weak self] in
            guard let self else { return }
            guard let pending = self.fetchCalls.removeValue(forKey: id), !pending.finished else { return }
            pending.finished = true
            pending.task?.cancel()
            self.rejectFetch(id: id, moduleID: pending.moduleID, message: "Request timed out.")
        }
        task.resume()
    }

    private func resolveFetch(id: Int, moduleID: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            rejectFetch(id: id, moduleID: moduleID, message: "Could not encode the network response.")
            return
        }
        guard let context = runtimes[moduleID]?.context else { return }
        let safe = escapeJSLineSeparators(json)
        context.evaluateScript("if (typeof globalThis.__resonanceFetchResolve === 'function') { globalThis.__resonanceFetchResolve(\(id), \(safe)); }")
    }

    private func rejectFetch(id: Int, moduleID: String, message: String) {
        guard let context = runtimes[moduleID]?.context else { return }
        context.evaluateScript("if (typeof globalThis.__resonanceFetchReject === 'function') { globalThis.__resonanceFetchReject(\(id), \(jsStringLiteral(message))); }")
    }

    private static let urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private static let bootstrapScript = """
    (function(){
      var pending = {};
      var nextId = 1;

      function makeHeaders(raw) {
        return {
          get: function(name) {
            if (!raw) return null;
            var lower = String(name).toLowerCase();
            for (var k in raw) {
              if (Object.prototype.hasOwnProperty.call(raw, k) && k.toLowerCase() === lower) return raw[k];
            }
            return null;
          },
          has: function(name) { return this.get(name) !== null; }
        };
      }

      function makeResponse(raw) {
        return {
          ok: raw.status >= 200 && raw.status < 300,
          status: raw.status,
          statusText: raw.statusText || "",
          url: raw.url || "",
          headers: makeHeaders(raw.headers || {}),
          text: function() { return Promise.resolve(raw.body || ""); },
          json: function() { return Promise.resolve().then(function(){ return JSON.parse(raw.body || "null"); }); }
        };
      }

      globalThis.fetch = function(url, options) {
        return new Promise(function(resolve, reject) {
          if (typeof url !== "string" || !url) {
            reject(new Error("fetch(url): url must be a non-empty string"));
            return;
          }
          var opts = options || {};
          if (typeof opts !== "object") {
            reject(new Error("fetch(url, options): options must be an object"));
            return;
          }
          var payload;
          try {
            payload = JSON.stringify(opts);
          } catch (e) {
            reject(new Error("fetch options are not serializable"));
            return;
          }
          var id = nextId++;
          pending[id] = { resolve: resolve, reject: reject };
          try {
            globalThis.__resonanceFetch(id, url, payload || "{}");
          } catch (e) {
            delete pending[id];
            reject(new Error("fetch is not available"));
          }
        });
      };

      globalThis.__resonanceFetchResolve = function(id, raw) {
        var p = pending[id];
        if (!p) return;
        delete pending[id];
        p.resolve(makeResponse(raw || {}));
      };

      globalThis.__resonanceFetchReject = function(id, message) {
        var p = pending[id];
        if (!p) return;
        delete pending[id];
        p.reject(new Error(message || "Network request failed"));
      };

      globalThis.__resonanceSafeJSON = function(v) {
        try {
          var s = JSON.stringify(v);
          return s === undefined ? "null" : s;
        } catch (e) {
          try { return JSON.stringify(String(v)); } catch (e2) { return "null"; }
        }
      };
    })();
    """

}

// MARK: - Manifest parsing

private enum ModuleManifest {
    static func parse(source: String) -> [String: Any] {
        guard let header = extractHeader(from: source),
              let data = header.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    static func extractHeader(from source: String) -> String? {
        let limit = source.index(source.startIndex, offsetBy: min(source.count, 2000))
        let head = String(source[source.startIndex..<limit])
        guard let marker = head.range(of: "@manifest") else { return nil }
        let before = head[head.startIndex..<marker.lowerBound]
        let cleanedBefore = before
            .replacingOccurrences(of: "/*", with: "")
            .replacingOccurrences(of: "//", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanedBefore.isEmpty else { return nil }
        let rest = head[marker.upperBound...]
        guard let open = rest.firstIndex(of: "{") else { return nil }
        return jsonObjectString(startingAt: open, in: head)
    }

    private static func jsonObjectString(startingAt start: String.Index, in text: String) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var idx = start
        while idx < text.endIndex {
            let ch = text[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    let end = text.index(after: idx)
                    return String(text[start..<end])
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    static func syntaxError(in source: String) -> String? {
        guard let context = JSContext() else { return "Could not create a JavaScript context." }
        var message: String?
        context.exceptionHandler = { _, exception in
            message = exception?.toString() ?? "JavaScript syntax error."
        }
        context.evaluateScript("new Function(\(jsStringLiteral(source)));")
        if let message, !message.isEmpty { return message }
        if let exception = context.exception, let text = exception.toString(), !text.isEmpty { return text }
        return nil
    }
}

// MARK: - JavaScript helpers

private func jsStringLiteral(_ value: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [value]),
          let json = String(data: data, encoding: .utf8),
          json.count >= 2 else {
        return "\"\""
    }
    return escapeJSLineSeparators(String(json.dropFirst().dropLast()))
}

private func jsJSONLiteral(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: []),
          let json = String(data: data, encoding: .utf8) else {
        return "null"
    }
    return escapeJSLineSeparators(json)
}

private func escapeJSLineSeparators(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
}
