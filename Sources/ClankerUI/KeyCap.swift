import SwiftUI

/// One keyboard key, drawn as quietly as the key glyphs in macOS menus: secondary text on a faint, hairline-edged cap.
public struct KeyCap: View {
    static let height: CGFloat = 17
    static let radius: CGFloat = 4

    let label: String

    public init(_ label: String) { self.label = label }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        Text(label)
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .frame(minWidth: Self.height, minHeight: Self.height)
            .background(shape.fill(Color.primary.opacity(0.05)))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .fixedSize()
    }
}

/// Keys followed by what they do, e.g. ⇧ return  new line.
public struct KeyHint: View {
    let keys: [String]
    let action: String

    public init(_ keys: String..., action: String) {
        self.keys = keys
        self.action = action
    }

    public var body: some View {
        HStack(spacing: 5) {
            HStack(spacing: 2) { ForEach(keys, id: \.self) { KeyCap($0) } }
            Text(action)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(keys.joined(separator: " ")), \(action)")
    }
}
