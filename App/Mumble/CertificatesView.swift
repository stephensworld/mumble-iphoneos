// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI
import UniformTypeIdentifiers

/// Client-Zertifikate: erzeugen, importieren, exportieren, löschen und
/// das Standardzertifikat wählen.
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
                            Label("Löschen", systemImage: "trash")
                        }
                        Button { beginExport(identity) } label: {
                            Label("Exportieren", systemImage: "square.and.arrow.up")
                        }
                        .tint(.blue)
                    }
                    .swipeActions(edge: .leading) {
                        Button { toggleDefault(identity) } label: {
                            Label(identity.id == defaultHash ? "Kein Standard" : "Standard", systemImage: "star")
                        }
                        .tint(.yellow)
                    }
                    .contextMenu {
                        Button { toggleDefault(identity) } label: {
                            Label(identity.id == defaultHash ? "Nicht mehr Standard" : "Als Standard verwenden",
                                  systemImage: "star")
                        }
                        Button { beginExport(identity) } label: {
                            Label("Exportieren (.p12)", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) { deleteCandidate = identity } label: {
                            Label("Löschen", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text("Das Standardzertifikat (Stern) gilt für alle Server ohne eigene Auswahl. Wie im Desktop-Client erkennt der Server registrierte Benutzer an ihrem Zertifikat; ohne Sicherung geht die Registrierung mit dem Zertifikat verloren.")
            }

            Section {
                Button { showCreate = true } label: {
                    Label("Neues Zertifikat erzeugen", systemImage: "plus.circle")
                }
                Button { showImporter = true } label: {
                    Label("Importieren (.p12)", systemImage: "square.and.arrow.down")
                }
            }
        }
        .overlay {
            if isWorking { ProgressView().controlSize(.large) }
        }
        .navigationTitle("Zertifikate")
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
                    errorMessage = "Datei nicht lesbar: \(error.localizedDescription)"
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("Passwort der Datei", isPresented: Binding(get: { importData != nil }, set: { if !$0 { importData = nil } })) {
            SecureField("Passwort", text: $importPassword)
            Button("Importieren") { performImport() }
            Button("Abbrechen", role: .cancel) { importData = nil }
        } message: {
            Text("Das Passwort, mit dem das Zertifikat exportiert wurde (im Desktop-Client oft leer).")
        }
        .alert("Passwort für den Export", isPresented: Binding(get: { exportCandidate != nil }, set: { if !$0 { exportCandidate = nil } })) {
            SecureField("Passwort", text: $exportPassword)
            Button("Exportieren") { performExport() }
            Button("Abbrechen", role: .cancel) { exportCandidate = nil }
        } message: {
            Text("Schützt den privaten Schlüssel in der Datei. Ohne Passwort kann jeder mit der Datei deine Identität verwenden.")
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .pkcs12,
                      defaultFilename: exportDocument?.filename ?? "Mumble.p12") { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
            exportDocument = nil
        }
        .confirmationDialog(
            "Zertifikat löschen?",
            isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { identity in
            Button("„\(identity.info.displayName)“ löschen", role: .destructive) { delete(identity) }
        } message: { _ in
            Text("Ohne Sicherung (Export) lässt sich die Registrierung auf Servern damit nicht wiederherstellen.")
        }
        .alert("Fehler", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: Aktionen

    private func reload() {
        do {
            identities = try IdentityKeychain.all()
        } catch {
            errorMessage = "Schlüsselbund nicht lesbar: \(error)"
        }
    }

    private func toggleDefault(_ identity: StoredIdentity) {
        defaultHash = identity.id == defaultHash ? "" : identity.id
    }

    private func create(name: String, email: String?) {
        isWorking = true
        Task {
            // Schlüsselerzeugung dauert einen Moment; nicht auf dem Main Actor.
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IdentityKeychain.generate(commonName: name, email: email) }
            }.value
            isWorking = false
            switch result {
            case .success(let identity):
                model.log.add("Zertifikat erzeugt: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                if defaultHash.isEmpty { defaultHash = identity.id }
                reload()
            case .failure(let error):
                errorMessage = "Erzeugen fehlgeschlagen: \(error)"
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
                model.log.add("Zertifikat importiert: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                if defaultHash.isEmpty { defaultHash = identity.id }
                reload()
            case .failure(let error as PKCS12Error) where error == .wrongPassword:
                errorMessage = "Falsches Passwort."
            case .failure(PKCS12Error.missingIntegrityCheck):
                errorMessage = "Die Datei hat keine Integritätsprüfung (MAC) und wird deshalb nicht importiert."
            case .failure(PKCS12Error.unsupportedIterationCount(let count)):
                errorMessage = "Die Datei verlangt \(count) Iterationen der Schlüsselableitung; "
                    + "unterstützt werden höchstens \(PKCS12.supportedIterations.upperBound)."
            case .failure(let error):
                errorMessage = "Import fehlgeschlagen: \(error)"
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
            errorMessage = "Export fehlgeschlagen: \(error)"
        }
    }

    private func delete(_ identity: StoredIdentity) {
        do {
            try IdentityKeychain.delete(identity)
            if identity.id == defaultHash { defaultHash = "" }
            model.log.add("Zertifikat gelöscht: \(identity.info.displayName)")
        } catch {
            errorMessage = "Löschen fehlgeschlagen: \(error)"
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
                Text(identity.info.isValid() ? "Gültig bis \(identity.info.notAfter.formatted(date: .abbreviated, time: .omitted))"
                                             : "Abgelaufen oder noch nicht gültig")
                    .font(.caption)
                    .foregroundStyle(identity.info.isValid() ? Color.secondary : Color.red)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isDefault ? "Standard" : "")
    }
}

/// Einzelheiten eines Zertifikats.
private struct CertificateDetailView: View {
    let identity: StoredIdentity

    var body: some View {
        let info = identity.info
        List {
            Section("Inhaber") {
                LabeledContent("Name", value: info.subjectCommonName ?? "–")
                LabeledContent("E-Mail", value: info.subjectEmail ?? "–")
            }
            Section("Aussteller") {
                LabeledContent("Name", value: info.issuerCommonName ?? "–")
                LabeledContent("Selbstsigniert", value: info.isSelfIssued ? "ja" : "nein")
            }
            Section("Gültigkeit") {
                LabeledContent("Von", value: info.notBefore.formatted(date: .long, time: .shortened))
                LabeledContent("Bis", value: info.notAfter.formatted(date: .long, time: .shortened))
            }
            Section("Fingerabdrücke") {
                FingerprintRow(title: "SHA-1", value: info.sha1Fingerprint)
                FingerprintRow(title: "SHA-256", value: info.sha256Fingerprint)
                FingerprintRow(title: "Seriennummer", value: info.serialNumber)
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

/// Eingabe für ein neues Zertifikat.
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
                    TextField("E-Mail (optional)", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("Erzeugt ein selbstsigniertes Zertifikat (RSA 2048, 20 Jahre gültig) wie der Desktop-Client. Als Name eignet sich der Benutzername.")
                }
            }
            .navigationTitle("Neues Zertifikat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Erzeugen") {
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

/// PKCS#12-Daten für den Datei-Export.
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
