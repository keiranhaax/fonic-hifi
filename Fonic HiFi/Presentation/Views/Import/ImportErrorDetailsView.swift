//
//  ImportErrorDetailsView.swift
//  Fonic HiFi
//

import SwiftUI

/// Lists the files an import could not add and why.
struct ImportErrorDetailsView: View {
    let errors: [ImportError]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(errors) { error in
                VStack(alignment: .leading, spacing: 8) {
                    if let url = error.url {
                        Text(url.lastPathComponent)
                            .font(.headline)
                    }

                    // One reason per file; the underlying error is only logged.
                    Text(error.message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .navigationTitle("Import Errors")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}
