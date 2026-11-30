// MARK: - Batch Auth File Scanner
// Generic scanner that finds importable auth files in a directory.
// Works with any provider that supports .authFile (Codex, Kiro, Gemini, Antigravity, Droid).

import Foundation
import QuotaBackend

struct ScannedAuthFile: Identifiable, Hashable {
    let id: String
    let fileURL: URL
    let fileName: String
    let detectedEmail: String?
    let modifiedAt: Date?
    let fileSize: Int64
    let providerId: String
}

enum BatchAuthFileScanner {

    static func scanDirectory(at directoryURL: URL, for providerId: String, recursive: Bool = false) -> [ScannedAuthFile] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !recursive { options.insert(.skipsSubdirectoryDescendants) }

        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: options
        ) else { return [] }

        var results: [ScannedAuthFile] = []

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true else { continue }

            let ext = fileURL.pathExtension.lowercased()
            guard ext == "json" || isKnownAuthFileName(fileURL.lastPathComponent, for: providerId) else { continue }

            guard let email = quickExtractEmail(from: fileURL, for: providerId) else { continue }

            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate

            results.append(ScannedAuthFile(
                id: fileURL.absoluteString,
                fileURL: fileURL,
                fileName: fileURL.lastPathComponent,
                detectedEmail: email.nilIfBlank,
                modifiedAt: modified,
                fileSize: size,
                providerId: providerId
            ))
        }

        return results.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
    }

    static func scanFiles(_ fileURLs: [URL], for providerId: String) -> [ScannedAuthFile] {
        fileURLs.compactMap { fileURL in
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            guard let email = quickExtractEmail(from: fileURL, for: providerId) else { return nil }

            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return ScannedAuthFile(
                id: fileURL.absoluteString,
                fileURL: fileURL,
                fileName: fileURL.lastPathComponent,
                detectedEmail: email.nilIfBlank,
                modifiedAt: values?.contentModificationDate,
                fileSize: Int64(values?.fileSize ?? 0),
                providerId: providerId
            )
        }
    }

    static let authFileProviderIds: Set<String> = ["codex", "kiro", "gemini", "antigravity"]

    // MARK: - Quick Parse

    private static func quickExtractEmail(from fileURL: URL, for providerId: String) -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        switch providerId {
        case "codex":
            return codexEmailFromJSON(json)
        case "kiro":
            return kiroEmailFromJSON(json)
        case "gemini":
            return geminiEmailFromJSON(json)
        case "antigravity":
            return antigravityEmailFromJSON(json)
        case "droid":
            return droidEmailFromJSON(json)
        default:
            return genericEmailFromJSON(json)
        }
    }

    private static func codexEmailFromJSON(_ json: [String: Any]) -> String? {
        let tokens = json["tokens"] as? [String: Any]
        if let idToken = str(tokens?["id_token"]) ?? str(json["id_token"]) {
            if let email = ProviderAuthManager.jwtEmail(from: idToken) { return email }
        }
        return str(json["email"])
            ?? str(json["accountEmail"])
            ?? (tokens != nil || json["access_token"] != nil ? "ChatGPT Login" : nil)
    }

    private static func kiroEmailFromJSON(_ json: [String: Any]) -> String? {
        str(json["email"])
            ?? str(json["accountEmail"])
            ?? str(json["userEmail"])
            ?? (str(json["access_token"]) != nil || str(json["accessToken"]) != nil ? "Kiro Account" : nil)
    }

    private static func geminiEmailFromJSON(_ json: [String: Any]) -> String? {
        str(json["email"])
            ?? str(json["client_email"])
            ?? ProviderAuthManager.jwtEmail(from: str(json["id_token"]))
            ?? (str(json["refresh_token"]) != nil ? "Gemini Login" : nil)
    }

    private static func antigravityEmailFromJSON(_ json: [String: Any]) -> String? {
        func strictOptionalString(_ key: String) -> (valid: Bool, value: String?) {
            guard let raw = json[key], !(raw is NSNull) else { return (true, nil) }
            guard let text = raw as? String else { return (false, nil) }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, trimmed.isEmpty ? nil : trimmed)
        }
        func strictOptionalBool(_ key: String) -> (valid: Bool, value: Bool?) {
            guard let raw = json[key], !(raw is NSNull) else { return (true, nil) }
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return (false, nil)
            }
            return (true, number.boolValue)
        }

        let typeField = strictOptionalString("type")
        let authModeField = strictOptionalString("auth_mode")
        let localOnlyField = strictOptionalBool("local_only")
        let emailField = strictOptionalString("email")
        let accessSnake = strictOptionalString("access_token")
        let accessCamel = strictOptionalString("accessToken")
        let refreshSnake = strictOptionalString("refresh_token")
        let refreshCamel = strictOptionalString("refreshToken")
        let projectSnake = strictOptionalString("project_id")
        let projectCamel = strictOptionalString("projectId")

        guard typeField.valid,
              authModeField.valid,
              localOnlyField.valid,
              emailField.valid,
              accessSnake.valid,
              accessCamel.valid,
              refreshSnake.valid,
              refreshCamel.valid,
              projectSnake.valid,
              projectCamel.valid else {
            return nil
        }

        let explicitType = typeField.value?.lowercased()
        if let explicitType, !["antigravity", "google-antigravity"].contains(explicitType) {
            return nil
        }
        let explicitAuthMode = authModeField.value
        if let explicitAuthMode, explicitAuthMode != "local_loopback_only" {
            return nil
        }
        if localOnlyField.value == false && explicitAuthMode == "local_loopback_only" {
            return nil
        }
        guard let explicitEmail = emailField.value else {
            return nil
        }

        let isValidTokenlessEnvelope = (localOnlyField.value != false)
            && (localOnlyField.value == true || explicitAuthMode == "local_loopback_only")
        let isTypedAntigravity = explicitType == "antigravity" || explicitType == "google-antigravity"
        let hasLegacyToken = accessSnake.value != nil
            || accessCamel.value != nil
            || refreshSnake.value != nil
            || refreshCamel.value != nil
        guard isValidTokenlessEnvelope || (isTypedAntigravity && hasLegacyToken) else {
            return nil
        }
        return explicitEmail
    }

    private static func droidEmailFromJSON(_ json: [String: Any]) -> String? {
        let token = str(json["accessToken"]) ?? str(json["access_token"])
        return ProviderAuthManager.jwtEmail(from: token)
            ?? str(json["email"])
            ?? (token != nil || str(json["refreshToken"]) != nil ? "Droid Login" : nil)
    }

    private static func genericEmailFromJSON(_ json: [String: Any]) -> String? {
        str(json["email"])
            ?? str(json["accountEmail"])
            ?? ProviderAuthManager.jwtEmail(from: str(json["id_token"]))
            ?? ProviderAuthManager.jwtEmail(from: str(json["access_token"]))
    }

    private static func isKnownAuthFileName(_ name: String, for providerId: String) -> Bool {
        let lower = name.lowercased()
        switch providerId {
        case "codex": return lower == "auth.json"
        case "droid": return lower.hasPrefix("auth") && (lower.hasSuffix(".json") || lower.contains(".v2."))
        default: return lower.hasSuffix(".json")
        }
    }

    private static func str(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
