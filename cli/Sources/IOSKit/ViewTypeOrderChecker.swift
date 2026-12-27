import Foundation
import HarnessCore
import SwiftParser
import SwiftSyntax

/// SW12: Checks SwiftUI View-first type ordering within types and extensions.
public enum ViewTypeOrderChecker {
    public static func check(paths: [URL]) -> [IOSLintFinding] {
        let files = FileUtilities.walkFiles(
            roots: paths,
            skipDirNames: [".build", "DerivedData", ".git"],
            allowedExtensions: ["swift"]
        )
        var allFindings: [IOSLintFinding] = []
        for file in files {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if !source.contains("View") { continue }
            allFindings.append(contentsOf: checkSource(source, filePath: file.standardizedFileURL.path))
        }
        return allFindings
    }

    public static func checkSource(_ source: String, filePath: String) -> [IOSLintFinding] {
        let tree = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: filePath, tree: tree)
        var findings: [IOSLintFinding] = []
        walkTopLevel(tree.statements, filePath: filePath, converter: converter, findings: &findings)
        findings.sort { lhs, rhs in
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            return lhs.column < rhs.column
        }
        return findings
    }

    private struct ChildType {
        let position: AbsolutePosition
        let name: String
        let isView: Bool
    }

    private static func walkTopLevel(
        _ statements: CodeBlockItemListSyntax,
        filePath: String,
        converter: SourceLocationConverter,
        findings: inout [IOSLintFinding]
    ) {
        for item in statements {
            guard case .decl(let decl) = item.item else { continue }
            if let ifCfg = decl.as(IfConfigDeclSyntax.self) {
                for clause in ifCfg.clauses {
                    if case .statements(let stmts) = clause.elements {
                        walkTopLevel(stmts, filePath: filePath, converter: converter, findings: &findings)
                    }
                }
                continue
            }
            checkScopeDecl(decl, parentName: nil, filePath: filePath, converter: converter, findings: &findings)
        }
    }

    private static func checkScopeDecl(
        _ decl: DeclSyntax,
        parentName: String?,
        filePath: String,
        converter: SourceLocationConverter,
        findings: inout [IOSLintFinding]
    ) {
        let label: String
        let fullName: String
        let isView: Bool
        let memberBlock: MemberBlockSyntax

        if let s = decl.as(StructDeclSyntax.self) {
            let name = s.name.text
            fullName = parentName.map { "\($0).\(name)" } ?? name
            label = fullName
            isView = SwiftUITypeHelpers.conformsToView(s.inheritanceClause)
            memberBlock = s.memberBlock
        } else if let c = decl.as(ClassDeclSyntax.self) {
            let name = c.name.text
            fullName = parentName.map { "\($0).\(name)" } ?? name
            label = fullName
            isView = SwiftUITypeHelpers.conformsToView(c.inheritanceClause)
            memberBlock = c.memberBlock
        } else if let e = decl.as(EnumDeclSyntax.self) {
            let name = e.name.text
            fullName = parentName.map { "\($0).\(name)" } ?? name
            label = fullName
            isView = SwiftUITypeHelpers.conformsToView(e.inheritanceClause)
            memberBlock = e.memberBlock
        } else if let a = decl.as(ActorDeclSyntax.self) {
            let name = a.name.text
            fullName = parentName.map { "\($0).\(name)" } ?? name
            label = fullName
            isView = SwiftUITypeHelpers.conformsToView(a.inheritanceClause)
            memberBlock = a.memberBlock
        } else if let ext = decl.as(ExtensionDeclSyntax.self) {
            guard let path = SwiftUITypeHelpers.extractTypePath(ext.extendedType) else { return }
            fullName = path.joined(separator: ".")
            label = "extension \(fullName)"
            isView = false
            memberBlock = ext.memberBlock
        } else {
            return
        }

        var bodyPos: AbsolutePosition?
        var children: [ChildType] = []

        func inspectMembers(_ members: MemberBlockItemListSyntax) {
            for item in members {
                let d = item.decl
                if let ifCfg = d.as(IfConfigDeclSyntax.self) {
                    for clause in ifCfg.clauses {
                        if case .decls(let inner) = clause.elements {
                            inspectMembers(inner)
                        }
                    }
                    continue
                }

                if isView && bodyPos == nil, let varDecl = d.as(VariableDeclSyntax.self) {
                    for binding in varDecl.bindings {
                        if let ident = binding.pattern.as(IdentifierPatternSyntax.self),
                           ident.identifier.text == "body",
                           let typeAnn = binding.typeAnnotation,
                           SwiftUITypeHelpers.isSomeViewType(typeAnn.type),
                           binding.accessorBlock != nil {
                            bodyPos = varDecl.bindingSpecifier.positionAfterSkippingLeadingTrivia
                            break
                        }
                    }
                } else if let s = d.as(StructDeclSyntax.self) {
                    children.append(ChildType(
                        position: s.structKeyword.positionAfterSkippingLeadingTrivia,
                        name: s.name.text,
                        isView: SwiftUITypeHelpers.conformsToView(s.inheritanceClause)
                    ))
                    checkScopeDecl(d, parentName: fullName, filePath: filePath, converter: converter, findings: &findings)
                } else if let c = d.as(ClassDeclSyntax.self) {
                    children.append(ChildType(
                        position: c.classKeyword.positionAfterSkippingLeadingTrivia,
                        name: c.name.text,
                        isView: SwiftUITypeHelpers.conformsToView(c.inheritanceClause)
                    ))
                    checkScopeDecl(d, parentName: fullName, filePath: filePath, converter: converter, findings: &findings)
                } else if let e = d.as(EnumDeclSyntax.self) {
                    children.append(ChildType(
                        position: e.enumKeyword.positionAfterSkippingLeadingTrivia,
                        name: e.name.text,
                        isView: SwiftUITypeHelpers.conformsToView(e.inheritanceClause)
                    ))
                    checkScopeDecl(d, parentName: fullName, filePath: filePath, converter: converter, findings: &findings)
                } else if let a = d.as(ActorDeclSyntax.self) {
                    children.append(ChildType(
                        position: a.actorKeyword.positionAfterSkippingLeadingTrivia,
                        name: a.name.text,
                        isView: SwiftUITypeHelpers.conformsToView(a.inheritanceClause)
                    ))
                    checkScopeDecl(d, parentName: fullName, filePath: filePath, converter: converter, findings: &findings)
                }
            }
        }

        inspectMembers(memberBlock.members)

        // 1. Inside a View type that defines `var body: some View`, nested types belong below `var body`.
        if isView, let bodyPos {
            for child in children where child.position < bodyPos {
                let loc = converter.location(for: child.position)
                findings.append(IOSLintFinding(
                    path: filePath,
                    line: loc.line,
                    column: loc.column,
                    message: "Declare nested type '\(child.name)' below 'var body' in '\(label)' (SW12)."
                ))
            }
        }

        // 2. Within any type or extension scope, declare View types before non-View types.
        var firstNonView: String?
        for child in children {
            if !child.isView {
                if firstNonView == nil {
                    firstNonView = child.name
                }
            } else if let firstNonView {
                let loc = converter.location(for: child.position)
                findings.append(IOSLintFinding(
                    path: filePath,
                    line: loc.line,
                    column: loc.column,
                    message: "Declare View type '\(child.name)' before non-View type '\(firstNonView)' in '\(label)' (SW12)."
                ))
            }
        }
    }
}
