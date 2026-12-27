import UIKit
import UniformTypeIdentifiers
import Social

/// BTmus Share Extension (item 11, 4.3.0) — receives audio files and
/// videos shared from outside BTmus (Files, Photos, Voice Memos, Mail,
/// Telegram, …) and copies them into the App Group container
/// (`group.com.ahmed.btmu`/share_inbox) for the main app to import.
///
/// The extension never touches the library itself: the app owns import
/// on next foreground (audio → Library with magic-bytes validation,
/// SHA-256 dedup and metadata; video → Videos with its own dedup).
/// Inbox files are named `btmus-share-<UUID>__<original name>` so the
/// app can recover the original filename exactly (the pre-4.3
/// `<UUID>-<name>` form also contained hyphens inside the UUID, which
/// corrupted the recovered title).
///
/// Copying is all-or-nothing and atomic per file: each file lands as
/// `.partial-<UUID>__<name>` first and is renamed into place only when
/// the copy finished. If anything fails, every file copied by this
/// share is removed again and the request is cancelled with the real
/// error — the main app never sees a partial or half-shared batch.
class ShareViewController: SLComposeServiceViewController {
  static let appGroup = "group.com.ahmed.btmu"
  static let inboxFolder = "share_inbox"

  /// Matches the activation rule's attachment cap in Info.plist.
  private let maxFiles = 10
  /// Per-file safety cap. A larger file is refused with its real size
  /// in the message, never silently truncated or skipped.
  private let maxBytes: Int64 = 2 * 1024 * 1024 * 1024 // 2 GB

  /// Extensions the main app can actually import. Audio goes through
  /// AudioValidator (mp3/m4a/aac/flac/wav/ogg magic; opus arrives in an
  /// Ogg container), video through VideoRepository (mp4/mov/m4v on
  /// iOS). Anything else is refused here with a real message instead
  /// of rotting in the inbox forever.
  private static let audioExtensions: Set<String> = [
    "mp3", "m4a", "wav", "flac", "ogg", "opus", "aac",
  ]
  private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

  /// Generic supertypes that must never win over a concrete file type:
  /// loading `public.data`/`public.content` loses the real extension.
  private static let genericTypeIdentifiers: Set<String> = [
    "public.audio", "public.movie", "public.audiovisual-content",
    "public.data", "public.content", "public.item",
    "public.composite-content",
  ]

  override func isContentValid() -> Bool { true }

  override func didSelectPost() {
    let providers = (extensionContext?.inputItems as? [NSExtensionItem])?
      .flatMap { $0.attachments ?? [] } ?? []
    // Only audio/video attachments are ours; a share that also carries
    // e.g. a text attachment still imports its media.
    let media: [(provider: NSItemProvider, type: UTType)] =
      providers.compactMap { provider in
        Self.mediaType(for: provider).map { (provider, $0) }
      }
    guard !media.isEmpty else {
      finish(error: "Nothing to share: no audio file or video was attached.")
      return
    }
    guard media.count <= maxFiles else {
      finish(error: "Share at most \(maxFiles) files at a time "
        + "(\(media.count) were attached). Nothing was imported.")
      return
    }
    guard let container = FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: ShareViewController.appGroup)
    else {
      finish(error: "BTmus could not open its shared inbox "
        + "(App Group container unavailable). Nothing was imported.")
      return
    }
    let inbox = container.appendingPathComponent(
      ShareViewController.inboxFolder, isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: inbox, withIntermediateDirectories: true)
    } catch {
      finish(error: "Could not prepare the BTmus inbox: "
        + error.localizedDescription)
      return
    }

    // Load every file concurrently; finish exactly once, when all of
    // them have settled. No blocking wait on any queue (the old code
    // called group.wait() inside the loop, serialising the loads and
    // risking a hang on the main queue).
    let group = DispatchGroup()
    let lock = NSLock()
    var copied: [URL] = []
    var failures: [String] = []

    for (provider, type) in media {
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: type.identifier) {
        [weak self] url, error in
        defer { group.leave() }
        guard let self else { return }
        func fail(_ message: String) {
          lock.lock(); failures.append(message); lock.unlock()
        }
        if let error {
          fail(error.localizedDescription)
          return
        }
        guard let url else {
          fail("A shared file could not be read.")
          return
        }
        do {
          let dest = try self.copyIntoInbox(
            source: url,
            suggestedName: provider.suggestedName,
            type: type,
            inbox: inbox)
          lock.lock(); copied.append(dest); lock.unlock()
        } catch {
          fail(error.localizedDescription)
        }
      }
    }

    group.notify(queue: .main) { [weak self] in
      guard let self else { return }
      if failures.isEmpty && copied.count == media.count {
        self.finish(error: nil)
        return
      }
      // All-or-nothing: remove this batch again so a cancelled share
      // cannot half-import on the next app launch.
      for dest in copied {
        try? FileManager.default.removeItem(at: dest)
      }
      let detail = failures.first ?? "The share did not complete."
      self.finish(error: "\(detail) Nothing was imported.")
    }
  }

  /// Copies one loaded file into the inbox atomically and returns its
  /// final URL. Throws an NSError whose localizedDescription is the
  /// real, user-readable reason (unsupported type, empty, too large,
  /// or the underlying copy error).
  private func copyIntoInbox(
    source: URL,
    suggestedName: String?,
    type: UTType,
    inbox: URL
  ) throws -> URL {
    let rawName = Self.originalName(
      source: source, suggestedName: suggestedName, type: type)
    let ext = (rawName as NSString).pathExtension.lowercased()
    guard Self.audioExtensions.contains(ext)
      || Self.videoExtensions.contains(ext)
    else {
      throw Self.shareError(
        "\"\(rawName)\" is not an audio file or video BTmus can import "
          + "(audio: mp3, m4a, wav, flac, ogg, opus, aac; "
          + "video: mov, mp4, m4v).")
    }

    let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
      .map(Int64.init)
      ?? ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size]
        as? NSNumber)?.int64Value
      ?? -1
    if size == 0 {
      throw Self.shareError("\"\(rawName)\" is empty.")
    }
    if size > maxBytes {
      throw Self.shareError(
        "\"\(rawName)\" is \(Self.humanBytes(size)); BTmus accepts "
          + "shared files up to \(Self.humanBytes(maxBytes)).")
    }

    let safeName = Self.sanitizedFileName(rawName)
    let token = UUID().uuidString
    let partial = inbox.appendingPathComponent(
      ".partial-\(token)__\(safeName)")
    let dest = inbox.appendingPathComponent(
      "btmus-share-\(token)__\(safeName)")
    do {
      try FileManager.default.copyItem(at: source, to: partial)
      // Same-volume rename: the main app only ever sees whole files.
      try FileManager.default.moveItem(at: partial, to: dest)
    } catch {
      try? FileManager.default.removeItem(at: partial)
      try? FileManager.default.removeItem(at: dest)
      throw Self.shareError(
        "Could not copy \"\(rawName)\" into BTmus: "
          + error.localizedDescription)
    }
    return dest
  }

  /// Best media type for this provider, or nil when it carries no
  /// audio/video. Concrete types (public.mp3, com.apple.quicktime-movie,
  /// …) beat the generic supertypes, and a type whose preferred
  /// extension BTmus can import beats one it cannot.
  private static func mediaType(for provider: NSItemProvider) -> UTType? {
    var best: UTType?
    var bestScore = -1
    for identifier in provider.registeredTypeIdentifiers {
      guard let ut = UTType(identifier),
        ut.conforms(to: .audio) || ut.conforms(to: .movie)
          || ut.conforms(to: .audiovisualContent)
      else { continue }
      var score = 0
      if !genericTypeIdentifiers.contains(identifier) { score += 2 }
      if let ext = ut.preferredFilenameExtension?.lowercased(),
        audioExtensions.contains(ext) || videoExtensions.contains(ext)
      {
        score += 1
      }
      if score > bestScore {
        best = ut
        bestScore = score
      }
    }
    return best
  }

  /// The name the file should keep in the library. The loaded file's
  /// own name wins when it has a usable extension; otherwise the
  /// provider's suggested name, otherwise a name built from the type.
  private static func originalName(
    source: URL, suggestedName: String?, type: UTType
  ) -> String {
    let sourceName = source.lastPathComponent
    if !(sourceName as NSString).pathExtension.isEmpty,
      sourceName != "." && sourceName != ".."
    {
      return sourceName
    }
    if let suggestedName, !suggestedName.isEmpty {
      if !(suggestedName as NSString).pathExtension.isEmpty {
        return suggestedName
      }
      if let ext = type.preferredFilenameExtension {
        return "\(suggestedName).\(ext)"
      }
      return suggestedName
    }
    let stem = type.conforms(to: .movie)
      || type.conforms(to: .audiovisualContent)
      ? "shared-video" : "shared-audio"
    if let ext = type.preferredFilenameExtension {
      return "\(stem).\(ext)"
    }
    return stem
  }

  /// Filesystem-safe form of the original name: no path separators or
  /// control characters, no leading dots (never a hidden file), length
  /// capped while preserving the extension. Collisions between two
  /// shares of the same name are impossible — the UUID token in the
  /// inbox name differs; dedup of identical content is the app's
  /// SHA-256 job at import.
  private static func sanitizedFileName(_ rawName: String) -> String {
    var name = (rawName as NSString).lastPathComponent
    name = name.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
      .joined(separator: "_")
    name = name.components(separatedBy: .controlCharacters)
      .joined(separator: "_")
    while name.hasPrefix(".") { name.removeFirst() }
    name = name.trimmingCharacters(in: .whitespaces)
    if name.isEmpty { name = "shared-file" }
    let ext = (name as NSString).pathExtension
    let stem = (name as NSString).deletingPathExtension
    let maxStem = 120
    let cappedStem = stem.count > maxStem
      ? String(stem.prefix(maxStem)).trimmingCharacters(in: .whitespaces)
      : stem
    return ext.isEmpty ? cappedStem : "\(cappedStem).\(ext.lowercased())"
  }

  private static func humanBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
  }

  private static func shareError(_ message: String) -> NSError {
    NSError(
      domain: "com.ahmed.btmu.share", code: 1,
      userInfo: [NSLocalizedDescriptionKey: message])
  }

  private func finish(error: String?) {
    if let error {
      let alert = UIAlertController(
        title: "BTmus",
        message: error,
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
        self.extensionContext?.cancelRequest(
          withError: Self.shareError(error))
      })
      present(alert, animated: true)
    } else {
      extensionContext?.completeRequest(
        returningItems: [], completionHandler: nil)
    }
  }

  override func configurationItems() -> [Any]! { [] }
}
