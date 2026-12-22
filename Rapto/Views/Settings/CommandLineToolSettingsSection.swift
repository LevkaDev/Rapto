//
//  CommandLineToolSettingsSection.swift
//  Rapto
//
//  Settings → General section for linking the bundled `rapto` CLI into PATH
//  (Homebrew installs link it automatically; DMG and Sparkle users can link it in one click).
//

import SwiftUI

struct CommandLineToolSettingsSection: View {
    @State private var installState: CLIInstallState = CLIInstaller.status()
    @State private var feedbackMessage: String?
    @State private var feedbackIsError: Bool = false

    var body: some View {
        SettingsSection("Command Line Tool", icon: "terminal") {
            SettingsRow("Install `rapto` Command", subtitle: statusSubtitle) {
                HStack(spacing: 10) {
                    switch installState {
                    case .installed:
                        Button("Uninstall") {
                            performUninstall()
                        }
                        .buttonStyle(.neu)

                    case .pointsElsewhere:
                        Button("Update Link") {
                            performInstall(replaceExistingRaptoLink: true)
                        }
                        .buttonStyle(.neuPrimary)

                        Button("Uninstall") {
                            performUninstall()
                        }
                        .buttonStyle(.neu)

                    case .conflict:
                        Button("Recheck") {
                            installState = CLIInstaller.status()
                            feedbackMessage = nil
                        }
                        .buttonStyle(.neu)

                    case .notInstalled:
                        Button("Install…") {
                            performInstall(replaceExistingRaptoLink: false)
                        }
                        .buttonStyle(.neu)

                    case .binaryMissing:
                        Text("Unavailable")
                            .font(.subheadline)
                            .foregroundStyle(.neuTextSecondary)
                    }
                }
            }

            if let feedbackMessage {
                Text(feedbackMessage)
                    .font(.caption)
                    .foregroundStyle(feedbackIsError ? Color.orange : Color.neuTextSecondary)
                    .padding(.vertical, 2)
            }

            Text("Control Rapto from Terminal, scripts, or rapto:// links in Apple Shortcuts, Stream Deck, and BetterTouchTool. Keep your settings with your dotfiles as a TOML file (`rapto config init`) or a JSON backup (`rapto config export`). Updates automatically with Rapto.")
                .font(.caption)
                .foregroundStyle(.neuTextSecondary)
                .padding(.vertical, 4)
        }
        .onAppear {
            installState = CLIInstaller.status()
        }
    }

    private var statusSubtitle: String {
        switch installState {
        case .installed(let path):
            return "Installed at \(path)"
        case .pointsElsewhere(let path, let destination):
            return "Linked at \(path) to \(destination)"
        case .conflict(let path, let kind):
            switch kind {
            case .regularFile:
                return "Another file already exists at \(path). Remove or rename it first."
            case .directory:
                return "A folder already exists at \(path). Remove or rename it first."
            case .foreignSymlink(let destination):
                return "Another link at \(path) points to \(destination). Remove or rename it first."
            case .other:
                return "Another item already exists at \(path). Remove or rename it first."
            }
        case .notInstalled(let suggested):
            return "Links the bundled CLI to \(suggested)"
        case .binaryMissing:
            return "Bundled CLI tool is not included in this build"
        }
    }

    private func performInstall(replaceExistingRaptoLink: Bool) {
        switch CLIInstaller.install(replaceExistingRaptoLink: replaceExistingRaptoLink) {
        case .success(let linkPath):
            installState = CLIInstaller.status()
            feedbackIsError = false
            feedbackMessage = "Installed at \(linkPath). Run `rapto --help` in Terminal."
        case .failure(let error):
            installState = CLIInstaller.status()
            feedbackIsError = true
            feedbackMessage = error.message
        }
    }

    private func performUninstall() {
        switch CLIInstaller.uninstall() {
        case .success(let linkPath):
            installState = CLIInstaller.status()
            feedbackIsError = false
            feedbackMessage = "Removed link at \(linkPath)."
        case .failure(let error):
            installState = CLIInstaller.status()
            feedbackIsError = true
            feedbackMessage = error.message
        }
    }
}
