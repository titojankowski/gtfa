import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var fetcher = ArticleFetcher()
    @State private var doiInput = ""
    @State private var downloadPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    @State private var showSuccess = false
    @State private var showFolderPicker = false

    var body: some View {
        VStack(spacing: 0) {
            // Main card
            VStack(spacing: 0) {
                // Title
                Text("GTFA")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(Color(red: 0.23, green: 0.56, blue: 0.82))
                    .padding(.top, 40)
                    .padding(.bottom, 5)

                Text("Get The F***ing Article")
                    .font(.system(size: 14))
                    .foregroundStyle(.gray)
                    .padding(.bottom, 30)

                // DOI input
                TextField("Enter DOI or article URL", text: $doiInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.gray.opacity(0.5), lineWidth: 2)
                    )
                    .frame(width: 350, height: 50)
                    .disabled(fetcher.isLoading)
                    .onSubmit { startFetch() }

                // Fetch button
                Button(action: startFetch) {
                    Text(fetcher.isLoading ? "Fetching..." : "Get Article")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 350, height: 50)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color(red: 0.23, green: 0.56, blue: 0.82))
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 20)
                .disabled(fetcher.isLoading)

                // Progress bar
                if fetcher.isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .frame(width: 350)
                        .padding(.top, 20)
                        .tint(Color(red: 0.23, green: 0.56, blue: 0.82))
                }

                // Status
                Text(fetcher.status)
                    .font(.system(size: 13))
                    .foregroundStyle(statusColor)
                    .padding(.top, fetcher.isLoading ? 10 : 30)
                    .padding(.bottom, 10)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(width: 350)

                // Success checkmark
                if showSuccess {
                    Text("\u{2713}")
                        .font(.system(size: 60))
                        .foregroundStyle(Color(red: 0.17, green: 0.79, blue: 0.52))
                        .padding(.bottom, 10)
                        .transition(.scale.combined(with: .opacity))
                }

                Spacer(minLength: 20)
            }
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color(nsColor: NSColor(red: 0.17, green: 0.17, blue: 0.17, alpha: 1.0)))
            )
            .padding(.horizontal, 40)
            .padding(.top, 40)

            // Footer - path selection
            HStack(spacing: 5) {
                Text("Saving to: \(downloadPath.lastPathComponent)")
                    .font(.system(size: 12))
                    .foregroundStyle(.gray)

                Button("Change") {
                    showFolderPicker = true
                }
                .font(.system(size: 11))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(20)
        }
        .frame(width: 600, height: 550)
        .background(Color(nsColor: NSColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0)))
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                downloadPath = url
            }
        }
    }

    private var statusColor: Color {
        if fetcher.status.contains("Saved:") || fetcher.status.contains("Found") || fetcher.status.contains("Downloading") {
            return Color(red: 0.17, green: 0.79, blue: 0.52)
        } else if fetcher.status.contains("failed") || fetcher.status.contains("Error") || fetcher.status.contains("not found") || fetcher.status.contains("Not Found") {
            return Color(red: 1.0, green: 0.33, blue: 0.33)
        }
        return .gray
    }

    private func startFetch() {
        let doi = doiInput.trimmingCharacters(in: .whitespaces)
        guard !doi.isEmpty else { return }
        showSuccess = false

        Task {
            let result = await fetcher.fetchPDF(doi: doi)
            if let (data, filename) = result {
                do {
                    let safeName = sanitizeFilename(filename)
                    let fullPath = downloadPath.appendingPathComponent(safeName)
                    try data.write(to: fullPath)
                    fetcher.status = "Saved: \(safeName)"
                    withAnimation { showSuccess = true }
                } catch {
                    fetcher.status = "Save failed: \(error.localizedDescription)"
                }
            } else if !fetcher.status.contains("Error") {
                fetcher.status = "Article not found."
            }
        }
    }

    private func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- "))
        var safe = String(name.unicodeScalars.filter { allowed.contains($0) })
        safe = safe.trimmingCharacters(in: .whitespaces)
        if !safe.hasSuffix(".pdf") { safe += ".pdf" }
        return safe
    }
}
