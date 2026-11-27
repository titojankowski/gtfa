import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var fetcher = ArticleFetcher()
    @State private var doiInput = ""
    @State private var downloadPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    @State private var showSuccess = false
    /// The PDF the last fetch wrote. Drives the "Open PDF" button; cleared
    /// when a new fetch starts so a stale button can't open the wrong paper.
    @State private var savedFileURL: URL?
    @State private var showFolderPicker = false
    @State private var greyZone = false
    @AppStorage("includeComments") private var includeComments = false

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
                TextField("Enter DOI, article URL, or archive link", text: $doiInput)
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

                // Grey-zone opt-in. Off every launch by design — it is not
                // persisted, so reaching for Sci-Hub stays a deliberate act
                // rather than a setting someone flipped once and forgot.
                Toggle(isOn: $greyZone) {
                    Text("Also try Sci-Hub if nothing legal is found")
                        .font(.system(size: 11))
                        .foregroundStyle(.gray)
                }
                .toggleStyle(.checkbox)
                .frame(width: 350, alignment: .leading)
                .padding(.top, 12)
                .disabled(fetcher.isLoading)

                // Remembered between launches: unlike Sci-Hub there is
                // nothing to opt into deliberately, it only adds pages.
                Toggle(isOn: $includeComments) {
                    Text("Add reader comments (NYT, Guardian, Fox, HN and more)")
                        .font(.system(size: 11))
                        .foregroundStyle(.gray)
                }
                .toggleStyle(.checkbox)
                .frame(width: 350, alignment: .leading)
                .padding(.top, 4)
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

                // Success row: checkmark plus a one-click way to the PDF.
                // Sharing the row keeps everything inside the fixed 550pt
                // window; a separate button row would push the footer off.
                if showSuccess, let savedFileURL {
                    HStack(spacing: 14) {
                        Text("\u{2713}")
                            .font(.system(size: 34))
                            .foregroundStyle(Color(red: 0.17, green: 0.79, blue: 0.52))

                        Button {
                            NSWorkspace.shared.open(savedFileURL)
                        } label: {
                            Label("Open PDF", systemImage: "doc.richtext")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: 38)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color(red: 0.17, green: 0.79, blue: 0.52))
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Open \(savedFileURL.lastPathComponent) in your default PDF viewer")

                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([savedFileURL])
                        }
                        .font(.system(size: 12))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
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

                Spacer()

                // Build stamp: the only way to tell at a glance that you are
                // looking at an old copy of the app rather than a broken fetch.
                Text("build \(Self.buildStamp)")
                    .font(.system(size: 11))
                    .foregroundStyle(.gray.opacity(0.7))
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

    /// `CFBundleVersion`, which build_app.sh stamps with the build date.
    static var buildStamp: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "dev"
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
        savedFileURL = nil

        Task {
            fetcher.greyZone = greyZone
            fetcher.commentsLimit = includeComments ? 100 : 0
            // The app has a screen: archive.today's CAPTCHA is shown to solve.
            fetcher.interactive = true
            let result = await fetcher.fetchPDF(doi: doi)
            if let (data, filename) = result {
                do {
                    let safeName = sanitizeFilename(filename)
                    let fullPath = downloadPath.appendingPathComponent(safeName)
                    try data.write(to: fullPath)
                    fetcher.status = "Saved: \(safeName)"
                    savedFileURL = fullPath
                    withAnimation { showSuccess = true }
                } catch {
                    fetcher.status = "Save failed: \(error.localizedDescription)"
                }
            } else if let reason = fetcher.notFoundReason {
                // A wall we can name beats a shrug: this tells the user the
                // paper exists, why the app can't take it, and where to click.
                fetcher.status = reason
            } else if fetcher.greyZoneWouldHelp {
                // Distinguish "no copy exists" from "no free copy exists".
                fetcher.status = "No openly licensed copy found. Tick the Sci-Hub box to look further."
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
