import Foundation
import Testing
@testable import HarnessCore
@testable import IOSKit

@Suite("IOSKit SW7 Nested Qualification")
struct NestedQualificationTests {
    @Test func cleanMultiFileFixturePasses() {
        let cardSwift = """
        import SwiftUI

        struct Card: View {
            private static let wideWidth: CGFloat = 560

            private struct Content: View {
                var body: some View { EmptyView() }
            }

            private struct Sizing: ViewModifier {
                // ViewModifier.Content is shadowed by Card.Content; Self.Content is required.
                func body(content: Self.Content) -> some View { content }
            }

            private struct Layout {
                let isWide: Bool
                init(width: CGFloat) {
                    // Static member of enclosing type called from nested type requires Card.
                    isWide = width >= Card.wideWidth
                }
            }

            var body: some View {
                let _ = "Card.BarData in string is ignored"
                // Card.BarData in comment is ignored
                BarArea(data: BarData(value: Self.wideWidth))
            }

            static func helper() -> Int { 1 }
        }

        #Preview {
            Card.BarArea(data: Card.BarData(value: 0))
        }
        """

        let extSwift = """
        import SwiftUI

        extension Card {
            struct BarData: Equatable {
                let value: CGFloat
                var count: Int { Card.helper() }
            }

            struct BarArea: View {
                let data: BarData
                var body: some View { EmptyView() }
            }

            struct Item {}

            struct Shadowed {
                struct Item {}
                // Card.Item is shadowed by Shadowed.Item, so Card.Item is required.
                let outer: Card.Item
            }
        }

        extension Card.BarArea {
            // Top-level `extension Outer.Inner` does not put `Outer` siblings in unqualified scope.
            func makeData() -> Card.BarData {
                Card.BarData(value: 1)
            }
        }

        extension Card.Shadowed: Equatable {
            static func == (lhs: Self, rhs: Self) -> Bool { true }
        }
        """

        let findings = NestedQualificationChecker.checkSources([
            .init(path: "/tmp/Card.swift", content: cardSwift),
            .init(path: "/tmp/Card+BarArea.swift", content: extSwift),
        ])
        #expect(findings.isEmpty, "Unexpected findings: \(findings.map(\.formatted))")
    }

    @Test func catchesRedundantOwnerAndSelfPrefixes() {
        let cardSwift = """
        struct Card {
            struct BarData {}
            struct Outer {
                struct Sub {}
                let a: Outer.Sub
                let b: Card.Outer.Sub
                let c: Self.Sub
            }
            func make() -> Self.BarData {
                Card.BarData()
            }
        }
        """

        let extSwift = """
        extension Card {
            struct BarArea {
                let data: Card.BarData
            }
        }
        """

        let findings = NestedQualificationChecker.checkSources([
            .init(path: "/tmp/Card.swift", content: cardSwift),
            .init(path: "/tmp/Card+Area.swift", content: extSwift),
        ])
        let formatted = findings.map(\.formatted)
        #expect(findings.count == 6, "Got \(findings.count): \(formatted)")
        #expect(formatted.contains { $0.contains("Card.swift:5:") && $0.contains("'Outer.'") })
        #expect(formatted.contains { $0.contains("Card.swift:6:") && $0.contains("'Card.Outer.'") })
        #expect(formatted.contains { $0.contains("Card.swift:7:") && $0.contains("'Self.'") })
        #expect(formatted.contains { $0.contains("Card.swift:9:") && $0.contains("'Self.'") })
        #expect(formatted.contains { $0.contains("Card.swift:10:") && $0.contains("'Card.'") })
        #expect(formatted.contains { $0.contains("Card+Area.swift:3:") && $0.contains("'Card.'") })
    }
}

@Suite("IOSKit SW11 View Body")
struct ViewBodyTests {
    @Test func cleanViewBodyWithBindableAndConditionalsPasses() {
        let src = """
        import SwiftUI

        struct CleanView: View {
            @Environment(Store.self) private var store
            var body: some View {
                @Bindable var bindableStore = store
                let a = 1
                let b = 2
                let c = 3
                if let name = bindableStore.name {
                    Text(name)
                }
            }
        }
        """
        let findings = ViewBodyChecker.checkSource(src, filePath: "/tmp/CleanView.swift")
        #expect(findings.isEmpty, "Unexpected findings: \(findings.map(\.formatted))")
    }

    @Test func catchesExcessBindingsAndClosureBindings() {
        let src = """
        import SwiftUI

        struct HeavyView: View {
            var body: some View {
                let a = 1
                let b = 2
                let c = 3
                let d = { Text("nope") }
                let e = { 42 }()
                Text("\\(a + b + c + e)")
            }
        }
        """
        let findings = ViewBodyChecker.checkSource(src, filePath: "/tmp/HeavyView.swift")
        let formatted = findings.map(\.formatted)
        #expect(findings.count == 3, "Got \(findings.count): \(formatted)")
        #expect(formatted.contains { $0.contains(":8:") && $0.contains("local closure binding") })
        #expect(formatted.contains { $0.contains(":9:") && $0.contains("local closure binding") })
        #expect(formatted.contains { $0.contains(":4:") && $0.contains("5 top-level bindings (limit 3)") })
    }

    @Test func checksViewModifierBodyFunction() {
        let src = """
        import SwiftUI

        struct HeavyModifier: ViewModifier {
            func body(content: Content) -> some View {
                let action = { print("hi") }
                content.onAppear(perform: action)
            }
        }
        """
        let findings = ViewBodyChecker.checkSource(src, filePath: "/tmp/HeavyModifier.swift")
        #expect(findings.count == 1)
        #expect(findings[0].line == 5)
        #expect(findings[0].message.contains("local closure binding"))
    }
}

@Suite("IOSKit SW12 View Type Order")
struct ViewTypeOrderTests {
    @Test func cleanFixturePasses() {
        let cardSwift = """
        import SwiftUI

        struct Card<Primary: View>: View {
            let body: String
            let primary: Primary

            var body: some View {
                let _ = "struct Ignored: View {}"
                Row(title: body)
            }

            func helper() {
                struct LocalModel {}
                struct LocalView: View {
                    var body: some View { EmptyView() }
                }
                _ = (LocalModel(), LocalView())
            }

            private struct Row: View {
                let title: String
                var body: some View { Text(verbatim: title) }
            }

            private struct Wrapper<Content: View>: Equatable {
                let count: Int
            }

            private struct Sizing: ViewModifier {
                func body(content: Content) -> some View { content }
            }

            private enum Mode {
                case compact, wide
            }
        }

        private enum PreviewData {
            static let title = "Sample"
        }

        private struct CardPreview: View {
            var body: some View {
                Card(body: PreviewData.title, primary: EmptyView())
            }
        }

        #Preview {
            CardPreview()
        }
        """

        let extSwift = """
        import SwiftUI

        extension Card {
            struct BarArea: View {
                var body: some View { EmptyView() }
            }

            struct BarContent: Equatable, SwiftUI.View {
                var body: some View { EmptyView() }
            }

            struct Bridge: UIViewRepresentable {
                func makeUIView(context: Context) -> UIView { UIView() }
                func updateUIView(_ uiView: UIView, context: Context) {}
            }

            struct BarData: Equatable {
                let value: Int
            }

            enum MotionState {
                case idle
            }
        }
        """

        #expect(ViewTypeOrderChecker.checkSource(cardSwift, filePath: "/tmp/Card.swift").isEmpty)
        #expect(ViewTypeOrderChecker.checkSource(extSwift, filePath: "/tmp/Card+BarArea.swift").isEmpty)
    }

    @Test func catchesAboveBodyAndViewAfterNonView() {
        let cardSwift = """
        import SwiftUI

        struct Card: View {
            private enum Route {
                case detail
            }

            private struct Header: View {
                var body: some View { EmptyView() }
            }

            var body: some View {
                Header()
            }

            private struct Metrics {
                let width: CGFloat
            }

            private struct Footer: View {
                var body: some View { EmptyView() }
            }
        }
        """

        let extSwift = """
        import SwiftUI

        extension Card {
            struct BarArea: View {
                var body: some View { EmptyView() }
            }

            struct BarData: Equatable {}

            struct BarContent: View {
                var body: some View { EmptyView() }
            }

            struct GenericHolder<Content: View> {}

            struct BarRow: View {
                var body: some View { EmptyView() }
            }
        }
        """

        let findings = ViewTypeOrderChecker.checkSource(cardSwift, filePath: "/tmp/Card.swift")
            + ViewTypeOrderChecker.checkSource(extSwift, filePath: "/tmp/Card+BarArea.swift")
        let formatted = findings.map(\.formatted)
        #expect(findings.count == 6, "Got \(findings.count): \(formatted)")
        #expect(formatted.contains { $0.contains("Card.swift:4:") && $0.contains("'Route'") && $0.contains("below 'var body'") })
        #expect(formatted.contains { $0.contains("Card.swift:8:") && $0.contains("'Header'") && $0.contains("below 'var body'") })
        #expect(formatted.contains { $0.contains("Card.swift:8:") && $0.contains("'Header'") && $0.contains("'Route'") })
        #expect(formatted.contains { $0.contains("Card.swift:20:") && $0.contains("'Footer'") && $0.contains("'Route'") })
        #expect(formatted.contains { $0.contains("Card+BarArea.swift:10:") && $0.contains("'BarContent'") && $0.contains("'BarData'") })
        #expect(formatted.contains { $0.contains("Card+BarArea.swift:16:") && $0.contains("'BarRow'") && $0.contains("'BarData'") })
    }

    @Test func genericNonViewBeforeViewIsFlagged() {
        let src = """
        import SwiftUI

        extension Box {
            struct Holder<Content: View> {}
            struct Row: View {
                var body: some View { EmptyView() }
            }
        }
        """
        let findings = ViewTypeOrderChecker.checkSource(src, filePath: "/tmp/Box+Nested.swift")
        #expect(findings.count == 1)
        #expect(findings[0].line == 5)
        #expect(findings[0].message.contains("'Holder'"))
    }
}

@Suite("IOSKit Review Context")
struct ReviewContextTests {
    @Test func discoversXcodeprojInsideWorktree() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ios-ctx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent("MyApp/MyApp.xcodeproj/project.xcworkspace"),
            withIntermediateDirectories: true
        )
        let out = try #require(ReviewContext.render(projectRoot: tmp))
        #expect(out.contains("MyApp/MyApp.xcodeproj"))
        #expect(out.contains("XcodeOpenWorkspace"))
    }
}
