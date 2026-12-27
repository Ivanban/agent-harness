import Foundation
import SwiftParser
import SwiftSyntax

public struct IOSLintFinding: Equatable, Sendable {
    public let path: String
    public let line: Int
    public let column: Int
    public let message: String

    public init(path: String, line: Int, column: Int, message: String) {
        self.path = path
        self.line = line
        self.column = column
        self.message = message
    }

    public var formatted: String {
        "\(path):\(line):\(column): error: \(message)"
    }
}

enum SwiftUITypeHelpers {
    static let viewConformanceNames: Set<String> = [
        "View",
        "SwiftUI.View",
        "UIViewRepresentable",
        "SwiftUI.UIViewRepresentable",
        "UIViewControllerRepresentable",
        "SwiftUI.UIViewControllerRepresentable",
        "NSViewRepresentable",
        "SwiftUI.NSViewRepresentable",
        "NSViewControllerRepresentable",
        "SwiftUI.NSViewControllerRepresentable",
    ]

    static func isSomeViewType(_ type: TypeSyntax) -> Bool {
        guard let someOrAny = type.as(SomeOrAnyTypeSyntax.self),
              someOrAny.someOrAnySpecifier.text == "some" else {
            return false
        }
        return isViewTypeName(someOrAny.constraint)
    }

    static func isViewTypeName(_ type: TypeSyntax) -> Bool {
        if let ident = type.as(IdentifierTypeSyntax.self) {
            return ident.name.text == "View"
        }
        if let member = type.as(MemberTypeSyntax.self),
           let base = member.baseType.as(IdentifierTypeSyntax.self) {
            return base.name.text == "SwiftUI" && member.name.text == "View"
        }
        return false
    }

    static func conformsToView(_ inheritanceClause: InheritanceClauseSyntax?) -> Bool {
        guard let clause = inheritanceClause else { return false }
        for inherited in clause.inheritedTypes {
            if typeMatchesViewConformance(inherited.type) {
                return true
            }
        }
        return false
    }

    private static func typeMatchesViewConformance(_ type: TypeSyntax) -> Bool {
        if let attributed = type.as(AttributedTypeSyntax.self) {
            return typeMatchesViewConformance(attributed.baseType)
        }
        if let composition = type.as(CompositionTypeSyntax.self) {
            return composition.elements.contains { typeMatchesViewConformance($0.type) }
        }
        if let ident = type.as(IdentifierTypeSyntax.self) {
            return viewConformanceNames.contains(ident.name.text)
        }
        if let member = type.as(MemberTypeSyntax.self),
           let base = member.baseType.as(IdentifierTypeSyntax.self) {
            return viewConformanceNames.contains("\(base.name.text).\(member.name.text)")
        }
        return false
    }

    static func extractTypePath(_ type: TypeSyntax) -> [String]? {
        if let ident = type.as(IdentifierTypeSyntax.self) {
            return [ident.name.text]
        }
        if let member = type.as(MemberTypeSyntax.self),
           let base = extractTypePath(member.baseType) {
            return base + [member.name.text]
        }
        return nil
    }

    static func extractExprPath(_ expr: ExprSyntax) -> [String]? {
        if let ref = expr.as(DeclReferenceExprSyntax.self), ref.argumentNames == nil {
            return [ref.baseName.text]
        }
        if let member = expr.as(MemberAccessExprSyntax.self),
           let base = member.base,
           let basePath = extractExprPath(base) {
            return basePath + [member.declName.baseName.text]
        }
        return nil
    }
}
