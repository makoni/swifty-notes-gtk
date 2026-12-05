import Adwaita
import CAdwaita
import CGtkSource
import Foundation

/// The app's way to GtkSourceView's language definitions, with fixes for
/// definitions that GtkSourceView itself gets wrong.
///
/// The shell definition (`sh.lang`, used for `bash`, `sh`, `zsh` code
/// blocks) names one group twice, `HDB`, in the two alternatives that start
/// a quoted here-document (`<<'EOF'`, `<<"EOF"`). GtkSourceView 5.18 to 5.22
/// cannot look up a name used twice (fixed after 5.22.0, in commit
/// feb8c354): it logs `Invalid group: HDB`, the here-document never ends,
/// and nothing after it in the code block is highlighted any more. A copy of
/// the installed definition with the two alternatives in a branch reset
/// (`(?|…|…)`, which gives both the same group number) has one group of that
/// name, and works on every version.
///
/// The copy is written to the cache directory and put first in the default
/// manager's search path. GtkSourceView reads its search path only when it
/// first loads its languages, so every lookup goes through ``manager``.
@MainActor
enum SourceLanguages {
    /// The default language manager, with the fixed definitions first in
    /// its search path.
    static var manager: SourceLanguageManager {
        _ = fixesInstalled
        return .default
    }

    private static let fixesInstalled: Void = {
        guard let manager = gtk_source_language_manager_get_default() else { return }
        let directory = AppIdentity.applicationDirectory(in: URL(fileURLWithPath: String(cString: g_get_user_cache_dir())))
            .appendingPathComponent("language-specs", isDirectory: true)
        guard let original = installedDefinition(named: "sh.lang", searchPath: searchPath(of: manager)),
              let fixed = fixingShellHereDocuments(in: original)
        else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(fixed.utf8).write(to: directory.appendingPathComponent("sh.lang"), options: .atomic)
        } catch {
            return
        }
        gtk_source_language_manager_prepend_search_path(manager, directory.path)
    }()

    private static func searchPath(of manager: OpaquePointer) -> [String] {
        guard let paths = gtk_source_language_manager_get_search_path(manager) else { return [] }
        var result: [String] = []
        var index = 0
        while let path = paths[index] {
            result.append(String(cString: path))
            index += 1
        }
        return result
    }

    /// The definition GtkSourceView would load: the first file of that name
    /// along its search path, whose entries are directories or (since 5.4)
    /// `resource:///` URIs.
    private static func installedDefinition(named name: String, searchPath: [String]) -> String? {
        for entry in searchPath {
            let directory = entry.contains("://") ? g_file_new_for_uri(entry) : g_file_new_for_path(entry)
            guard let directory else { continue }
            defer { g_object_unref(UnsafeMutableRawPointer(directory)) }
            guard let file = g_file_get_child(directory, name) else { continue }
            defer { g_object_unref(UnsafeMutableRawPointer(file)) }
            var contents: UnsafeMutablePointer<CChar>?
            var length: gsize = 0
            guard g_file_load_contents(file, nil, &contents, &length, nil, nil) != 0, let contents else { continue }
            defer { g_free(contents) }
            return String(decoding: UnsafeRawBufferPointer(start: contents, count: Int(length)), as: UTF8.self)
        }
        return nil
    }

    /// `definition` with the two quoted here-document alternatives in a
    /// branch reset, or nil when it does not name `HDB` in both (a
    /// GtkSourceView that changed or already fixed the definition).
    nonisolated static func fixingShellHereDocuments(in definition: String) -> String? {
        let singleQuoted = "'(?P&lt;HDB&gt;[^']*)'"
        let doubleQuoted = "\"(?P&lt;HDB&gt;[^\"]*)\""
        guard let first = definition.range(of: singleQuoted),
              let second = definition.range(of: doubleQuoted, range: first.upperBound ..< definition.endIndex)
        else { return nil }
        // Only a comment, whitespace and the `|` may stand between them:
        // the two alternatives of one pattern.
        let between = definition[first.upperBound ..< second.lowerBound]
        let code = between.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "" }
            .joined()
            .filter { !$0.isWhitespace }
        guard code == "|", !definition[..<first.lowerBound].hasSuffix("(?|") else { return nil }
        return definition[..<first.lowerBound] + "(?|" + definition[first.lowerBound ..< second.upperBound] + ")"
            + definition[second.upperBound...]
    }
}
