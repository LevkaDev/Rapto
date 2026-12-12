//
//  Zone.swift
//  Rapto
//
//  Model representing an individual zone within a grid template.
//

import Foundation

/// An individual rectangular area within a grid template where a window can be placed
nonisolated struct Zone: Identifiable, Codable, Equatable {
    let id: UUID
    /// Relative frame with values 0.0-1.0 that adapt to screen dimensions.
    /// Bottom-left origin like AppKit, so y 0.5 with height 0.5 is the top half.
    let relativeFrame: CGRect
    let fillOrder: Int
    
    init(id: UUID = UUID(), relativeFrame: CGRect, fillOrder: Int) {
        self.id = id
        self.relativeFrame = relativeFrame
        self.fillOrder = fillOrder
    }

    /// True when the relative rectangle is finite, positive-sized, and within the 0...1 screen bounds.
    nonisolated var hasValidRelativeFrame: Bool {
        let r = relativeFrame
        return r.origin.x.isFinite && r.origin.y.isFinite
            && r.size.width.isFinite && r.size.height.isFinite
            && r.size.width > 0 && r.size.height > 0
            && r.origin.x >= -0.001 && r.origin.y >= -0.001
            && r.origin.x + r.size.width <= 1.001
            && r.origin.y + r.size.height <= 1.001
    }
}
