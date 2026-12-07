//
//  GridTemplatePreview.swift
//  Rapto
//
//  Visual preview of a grid template showing zone layout.
//

import SwiftUI

struct GridTemplatePreview: View {
    let template: GridTemplate
    
    let isSelected: Bool
    
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.colorScheme) private var colorScheme
    
    private let previewWidth: CGFloat = 100
    private let previewHeight: CGFloat = 62
    
    @State private var isHovered: Bool = false
    
    private var accent: Color { themeManager.current.palette.resolvedAccentColor(isDark: colorScheme == .dark) }
    
    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(spacing: 6) {
            ZStack {
                cardShape
                    .fill(
                        LinearGradient(
                            colors: isSelected
                                ? [accent.opacity(0.28), accent.opacity(0.14)]
                                : [Color.white.opacity(isHovered ? 0.18 : 0.12), Color.white.opacity(isHovered ? 0.09 : 0.05)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: previewWidth, height: previewHeight)
                
                GeometryReader { geo in
                    ForEach(template.zones) { zone in
                        // Flip Y coordinate: AppKit uses bottom-left origin, SwiftUI uses top-left
                        let flippedY = 1.0 - zone.relativeFrame.origin.y - zone.relativeFrame.height
                        let flippedMidY = flippedY + zone.relativeFrame.height / 2
                        
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isSelected ? accent.opacity(0.28) : Color.white.opacity(isHovered ? 0.18 : 0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? accent.opacity(0.9) : Color.white.opacity(isHovered ? 0.55 : 0.35),
                                        lineWidth: isSelected ? 1.25 : 0.75
                                    )
                            )
                            .frame(
                                width: zone.relativeFrame.width * geo.size.width - 4,
                                height: zone.relativeFrame.height * geo.size.height - 4
                            )
                            .position(
                                x: zone.relativeFrame.midX * geo.size.width,
                                y: flippedMidY * geo.size.height
                            )
                    }
                }
                .frame(width: previewWidth - 8, height: previewHeight - 8)
            }
            .overlay(
                cardShape
                    .strokeBorder(
                        isSelected ? accent : Color.white.opacity(isHovered ? 0.36 : 0.14),
                        lineWidth: isSelected ? 1.75 : 0.75
                    )
            )
            .shadow(color: isSelected ? accent.opacity(0.26) : Color.clear, radius: 8, x: 0, y: 2)
            .scaleEffect(isHovered && !isSelected ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovered)
            .animation(.easeOut(duration: 0.15), value: isSelected)
            
            Text(template.name)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundColor(isSelected ? .white : .white.opacity(0.8))
                .lineLimit(1)
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Preview

#if DEBUG
struct GridTemplatePreview_Previews: PreviewProvider {
    static var previews: some View {
        HStack(spacing: 16) {
            GridTemplatePreview(template: PredefinedTemplates.halvesVertical, isSelected: false)
            GridTemplatePreview(template: PredefinedTemplates.quarters, isSelected: true)
            GridTemplatePreview(template: PredefinedTemplates.thirdsVertical, isSelected: false)
        }
        .padding()
        .background(Color.black)
    }
}
#endif
