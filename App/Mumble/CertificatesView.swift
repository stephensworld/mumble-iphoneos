// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI
import UniformTypeIdentifiers

/// Client certificates: generate, import, export, delete and choose the
/// default certificate.
struct CertificatesView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.Key.defaultCertificate) private var defaultHash = AppSettings.Default.defaultCertificate

    @State private var identities: [StoredIdentity] = []
    @State private var errorMessage: String?
    @State private var isWorking = false

    @State private var showCreate = false
    @State private var showImporter = false
    @State private var importData: Data?
    @State private var importPassword = ""
    @State private var exportCandidate: StoredIdentity?
    @State private var exportPassword = ""
    @State private var exportDocument: PKCS12Document?
    @State private var showExporter = false
    @State private var deleteCandidate: StoredIdentity?

    var body: some View {
        List {
            Section {
                ForEach(identities) { identity in
                    NavigationLink {
                        CertificateDetailView(identity: identity)
                    } label: {
                        CertificateRow(identity: identity, isDefault: identity.id == defaultHash)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { deleteCandidate = identity } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button { beginExport(identity) } label: {
                            Label("Export", systemImage: "square.and.arrow.up")
                        }
                        .tint(.blue)
                    }
                    .swipeActions(edge: .leading) {
                        Button { toggleDefault(identity) } label: {
                            Label(identity.id == defaultHash ? String(localized: "No Default") : String(localized: "Default"),
                                  systemImage: "star")
                        }
                        .tint(.yellow)
                    }
                    .contextMenu {
                        Button { toggleDefault(identity) } label: {
                            Label(identity.id == defaultHash ? String(localized: "Remove as Default")
                                    : String(localized: "Use as Default"),
                                  systemImage: "star")
                        }
                        Button { beginExport(identity) } label: {
                            Label("Export (.p12)", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) { deleteCandidate = identity } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text("The default certificate (star) applies to all servers without their own selection. As with the desktop client, the server recognizes registered users by their certificate; without a backup, the registration is lost together with the certificate.")
            }

            Section {
                Button { showCreate = true } label: {
                    Label("Generate New Certificate", systemImage: "plus.circle")
                }
                Button { showImporter = true } label: {
                    Label("Import (.p12)", systemImage: "square.and.arrow.down")
                }
            }
        }
        .overlay {
            if isWorking { ProgressView().controlSize(.large) }
        }
        .navigationTitle("Certificates")
        .task { reload() }
        .sheet(isPresented: $showCreate) {
            CertificateCreateView { name, email in create(name: name, email: email) }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pkcs12, .data]) { result in
            switch result {
            case .success(let url):
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    importData = try Data(contentsOf: url)
                    importPassword = ""
                } catch {
                    errorMessage = String(localized: "Cannot read file: \(error.localizedDescription)")
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("Password of the File", isPresented: Binding(get: { importData != nil }, set: { if !$0 { importData = nil } })) {
            SecureField("Password", text: $importPassword)
            Button("Import") { performImport() }
            Button("Cancel", role: .cancel) { importData = nil }
        } message: {
            Text("The password the certificate was exported with (often empty in the desktop client).")
        }
        .alert("Password for the Export", isPresented: Binding(get: { exportCandidate != nil }, set: { if !$0 { exportCandidate = nil } })) {
            SecureField("Password", text: $exportPassword)
            Button("Export") { performExport() }
            Button("Cancel", role: .cancel) { exportCandidate = nil }
        } message: {
            Text("Protects the private key in the file. Without a password, anyone with the file can use your identity.")
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .pkcs12,
                      defaultFilename: exportDocument?.filename ?? "Mumble.p12") { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
            exportDocument = nil
        }
        .confirmationDialog(
            "Delete Certificate?",
            isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { identity in
            Button("Delete “\(identity.info.displayName)”", role: .destructive) { delete(identity) }
        } message: { _ in
            Text("Without a backup (export), the registration on servers cannot be restored with it.")
        }
        .alert("Error", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Actions

    private func reload() {
        do {
            identities = try IdentityKeychain.all()
        } catch {
            errorMessage = String(localized: "Cannot read keychain: \(error.localizedDescription)")
        }
    }

    private func toggleDefault(_ identity: StoredIdentity) {
        defaultHash = identity.id == defaultHash ? "" : identity.id
    }

    private func create(name: String, email: String?) {
        isWorking = true
        Task {
            // Key generation takes a moment; not on the main actor.
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IdentityKeychain.generate(commonName: name, email: email) }
            }.value
            isWorking = false
            switch result {
            case .success(let identity):
                model.log.add("Certificate generated: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                if defaultHash.isEmpty { defaultHash = identity.id }
                reload()
            case .failure(let error):
                errorMessage = String(localized: "Generating failed: \(String(describing: error))")
            }
        }
    }

    private func performImport() {
        guard let data = importData else { return }
        let password = importPassword
        importData = nil
        isWorking = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IdentityKeychain.importPKCS12(data, password: password) }
            }.value
            isWorking = false
            switch result {
            case .success(let identity):
                model.log.add("Certificate imported: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                if defaultHash.isEmpty { defaultHash = identity.id }
                reload()
            case .failure(let error as PKCS12Error) where error == .wrongPassword:
                errorMessage = String(localized: "Wrong password.")
            case .failure(PKCS12Error.missingIntegrityCheck):
                errorMessage = String(localized: "The file has no integrity check (MAC) and is therefore not imported.")
            case .failure(PKCS12Error.unsupportedIterationCount(let count)):
                let maximum = PKCS12.supportedIterations.upperBound
                errorMessage = String(localized: "The file requires \(count) iterations of key derivation; at most \(maximum) are supported.")
            case .failure(let error):
                errorMessage = String(localized: "Import failed: \(String(describing: error))")
            }
        }
    }

    private func beginExport(_ identity: StoredIdentity) {
        exportPassword = ""
        exportCandidate = identity
    }

    private func performExport() {
        guard let identity = exportCandidate else { return }
        exportCandidate = nil
        do {
            let data = try IdentityKeychain.exportPKCS12(identity, password: exportPassword)
            exportDocument = PKCS12Document(data: data, filename: "\(identity.info.displayName).p12")
            showExporter = true
        } catch {
            errorMessage = String(localized: "Export failed: \(String(describing: error))")
        }
    }

    private func delete(_ identity: StoredIdentity) {
        do {
            try IdentityKeychain.delete(identity)
            if identity.id == defaultHash { defaultHash = "" }
            model.log.add("Certificate deleted: \(identity.info.displayName)")
        } catch {
            errorMessage = String(localized: "Deleting failed: \(String(describing: error))")
        }
        deleteCandidate = nil
        reload()
    }
}

private struct CertificateRow: View {
    let identity: StoredIdentity
    let isDefault: Bool

    var body: some View {
        HStack {
            Image(systemName: isDefault ? "star.fill" : "person.text.rectangle")
                .foregroundStyle(isDefault ? .yellow : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(identity.info.displayName)
                if let email = identity.info.subjectEmail {
                    Text(email).font(.caption).foregroundStyle(.secondary)
                }
                Text(identity.info.isValid()
                     ? String(localized: "Valid until \(identity.info.notAfter.formatted(date: .abbreviated, time: .omitted))")
                     : String(localized: "Expired or not yet valid"))
                    .font(.caption)
                    .foregroundStyle(identity.info.isValid() ? Color.secondary : Color.red)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isDefault ? Text("Default") : Text(verbatim: ""))
    }
}

/// Details of a certificate.
private struct CertificateDetailView: View {
    let identity: StoredIdentity

    var body: some View {
        let info = identity.info
        List {
            Section("Subject") {
                LabeledContent("Name", value: info.subjectCommonName ?? "–")
                LabeledContent("Email", value: info.subjectEmail ?? "–")
            }
            Section("Issuer") {
                LabeledContent("Name", value: info.issuerCommonName ?? "–")
                LabeledContent("Self-Signed", value: info.isSelfIssued ? String(localized: "yes") : String(localized: "no"))
            }
            Section("Validity") {
                LabeledContent("From", value: info.notBefore.formatted(date: .long, time: .shortened))
                LabeledContent("Until", value: info.notAfter.formatted(date: .long, time: .shortened))
            }
            Section("Fingerprints") {
                FingerprintRow(title: "SHA-1", value: info.sha1Fingerprint)
                FingerprintRow(title: "SHA-256", value: info.sha256Fingerprint)
                FingerprintRow(title: String(localized: "Serial Number"), value: info.serialNumber)
            }
        }
        .navigationTitle(info.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct FingerprintRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
    }
}

/// Input for a new certificate.
private struct CertificateCreateView: View {
    let create: (String, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var email = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Email (Optional)", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Generates a self-signed certificate (RSA 2048, valid for 20 years) like the desktop client. The user name is a good choice for the name.")
                }
            }
            .navigationTitle("New Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Generate") {
                        let trimmedEmail = email.trimmingCharacters(in: .whitespaces)
                        create(name, trimmedEmail.isEmpty ? nil : trimmedEmail)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

/// PKCS#12 data for the file export.
struct PKCS12Document: FileDocument {
    static var readableContentTypes: [UTType] { [.pkcs12] }

    let data: Data
    let filename: String

    init(data: Data, filename: String) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        filename = configuration.file.filename ?? "Mumble.p12"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
