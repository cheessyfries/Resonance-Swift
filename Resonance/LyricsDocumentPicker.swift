import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Result handed back by `LyricsDocumentPicker` after a lyric file is picked.
struct PickedLyricsFile {
    let url: URL
    let text: String?
    let errorMessage: String?
}

/// File-only document picker for lyric files (.ttml, .lrc, .xml, .txt).
/// `.ttml` is XML and `.lrc` is plain text, so `[.xml, .plainText, .text]` covers every
/// lyric file. Folders, `.item` and `.data` are never allowed.
/// `asCopy: true` copies the picked file to a readable temporary URL, so security-scoped
/// access never fails when the file is read.
struct LyricsDocumentPicker: UIViewControllerRepresentable {
    var onPick: (PickedLyricsFile) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.xml, .plainText, .text],
            asCopy: true
        )
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (PickedLyricsFile) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (PickedLyricsFile) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard let decoded = LyricsImportContent.decodeText(data) else {
                    onPick(PickedLyricsFile(
                        url: url,
                        text: nil,
                        errorMessage: "Could not read lyrics from \(url.lastPathComponent)."
                    ))
                    return
                }
                onPick(PickedLyricsFile(url: url, text: decoded, errorMessage: nil))
            } catch {
                onPick(PickedLyricsFile(
                    url: url,
                    text: nil,
                    errorMessage: "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                ))
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
