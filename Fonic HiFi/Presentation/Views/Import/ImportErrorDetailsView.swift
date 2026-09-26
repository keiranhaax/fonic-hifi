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

                    Text(error.message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Text(error.error.localizedDescription)
                        .font(.caption)
                        .foregroundStyle(.red)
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
