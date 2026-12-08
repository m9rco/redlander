import SwiftUI

struct IdentitySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private let publicKeyLine = IdentityKeychain.shared.publicKeyLine
    private let fingerprint = IdentityKeychain.shared.fingerprint
    private let enrolledHost = RelayClientCertificateStore.shared.enrolledHost
    private let hasIdentity = RelayClientCertificateStore.shared.hasActiveIdentity
    private let enrollmentError = RelayClientCertificateStore.shared.lastEnrollmentError

    var body: some View {
        NavigationStack {
            Form {
                Section("Phone E2E Ed25519 Identity") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Fingerprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(fingerprint)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Public Key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(publicKeyLine)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    Button {
                        UIPasteboard.general.string = publicKeyLine
                        copied = true
                    } label: {
                        Label(
                            copied ? "Copied to Clipboard" : "Copy Phone Public Key",
                            systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                    }
                }

                Section {
                    if let enrolledHost {
                        LabeledContent("mTLS Relay Host", value: enrolledHost)
                        if hasIdentity {
                            Label("Keychain SecIdentity active", systemImage: "checkmark.shield.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("Certificate stored; Keychain identity unavailable", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        Text("Not enrolled (not required for Direct LAN or non-mTLS dev centers).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let enrollmentError {
                        Text(enrollmentError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Public Center mTLS Certificate")
                } footer: {
                    Text("For public centers behind nginx mTLS, issue a certificate with `deploy/device-cert.py` and push `Documents/redlander-enrollment.json` via `xcrun devicectl`.")
                }
            }
            .navigationTitle("Device Identity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
