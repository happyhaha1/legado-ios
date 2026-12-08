import Foundation
import JavaScriptCore

private struct InstrumentationError: Error {
    let message: String
}

private struct InstrumentationPlan: Sendable {
    struct Insertion: Sendable {
        let position: Int
        let text: String
    }

    let insertions: [Insertion]
}

/// Runs trusted rule JavaScript with an execution budget that survives ordinary
/// `try/catch`, including loops and recursive calls.
///
/// The source is instrumented with Acorn before it reaches JavaScriptCore.
/// Loop tests, `for(;;)`, `for-in`/`for-of` bodies, and function entry points
/// consult a per-context check function. The check function is installed as a
/// non-writable global and is captured lexically inside `with` bodies, so a
/// `with` proxy that answers every name cannot hide it. The budget is sticky:
/// once a script exhausts its steps or deadline, `check()` reports the failure
/// even if the script caught the JavaScript-level error.
///
/// The deadline counts CPU time burned by the evaluating thread, not wall time.
/// A rule that waits in a native bridge (network, refresh) or that the scheduler
/// starves on a loaded machine has not spent its execution budget; runaway
/// scripts still burn CPU and trip the deadline.
final class JavaScriptExecutionBudget {
    static let defaultMaximumDuration: TimeInterval = 30
    static let defaultMaximumSteps: Int = 20_000_000
    private static let maximumDynamicSourceLength = 2 * 1024 * 1024

    private enum Exhaustion {
        case parse(String)
        case deadline
        case stepLimit
        case cancelled(String)
    }

    private struct Names {
        let check: String
        let throwing: String
        let localCheck: String
        let localThrowing: String
        let nativeCheck: String
        let nativeInstrumentParams: String
        let nativeInstrument: String
        let nativeExhausted: String
        let errorPrefix: String
    }

    private let context: JSContext
    private let cancellationCheck: () throws -> Void
    private let maximumDuration: TimeInterval
    private let maximumSteps: Int
    private let startedAt: TimeInterval
    private var exhaustion: Exhaustion?
    private var names: Names?
    private var bindingsInstalled = false
    private var diagnosticScript = ""

    init(
        context: JSContext,
        cancellationCheck: @escaping () throws -> Void,
        maximumDuration: TimeInterval = JavaScriptExecutionBudget.defaultMaximumDuration,
        maximumSteps: Int = JavaScriptExecutionBudget.defaultMaximumSteps
    ) throws {
        guard maximumDuration > 0 else {
            throw RuleEngineError.invalidInput(rule: "", expected: "JavaScript 执行时限必须大于 0")
        }
        guard maximumSteps > 0 else {
            throw RuleEngineError.invalidInput(rule: "", expected: "JavaScript 执行步数上限必须大于 0")
        }
        self.context = context
        self.cancellationCheck = cancellationCheck
        self.maximumDuration = maximumDuration
        self.maximumSteps = maximumSteps
        self.startedAt = Self.threadCPUTime()
    }

    private var deadlineExceeded: Bool {
        Self.threadCPUTime() - startedAt >= maximumDuration
    }

    /// CPU time consumed by the evaluating thread. Wall time spent blocked in a
    /// native bridge or waiting for a core under load is not script execution.
    private static func threadCPUTime() -> TimeInterval {
        var time = timespec()
        guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0 else {
            return ProcessInfo.processInfo.systemUptime
        }
        return TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000
    }

    /// Returns the source with loop and function-entry guards installed.
    func prepare(_ script: String) throws -> String {
        diagnosticScript = script
        try check()
        let names = try ensureBindings(using: script)
        do {
            return try Self.instrument(script, names: names)
        } catch let error as InstrumentationError {
            let failure = Exhaustion.parse(error.message)
            exhaustion = failure
            throw mappedError(failure)
        }
    }

    /// Verifies the budget after an evaluation, even when the script caught the
    /// guard error itself.
    func check() throws {
        if let failure = exhaustion {
            throw mappedError(failure)
        }
        if deadlineExceeded {
            let failure = Exhaustion.deadline
            exhaustion = failure
            throw mappedError(failure)
        }
        do {
            try cancellationCheck()
        } catch {
            let failure = Exhaustion.cancelled(Self.describe(error))
            exhaustion = failure
            throw mappedError(failure)
        }
    }

    private func ensureBindings(using script: String) throws -> Names {
        if bindingsInstalled, let names {
            return names
        }
        let candidate = Self.makeNames(avoiding: script)
        do {
            try install(candidate)
        } catch let error as InstrumentationError {
            let failure = Exhaustion.parse(error.message)
            exhaustion = failure
            throw mappedError(failure)
        } catch {
            let failure = Exhaustion.parse(String(describing: error))
            exhaustion = failure
            throw mappedError(failure)
        }
        names = candidate
        bindingsInstalled = true
        return candidate
    }

    private func install(_ names: Names) throws {
        let nativeCheck: @convention(block) () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.onNativeCheck()
        }
        let nativeExhausted: @convention(block) () -> Void = { [weak self] in
            self?.markStepLimit()
        }
        let errorPrefix = names.errorPrefix
        let nativeInstrument: @convention(block) (String) -> String = { [weak self] source in
            guard let self else {
                return errorPrefix + "JavaScript 执行预算已释放"
            }
            return self.instrumentDynamic(source, errorPrefix: errorPrefix)
        }
        let nativeInstrumentParams: @convention(block) (String) -> String = { [weak self] source in
            guard let self else {
                return errorPrefix + "JavaScript 执行预算已释放"
            }
            return self.instrumentDynamicParameters(source, errorPrefix: errorPrefix)
        }

        context.setObject(nativeCheck, forKeyedSubscript: names.nativeCheck as NSString)
        context.setObject(nativeInstrument, forKeyedSubscript: names.nativeInstrument as NSString)
        context.setObject(nativeInstrumentParams, forKeyedSubscript: names.nativeInstrumentParams as NSString)
        context.setObject(nativeExhausted, forKeyedSubscript: names.nativeExhausted as NSString)

        context.exception = nil
        _ = context.evaluateScript(Self.installScript(names: names, maximumSteps: maximumSteps))
        if let exception = context.exception {
            context.exception = nil
            throw InstrumentationError(
                message: "无法安装 JavaScript 执行预算：\(exception.toString() ?? "unknown")"
            )
        }
    }

    private func onNativeCheck() -> Bool {
        if exhaustion != nil {
            return false
        }
        if deadlineExceeded {
            exhaustion = .deadline
            return false
        }
        do {
            try cancellationCheck()
        } catch {
            exhaustion = .cancelled(Self.describe(error))
            return false
        }
        return true
    }

    private func markStepLimit() {
        if exhaustion == nil {
            exhaustion = .stepLimit
        }
    }

    private func instrumentDynamic(_ source: String, errorPrefix: String) -> String {
        if let error = dynamicSourceError(source) {
            return errorPrefix + error
        }
        guard let names else {
            return errorPrefix + "JavaScript 执行预算尚未安装"
        }
        do {
            return try Self.instrument(source, names: names)
        } catch let error as InstrumentationError {
            return errorPrefix + error.message
        } catch {
            return errorPrefix + String(describing: error)
        }
    }

    private func instrumentDynamicParameters(_ source: String, errorPrefix: String) -> String {
        if let error = dynamicSourceError(source) {
            return errorPrefix + error
        }
        guard let names else {
            return errorPrefix + "JavaScript 执行预算尚未安装"
        }
        do {
            return try Self.instrumentParameters(source, names: names)
        } catch let error as InstrumentationError {
            return errorPrefix + error.message
        } catch {
            return errorPrefix + String(describing: error)
        }
    }

    private func dynamicSourceError(_ source: String) -> String? {
        guard source.utf8.count <= Self.maximumDynamicSourceLength else {
            return "动态 JavaScript 超过长度上限"
        }
        if exhaustion != nil {
            return "JavaScript 执行预算已耗尽"
        }
        if deadlineExceeded {
            exhaustion = .deadline
            return "JavaScript 执行超时"
        }
        do {
            try cancellationCheck()
        } catch {
            exhaustion = .cancelled(Self.describe(error))
            return "JavaScript 执行已取消"
        }
        return nil
    }

    private func mappedError(_ failure: Exhaustion) -> RuleEngineError {
        switch failure {
        case .parse(let detail):
            return .malformedRule(rule: diagnosticScript, detail: detail)
        case .deadline:
            return .resourceLimit(
                rule: diagnosticScript,
                detail: "JavaScript 执行超时（\(Int(maximumDuration.rounded())) 秒）"
            )
        case .stepLimit:
            return .resourceLimit(rule: diagnosticScript, detail: "JavaScript 执行步数超过上限")
        case .cancelled(let detail):
            return .resourceLimit(rule: diagnosticScript, detail: "JavaScript 执行已取消：\(detail)")
        }
    }

    private static func describe(_ error: Error) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return String(describing: error)
    }

    private static func makeNames(avoiding source: String) -> Names {
        for _ in 0..<16 {
            var generator = SystemRandomNumberGenerator()
            let token = String(generator.next(), radix: 16) + String(generator.next(), radix: 16)
            let prefix = "__legado_budget_\(token)"
            guard !source.contains(prefix) else {
                continue
            }
            return names(prefix: prefix)
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return names(prefix: "__legado_budget_\(token)")
    }

    private static func names(prefix: String) -> Names {
        Names(
            check: "\(prefix)_check",
            throwing: "\(prefix)_throw",
            localCheck: "\(prefix)_local_check",
            localThrowing: "\(prefix)_local_throw",
            nativeCheck: "\(prefix)_native_check",
            nativeInstrumentParams: "\(prefix)_native_instrument_params",
            nativeInstrument: "\(prefix)_native_instrument",
            nativeExhausted: "\(prefix)_native_exhausted",
            errorPrefix: "\(prefix)_error_"
        )
    }

    private static func instrument(_ source: String, names: Names) throws -> String {
        try render(plan(for: source), source: source, names: names)
    }

    private static func instrumentParameters(_ source: String, names: Names) throws -> String {
        try render(parameterPlan(for: source), source: source, names: names)
    }

    private static func render(_ plan: InstrumentationPlan, source: String, names: Names) throws -> String {
        let units = Array(source.utf16)
        var pieces: [String] = []
        pieces.reserveCapacity(plan.insertions.count * 2 + 1)
        var cursor = 0
        for insertion in plan.insertions {
            guard insertion.position >= cursor, insertion.position <= units.count else {
                throw InstrumentationError(message: "JavaScript 解析器返回了越界插桩位置")
            }
            if insertion.position > cursor {
                pieces.append(String(decoding: units[cursor..<insertion.position], as: UTF16.self))
            }
            pieces.append(render(insertion.text, names: names))
            cursor = insertion.position
        }
        if cursor < units.count {
            pieces.append(String(decoding: units[cursor...], as: UTF16.self))
        }
        return pieces.joined()
    }

    private static func render(_ text: String, names: Names) -> String {
        var output = text
        output = output.replacingOccurrences(of: "@@CHECK@@", with: names.check)
        output = output.replacingOccurrences(of: "@@THROW@@", with: names.throwing)
        output = output.replacingOccurrences(of: "@@LOCAL@@", with: names.localCheck)
        output = output.replacingOccurrences(of: "@@LOCALTHROW@@", with: names.localThrowing)
        return output
    }

    private static func plan(for source: String) throws -> InstrumentationPlan {
        if let cached = planCache.value(for: source) {
            return cached
        }
        let plan = try instrumenter.plan(for: source)
        planCache.insert(plan, for: source)
        return plan
    }

    private static func parameterPlan(for source: String) throws -> InstrumentationPlan {
        if let cached = parameterPlanCache.value(for: source) {
            return cached
        }
        let plan = try instrumenter.parameterPlan(for: source)
        parameterPlanCache.insert(plan, for: source)
        return plan
    }

    private static let planCache = PlanCache()
    private static let parameterPlanCache = PlanCache()
    private static let instrumenter = JavaScriptInstrumenter()

    private static func installScript(names: Names, maximumSteps: Int) -> String {
        """
        (function (g) {
          "use strict";
          var remaining = \(maximumSteps);
          var ticks = 0;
          var dead = false;

          function \(names.check)() {
            if (dead) return false;
            if (remaining <= 0) {
              dead = true;
              g.\(names.nativeExhausted)();
              return false;
            }
            remaining -= 1;
            ticks += 1;
            if ((ticks & 1023) === 0 && !g.\(names.nativeCheck)()) {
              dead = true;
              return false;
            }
            return true;
          }

          function \(names.throwing)() {
            if (!\(names.check)()) {
              throw { name: "Error", message: "Legado execution budget exhausted" };
            }
          }

          Object.defineProperty(g, "\(names.check)", {
            value: \(names.check), writable: false, configurable: false, enumerable: false
          });
          Object.defineProperty(g, "\(names.throwing)", {
            value: \(names.throwing), writable: false, configurable: false, enumerable: false
          });
          try {
            Object.defineProperty(g, "\(names.nativeCheck)", {
              writable: false, configurable: false, enumerable: false
            });
            Object.defineProperty(g, "\(names.nativeInstrumentParams)", {
              writable: false, configurable: false, enumerable: false
            });
            Object.defineProperty(g, "\(names.nativeInstrument)", {
              writable: false, configurable: false, enumerable: false
            });
            Object.defineProperty(g, "\(names.nativeExhausted)", {
              writable: false, configurable: false, enumerable: false
            });
          } catch (ignored) {}

          function instrumentArgument(source, parameters) {
            var instrumented = parameters
              ? g.\(names.nativeInstrumentParams)(source)
              : g.\(names.nativeInstrument)(source);
            if (instrumented.lastIndexOf("\(names.errorPrefix)", 0) === 0) {
              throw new SyntaxError(instrumented.slice(\(names.errorPrefix.count)));
            }
            return instrumented;
          }

          var ToString = g.String;

          function wrapConstructor(Original) {
            function Wrapped() {
              var args = Array.prototype.slice.call(arguments);
              var last = args.length - 1;
              for (var i = 0; i < args.length; i++) {
                args[i] = instrumentArgument(ToString(args[i]), i !== last);
              }
              return Original.apply(this, args);
            }
            Wrapped.prototype = Original.prototype;
            try {
              Object.defineProperty(Original.prototype, "constructor", {
                value: Wrapped, writable: true, configurable: true
              });
            } catch (ignored) {}
            try {
              Object.defineProperty(Wrapped, "length", {
                value: Original.length, configurable: true
              });
            } catch (ignored) {}
            return Wrapped;
          }

          g.Function = wrapConstructor(g.Function);
          try { wrapConstructor((async function () {}).constructor); } catch (ignored) {}
          try { wrapConstructor((function* () {}).constructor); } catch (ignored) {}
          try { wrapConstructor((async function* () {}).constructor); } catch (ignored) {}

          var OriginalEval = g.eval;
          function LegadoEval(source) {
            if (typeof source !== "string") {
              return OriginalEval(source);
            }
            return OriginalEval(instrumentArgument(source, false));
          }
          g.eval = LegadoEval;
        })(this);
        """
    }
}

private final class PlanCache: @unchecked Sendable {
    private struct Entry {
        let plan: InstrumentationPlan
        let bytes: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var totalBytes = 0
    private let maximumEntries = 32
    private let maximumBytes = 32 * 1024 * 1024

    func value(for key: String) -> InstrumentationPlan? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else {
            return nil
        }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return entry.plan
    }

    func insert(_ plan: InstrumentationPlan, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if let previous = entries[key] {
            totalBytes -= previous.bytes
        }
        let bytes = plan.insertions.reduce(0) { $0 + $1.text.utf8.count }
        let entry = Entry(plan: plan, bytes: bytes)
        entries[key] = entry
        totalBytes += bytes
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
        while order.count > maximumEntries || totalBytes > maximumBytes {
            guard order.count > 1 else {
                break
            }
            let evicted = order.removeFirst()
            if let removed = entries.removeValue(forKey: evicted) {
                totalBytes -= removed.bytes
            }
        }
    }
}

private final class JavaScriptInstrumenter: @unchecked Sendable {
    private let lock = NSLock()
    private var context: JSContext?

    func plan(for source: String) throws -> InstrumentationPlan {
        try plan(for: source, function: "__legadoInstrument")
    }

    func parameterPlan(for source: String) throws -> InstrumentationPlan {
        try plan(for: source, function: "__legadoInstrumentParameters")
    }

    private func plan(for source: String, function name: String) throws -> InstrumentationPlan {
        lock.lock()
        defer { lock.unlock() }
        let context = try parserContext()
        context.exception = nil
        guard let function = context.objectForKeyedSubscript(name),
              !function.isUndefined else {
            throw InstrumentationError(message: "JavaScript 解析器未安装")
        }
        let result = function.call(withArguments: [source])
        if let exception = context.exception {
            context.exception = nil
            throw InstrumentationError(
                message: "JavaScript 解析失败：\(exception.toString() ?? "unknown")"
            )
        }
        guard let json = result?.toString() else {
            throw InstrumentationError(message: "JavaScript 解析器没有返回结果")
        }
        return try Self.plan(from: json, source: source)
    }

    private func parserContext() throws -> JSContext {
        if let context {
            return context
        }
        guard let context = JSContext() else {
            throw InstrumentationError(message: "无法创建 JavaScript 解析上下文")
        }
        context.exception = nil
        _ = context.evaluateScript(AcornJavaScriptParser.source)
        if let exception = context.exception {
            context.exception = nil
            throw InstrumentationError(
                message: "无法加载 JavaScript 解析器：\(exception.toString() ?? "unknown")"
            )
        }
        _ = context.evaluateScript(Self.instrumenterSource)
        if let exception = context.exception {
            context.exception = nil
            throw InstrumentationError(
                message: "无法加载 JavaScript 插桩器：\(exception.toString() ?? "unknown")"
            )
        }
        self.context = context
        return context
    }

    private static func plan(from json: String, source: String) throws -> InstrumentationPlan {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw InstrumentationError(message: "JavaScript 解析器返回了无效结果")
        }
        if let error = root["error"] as? String {
            throw InstrumentationError(message: "JavaScript 解析失败：\(error)")
        }
        guard let raw = root["insertions"] as? [[Any]] else {
            throw InstrumentationError(message: "JavaScript 解析器返回了无效插桩位置")
        }
        let length = source.utf16.count
        var insertions: [InstrumentationPlan.Insertion] = []
        insertions.reserveCapacity(raw.count)
        var cursor = 0
        for item in raw {
            guard item.count >= 2,
                  let number = item[0] as? NSNumber,
                  let text = item[1] as? String else {
                throw InstrumentationError(message: "JavaScript 解析器返回了无效插桩项")
            }
            let position = number.intValue
            guard position >= cursor, position <= length else {
                throw InstrumentationError(message: "JavaScript 解析器返回了越界插桩位置")
            }
            insertions.append(InstrumentationPlan.Insertion(position: position, text: text))
            cursor = position
        }
        return InstrumentationPlan(insertions: insertions)
    }

    private static let instrumenterSource: String = #"""

(function (global) {
  'use strict';

  var acorn = global.acorn;
  var CHECK = '@@CHECK@@';
  var THROW = '@@THROW@@';
  var LOCAL = '@@LOCAL@@';
  var LOCAL_THROW = '@@LOCALTHROW@@';

  function isTriviaCode(c) {
    return c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12 ||
      c === 0xA0 || c === 0xFEFF || c === 0x2028 || c === 0x2029;
  }

  function skipTrivia(source, index) {
    var length = source.length;
    while (index < length) {
      var c = source.charCodeAt(index);
      if (isTriviaCode(c)) { index += 1; continue; }
      if (c === 47 && source.charCodeAt(index + 1) === 47) {
        index += 2;
        while (index < length) {
          var line = source.charCodeAt(index);
          if (line === 10 || line === 13 || line === 0x2028 || line === 0x2029) break;
          index += 1;
        }
        continue;
      }
      if (c === 47 && source.charCodeAt(index + 1) === 42) {
        index += 2;
        while (index < length &&
               !(source.charCodeAt(index) === 42 && source.charCodeAt(index + 1) === 47)) {
          index += 1;
        }
        index += 2;
        continue;
      }
      break;
    }
    return index;
  }

  function afterForOpenParen(source, start) {
    var index = start + 3;
    index = skipTrivia(source, index);
    if (source.charCodeAt(index) !== 40) {
      var found = source.indexOf('(', index);
      index = found < 0 ? index : found;
    }
    return index + 1;
  }
  function afterDirectives(list, fallback) {
    var position = fallback;
    for (var i = 0; i < list.length; i++) {
      var statement = list[i];
      if (statement && statement.type === 'ExpressionStatement' &&
          typeof statement.directive === 'string') {
        position = statement.end;
      } else {
        break;
      }
    }
    return position;
  }



  function instrument(source, visitRoot) {
    var insertions = [];
    var sequence = 0;
    var aliases = [];

    function insert(position, text) {
      insertions.push([position, text, sequence]);
      sequence += 1;
    }

    function currentCheck() {
      return aliases.length > 0 ? aliases[aliases.length - 1].check : CHECK;
    }

    function currentThrow() {
      return aliases.length > 0 ? aliases[aliases.length - 1].throwName : THROW;
    }

    function entryText() {
      return currentThrow() + '();';
    }

    function loopGuardText() {
      return 'if(!' + currentCheck() + '())break;';
    }

    function afterDirectives(list, fallback) {
      var position = fallback;
      for (var i = 0; i < list.length; i++) {
        var statement = list[i];
        if (statement && statement.type === 'ExpressionStatement' &&
            typeof statement.directive === 'string') {
          position = statement.end;
        } else {
          break;
        }
      }
      return position;
    }

    function guardTest(test) {
      insert(test.start, currentCheck() + '()&&(');
      insert(test.end, ')');
    }

    function guardBlockBody(block) {
      insert(afterDirectives(block.body, block.start + 1), entryText());
    }

    function guardSingleBody(body) {
      if (body.type === 'BlockStatement') {
        insert(body.start + 1, loopGuardText());
      } else {
        insert(body.start, '{' + loopGuardText());
        insert(body.end, '}');
      }
    }

    function visit(node, parent) {
      if (!node || typeof node.type !== 'string') return;
      switch (node.type) {
        case 'Program':
          for (var p = 0; p < node.body.length; p++) visit(node.body[p], node);
          return;
        case 'WithStatement': {
          visit(node.object, node);
          var alias = { check: LOCAL, throwName: LOCAL_THROW };
          if (node.body.type === 'BlockStatement') {
            insert(node.body.start + 1,
              'const ' + LOCAL + '=[].constructor.constructor("return ' + CHECK + '")();' +
              'const ' + LOCAL_THROW + '=function(){if(!' + LOCAL + '())throw{name:"Error",message:"Legado execution budget exhausted"};};');
            aliases.push(alias);
            visit(node.body, node);
            aliases.pop();
          } else {
            insert(node.body.start,
              '{const ' + LOCAL + '=[].constructor.constructor("return ' + CHECK + '")();' +
              'const ' + LOCAL_THROW + '=function(){if(!' + LOCAL + '())throw{name:"Error",message:"Legado execution budget exhausted"};};');
            insert(node.body.end, '}');
            aliases.push(alias);
            visit(node.body, node);
            aliases.pop();
          }
          return;
        }
        case 'FunctionDeclaration':
        case 'FunctionExpression':
        case 'ArrowFunctionExpression':
          for (var d = 0; d < node.params.length; d++) visit(node.params[d], node);
          if (node.body.type === 'BlockStatement') {
            insert(afterDirectives(node.body.body, node.body.start + 1), entryText());
            visit(node.body, node);
          } else {
            insert(node.body.start, '(' + currentThrow() + '(),');
            insert(node.body.end, ')');
            visit(node.body, node);
          }
          return;
        case 'ForStatement': {
          if (node.init) visit(node.init, node);
          if (node.test) {
            guardTest(node.test);
            visit(node.test, node);
          } else {
            var from = node.init ? node.init.end : afterForOpenParen(source, node.start);
            var semi = skipTrivia(source, from);
            if (source.charCodeAt(semi) !== 59) semi = source.indexOf(';', from);
            if (semi < 0) throw new Error('cannot locate for(;;) header');
            insert(semi + 1, currentCheck() + '()');
          }
          if (node.update) visit(node.update, node);
          if (node.body) visit(node.body, node);
          return;
        }
        case 'WhileStatement':
        case 'DoWhileStatement':
          guardTest(node.test);
          visit(node.test, node);
          visit(node.body, node);
          return;
        case 'ForInStatement':
        case 'ForOfStatement':
          visit(node.left, node);
          visit(node.right, node);
          if (node.body) {
            guardSingleBody(node.body);
            visit(node.body, node);
          }
          return;
        default:
          for (var key in node) {
            if (key === 'type' || key === 'start' || key === 'end' ||
                key === 'loc' || key === 'range' || key === 'regex') continue;
            var value = node[key];
            if (Array.isArray(value)) {
              for (var i = 0; i < value.length; i++) {
                if (value[i] && typeof value[i].type === 'string') visit(value[i], node);
              }
            } else if (value && typeof value.type === 'string') {
              visit(value, node);
            }
          }
          return;
      }
    }

    var ast = acorn.parse(source, {
      ecmaVersion: 'latest',
      allowHashBang: true,
      allowReturnOutsideFunction: true,
      allowAwaitOutsideFunction: true,
      allowImportExportEverywhere: false
    });
    if (visitRoot) {
      visitRoot(ast, function (node, parent) { visit(node, parent); });
    } else {
      visit(ast, null);
    }
    insertions.sort(function (a, b) {
      return a[0] - b[0] || a[2] - b[2];
    });
    for (var i = 0; i < insertions.length; i++) {
      insertions[i] = [insertions[i][0], insertions[i][1]];
    }
    return { insertions: insertions };
  }

  var PARAMETER_PREFIX = 'function __legadoParameters(';

  function instrumentParameters(source) {
    var insertions = [];
    var sequence = 0;
    var aliases = [];
    var originalLength = source.length;
    source = PARAMETER_PREFIX + source + '\n) {}';

    function insert(position, text) {
      insertions.push([position, text, sequence]);
      sequence += 1;
    }

    function currentCheck() {
      return aliases.length > 0 ? aliases[aliases.length - 1].check : CHECK;
    }

    function currentThrow() {
      return aliases.length > 0 ? aliases[aliases.length - 1].throwName : THROW;
    }

    function visit(node, parent) {
      if (!node || typeof node.type !== 'string') return;
      switch (node.type) {
        case 'WithStatement': {
          visit(node.object, node);
          var alias = { check: LOCAL, throwName: LOCAL_THROW };
          if (node.body.type === 'BlockStatement') {
            insert(node.body.start + 1,
              'const ' + LOCAL + '=[].constructor.constructor("return ' + CHECK + '")();' +
              'const ' + LOCAL_THROW + '=function(){if(!' + LOCAL + '())throw{name:"Error",message:"Legado execution budget exhausted"};};');
            aliases.push(alias);
            visit(node.body, node);
            aliases.pop();
          } else {
            insert(node.body.start,
              '{const ' + LOCAL + '=[].constructor.constructor("return ' + CHECK + '")();' +
              'const ' + LOCAL_THROW + '=function(){if(!' + LOCAL + '())throw{name:"Error",message:"Legado execution budget exhausted"};};');
            insert(node.body.end, '}');
            aliases.push(alias);
            visit(node.body, node);
            aliases.pop();
          }
          return;
        }
        case 'FunctionDeclaration':
        case 'FunctionExpression':
        case 'ArrowFunctionExpression':
          for (var d = 0; d < node.params.length; d++) visit(node.params[d], node);
          if (node.body.type === 'BlockStatement') {
            insert(afterDirectives(node.body.body, node.body.start + 1), currentThrow() + '();');
            visit(node.body, node);
          } else {
            insert(node.body.start, '(' + currentThrow() + '(),');
            insert(node.body.end, ')');
            visit(node.body, node);
          }
          return;
        case 'ForStatement': {
          if (node.init) visit(node.init, node);
          if (node.test) {
            insert(node.test.start, currentCheck() + '()&&(');
            insert(node.test.end, ')');
            visit(node.test, node);
          } else {
            var from = node.init ? node.init.end : afterForOpenParen(source, node.start);
            var semi = skipTrivia(source, from);
            if (source.charCodeAt(semi) !== 59) semi = source.indexOf(';', from);
            if (semi < 0) throw new Error('cannot locate for(;;) header');
            insert(semi + 1, currentCheck() + '()');
          }
          if (node.update) visit(node.update, node);
          if (node.body) visit(node.body, node);
          return;
        }
        case 'WhileStatement':
        case 'DoWhileStatement':
          insert(node.test.start, currentCheck() + '()&&(');
          insert(node.test.end, ')');
          visit(node.test, node);
          visit(node.body, node);
          return;
        case 'ForInStatement':
        case 'ForOfStatement':
          visit(node.left, node);
          visit(node.right, node);
          if (node.body) {
            var guard = 'if(!' + currentCheck() + '())break;';
            if (node.body.type === 'BlockStatement') {
              insert(node.body.start + 1, guard);
            } else {
              insert(node.body.start, '{' + guard);
              insert(node.body.end, '}');
            }
            visit(node.body, node);
          }
          return;
        default:
          for (var key in node) {
            if (key === 'type' || key === 'start' || key === 'end' ||
                key === 'loc' || key === 'range' || key === 'regex') continue;
            var value = node[key];
            if (Array.isArray(value)) {
              for (var i = 0; i < value.length; i++) {
                if (value[i] && typeof value[i].type === 'string') visit(value[i], node);
              }
            } else if (value && typeof value.type === 'string') {
              visit(value, node);
            }
          }
          return;
      }
    }

    var ast = acorn.parse(source, {
      ecmaVersion: 'latest',
      allowHashBang: true,
      allowReturnOutsideFunction: true,
      allowAwaitOutsideFunction: true,
      allowImportExportEverywhere: false
    });
    var fn = ast.body[0];
    for (var p = 0; p < fn.params.length; p++) visit(fn.params[p], fn);
    insertions.sort(function (a, b) {
      return a[0] - b[0] || a[2] - b[2];
    });
    for (var i = 0; i < insertions.length; i++) {
      var position = insertions[i][0] - PARAMETER_PREFIX.length;
      if (position < 0 || position > originalLength) {
        throw new Error('parameter insertion outside source');
      }
      insertions[i] = [position, insertions[i][1]];
    }
    return { insertions: insertions };
  }

  global.__legadoInstrument = function (source) {
    try {
      return JSON.stringify(instrument(source, null));
    } catch (error) {
      return JSON.stringify({ error: String(error && error.message ? error.message : error) });
    }
  };

  global.__legadoInstrumentParameters = function (source) {
    try {
      return JSON.stringify(instrumentParameters(source));
    } catch (error) {
      return JSON.stringify({ error: String(error && error.message ? error.message : error) });
    }
  };
})(this);
"""#
}
