import Foundation
import MotionKit
import MuciColor

/// Per-evaluation inputs. `locals` holds node-scoped names: `item`, `index`, `count`,
/// `self`, `parent`, `gesture` and the props of an author template.
public struct SkinEvaluationContext {
    public let data: SkinSceneData
    var locals: [String: SkinValue] = [:]
    /// The display frame being drawn, in reference-date seconds. Change-tier nodes use the
    /// time they were evaluated; frame-tier nodes use their timeline's frame date.
    var now: Double = Date.timeIntervalSinceReferenceDate
    /// Size-derived facts of the frame being drawn; the feeds only catch up after the update.
    var live: SkinLiveViewport?
    /// MotionKit tokens in effect at the node, after any `motion` retuning above it, and
    /// whether motion is allowed at all.
    var motionTokens = MotionTokens.standard
    var moves = true
    /// The node instance's `follow()` springs; without them `follow()` returns its target.
    var followers: SkinFollowers?
    /// Separates the springs of one call site per glyph.
    var followSlot = 0
    /// `let` values already worked out while drawing this node instance this frame; nil turns
    /// the caching off (actions, whose commands change state between reads, leave it nil).
    var memo: SkinLetMemo?
    /// `let` values that do not depend on node-local bindings (`self`, `parent`, `item`, `index`,
    /// `count`, `gesture`, `glyph`), shared across all nodes evaluated at the same frame timestamp.
    var sharedMemo: SkinLetMemo?
    /// The same for lets that read `glyph`, renewed for every glyph.
    var glyphMemo: SkinLetMemo?

    public nonisolated init(
        data: SkinSceneData,
        locals: [String: SkinValue] = [:],
        now: Double = Date.timeIntervalSinceReferenceDate,
        live: SkinLiveViewport? = nil,
        motionTokens: MotionTokens = MotionTokens.standard,
        moves: Bool = true,
        followers: SkinFollowers? = nil,
        followSlot: Int = 0,
        memo: SkinLetMemo? = nil,
        sharedMemo: SkinLetMemo? = nil,
        glyphMemo: SkinLetMemo? = nil
    ) {
        self.data = data
        self.locals = locals
        self.now = now
        self.live = live
        self.motionTokens = motionTokens
        self.moves = moves
        self.followers = followers
        self.followSlot = followSlot
        self.memo = memo
        self.sharedMemo = sharedMemo
        self.glyphMemo = glyphMemo
    }

    func local(_ name: String) -> SkinValue { locals[name] ?? .null }

    /// A token name or a retuning record, resolved against the scene's own tokens too;
    /// nil when motion is reduced, so motion functions land on their end state.
    func motionSpec(_ value: SkinValue) -> MotionSpec? {
        moves ? SkinMotion.spec(value, tokens: motionTokens, custom: data.motion.tokens) : nil
    }
    var time: Double { data.time(at: now) }
}

public typealias SkinEvaluator = @MainActor (SkinEvaluationContext) -> SkinValue

/// A `let` used by several properties of a node, or several times in one expression, would be
/// worked out again at each use. Within one evaluation its inputs stay the same, so the first
/// result is kept here and reused.
/// A memo lives for one drawing pass of one node instance. A prop expression handed to a component
/// was compiled where the component is used, so the same let can meet two `props` bindings in one
/// pass; the key names the binding too.
public final class SkinLetMemo {
    private var storage: [SkinValue?] = []
    private var stamps: [UInt64] = []
    private var generation: UInt64 = 1

    @inline(__always)
    func value(forKey key: Int) -> SkinValue? {
        key < stamps.count && stamps[key] == generation ? storage[key] : nil
    }

    @inline(__always)
    func setValue(_ value: SkinValue, forKey key: Int) {
        if key >= storage.count {
            let newCount = max(key + 1, Self.keyCount)
            storage.reserveCapacity(newCount)
            storage.append(contentsOf: repeatElement(nil, count: newCount - storage.count))
            stamps.reserveCapacity(newCount)
            stamps.append(contentsOf: repeatElement(0, count: newCount - stamps.count))
        }
        storage[key] = value
        stamps[key] = generation
    }

    @inline(__always)
    func reset() {
        generation &+= 1
        if generation == 0 {
            stamps.replaceSubrange(stamps.indices, with: repeatElement(0, count: stamps.count))
            generation = 1
        }
    }

    private static var keys: [String: Int] = [:]
    private static var keyCount = 0

    static func key(_ name: String, scope: String) -> Int {
        let text = scope + "|" + name
        if let key = keys[text] { return key }
        let key = keyCount
        keyCount += 1
        keys[text] = key
        return key
    }
}

/// A checked expression. Equality uses the source text: two identical expressions in the same
/// scope always evaluate the same way.
public struct SkinCompiledExpression: Equatable {
    let source: String
    let type: SkinValueType
    let tier: SkinDataTier
    let domains: Set<SkinDataDomain>
    let capabilities: Set<String>
    public let evaluate: SkinEvaluator

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source }

    static func constant(_ value: SkinValue) -> Self {
        Self(source: "#\(value.textValue)", type: value.type, tier: .constant, domains: [], capabilities: [], evaluate: { _ in value })
    }

    /// Constant expressions are folded at compile time, so reading one is free.
    var constantValue: SkinValue? {
        guard tier == .constant, domains.isEmpty else { return nil }
        return evaluate(SkinEvaluationContext(data: .placeholder))
    }
}

/// What the compiler may resolve at a given position in the document.
public struct SkinCompileEnvironment {
    public var params: [String: SkinValueType] = [:]
    var state: [String: SkinValueType] = [:]
    var props: [String: SkinCompiledExpression] = [:]
    /// Node-scoped namespaces available here (`item` only inside `repeat`, `gesture` only in actions).
    var locals: Set<String> = ["self", "parent"]
    var hostCapabilities: Set<String> = []
    /// The package's named expressions. `let.name` reads the `props` and `item` of the place that
    /// uses it, and each `follow()` in it springs on its own. Set them before the first compile.
    var lets: [String: SkinExpr] = [:]
    /// Lets compiled so far, shared by every copy of this environment.
    let compiledLets = SkinCompiledLets()
    /// Functions of the package's `scripts/*.js`; nil when it has none.
    var scriptFunctions: Set<String>?
    /// Where the current `props` were bound (the `use` node's path), so a let that reads `props`
    /// is shared, compiled or evaluated, only where it reads the same ones.
    var scope = ""

    public nonisolated init(
        params: [String: SkinValueType] = [:],
        state: [String: SkinValueType] = [:],
        props: [String: SkinCompiledExpression] = [:],
        locals: Set<String> = ["self", "parent"],
        hostCapabilities: Set<String> = [],
        lets: [String: SkinExpr] = [:],
        scriptFunctions: Set<String>? = nil,
        scope: String = ""
    ) {
        self.params = params
        self.state = state
        self.props = props
        self.locals = locals
        self.hostCapabilities = hostCapabilities
        self.lets = lets
        self.scriptFunctions = scriptFunctions
        self.scope = scope
    }
}

public enum SkinExpressionCompiler {
    /// Strings that start with `=` are expressions; everything else is a literal.
    public static func compile(_ raw: SkinParameterValue, expected: SkinValueType, environment: SkinCompileEnvironment) throws -> SkinCompiledExpression {
        if case .text(let text) = raw, text.hasPrefix("=") {
            return try compile(source: String(text.dropFirst()), expected: expected, environment: environment)
        }
        let value = literal(raw, expected: expected)
        guard value.type.conforms(to: expected) else {
            throw SkinExpressionError(message: "需要\(expected.displayName)，这里是\(value.type.displayName)", offset: 0)
        }
        return .constant(value)
    }

    static func compile(source: String, expected: SkinValueType, environment: SkinCompileEnvironment) throws -> SkinCompiledExpression {
        let expression = try SkinExpressionParser.parse(source)
        let node = try Compiler(environment: environment).compile(expression)
        guard node.type.conforms(to: expected) else {
            throw SkinExpressionError(message: "结果是\(node.type.displayName)，这里需要\(expected.displayName)", offset: 0)
        }
        if node.tier == .constant, !node.domains.contains(.local) {
            // Fold once; a constant expression never needs to run again.
            let value = node.evaluate(SkinEvaluationContext(data: SkinSceneData.placeholder))
            return SkinCompiledExpression(source: source, type: value.type, tier: .constant, domains: [], capabilities: node.capabilities, evaluate: { _ in value })
        }
        return SkinCompiledExpression(source: source, type: node.type, tier: node.tier, domains: node.domains, capabilities: node.capabilities, evaluate: node.evaluate)
    }

    /// JSON literals become typed values. A colour may be written as a hex string.
    static func literal(_ raw: SkinParameterValue, expected: SkinValueType) -> SkinValue {
        let value = SkinValue(raw)
        if expected == .color, case .text(let text) = value, let color = OKLCHColor(named: text) { return .color(color) }
        return value
    }
}

private struct CompiledNode {
    let type: SkinValueType
    let tier: SkinDataTier
    let domains: Set<SkinDataDomain>
    let capabilities: Set<String>
    let evaluate: SkinEvaluator

    static func constant(_ value: SkinValue) -> Self {
        Self(type: value.type, tier: .constant, domains: [], capabilities: [], evaluate: { _ in value })
    }
}

/// Compiled lets of one scene. Expanding a let at every use multiplies along chains of lets: a
/// scene with a few hundred of them grew to millions of closures. One compiled copy serves every
/// use that reads the same names.
final class SkinCompiledLets {
    fileprivate struct Key: Hashable {
        let name: String
        /// The `props` binding, empty for a let that reads none.
        let scope: String
        /// Names such as `item` are checked while compiling, so a copy serves only places that
        /// offer the same ones.
        let locals: Set<String>
    }

    /// What a let reads, with the lets it uses.
    fileprivate struct Reads {
        var glyph = false
        var props = false
        /// Calls `follow()` or `followVelocity()` (a spring per call site) or `script()` (which may
        /// keep its own state), so it is compiled and run at every use.
        var perUse = false

        mutating func formUnion(_ other: Reads) {
            glyph = glyph || other.glyph
            props = props || other.props
            perUse = perUse || other.perUse
        }
    }

    fileprivate var nodes: [Key: CompiledNode] = [:]
    private var known: [String: Reads] = [:]

    var count: Int { nodes.count }

    fileprivate func reads(of name: String, in lets: [String: SkinExpr]) -> Reads {
        if let reads = known[name] { return reads }
        // Ends the walk when lets refer to each other; compiling them reports the error.
        known[name] = Reads()
        var result = Reads()
        if let expression = lets[name] { collect(expression, lets: lets, into: &result) }
        known[name] = result
        return result
    }

    private func collect(_ expression: SkinExpr, lets: [String: SkinExpr], into result: inout Reads) {
        switch expression {
        case .literal: break
        case .path(let components):
            switch components.first ?? "" {
            case "glyph": result.glyph = true
            case "props": result.props = true
            case "let" where components.count > 1: result.formUnion(reads(of: components[1], in: lets))
            default: break
            }
        case .member(let base, _): collect(base, lets: lets, into: &result)
        case .index(let base, let index):
            collect(base, lets: lets, into: &result)
            collect(index, lets: lets, into: &result)
        case .call(let name, let arguments):
            if ["follow", "followVelocity", "script"].contains(name) { result.perUse = true }
            arguments.forEach { collect($0, lets: lets, into: &result) }
        case .unary(_, let operand): collect(operand, lets: lets, into: &result)
        case .binary(_, let lhs, let rhs):
            collect(lhs, lets: lets, into: &result)
            collect(rhs, lets: lets, into: &result)
        case .conditional(let condition, let whenTrue, let whenFalse):
            collect(condition, lets: lets, into: &result)
            collect(whenTrue, lets: lets, into: &result)
            collect(whenFalse, lets: lets, into: &result)
        case .list(let items): items.forEach { collect($0, lets: lets, into: &result) }
        case .record(_, let values): values.forEach { collect($0, lets: lets, into: &result) }
        }
    }
}

private struct Compiler {
    let environment: SkinCompileEnvironment
    /// Lets being expanded, outermost first, so one that refers back to itself is caught.
    var expanding: [String] = []

    func compile(_ expression: SkinExpr) throws -> CompiledNode {
        switch expression {
        case .literal(let value):
            return .constant(value)
        case .list(let items):
            let nodes = try items.map { try compile($0) }
            let evaluators = nodes.map(\.evaluate)
            return merge(nodes, type: .list) { context in .list(evaluators.map { $0(context) }) }
        case .record(let names, let values):
            let nodes = try values.map { try compile($0) }
            let evaluators = nodes.map(\.evaluate)
            return merge(nodes, type: .record) { context in
                var fields: [String: SkinValue] = [:]
                for (name, evaluate) in zip(names, evaluators) { fields[name] = evaluate(context) }
                return .record(fields)
            }
        case .path(let components):
            return try path(components)
        case .member(let base, let name):
            let node = try compile(base)
            let evaluate = node.evaluate
            return CompiledNode(type: .any, tier: node.tier, domains: node.domains, capabilities: node.capabilities) { context in
                evaluate(context)[member: name]
            }
        case .index(let base, let index):
            let baseNode = try compile(base)
            let indexNode = try compile(index)
            let baseEvaluate = baseNode.evaluate, indexEvaluate = indexNode.evaluate
            return merge([baseNode, indexNode], type: .any) { context in
                let container = baseEvaluate(context)
                let key = indexEvaluate(context)
                if case .text(let name) = key, case .record = container { return container[member: name] }
                return container[index: SkinValue.number(key.number().rounded(.down)).integer()]
            }
        case .unary(let operation, let operand):
            let node = try compile(operand)
            let evaluate = node.evaluate
            switch operation {
            case .negate:
                guard node.type.conforms(to: .number) else { throw typeError("“-”需要数字") }
                return merge([node], type: .number) { .number(-evaluate($0).number()) }
            case .not:
                return merge([node], type: .boolean) { .boolean(!evaluate($0).isTruthy) }
            }
        case .binary(let operation, let lhs, let rhs):
            return try binary(operation, try compile(lhs), try compile(rhs))
        case .conditional(let condition, let whenTrue, let whenFalse):
            let c = try compile(condition), t = try compile(whenTrue), f = try compile(whenFalse)
            let ce = c.evaluate, te = t.evaluate, fe = f.evaluate
            let type: SkinValueType = t.type == f.type ? t.type : (t.type == .null ? f.type : (f.type == .null ? t.type : .any))
            return merge([c, t, f], type: type) { context in ce(context).isTruthy ? te(context) : fe(context) }
        case .call(let name, let arguments):
            return try call(name, arguments.map { try compile($0) })
        }
    }

    private func merge(_ nodes: [CompiledNode], type: SkinValueType, evaluate: @escaping SkinEvaluator) -> CompiledNode {
        CompiledNode(
            type: type,
            tier: nodes.map(\.tier).max() ?? .constant,
            domains: nodes.reduce(into: Set<SkinDataDomain>()) { $0.formUnion($1.domains) },
            capabilities: nodes.reduce(into: Set<String>()) { $0.formUnion($1.capabilities) },
            evaluate: evaluate
        )
    }

    private func typeError(_ message: String) -> SkinExpressionError { SkinExpressionError(message: message, offset: 0) }

    private func path(_ components: [String]) throws -> CompiledNode {
        let head = components[0]
        let remainder = Array(components.dropFirst())
        func applying(_ node: CompiledNode, _ members: [String]) -> CompiledNode {
            guard !members.isEmpty else { return node }
            let evaluate = node.evaluate
            if members.count == 1, let member = members.first {
                return CompiledNode(type: .any, tier: node.tier, domains: node.domains, capabilities: node.capabilities) { context in
                    evaluate(context)[member: member]
                }
            }
            return CompiledNode(type: .any, tier: node.tier, domains: node.domains, capabilities: node.capabilities) { context in
                members.reduce(evaluate(context)) { $0[member: $1] }
            }
        }

        switch head {
        case "let":
            guard let name = remainder.first else { throw typeError("let 后需要名称") }
            guard let expression = environment.lets[name] else {
                throw typeError("皮肤没有定义 let.\(name)" + skinSuggestion(name, in: environment.lets.keys))
            }
            guard !expanding.contains(name) else { throw typeError("let.\(name) 引用了自己：" + (expanding + [name]).joined(separator: " → ")) }
            do {
                return applying(try compiledLet(name, expression), Array(remainder.dropFirst()))
            } catch let error as SkinExpressionError where expanding.isEmpty {
                throw typeError("let.\(name)：\(error.message)")
            }
        case "props":
            guard let name = remainder.first else { throw typeError("props 后需要参数名") }
            guard let prop = environment.props[name] else { throw typeError("组件没有声明参数“\(name)”") }
            let node = CompiledNode(type: prop.type, tier: prop.tier, domains: prop.domains, capabilities: prop.capabilities, evaluate: prop.evaluate)
            return applying(node, Array(remainder.dropFirst()))
        case "params":
            guard let name = remainder.first else { throw typeError("params 后需要参数 ID") }
            guard let type = environment.params[name] else { throw typeError("皮肤没有声明参数“\(name)”") }
            let node = CompiledNode(type: type, tier: .change, domains: [.params], capabilities: ["params@1"]) { context in
                context.data.parameter(name)
            }
            return applying(node, Array(remainder.dropFirst()))
        case "state":
            guard let name = remainder.first else { throw typeError("state 后需要状态名") }
            guard let type = environment.state[name] else { throw typeError("场景没有声明状态“\(name)”") }
            let node = CompiledNode(type: type, tier: .change, domains: [.state], capabilities: ["state@1"]) { context in
                context.data.stateValue(name)
            }
            return applying(node, Array(remainder.dropFirst()))
        case "item", "index", "count", "self", "parent", "gesture", "glyph":
            guard environment.locals.contains(head) else {
                throw typeError("“\(head)”只能在\(Self.localScopeDescription(head))中使用")
            }
            let type: SkinValueType = head == "index" || head == "count" ? .number : .any
            // Node-scoped values change with interaction and geometry, never per frame by themselves.
            let node = CompiledNode(type: type, tier: .change, domains: [.local], capabilities: []) { context in
                context.local(head)
            }
            return applying(node, remainder)
        default:
            guard let (field, members) = SkinDataSchema.field(for: components) else {
                let joined = components.joined(separator: ".")
                let hint = SkinDataSchema.suggestion(for: joined).map { "，是否指 \($0)？" } ?? ""
                throw typeError("未知数据“\(joined)”\(hint)")
            }
            let key = components.prefix(components.count - members.count).joined(separator: ".")
            let domain = field.domain
            let sized = domain == .viewport || domain == .host
            // `host.pointerIdleTime` counts wall-clock time, so it keeps a node's timeline running
            // while paused; the rest of `host` only changes with the window.
            let domains: Set<SkinDataDomain> = domain == .host && field.tier == .frame ? [domain, .wallTime] : [domain]
            let node = CompiledNode(type: field.type, tier: field.tier, domains: domains, capabilities: [field.capability]) { context in
                (sized ? context.live?.facts[key] : nil) ?? context.data.value(forKey: key, domain: domain, now: context.now)
            }
            return applying(node, members)
        }
    }

    private func compiledLet(_ name: String, _ expression: SkinExpr) throws -> CompiledNode {
        let compiler = Compiler(environment: environment, expanding: expanding + [name])
        let reads = environment.compiledLets.reads(of: name, in: environment.lets)
        guard !reads.perUse else { return try compiler.compile(expression) }
        let scope = reads.props ? environment.scope : ""
        let key = SkinCompiledLets.Key(name: name, scope: scope, locals: environment.locals)
        if let node = environment.compiledLets.nodes[key] { return node }
        let node = memoized(try compiler.compile(expression), name: name, scope: scope, readsGlyph: reads.glyph)
        environment.compiledLets.nodes[key] = node
        return node
    }

    /// Keeps a let's value for the rest of the evaluation.
    private func memoized(_ node: CompiledNode, name: String, scope: String, readsGlyph: Bool) -> CompiledNode {
        guard node.tier != .constant || node.domains.contains(.local) else { return node }
        let key = SkinLetMemo.key(name, scope: scope)
        let isLocal = node.domains.contains(.local)
        let evaluate = node.evaluate
        return CompiledNode(type: node.type, tier: node.tier, domains: node.domains, capabilities: node.capabilities) { context in
            guard let memo = readsGlyph ? context.glyphMemo : (isLocal ? context.memo : (context.sharedMemo ?? context.memo)) else {
                return evaluate(context)
            }
            if let value = memo.value(forKey: key) { return value }
            let value = evaluate(context)
            memo.setValue(value, forKey: key)
            return value
        }
    }

    private static func localScopeDescription(_ name: String) -> String {
        switch name {
        case "item", "index", "count": return " repeat 的子节点"
        case "gesture": return "手势操作"
        case "glyph": return " glyphMotion "
        default: return "节点属性"
        }
    }

    private func binary(_ operation: SkinBinaryOperator, _ lhs: CompiledNode, _ rhs: CompiledNode) throws -> CompiledNode {
        let l = lhs.evaluate, r = rhs.evaluate
        switch operation {
        case .add:
            if lhs.type == .text || rhs.type == .text {
                return merge([lhs, rhs], type: .text) { .text(l($0).textValue + r($0).textValue) }
            }
            if lhs.type == .any || rhs.type == .any {
                return merge([lhs, rhs], type: .any) { context in
                    let a = l(context), b = r(context)
                    if case .text = a { return .text(a.textValue + b.textValue) }
                    if case .text = b { return .text(a.textValue + b.textValue) }
                    return .number(a.number() + b.number())
                }
            }
            guard lhs.type.conforms(to: .number), rhs.type.conforms(to: .number) else { throw typeError("“+”需要数字或文字") }
            return merge([lhs, rhs], type: .number) { .number(l($0).number() + r($0).number()) }
        case .subtract, .multiply, .divide, .remainder:
            guard lhs.type.conforms(to: .number), rhs.type.conforms(to: .number) else {
                throw typeError("“\(operation.rawValue)”需要数字")
            }
            // One closure per operator: these run for most properties on every frame.
            switch operation {
            case .subtract: return merge([lhs, rhs], type: .number) { .number(l($0).number() - r($0).number()) }
            case .multiply: return merge([lhs, rhs], type: .number) { .number(l($0).number() * r($0).number()) }
            case .divide:
                return merge([lhs, rhs], type: .number) { context in
                    let a = l(context).number(), b = r(context).number()
                    return .number(b == 0 ? 0 : a / b)
                }
            default:
                return merge([lhs, rhs], type: .number) { context in
                    let a = l(context).number(), b = r(context).number()
                    return .number(b == 0 ? 0 : a.truncatingRemainder(dividingBy: b))
                }
            }
        case .equal, .notEqual:
            return merge([lhs, rhs], type: .boolean) { context in
                let equal = Self.looseEqual(l(context), r(context))
                return .boolean(operation == .equal ? equal : !equal)
            }
        case .less, .lessOrEqual, .greater, .greaterOrEqual:
            return merge([lhs, rhs], type: .boolean) { context in
                let a = l(context), b = r(context)
                let ordering: ComparisonResult
                if case .text(let x) = a, case .text(let y) = b { ordering = x.compare(y) }
                else {
                    let x = a.number(), y = b.number()
                    ordering = x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
                }
                switch operation {
                case .less: return .boolean(ordering == .orderedAscending)
                case .lessOrEqual: return .boolean(ordering != .orderedDescending)
                case .greater: return .boolean(ordering == .orderedDescending)
                default: return .boolean(ordering != .orderedAscending)
                }
            }
        case .and:
            return merge([lhs, rhs], type: .boolean) { .boolean(l($0).isTruthy && r($0).isTruthy) }
        case .or:
            return merge([lhs, rhs], type: .boolean) { .boolean(l($0).isTruthy || r($0).isTruthy) }
        case .coalesce:
            let type = lhs.type == rhs.type ? lhs.type : .any
            return merge([lhs, rhs], type: type) { context in
                let value = l(context)
                if case .null = value { return r(context) }
                return value
            }
        }
    }

    static func looseEqual(_ a: SkinValue, _ b: SkinValue) -> Bool {
        switch (a, b) {
        case (.number, .boolean), (.boolean, .number), (.number, .number): return a.number() == b.number()
        case (.color(let x), .color(let y)): return x.hexString == y.hexString
        default: return a == b
        }
    }

    private func call(_ name: String, _ arguments: [CompiledNode]) throws -> CompiledNode {
        if name == "follow" || name == "followVelocity" { return try follow(name, arguments) }
        if name == "followShared" { return try followShared(arguments) }
        guard let function = SkinFunctions.table[name] else {
            let hint = SkinFunctions.table.keys.min { levenshtein($0, name) < levenshtein($1, name) }.map { "，是否指 \($0)()？" } ?? ""
            throw typeError("未知函数“\(name)”\(hint)")
        }
        guard function.arity.contains(arguments.count) else {
            throw typeError("\(name)() 需要 \(function.arityDescription) 个参数，这里有 \(arguments.count) 个")
        }
        for (position, argument) in arguments.enumerated() {
            let expected = function.argumentType(position)
            guard argument.type.conforms(to: expected) else {
                throw typeError("\(name)() 的第 \(position + 1) 个参数需要\(expected.displayName)")
            }
        }
        if name == "script", let first = arguments.first, first.tier == .constant, first.domains.isEmpty {
            let scriptName = first.evaluate(SkinEvaluationContext(data: .placeholder)).textValue
            guard let available = environment.scriptFunctions else { throw typeError("皮肤包没有 scripts 目录里的脚本") }
            guard available.contains(scriptName) else {
                throw typeError("脚本里没有函数“\(scriptName)”" + skinSuggestion(scriptName, in: available))
            }
        }
        if let direct = numeric(name, arguments) { return direct }
        let evaluators = arguments.map(\.evaluate)
        let implementation = function.implementation
        let base = merge(arguments, type: function.resultType(arguments.map(\.type))) { context in
            implementation(evaluators.map { $0(context) }, context)
        }
        return CompiledNode(
            type: base.type,
            tier: max(base.tier, function.tier),
            domains: base.domains.union(function.domains),
            capabilities: base.capabilities.union(function.capabilities),
            evaluate: base.evaluate
        )
    }

    /// Plain maths called with its arguments directly, without gathering them into arrays first.
    /// Same results as the table's implementations.
    private func numeric(_ name: String, _ arguments: [CompiledNode]) -> CompiledNode? {
        switch arguments.count {
        case 1:
            guard let body = SkinFunctions.unary[name] else { return nil }
            let a = arguments[0].evaluate
            return merge(arguments, type: .number) { .number(SkinFunctions.sanitized(body(a($0).number()))) }
        case 2:
            let a = arguments[0].evaluate, b = arguments[1].evaluate
            if let body = SkinFunctions.binary[name] {
                return merge(arguments, type: .number) { .number(SkinFunctions.sanitized(body(a($0).number(), b($0).number()))) }
            }
            // As `[x, y].min()` and `.max()`: the second wins only when strictly smaller or larger.
            if name == "min" {
                return merge(arguments, type: .number) { context in
                    let x = a(context).number(), y = b(context).number()
                    return .number(SkinFunctions.sanitized(y < x ? y : x))
                }
            }
            if name == "max" {
                return merge(arguments, type: .number) { context in
                    let x = a(context).number(), y = b(context).number()
                    return .number(SkinFunctions.sanitized(y > x ? y : x))
                }
            }
            return nil
        case 3:
            guard name == "clamp" else { return nil }
            let a = arguments[0].evaluate, b = arguments[1].evaluate, c = arguments[2].evaluate
            return merge(arguments, type: .number) { context in
                .number(SkinFunctions.sanitized(min(max(a(context).number(), b(context).number()), c(context).number())))
            }
        default:
            return nil
        }
    }

    /// `follow(target, token, ease)`: a spring for this call site in each node instance (and
    /// each glyph) that chases `target`, keeping position and velocity when the target moves
    /// again. `ease` (seconds) lets the pull build up gradually after a jump in the target.
    /// `followVelocity` reads the same spring's speed, in target units per second.
    private func follow(_ name: String, _ arguments: [CompiledNode]) throws -> CompiledNode {
        guard (1...3).contains(arguments.count) else { throw typeError("\(name)() 需要 1 到 3 个参数，这里有 \(arguments.count) 个") }
        guard arguments[0].type.conforms(to: .number) else { throw typeError("\(name)() 的第 1 个参数需要数字") }
        if arguments.count == 3, !arguments[2].type.conforms(to: .number) { throw typeError("\(name)() 的第 3 个参数需要数字") }
        let site = SkinFollowSites.next()
        let target = arguments[0].evaluate
        let token = arguments.count >= 2 ? arguments[1].evaluate : nil
        let ease = arguments.count == 3 ? arguments[2].evaluate : nil
        let readsVelocity = name == "followVelocity"
        let base = merge(arguments, type: .number) { context in
            let goal = target(context).number()
            guard let followers = context.followers else { return .number(readsVelocity ? 0 : goal) }
            let spec = context.motionSpec(token?(context) ?? .text(MotionToken.control.rawValue))
            let seconds = max(0, ease?(context).number() ?? 0)
            let state = followers.state(site: site &* 65_536 &+ context.followSlot, target: goal, spec: spec, ease: seconds, now: context.now)
            return .number(SkinFunctions.sanitized(readsVelocity ? state.velocity : state.value))
        }
        return CompiledNode(type: .number, tier: .frame, domains: base.domains.union([.follow]), capabilities: base.capabilities, evaluate: base.evaluate)
    }

    /// `followShared(key, target, token, ease)`: a single scene-wide MotionKit spring keyed by
    /// `key` so multiple GPU surfaces, cameras and SwiftUI layers animate in exact lockstep,
    /// including nodes that mount mid-transition.
    private func followShared(_ arguments: [CompiledNode]) throws -> CompiledNode {
        guard (2...4).contains(arguments.count) else { throw typeError("followShared() 需要 2 到 4 个参数，这里有 \(arguments.count) 个") }
        guard arguments[0].type.conforms(to: .text) else { throw typeError("followShared() 的第 1 个参数需要文本键名") }
        guard arguments[1].type.conforms(to: .number) else { throw typeError("followShared() 的第 2 个参数需要数字") }
        if arguments.count == 4, !arguments[3].type.conforms(to: .number) { throw typeError("followShared() 的第 4 个参数需要数字") }
        let keyEval = arguments[0].evaluate
        let target = arguments[1].evaluate
        let token = arguments.count >= 3 ? arguments[2].evaluate : nil
        let ease = arguments.count == 4 ? arguments[3].evaluate : nil
        let base = merge(arguments, type: .number) { context in
            let goal = target(context).number()
            guard context.followers != nil else { return .number(goal) }
            let key = keyEval(context).textValue
            let spec = context.motionSpec(token?(context) ?? .text(MotionToken.control.rawValue))
            let seconds = max(0, ease?(context).number() ?? 0)
            let state = context.data.sharedFollowers.state(key: key, target: goal, spec: spec, ease: seconds, now: context.now)
            return .number(SkinFunctions.sanitized(state.value))
        }
        return CompiledNode(type: .number, tier: .frame, domains: base.domains.union([.follow]), capabilities: base.capabilities, evaluate: base.evaluate)
    }
}

/// "，是否指 x？" for the closest candidate within a small edit distance, otherwise empty.
func skinSuggestion(_ name: String, in candidates: some Sequence<String>) -> String {
    guard let best = candidates.min(by: { levenshtein($0, name) < levenshtein($1, name) }),
          levenshtein(best, name) <= max(2, name.count / 3) else { return "" }
    return "，是否指 \(best)？"
}

private func levenshtein(_ lhs: String, _ rhs: String) -> Int {
    let a = Array(lhs), b = Array(rhs)
    guard !a.isEmpty else { return b.count }
    guard !b.isEmpty else { return a.count }
    var previous = Array(0...b.count)
    for (i, left) in a.enumerated() {
        var current = [i + 1]
        for (j, right) in b.enumerated() {
            current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (left == right ? 0 : 1)))
        }
        previous = current
    }
    return previous[b.count]
}

extension SkinValueType {
    var displayName: String {
        switch self {
        case .any: "任意值"
        case .null: "空值"
        case .boolean: "开关值"
        case .number: "数字"
        case .text: "文字"
        case .color: "颜色"
        case .list: "列表"
        case .record: "记录"
        }
    }
}
