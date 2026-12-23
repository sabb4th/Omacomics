import SwiftUI

/// Schermata "Informazioni", raggiunta dal pannello Tools.
struct AboutView: View {
    var body: some View {
        #if os(tvOS)
        // In-layout title (`.navigationTitle` overlays a fixed position on tvOS).
        TVPanel(title: "Informazioni") { EmptyView() } content: { form }
        #else
        form
            .navigationTitle("Informazioni")
        #endif
    }

    private var form: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.accentColor)
                    Text("OpenComics")
                        .font(.title2.bold())
                    Text(appVersion)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("Fork mantido por @sabb4th · baseado em Chunky")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            #if !os(tvOS)
            Section(header: Text("GitHub")) {
                if let forkURL = URL(string: "https://github.com/sabb4th/OpenComics") {
                    Link(destination: forkURL) {
                        Label("sabb4th/OpenComics (Fork)", systemImage: "arrow.triangle.branch")
                    }
                }
                if let upstreamURL = URL(string: "https://github.com/Scunio/Chunky") {
                    Link(destination: upstreamURL) {
                        Label("Scunio/Chunky (Projeto original)", systemImage: "link")
                    }
                }
            }
            #endif
            Section {
                NavigationLink("Licenze open source", destination: AcknowledgementsView())
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "Versione \(version) (\(build))"
    }
}

#Preview {
    AboutView()
}
