//
//  ConfigFileSettingsRow.swift
//  Rapto
//
//  Settings → General → Settings File: the optional config.toml.
//

import SwiftUI

struct ConfigFileSettingsRow: View {
    @ObservedObject var file: ConfigFile
    let isPaused: Bool
    @State private var asksAboutExisting = false
    @State private var failure: String?

    var body: some View {
        SettingsRow("Configuration File", subtitle: subtitle) {
            HStack(spacing: 12) {
                if file.status == .off {
                    Button("Create File") {
                        if file.exists { asksAboutExisting = true } else { create() }
                    }
                    .buttonStyle(.neu)
                    .disabled(isPaused)
                } else {
                    if !file.exists {
                        Button("Create Again") { create() }
                            .buttonStyle(.neu)
                    } else {
                        Button("Open") { NSWorkspace.shared.open(file.url) }
                            .buttonStyle(.neu)
                    }
                    Button("Turn Off") {
                        file.turnOff()
                        failure = nil
                    }
                    .buttonStyle(.neu)
                    .help("Rapto stops using the file. The file and your settings stay as they are.")
                }
            }
        }
        .confirmationDialog("A Settings File Already Exists", isPresented: $asksAboutExisting) {
            Button("Use Its Settings") { Task { await file.adopt() } }
            Button("Replace It with Current Settings", role: .destructive) { create() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Rapto found \(file.displayPath). Use its settings in Rapto, or write your current settings over it?")
        }

        if let warning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 2)
        }
    }

    private var subtitle: String {
        switch file.status {
        case .off: "Edit your settings in a TOML file. Changes in the file and in Rapto stay in step."
        case .waiting(let message): message
        case .synced, .problem: file.displayPath
        }
    }

    private var warning: String? {
        if case .problem(let message) = file.status { message } else { failure }
    }

    private func create() {
        do {
            try file.create()
            failure = nil
        } catch {
            failure = (error as? ConfigSetting.Problem)?.message ?? "Could not write \(file.displayPath). \(error.localizedDescription)"
        }
    }
}
