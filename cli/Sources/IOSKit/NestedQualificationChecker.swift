import Foundation
import HarnessCore
import SwiftParser
import SwiftSyntax

/// SW7: Checks for redundant enclosing-type or `Self.` prefixes on nested Swift types.
public enum NestedQualificationChecker {
    public struct SourceInput: Sendable {
        public let path: String
        public let content: String

        public init(path: String, content: String) {
            self.path = path
            self.content = content
        }
    }

    public static func check(paths: [URL]) -> [IOSLintFinding] {
        let files = FileUtilities.walkFiles(
            roots: paths,
            skipDirNames: [".build", "DerivedData", ".git"],
            allowedExtensions: ["swift"]
        )
        let inputs: [SourceInput] = files.compactMap { file in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return SourceInput(path: file.standardizedFileURL.path, content: text)
        }
        return checkSources(inputs)
    }

    public static func checkSources(_ inputs: [SourceInput]) -> [IOSLintFinding] {
        var parsed: [(path: String, tree: SourceFileSyntax, converter: SourceLocationConverter)] = []
        var nestedTypes: [[String]: Set<String>] = [:]

        for input in inputs {
            let tree = Parser.parse(source: input.content)
            let converter = SourceLocationConverter(fileName: input.path, tree: tree)
            collectTopLevel(in: tree.statements, into: &nestedTypes)
            parsed.append((input.path, tree, converter))
        }

        var findings: [IOSLintFinding] = []
        for item in parsed {
            let checker = FileChecker(
                filePath: item.path,
                converter: item.converter,
                nestedTypes: nestedTypes
            )
            checker.walk(item.tree)
            findings.append(contentsOf: checker.findings)
        }
        return findings
    }

    // MARK: - Pass 1: Collect nested type declarations per lexical owner path

    private static func collectTopLevel(
        in statements: CodeBlockItemListSyntax,
        into nestedTypes: inout [[String]: Set<String>]
    ) {
        for item in statements {
            guard case .decl(let decl) = item.item else { continue }
            collectDecl(decl, parentPath: nil, into: &nestedTypes)
        }
    }

    private static func collectMembers(
        in members: MemberBlockItemListSyntax,
        ownerPath: [String],
        into nestedTypes: inout [[String]: Set<String>]
    ) {
        for item in members {
            collectDecl(item.decl, parentPath: ownerPath, into: &nestedTypes)
        }
    }

    private static func collectDecl(
        _ decl: DeclSyntax,
        parentPath: [String]?,
        into nestedTypes: inout [[String]: Set<String>]
    ) {
        if let s = decl.as(StructDeclSyntax.self) {
            let name = s.name.text
            if let parentPath { nestedTypes[parentPath, default: []].insert(name) }
            let path = (parentPath ?? []) + [name]
            collectMembers(in: s.memberBlock.members, ownerPath: path, into: &nestedTypes)
        } else if let c = decl.as(ClassDeclSyntax.self) {
            let name = c.name.text
            if let parentPath { nestedTypes[parentPath, default: []].insert(name) }
            let path = (parentPath ?? []) + [name]
            collectMembers(in: c.memberBlock.members, ownerPath: path, into: &nestedTypes)
        } else if let e = decl.as(EnumDeclSyntax.self) {
            let name = e.name.text
            if let parentPath { nestedTypes[parentPath, default: []].insert(name) }
            let path = (parentPath ?? []) + [name]
            collectMembers(in: e.memberBlock.members, ownerPath: path, into: &nestedTypes)
        } else if let a = decl.as(ActorDeclSyntax.self) {
            let name = a.name.text
            if let parentPath { nestedTypes[parentPath, default: []].insert(name) }
            let path = (parentPath ?? []) + [name]
            collectMembers(in: a.memberBlock.members, ownerPath: path, into: &nestedTypes)
        } else if let ext = decl.as(ExtensionDeclSyntax.self) {
            if let path = SwiftUITypeHelpers.extractTypePath(ext.extendedType) {
                collectMembers(in: ext.memberBlock.members, ownerPath: path, into: &nestedTypes)
            }
        } else if let ta = decl.as(TypeAliasDeclSyntax.self) {
            if let parentPath {
                nestedTypes[parentPath, default: []].insert(ta.name.text)
            }
        } else if let ifCfg = decl.as(IfConfigDeclSyntax.self) {
            for clause in ifCfg.clauses {
                guard let elements = clause.elements else { continue }
                switch elements {
                case .statements(let stmts):
                    if let parentPath {
                        for stmt in stmts {
                            if case .decl(let innerDecl) = stmt.item {
                                collectDecl(innerDecl, parentPath: parentPath, into: &nestedTypes)
                            }
                        }
                    } else {
                        collectTopLevel(in: stmts, into: &nestedTypes)
                    }
                case .decls(let memberItems):
                    if let parentPath {
                        collectMembers(in: memberItems, ownerPath: parentPath, into: &nestedTypes)
                    } else {
                        for mi in memberItems {
                            collectDecl(mi.decl, parentPath: nil, into: &nestedTypes)
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    // MARK: - Pass 2: Check references inside nominal/extension member blocks

    private final class FileChecker: SyntaxVisitor {
        let filePath: String
        let converter: SourceLocationConverter
        let nestedTypes: [[String]: Set<String>]
        var scopeStack: [[String]] = []
        var findings: [IOSLintFinding] = []
        private var inExecutableBodyDepth = 0

        init(
            filePath: String,
            converter: SourceLocationConverter,
            nestedTypes: [[String]: Set<String>]
        ) {
            self.filePath = filePath
            self.converter = converter
            self.nestedTypes = nestedTypes
            super.init(viewMode: .sourceAccurate)
        }

        // Track when we are inside function/initializer/closure/accessor bodies so local types
        // do not alter nominal scope tracking.
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            inExecutableBodyDepth += 1
            return .visitChildren
        }
        override func visitPost(_ node: FunctionDeclSyntax) { inExecutableBodyDepth -= 1 }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            inExecutableBodyDepth += 1
            return .visitChildren
        }
        override func visitPost(_ node: InitializerDeclSyntax) { inExecutableBodyDepth -= 1 }

        override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind {
            inExecutableBodyDepth += 1
            return .visitChildren
        }
        override func visitPost(_ node: AccessorBlockSyntax) { inExecutableBodyDepth -= 1 }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
            inExecutableBodyDepth += 1
            return .visitChildren
        }
        override func visitPost(_ node: ClosureExprSyntax) { inExecutableBodyDepth -= 1 }

        private func visitNominal(name: String, memberBlock: MemberBlockSyntax) -> SyntaxVisitorContinueKind {
            guard inExecutableBodyDepth == 0 else {
                return .visitChildren
            }
            let path = (scopeStack.last ?? []) + [name]
            scopeStack.append(path)
            walk(memberBlock)
            scopeStack.removeLast()
            return .skipChildren
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            visitNominal(name: node.name.text, memberBlock: node.memberBlock)
        }

        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            visitNominal(name: node.name.text, memberBlock: node.memberBlock)
        }

        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            visitNominal(name: node.name.text, memberBlock: node.memberBlock)
        }

        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            visitNominal(name: node.name.text, memberBlock: node.memberBlock)
        }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            guard inExecutableBodyDepth == 0,
                  let path = SwiftUITypeHelpers.extractTypePath(node.extendedType) else {
                return .skipChildren
            }
            scopeStack.append(path)
            walk(node.memberBlock)
            scopeStack.removeLast()
            return .skipChildren
        }

        override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
            // Allow `typealias X = Owner.X` re-export pattern.
            if let memberType = node.initializer.value.as(MemberTypeSyntax.self),
               memberType.name.text == node.name.text {
                return .skipChildren
            }
            return .visitChildren
        }

        override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
            guard !scopeStack.isEmpty,
                  let basePath = SwiftUITypeHelpers.extractTypePath(node.baseType) else {
                return .visitChildren
            }
            let member = node.name.text
            if checkQualification(
                basePath: basePath,
                member: member,
                position: node.positionAfterSkippingLeadingTrivia
            ) {
                if let genericClause = node.genericArgumentClause {
                    walk(genericClause)
                }
                return .skipChildren
            }
            return .visitChildren
        }

        override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
            guard !scopeStack.isEmpty,
                  let base = node.base,
                  let basePath = SwiftUITypeHelpers.extractExprPath(base) else {
                return .visitChildren
            }
            let member = node.declName.baseName.text
            if checkQualification(
                basePath: basePath,
                member: member,
                position: node.positionAfterSkippingLeadingTrivia
            ) {
                return .skipChildren
            }
            return .visitChildren
        }

        private func checkQualification(
            basePath: [String],
            member: String,
            position: AbsolutePosition
        ) -> Bool {
            guard let innerPath = scopeStack.last else { return false }

            // 1. `Self.<NestedType>` targeting a nested type of the innermost scope.
            if basePath == ["Self"] {
                if nestedTypes[innerPath]?.contains(member) == true {
                    let loc = converter.location(for: position)
                    findings.append(IOSLintFinding(
                        path: filePath,
                        line: loc.line,
                        column: loc.column,
                        message: "Redundant 'Self.' prefix on nested type '\(member)'; write '\(member)' directly (SW7)."
                    ))
                    return true
                }
                return false
            }

            // 2. `<Owner>.<NestedType>` matching an active lexical scope (innermost first).
            for scopeIdx in stride(from: scopeStack.count - 1, through: 0, by: -1) {
                let scopePath = scopeStack[scopeIdx]
                var candidates: [[String]] = [scopePath]
                if scopePath.count > 1, let last = scopePath.last {
                    candidates.append([last])
                }

                for prefixParts in candidates {
                    guard basePath == prefixParts else { continue }
                    guard nestedTypes[scopePath]?.contains(member) == true else { continue }

                    // Skip if shadowed by a more deeply nested active scope.
                    let shadowed = (scopeIdx + 1 ..< scopeStack.count).contains { innerIdx in
                        nestedTypes[scopeStack[innerIdx]]?.contains(member) == true
                    }
                    if shadowed { continue }

                    let prefixStr = prefixParts.joined(separator: ".")
                    let loc = converter.location(for: position)
                    findings.append(IOSLintFinding(
                        path: filePath,
                        line: loc.line,
                        column: loc.column,
                        message: "Redundant '\(prefixStr).' prefix inside '\(scopePath.joined(separator: "."))'; write '\(member)' directly (SW7)."
                    ))
                    return true
                }
            }
            return false
        }
    }
}
