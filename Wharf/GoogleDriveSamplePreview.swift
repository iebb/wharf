import PDFKit
import SwiftUI

struct GoogleDriveSamplePreview: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var document: PDFDocument?
    @State private var failed = false
    @State private var pdfProblem: GoogleDriveSample.PDFProblem?
    @State private var plan: TransferPlan?
    let location: LocationRef
    let directory: String
    let item: EngineItem

    private var file: GoogleDriveSample.Metadata? { model.googleDriveFile(location: location, directory: directory, path: item.path) }
    private var isDoc: Bool { file?.kind == .document }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                if isDoc {
                    Text("PDF Preview").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        .padding(.horizontal).padding(.vertical, 8)
                        .accessibilityIdentifier("google-drive-sample-pdf-format")
                }
                Group {
                    if file == nil {
                        ContentUnavailableView("Connection Unavailable", systemImage: "folder")
                    } else if let document {
                        PDFCanvas(document: document)
                            .accessibilityIdentifier(isDoc ? "google-drive-sample-pdf-preview" : "google-drive-sample-stored-pdf-preview")
                    } else if let text {
                        ScrollView {
                            Text(verbatim: text).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                        .accessibilityIdentifier("google-drive-sample-text-preview")
                    } else if failed {
                        ContentUnavailableView {
                            Label(isDoc ? GoogleDriveSample.pdfPreviewFailure : String(localized: "Couldn’t Open ‘\(item.name)’"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(pdfProblem?.message ?? DropboxSample.errorDetail).foregroundStyle(WharfColor.mutedForeground)
                        } actions: {
                            if pdfProblem == nil { Button("Try Again") { read() } }
                        }
                        .accessibilityIdentifier("google-drive-sample-preview-error")
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .navigationTitle(file == nil ? "" : item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if file != nil, pdfProblem == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button(isDoc ? "Export PDF…" : "Download…", systemImage: isDoc ? "arrow.down.doc" : "arrow.down.to.line") {
                                guard file != nil else { return }
                                plan = TransferPlan.googleDriveFile(item, source: location, directory: directory, pdf: isDoc)
                            }
                            .accessibilityIdentifier(isDoc ? "google-drive-sample-export" : "google-drive-sample-download")
                        } label: {
                            Label("More actions", systemImage: "ellipsis.circle")
                        }
                        .accessibilityIdentifier("google-drive-sample-preview-actions")
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $plan) { DestinationPicker(plan: $0) }
        }
        .task { if !Task.isCancelled { read() } }
    }

    @MainActor private func read() {
        guard let file else { return }
        do {
            let bytes = try model.readGoogleDriveFile(location: location, directory: directory, path: item.path, pdf: isDoc)
            if isDoc || file.mimeType == GoogleDriveSample.pdfMIMEType {
                guard let pdf = PDFDocument(data: bytes), pdf.pageCount > 0 else { throw GoogleDriveSample.unavailable() }
                document = pdf
            } else {
                guard let decoded = String(data: bytes, encoding: .utf8) else { throw GoogleDriveSample.unavailable() }
                text = decoded
            }
            failed = false
        } catch is CancellationError {
            return
        } catch {
            pdfProblem = error as? GoogleDriveSample.PDFProblem
            failed = true
        }
    }

    private struct PDFCanvas: UIViewRepresentable {
        let document: PDFDocument

        func makeUIView(context: Context) -> PDFView {
            let view = PDFView()
            view.autoScales = true
            view.document = document
            return view
        }

        func updateUIView(_ view: PDFView, context: Context) {
            if view.document !== document { view.document = document }
        }
    }
}
