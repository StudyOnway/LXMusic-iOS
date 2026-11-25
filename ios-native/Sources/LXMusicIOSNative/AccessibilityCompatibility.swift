#if canImport(SwiftUI)
import SwiftUI

public struct AccessibleNavigationContainer<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        NavigationView { content }
            .navigationViewStyle(StackNavigationViewStyle())
    }
}

public struct AccessibleEmptyState: View {
    let title: String
    let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }

    public var body: some View {
        VStack(alignment: .center, spacing: 8) {
            Text(title).font(.headline)
            Text(message).font(.body).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .accessibilityElement(children: .combine)
    }
}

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

public struct MagicTapModifier: ViewModifier {
    let action: () -> Void

    public init(action: @escaping () -> Void) { self.action = action }

    public func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 14.0, *) {
            content.accessibilityAction(.magicTap, action)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    public func magicTapAction(_ action: @escaping () -> Void) -> some View {
        modifier(MagicTapModifier(action: action))
    }
}
#endif

#if canImport(UIKit) && canImport(SwiftUI)
import UIKit

public struct LegacyTextEditor: UIViewRepresentable {
    @Binding private var text: String

    public init(text: Binding<String>) { _text = text }

    public func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    public func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.delegate = context.coordinator
        view.isAccessibilityElement = true
        return view
    }

    public func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }

    public final class Coordinator: NSObject, UITextViewDelegate {
        @Binding private var text: String
        init(text: Binding<String>) { _text = text }
        public func textViewDidChange(_ textView: UITextView) { text = textView.text }
    }
}
#elseif canImport(SwiftUI)
public struct LegacyTextEditor: View {
    @Binding private var text: String
    public init(text: Binding<String>) { _text = text }
    public var body: some View { TextEditor(text: $text) }
}
#endif

@MainActor
public protocol AccessibilityAnnouncing {
    func announce(_ message: String)
    func moveFocus(to identifier: String?)
}

#if canImport(UIKit)
public struct SystemAccessibilityAnnouncer: AccessibilityAnnouncing {
    public init() {}
    public func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
    public func moveFocus(to identifier: String?) {
        UIAccessibility.post(notification: .layoutChanged, argument: identifier)
    }
}
#else
public struct SystemAccessibilityAnnouncer: AccessibilityAnnouncing {
    public init() {}
    public func announce(_ message: String) {}
    public func moveFocus(to identifier: String?) {}
}
#endif
