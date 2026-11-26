import UIKit
import UniformTypeIdentifiers
import PhotosUI

/// Writes a diagnostic line to Documents/PDFCraft-log.txt (visible in Files -> On My iPad/iPhone -> PDFCraft).
func pdfcraftLog(_ message: String) {
    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
    let url = docs.appendingPathComponent("PDFCraft-log.txt")
    let line = "[swift] \(message)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
        try? handle.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

final class PDFCraftViewController:
    UIViewController,
    UIDocumentPickerDelegate,
    PHPickerViewControllerDelegate,
    UIFontPickerViewControllerDelegate
{
    private let metal = MetalView()
    private let notifyHaptic = UINotificationFeedbackGenerator()

    private enum PickerMode { case open, save }
    private var mode: PickerMode = .open
    private var openAsCopy = true
    private var saveStagingURL: URL?

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)

        metal.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(metal)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            metal.topAnchor.constraint(equalTo: guide.topAnchor),
            metal.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            metal.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            metal.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
        ])

        metal.onOpenDialog = { [weak self] multiple, allowImages in
            self?.presentOpenChooser(multiple: multiple, allowImages: allowImages)
        }
        metal.onSaveDialog = { [weak self] name, data, _ in
            self?.presentSaveOrShareChooser(name: name, data: data)
        }
        metal.onOpenURL = { urlString in
            guard let url = URL(string: urlString),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme) else { return }
            UIApplication.shared.open(url)
        }
        metal.onCopyText = { text in
            UIPasteboard.general.string = text
        }
        metal.onPrintPDF = { [weak self] data in
            self?.presentAirPrint(data: data)
        }

        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.metal.saveState()
            self?.metal.setFocused(false)
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.metal.setFocused(true)
        }
        nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            pdfcraftLog("didReceiveMemoryWarningNotification")
            self?.metal.didReceiveMemoryWarning()
        }
        nc.addObserver(forName: .pdfcraftOpenURL, object: nil, queue: .main) { [weak self] note in
            guard let url = note.object as? URL else { return }
            self?.openExternalURL(url)
        }
        nc.addObserver(forName: .pdfcraftAddFonts, object: nil, queue: .main) { [weak self] _ in
            self?.presentFontPicker()
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        metal.didReceiveMemoryWarning()
    }

    // MARK: Popover & Haptics Helpers

    private func centerPopover(_ vc: UIViewController) {
        if let pop = vc.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
    }

    // MARK: Open / Import (Files & Photos)

    private func presentOpenChooser(multiple: Bool, allowImages: Bool) {
        guard presentedViewController == nil else {
            metal.deliverDialogEnd(ok: false)
            return
        }
        if !allowImages {
            presentFilesOpen(multiple: multiple, allowImages: false)
            return
        }
        let sheet = UIAlertController(title: "Import from", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Photos", style: .default) { [weak self] _ in
            self?.presentPhotosPicker(multiple: multiple)
        })
        sheet.addAction(UIAlertAction(title: "Files", style: .default) { [weak self] _ in
            self?.presentFilesOpen(multiple: multiple, allowImages: true)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.metal.suspendFocus = false
            self?.metal.deliverDialogEnd(ok: false)
        })
        centerPopover(sheet)
        metal.suspendFocus = true
        present(sheet, animated: true)
    }

    private func presentFilesOpen(multiple: Bool, allowImages: Bool) {
        mode = .open
        // Single PDF/file opens in place via security-scoped bookmark; multi-file/image copies cleanly.
        openAsCopy = multiple || allowImages
        let types: [UTType] = allowImages ? [.image, .pdf, .item] : [.pdf, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: openAsCopy)
        picker.allowsMultipleSelection = multiple
        picker.delegate = self
        metal.suspendFocus = true
        present(picker, animated: true)
    }

    private func presentPhotosPicker(multiple: Bool) {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = multiple ? 0 : 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        metal.suspendFocus = true
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        metal.suspendFocus = false
        if results.isEmpty {
            metal.deliverDialogEnd(ok: false)
            return
        }
        var found: [(Int, String, Data)] = []
        let lock = NSLock()
        let group = DispatchGroup()
        let keep = ["jpg", "jpeg", "png", "tif", "tiff", "webp", "gif", "bmp"]
        for (i, result) in results.enumerated() {
            let provider = result.itemProvider
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                defer { group.leave() }
                guard let data else {
                    pdfcraftLog("photo \(i + 1) read failed: \(error?.localizedDescription ?? "unknown")")
                    return
                }
                let type = provider.registeredTypeIdentifiers.first.flatMap { UTType($0) }
                var ext = type?.preferredFilenameExtension?.lowercased() ?? "jpg"
                var out = data
                if !keep.contains(ext), let image = UIImage(data: data), let png = image.pngData() {
                    out = png
                    ext = "png"
                }
                let base = provider.suggestedName ?? "Photo \(i + 1)"
                lock.lock()
                found.append((i, "\(base).\(ext)", out))
                lock.unlock()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            let files = found.sorted { $0.0 < $1.0 }
            for (_, name, data) in files {
                self.metal.deliverDialogFile(name: name, data: data)
            }
            self.metal.deliverDialogEnd(ok: !files.isEmpty)
        }
    }

    // MARK: Save, Share Sheet & Photos Export

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "gif", "webp", "bmp"]

    private func stageExportFile(name: String, data: Data) -> URL? {
        let safeName = (name as NSString).lastPathComponent
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdfcraft-share", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(safeName.isEmpty ? "Document.pdf" : safeName)
        do {
            try data.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            pdfcraftLog("save staging write failed: \(error.localizedDescription)")
            notifyHaptic.notificationOccurred(.error)
            showAlertLater(title: "Save Failed", message: error.localizedDescription)
            return nil
        }
    }

    private func presentSaveOrShareChooser(name: String, data: Data) {
        guard presentedViewController == nil else {
            showAlertLater(title: "Save Unavailable", message: "Close the current sheet before saving.")
            return
        }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        let isImage = PDFCraftViewController.imageExtensions.contains(ext)
        let sheet = UIAlertController(title: "Export “\((name as NSString).lastPathComponent)”", message: nil, preferredStyle: .actionSheet)
        if isImage {
            sheet.addAction(UIAlertAction(title: "Save to Photos", style: .default) { [weak self] _ in
                self?.saveImageToPhotos(name: name, data: data)
            })
        }
        sheet.addAction(UIAlertAction(title: "Save to Files", style: .default) { [weak self] _ in
            self?.presentFilesSave(name: name, data: data)
        })
        sheet.addAction(UIAlertAction(title: "Share…", style: .default) { [weak self] _ in
            self?.presentShareSheet(name: name, data: data)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.metal.suspendFocus = false
        })
        centerPopover(sheet)
        metal.suspendFocus = true
        present(sheet, animated: true)
    }

    private func saveImageToPhotos(name: String, data: Data) {
        metal.suspendFocus = false
        PhotosExport.shared.saveImageData(data, fileName: name) { [weak self] ok, err in
            guard let self else { return }
            if ok {
                self.notifyHaptic.notificationOccurred(.success)
                self.showAlertLater(title: "Saved to Photos", message: "Added to your Photos library.")
            } else {
                self.notifyHaptic.notificationOccurred(.error)
                self.showAlertLater(title: "Couldn't Save to Photos", message: err ?? "Check Photos permission in Settings.")
            }
        }
    }

    private func presentFilesSave(name: String, data: Data) {
        guard let tempURL = stageExportFile(name: name, data: data) else {
            metal.suspendFocus = false
            return
        }
        mode = .save
        saveStagingURL = tempURL
        let picker = UIDocumentPickerViewController(forExporting: [tempURL], asCopy: true)
        picker.delegate = self
        metal.suspendFocus = true
        present(picker, animated: true)
    }

    private func presentShareSheet(name: String, data: Data) {
        guard let tempURL = stageExportFile(name: name, data: data) else {
            metal.suspendFocus = false
            return
        }
        saveStagingURL = tempURL
        let activity = UIActivityViewController(activityItems: [tempURL], applicationActivities: nil)
        activity.completionWithItemsHandler = { [weak self] _, completed, _, _ in
            self?.metal.suspendFocus = false
            self?.cleanupSaveStaging()
            if completed {
                self?.notifyHaptic.notificationOccurred(.success)
            }
        }
        centerPopover(activity)
        metal.suspendFocus = true
        present(activity, animated: true)
    }

    // MARK: AirPrint

    private func presentAirPrint(data: Data) {
        guard UIPrintInteractionController.canPrint(data) else {
            notifyHaptic.notificationOccurred(.error)
            showAlertLater(title: "AirPrint Unavailable", message: "This document cannot be formatted for AirPrint.")
            return
        }
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = "PDFCraft Document"
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.printingItem = data
        metal.suspendFocus = true
        controller.present(animated: true) { [weak self] _, completed, error in
            self?.metal.suspendFocus = false
            if let error {
                pdfcraftLog("AirPrint failed: \(error.localizedDescription)")
                self?.notifyHaptic.notificationOccurred(.error)
            } else if completed {
                self?.notifyHaptic.notificationOccurred(.success)
            }
        }
    }

    // MARK: Fonts (UIFontPickerViewController)

    private func presentFontPicker() {
        guard presentedViewController == nil else { return }
        var config = UIFontPickerViewController.Configuration()
        config.includeFaces = false
        let picker = UIFontPickerViewController(configuration: config)
        picker.delegate = self
        metal.suspendFocus = true
        present(picker, animated: true)
    }

    func fontPickerViewControllerDidPickFont(_ viewController: UIFontPickerViewController) {
        metal.suspendFocus = false
        guard let descriptor = viewController.selectedFontDescriptor else { return }
        let stored = SystemFonts.addPicked(descriptor)
        if presentedViewController != nil { dismiss(animated: true) }
        let family = (descriptor.object(forKey: .family) as? String) ?? "Font"
        if stored.isEmpty {
            notifyHaptic.notificationOccurred(.error)
            showAlertLater(title: "Couldn't Add Font", message: "iOS did not allow exporting “\(family)”. Protected fonts cannot be embedded.")
        } else {
            metal.rescanFonts()
            notifyHaptic.notificationOccurred(.success)
            showAlertLater(title: "Font Added", message: "Added \(stored.count) face(s) of “\(family)” to Documents/Fonts.")
        }
    }

    func fontPickerViewControllerDidCancel(_ viewController: UIFontPickerViewController) {
        metal.suspendFocus = false
    }

    // MARK: External Open & UIDocumentPickerDelegate

    private func openExternalURL(_ url: URL) {
        FileAccess.shared.remember(url)
        FileAccess.shared.prepareForReading(url)
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            metal.openExternalBytes(name: url.lastPathComponent, data: data)
        } catch {
            pdfcraftLog("openExternalURL failed: \(error.localizedDescription)")
            notifyHaptic.notificationOccurred(.error)
            showAlertLater(title: "Couldn't Open File", message: error.localizedDescription)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        metal.suspendFocus = false
        switch mode {
        case .open:
            var sentAny = false
            for url in urls {
                if !openAsCopy {
                    FileAccess.shared.remember(url)
                    FileAccess.shared.prepareForReading(url)
                    metal.deliverDialogPath(path: url.path)
                    sentAny = true
                } else {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    if let data = try? Data(contentsOf: url) {
                        metal.deliverDialogFile(name: url.lastPathComponent, data: data)
                        sentAny = true
                    }
                }
            }
            metal.deliverDialogEnd(ok: sentAny)
        case .save:
            if let url = urls.first {
                FileAccess.shared.remember(url)
                notifyHaptic.notificationOccurred(.success)
            }
            cleanupSaveStaging()
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        metal.suspendFocus = false
        if mode == .open {
            metal.deliverDialogEnd(ok: false)
        } else {
            cleanupSaveStaging()
        }
    }

    private func cleanupSaveStaging() {
        if let url = saveStagingURL {
            try? FileManager.default.removeItem(at: url)
            saveStagingURL = nil
        }
    }

    private func showAlertLater(title: String, message: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            self.present(alert, animated: true)
        }
    }
}
