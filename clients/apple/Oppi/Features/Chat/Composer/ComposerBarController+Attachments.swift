import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// Attaching media: the menu, the pickers, the canvas, and their delegates.
extension ComposerBarController {
    func attachmentMenu() -> UIMenu {
        ComposerAttachmentPickers.menu(
            identifierPrefix: "chat.attach",
            offersObjectScan: ObjectScan.isSupported,
            offers: host?.content.offers ?? [],
            onOffer: { [weak self] in self?.host?.content.onOffer?($0) },
            onSelect: { [weak self] item in
                switch item {
                case .photoLibrary: self?.presentPhotoLibrary()
                case .camera: self?.presentCamera()
                case .scanObject: self?.presentObjectScan()
                case .chooseFile: self?.presentFileImporter()
                case .canvas: self?.presentCanvas()
                }
            }
        )
    }

    private func presentPhotoLibrary() {
        present(ComposerAttachmentPickers.photoLibrary(delegate: self), animated: true)
    }

    private func presentCamera() {
        present(ComposerAttachmentPickers.camera(delegate: self), animated: true)
    }

    private func presentObjectScan() {
        let capturedGate = host?.content.mediaImportEpoch ?? 0
        let capturedLocal = localMediaImportEpoch
        ObjectScan.start(
            from: self,
            onScanned: { [weak self] scan in
                guard let self, let host = self.host else {
                    scan.folder.remove()
                    return
                }
                host.loadSelectedFiles(
                    .success([scan.modelURL]),
                    capturedGate: capturedGate,
                    capturedLocal: capturedLocal,
                    currentLocal: { [weak self] in self?.localMediaImportEpoch ?? 0 },
                    onFailure: { [weak self] message in
                        self?.presentAlert(title: "Couldn't Attach", message: message)
                    },
                    onImported: { [weak host] attached in
                        ComposerShared.finishObjectScanImport(
                            scan,
                            attached: attached,
                            getText: { host?.content.text ?? "" },
                            setText: { host?.setText($0) }
                        )
                    }
                )
                self.applyChrome()
            },
            onFailure: { [weak self] message in
                self?.presentAlert(title: "Couldn't Scan", message: message)
            }
        )
    }

    func presentCanvas() {
        let background = canvasBackgroundImage.map { PaperMarkupCanvasSession.Background.image($0) } ?? .blank
        let replacing = canvasReplacingAttachmentID
        // The host puts Cancel and Add to Chat on its navigation item, so the
        // bar's controller has to come with it. `.overFullScreen` keeps this
        // bar rendering while the canvas writes its attachment back. The canvas
        // dismisses itself; these closures only reset state, because a second
        // `dismiss` here would close this bar's own presenter once the canvas
        // is gone.
        let controller = PaperMarkupCanvasHostController.makeNavigationController(
            background: background,
            onAddToChat: { [weak self] attachment, recognizedText in
                guard let self else { return false }
                let accepted = self.host?.applyCanvas(
                    attachment: attachment,
                    recognizedText: recognizedText,
                    replacingAttachmentID: replacing
                ) ?? false
                if accepted {
                    self.canvasBackgroundImage = nil
                    self.canvasReplacingAttachmentID = nil
                    self.applyChrome()
                }
                return accepted
            },
            onCancel: { [weak self] in
                self?.canvasBackgroundImage = nil
                self?.canvasReplacingAttachmentID = nil
            }
        )
        controller.modalPresentationStyle = .overFullScreen
        present(controller, animated: true)
    }

    private func presentFileImporter() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }
        let capturedLocal = localMediaImportEpoch
        host?.importPhotoProviders(
            results.map(\.itemProvider),
            capturedGate: host?.content.mediaImportEpoch ?? 0,
            capturedLocal: capturedLocal,
            currentLocal: { [weak self] in self?.localMediaImportEpoch ?? 0 },
            onFailure: { [weak self] message in
                self?.presentAlert(title: "Couldn't Attach", message: message)
            }
        )
        applyChrome()
    }

    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        picker.dismiss(animated: true)
        if let image = info[.originalImage] as? UIImage {
            host?.addCapturedImage(
                image,
                capturedGate: host?.content.mediaImportEpoch ?? 0,
                capturedLocal: localMediaImportEpoch,
                currentLocal: { [weak self] in self?.localMediaImportEpoch ?? 0 }
            )
            applyChrome()
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let capturedLocal = localMediaImportEpoch
        host?.loadSelectedFiles(
            .success(urls),
            capturedGate: host?.content.mediaImportEpoch ?? 0,
            capturedLocal: capturedLocal,
            currentLocal: { [weak self] in self?.localMediaImportEpoch ?? 0 },
            onFailure: { [weak self] message in
                self?.presentAlert(title: "Couldn't Attach", message: message)
            },
            onImported: { _ in }
        )
        applyChrome()
    }
}
