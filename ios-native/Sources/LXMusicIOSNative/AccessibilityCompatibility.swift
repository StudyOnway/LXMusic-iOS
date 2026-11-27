#if canImport(SwiftUI)
import SwiftUI

public struct AdaptiveActionStack<Content: View>: View {
    @Environment(\.sizeCategory) private var sizeCategory
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: spacing) { content }
            } else {
                HStack(spacing: spacing) { content }
            }
        }
    }
}
#endif

#if canImport(UIKit)
import UIKit
#endif

@MainActor
public struct SystemAccessibilityAnnouncer {
    public init() {}
    public func announce(_ message: String) {
        #if canImport(UIKit)
        UIAccessibility.post(notification: .announcement, argument: message)
        #endif
    }
}
