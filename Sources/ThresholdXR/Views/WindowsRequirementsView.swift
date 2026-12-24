import AppKit
import SwiftUI
import ThresholdCore

struct WindowsRequirementsView: View {
    static let panelSize = CGSize(width: 540, height: 480)

    @Environment(\.dismiss) private var dismiss
    let context: DiscoveryContext
    @State private var requirements: WindowsSetupRequirements?
    @State private var checking = false

    private var rosettaStatus: String {
        guard let requirements else { return "Checking…" }
        return requirements.rosettaReceiptFound.map { $0 ? "Detected" : "Installation needed" }
            ?? "Could not check"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Set Up Windows XR").font(.title2.bold())
            Text("Windows games in Steam run through NotProton and CrossOver. CrossOver is a paid app with a free trial.")
                .foregroundStyle(.secondary)
            Form {
                Section("Requirements") {
                    LabeledContent("CrossOver", value: requirements.map { $0.crossOverFound ? "Detected" : "Install separately" } ?? "Checking…")
                    Link("Get CrossOver", destination: URL(string: "https://www.codeweavers.com/store/")!)
                    LabeledContent("Rosetta", value: rosettaStatus)
                    Link("Apple’s Rosetta installation instructions", destination: URL(string: "https://support.apple.com/en-us/102527")!)
                    LabeledContent("Apple command line tools", value: requirements.map { $0.developerToolsFound ? "Detected" : "Installation needed" } ?? "Checking…")
                    if requirements?.developerToolsFound == false {
                        Button("Install Apple’s Tools…") { Task { await DeveloperTools.requestInstall() } }
                    }
                    LabeledContent("NotProton", value: requirements.map { $0.notProtonConfigured ? "Ready" : "Install it and follow its setup" } ?? "Checking…")
                    Link("Get NotProton", destination: URL(string: "https://github.com/NotProtonNot/NotProton/releases")!)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Check Again") { Task { await check() } }.disabled(checking)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .background(.background)
        .task { await check() }
    }

    private func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let crossOver = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.codeweavers.CrossOver")
        requirements = await WindowsSetupRequirements.check(context: context, registeredCrossOver: crossOver)
    }
}
