import Foundation
import HarnessCore
import SwiftParser
import SwiftSyntax

/// SW11: Checks SwiftUI View bodies for heavy let preambles and inline closure bindings.
public enum ViewBodyChecker {
    public static let defaultMaxBindings = 3
    private static let exemptWrappers: Set<String> = ["Bindable"]

    public static func check(paths: [URL], maxBindings: Int = defaultMaxBindings) -> [IOSLintFinding] {
        let files = FileUtilities.walkFiles(
            roots: paths,
            skipDirNames: [".build", "DerivedData", ".git"],
            allowedExtensions: ["swift"]
        )
        var allFindings: [IOSLintFinding] = []
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if !source.contains("some View") && !source.contains("SwiftUI.View") { continue }
            allFindings.append(contentsOf: checkSource(source, filePath: file.standardizedFileURL.path, maxBindings: maxBindings))
        }
        return allFindings
    }

    public static func checkSource(
        _ source: String,
        filePath: String,
        maxBindings: Int = defaultMaxBindings
    ) -> [IOSLintFinding] {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: filePath, tree: tree)
        let visitor = Visitor(filePath: filePath, converter: converter, maxBindings: maxBindings)
        visitor.walk(tree)
        return visitor.findings
    }

    private final class Visitor: SyntaxVisitor {
        let filePath: String
        let converter: SourceLocationConverter
        let maxBindings: Int
        var findings: [IOSLintFinding] = []

        init(filePath: String, converter: SourceLocationConverter, maxBindings: Int) {
            self.filePath = filePath
            self.converter = converter
            self.maxBindings = maxBindings
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            for binding in node.bindings {
                guard let ident = binding.pattern.as(IdentifierPatternSyntax.self),
                      ident.identifier.text == "body",
                      let typeAnn = binding.typeAnnotation,
                      SwiftUITypeHelpers.isSomeViewType(typeAnn.type),
                      let accessorBlock = binding.accessorBlock else {
                    continue
                }
                switch accessorBlock.accessors {
                case .getter(let statements):
                    inspectBody(statements: statements, headerPos: node.bindingSpecifier.positionAfterSkippingLeadingTrivia)
                case .accessors(let list):
                    for accessor in list where accessor.accessorSpecifier.text == "get" {
                        if let stmts = accessor.body?.statements {
                            inspectBody(statements: stmts, headerPos: node.bindingSpecifier.positionAfterSkippingLeadingTrivia)
                        }
                    }
                }
            }
            return .visitChildren
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            if node.name.text == "body",
               let returnType = node.signature.returnClause?.type,
               SwiftUITypeHelpers.isSomeViewType(returnType),
               let statements = node.body?.statements {
                inspectBody(statements: statements, headerPos: node.funcKeyword.positionAfterSkippingLeadingTrivia)
            }
            return .visitChildren
        }

        private func inspectBody(statements: CodeBlockItemListSyntax, headerPos: AbsolutePosition) {
            var bindingCount = 0
            for item in statements {
                guard case .decl(let decl) = item.item,
                      let varDecl = decl.as(VariableDeclSyntax.self) else {
                    continue
                }
                if hasExemptWrapper(varDecl.attributes) {
                    continue
                }
                bindingCount += 1

                for binding in varDecl.bindings {
                    if let initializer = binding.initializer, isClosureInitializer(initializer.value) {
                        let loc = converter.location(for: varDecl.bindingSpecifier.positionAfterSkippingLeadingTrivia)
                        findings.append(IOSLintFinding(
                            path: filePath,
                            line: loc.line,
                            column: loc.column,
                            message: "Do not define a local closure binding in View body; use a separate View struct, method, or value struct outside body (SW11)."
                        ))
                    }
                }
            }

            if bindingCount > maxBindings {
                let loc = converter.location(for: headerPos)
                findings.append(IOSLintFinding(
                    path: filePath,
                    line: loc.line,
                    column: loc.column,
                    message: "View body has \(bindingCount) top-level bindings (limit \(maxBindings)); extract derived data into a value struct or helper outside body (SW11)."
                ))
            }
        }

        private func hasExemptWrapper(_ attributes: AttributeListSyntax) -> Bool {
            for attrElem in attributes {
                if case .attribute(let attr) = attrElem {
                    if exemptWrappers.contains(attr.attributeName.trimmedDescription) {
                        return true
                    }
                }
            }
            return false
        }

        private func isClosureInitializer(_ expr: ExprSyntax) -> Bool {
            if expr.is(ClosureExprSyntax.self) {
                return true
            }
            if let call = expr.as(FunctionCallExprSyntax.self),
               isClosureInitializer(call.calledExpression) {
                return true
            }
            if let tuple = expr.as(TupleExprSyntax.self),
               tuple.elements.count == 1,
               let only = tuple.elements.first,
               only.label == nil {
                return isClosureInitializer(only.expression)
            }
            if let tryExpr = expr.as(TryExprSyntax.self) {
                return isClosureInitializer(tryExpr.expression)
            }
            if let awaitExpr = expr.as(AwaitExprSyntax.self) {
                return isClosureInitializer(awaitExpr.expression)
            }
            return false
        }
    }
}
