import SwiftUI

extension Notification.Name {
    static let pdfcraftOpenURL = Notification.Name("PDFCraftOpenURL")
    static let pdfcraftAddFonts = Notification.Name("PDFCraftAddFonts")
}

@main
struct PDFCraftApp: App {
    init() {
        pdfcraft_ios_init_logging()
        FileAccess.shared.restore()
        SystemFonts.prepare(budget: 4.0)
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        pdfcraftLog("PDFCraft version \(ver) (build \(build))")
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                Color(red: 0.11, green: 0.11, blue: 0.12).ignoresSafeArea()
                PDFCraftHost()
                    .ignoresSafeArea(.keyboard, edges: .bottom)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .statusBarHidden(true)
            .onOpenURL { url in
                NotificationCenter.default.post(name: .pdfcraftOpenURL, object: url)
            }
        }
        .commands {
            CommandMenu("Fonts") {
                Button("Add Installed Fonts…") {
                    NotificationCenter.default.post(name: .pdfcraftAddFonts, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command, .option, .shift])
            }
        }
    }
}

struct PDFCraftHost: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PDFCraftViewController {
        PDFCraftViewController()
    }

    func updateUIViewController(_ vc: PDFCraftViewController, context: Context) {}
}
