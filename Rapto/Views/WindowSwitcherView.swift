//
//  WindowSwitcherView.swift
//  Rapto
//
//  Search field and window list of the window switcher, adapting to the active theme
//  (native macOS Liquid Glass or carved Rapto Neumorphic).
//

import SwiftUI

struct WindowSwitcherView: View {
    @ObservedObject var model: WindowSwitcherModel
    let onActivate: (WindowSwitcherEntry) -> Void

    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFocused: Bool

    private static let panelCornerRadius: CGFloat = 20
    private var isNeumorphic: Bool { themeManager.current.isNeumorphic }
    private var palette: ThemePalette { themeManager.current.palette }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.panelCornerRadius, style: .continuous)
        VStack(spacing: 0) {
            searchBar

            if !isNeumorphic {
                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(height: 0.5)
                    .padding(.horizontal, 14)
            }

            if model.results.isEmpty {
                Text("No matching windows")
                    .font(.system(size: 13))
                    .foregroundStyle(isNeumorphic ? palette.textSecondaryColor : .secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: isNeumorphic ? 4 : 2) {
                            ForEach(Array(model.results.enumerated()), id: \.element.id) { index, entry in
                                row(entry, index: index)
                                    .id(entry.id)
                                    .onTapGesture { onActivate(entry) }
                            }
                        }
                        .padding(isNeumorphic ? 8 : 6)
                    }
                    .scrollIndicators(.never)
                    .onChange(of: model.selection) { _, selection in
                        guard model.results.indices.contains(selection) else { return }
                        proxy.scrollTo(model.results[selection].id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            if isNeumorphic {
                let isDark = colorScheme == .dark
                shape
                    .fill(palette.baseColor)
                    .overlay {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [
                                    palette.shadowLightColor.opacity(isDark ? 0.50 : 0.95),
                                    palette.shadowDarkColor.opacity(isDark ? 0.70 : 0.40)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                    }
            } else if reduceTransparency {
                shape
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.96))
                    .overlay {
                        shape.strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
                    }
            }
        }
        .clipShape(shape)
        .onAppear { isSearchFocused = true }
    }

    @ViewBuilder
    private var searchBar: some View {
        let field = HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isNeumorphic ? palette.textSecondaryColor : .secondary)
            TextField("Search windows", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .regular))
                .focused($isSearchFocused)
        }

        if isNeumorphic {
            field
                .padding(.horizontal, 12)
                .frame(height: WindowSwitcherController.searchHeight - 14)
                .neuInset(cornerRadius: 11)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 4)
        } else {
            field
                .padding(.horizontal, 18)
                .frame(height: WindowSwitcherController.searchHeight)
        }
    }

    private func row(_ entry: WindowSwitcherEntry, index: Int) -> some View {
        let isSelected = index == model.selection
        let rowShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return HStack(spacing: 10) {
            Image(nsImage: model.icon(for: entry.window.pid))
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 13, weight: isSelected && isNeumorphic ? .semibold : .medium))
                    .foregroundStyle(isSelected && isNeumorphic ? palette.accentColor : Color.primary)
                    .lineLimit(1)
                Text(subtitle(for: entry))
                    .font(.system(size: 11))
                    .foregroundStyle(isNeumorphic ? palette.textSecondaryColor : .secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(isNeumorphic ? (isSelected ? palette.accentColor : palette.textSecondaryColor) : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background {
                        let chipShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
                        if isNeumorphic {
                            NeuSurface(shape: chipShape, level: .inset(.small))
                        } else {
                            chipShape.fill(Color.primary.opacity(isSelected ? 0.12 : 0.06))
                        }
                    }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: WindowSwitcherController.rowHeight)
        .background {
            if isNeumorphic {
                if isSelected {
                    NeuSurface(shape: rowShape, level: .raised(.small))
                }
            } else {
                rowShape
                    .fill(isSelected ? Color.accentColor.opacity(0.24) : Color.clear)
                    .overlay(
                        rowShape.strokeBorder(isSelected ? Color.accentColor.opacity(0.36) : Color.clear, lineWidth: 0.75)
                    )
            }
        }
        .contentShape(Rectangle())
    }

    private func subtitle(for entry: WindowSwitcherEntry) -> String {
        var parts: [String] = []
        if entry.title != entry.appName {
            parts.append(entry.appName)
        }
        parts.append(entry.isFullScreen ? "Full Screen" : "Desktop \(entry.desktopNumber)")
        if let displayName = entry.displayName {
            parts.append(displayName)
        }
        return parts.joined(separator: " · ")
    }
}
