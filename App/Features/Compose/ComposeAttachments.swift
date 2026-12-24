import Foundation
import PhotosUI
import Storage
import SwiftUI
import SyncEngine
import UniformTypeIdentifiers

extension ComposeViewModel {
    // MARK: - Attachments (Files & Photos)

    private var currentTotalAttachmentBytes: Int64 {
        attachments.reduce(into: Int64(0)) { total, item in
            total += item.byteCount
        }
    }

    func attachFiles(urls: [URL], environment: AppEnvironment) {
        guard isReady else { return }
        for url in urls {
            attach(
                filename: ComposeHelpers.sanitizeAttachmentFilename(
                    url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
                ),
                mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                environment: environment
            ) { try $0(url, false) }
        }
    }

    func attachPhotoItems(_ items: [PhotosPickerItem], environment: AppEnvironment) {
        guard isReady else { return }
        for (index, pickerItem) in items.enumerated() {
            let contentType = pickerItem.supportedContentTypes.first ?? .jpeg
            let ext = contentType.preferredFilenameExtension ?? "jpg"
            attach(
                filename: "Photo-\(Int(Date().timeIntervalSince1970))-\(index + 1).\(ext)",
                mimeType: contentType.preferredMIMEType ?? "image/jpeg",
                environment: environment
            ) { importFile in
                guard let photo = try await pickerItem.loadTransferable(type: PickedPhoto.self) else {
                    throw ComposeAttachmentError.unreadablePhoto
                }
                defer { try? FileManager.default.removeItem(at: photo.url) }
                return try importFile(photo.url, true)
            }
        }
    }

    /// Copies a file into the draft's own storage, off the main actor, and uploads it from there. The
    /// draft names it once the copy is there; closing waits for that.
    /// - Parameter load: Finds the file and passes it on, saying whether it may be moved.
    private func attach(
        filename: String,
        mimeType: String,
        environment: AppEnvironment,
        load: @escaping @Sendable (_ importFile: @Sendable (URL, Bool) throws -> Int64) async throws -> Int64
    ) {
        let id = UUID()
        let file = id.uuidString
        attachments.append(ComposeAttachmentItem(
            id: id, filename: filename, mimeType: mimeType, byteCount: 0, state: .uploading(progress: 0.1)
        ))
        let store = environment.database.draftAttachments
        hold(file, in: store)

        // Before copying it in vain. What counts is checked below, when its size is certain.
        let checkSize = sizeCheck()
        copiesUnderWay.insert(id)
        Task { @MainActor in
            let result: Result<Int64, any Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try await load { url, isTemporary in
                        let isAccessed = url.startAccessingSecurityScopedResource()
                        defer {
                            if isAccessed { url.stopAccessingSecurityScopedResource() }
                        }
                        try checkSize(Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0))
                        return try store.add(url, as: file, moving: isTemporary)
                    })
                } catch {
                    return .failure(error)
                }
            }.value
            copiesUnderWay.remove(id)
            defer { copiesChanged() }

            // Unless it was removed meanwhile, or the message closed without it.
            guard !isClosed, attachments.contains(where: { $0.id == id }) else {
                attachmentHold?.release(file)
                return
            }
            do {
                let size = try result.get()
                try sizeCheck()(size)
                updateAttachment(id: id) {
                    $0.byteCount = size
                    $0.localFile = file
                }
                scheduleAutoSave(environment: environment)
                startUpload(itemId: id, environment: environment)
            } catch {
                attachmentHold?.release(file)
                let message = ComposeAttachmentError.message(for: error)
                updateAttachment(id: id) { $0.state = .failed(message: message) }
                validationError = message
            }
        }
    }

    /// Whether a file of a size may be added to what is attached now.
    private func sizeCheck() -> @Sendable (Int64) throws -> Void {
        let (maxSingle, maxTotal) = (maxSizeUploadBytes, maxSizeAttachmentsPerEmailBytes)
        let existing = currentTotalAttachmentBytes
        return { size in
            if maxSingle > 0 && size > maxSingle {
                throw ComposeAttachmentError.fileTooLarge(limit: maxSingle)
            }
            if maxTotal > 0 && existing + size > maxTotal {
                throw ComposeAttachmentError.totalTooLarge(limit: maxTotal)
            }
        }
    }

    private func hold(_ file: String, in store: DraftAttachmentStore) {
        let hold = attachmentHold ?? store.makeHold()
        attachmentHold = hold
        hold.add(file)
    }

    func retryAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        if item.localFile != nil {
            startUpload(itemId: item.id, environment: environment)
        } else if case .failed(let message) = item.state {
            // Nothing to retry with: say why again.
            validationError = message
        }
    }

    func removeAttachment(_ item: ComposeAttachmentItem, environment: AppEnvironment) {
        guard !isClosed else { return }
        attachments.removeAll { $0.id == item.id }
        copiesChanged()
        // The file is kept until this closes, as a snapshot on its way may still name it.
        if let file = item.localFile, let engine = environment.syncEngine {
            Task { await engine.draftSync.cancelUpload(of: file) }
        }
        scheduleAutoSave(environment: environment)
    }

    /// Carries on with what a reopened draft had not finished uploading.
    func resumeUploads(environment: AppEnvironment) {
        for item in attachments {
            guard let file = item.localFile, let value = item.asEmailAttachmentValue else { continue }
            hold(file, in: environment.database.draftAttachments)
            if value.awaitsRetry {
                updateAttachment(id: item.id) {
                    $0.state = .failed(message: ComposeAttachmentError.droppedByServer.message)
                }
            } else if !value.isUploaded {
                startUpload(itemId: item.id, environment: environment)
            }
        }
    }

    func startUpload(itemId: UUID, environment: AppEnvironment) {
        guard !isClosed, let item = attachments.first(where: { $0.id == itemId }), let value = item.asEmailAttachmentValue
        else { return }
        guard let engine = environment.syncEngine else {
            updateAttachment(id: itemId) { $0.state = .failed(message: "Not connected") }
            return
        }
        updateAttachment(id: itemId) { $0.state = .uploading(progress: 0.55) }

        // The engine finishes the upload, and updates the stored draft, whether or not this is still open.
        Task { @MainActor [weak self] in
            do {
                let uploaded = try await engine.draftSync.uploadAttachment(value)
                guard let self, !self.isClosed else { return }
                self.updateAttachment(id: itemId) { $0.state = .uploaded(blobId: uploaded.blobId) }
            } catch {
                guard let self, !self.isClosed, self.attachments.contains(where: { $0.id == itemId }) else { return }
                var message = ComposeAttachmentError.message(for: error)
                if case SyncEngineError.attachedFileMissing = error {
                    message = ComposeAttachmentError.fileMissing(item.filename).message
                    self.validationError = message
                }
                self.updateAttachment(id: itemId) { $0.state = .failed(message: message) }
            }
        }
    }

    private func updateAttachment(id: UUID, mutate: (inout ComposeAttachmentItem) -> Void) {
        guard let idx = attachments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&attachments[idx])
    }
}
