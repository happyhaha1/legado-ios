import Foundation
import JavaScriptCore
import Testing
@testable import LegadoCore

private func makeContext() throws -> JSContext {
    try #require(JSContext())
}

private func makeBudget(
    context: JSContext,
    steps: Int = 20_000,
    duration: TimeInterval = 10
) throws -> JavaScriptExecutionBudget {
    try JavaScriptExecutionBudget(
        context: context,
        cancellationCheck: {},
        maximumDuration: duration,
        maximumSteps: steps
    )
}

private func resourceLimitCode(_ error: Error) -> String? {
    (error as? RuleEngineError)?.diagnostic.code
}

@Test func keepsFiniteLoopAndCompletionValue() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)
    let prepared = try budget.prepare("var n = 0; for (;;) { n++; if (n === 3) break; } n")
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(value?.toInt32() == 3)
}

@Test func stopsInfiniteWhileEvenWhenCaught() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 2_000)
    let prepared = try budget.prepare("try { while (true) {} } catch (error) {} 7")
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 7)
    do {
        try budget.check()
        Issue.record("expected the exhausted budget to fail after evaluation")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func stopsInfiniteForWithEmptyHeader() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 2_000)
    let prepared = try budget.prepare("for(/* no test */;;){}")
    _ = context.evaluateScript(prepared)

    do {
        try budget.check()
        Issue.record("expected the exhausted budget to fail after evaluation")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func stopsInfiniteDoWhileAndForIn() throws {
    for script in ["do {} while (true)", "for (var k in {a: 1}) { while (true) {} }"] {
        let context = try makeContext()
        let budget = try makeBudget(context: context, steps: 1_500)
        _ = context.evaluateScript(try budget.prepare(script))
        do {
            try budget.check()
            Issue.record("expected infinite loop to exhaust the budget")
        } catch {
            #expect(resourceLimitCode(error) == "rule.resource_limit")
        }
    }
}

@Test func stopsRecursiveFunctionEntry() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 500)
    let prepared = try budget.prepare("function f(n) { return n <= 0 ? 0 : 1 + f(n - 1); } f(100000)")
    _ = context.evaluateScript(prepared)

    do {
        try budget.check()
        Issue.record("expected recursive entry guards to exhaust the budget")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func instrumentsUnbracedLoopsAndLabels() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)
    let prepared = try budget.prepare(
        """
        var total = 0;
        outer: for (var i = 0; i < 3; i++) for (var j = 0; j < 3; j++) {
            if (j === 2) continue outer;
            total += i + j;
        }
        var keyTotal = 0;
        for (var key in {a: 1, b: 2}) keyTotal += 1;
        for (var value of [3, 4]) keyTotal += value;
        total + keyTotal
        """
    )
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(value?.toInt32() == 18)
}

@Test func leavesLoopTextInStringsCommentsAndRegexAlone() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)
    let script = #"""
    var text = "for(;;) while(true)";
    // while(true) for(;;)
    var expression = /for\(;;\)/;
    text
    """#
    let prepared = try budget.prepare(script)
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(prepared.contains("\"for(;;) while(true)\""))
    #expect(prepared.contains("// while(true) for(;;)"))
    #expect(prepared.contains(#"/for\(;;\)/"#))
    #expect(value?.toString() == "for(;;) while(true)")
}

@Test func lexicalGuardSurvivesWithProxy() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare(
        "with (new Proxy({}, { has: function() { return true; }, get: function() { return 1; } })) { for (;;) {} }"
    )
    _ = context.evaluateScript(prepared)

    do {
        try budget.check()
        Issue.record("expected the with proxy not to hide the loop guard")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func instrumentsDirectEvalBody() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare("eval('while (true) {}'); 5")
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 5)
    do {
        try budget.check()
        Issue.record("expected eval body instrumentation to exhaust the budget")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func instrumentsFunctionConstructorBody() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare("new Function('while (true) {}')(); 6")
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 6)
    do {
        try budget.check()
        Issue.record("expected Function body instrumentation to exhaust the budget")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func blocksFunctionConstructorAlias() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare("[].constructor.constructor('while (true) {}')(); 8")
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 8)
    do {
        try budget.check()
        Issue.record("expected Function.prototype.constructor alias to be wrapped")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func blocksReachableFunctionFamilyConstructors() throws {
    let scripts = [
        "var F = (function () {}).constructor; F('while (true) {}')(); 9",
        "var F = (async function () {}).constructor; F('while (true) {}')(); 10",
        "var F = (function* () {}).constructor; F('while (true) {}')().next(); 11",
        "var F = (async function* () {}).constructor; F('while (true) {}')().next(); 12",
    ]
    for script in scripts {
        let context = try makeContext()
        let budget = try makeBudget(context: context, steps: 1_000)
        _ = context.evaluateScript(try budget.prepare(script))
        do {
            try budget.check()
            Issue.record("expected reachable constructor to be wrapped")
        } catch {
            #expect(resourceLimitCode(error) == "rule.resource_limit")
        }
    }
}

@Test func instrumentsFunctionConstructorParameters() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare(
        "try { new Function('a = (function () { for (;;) {} })()', 'return 7')(); } catch (error) {} 13"
    )
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 13)
    do {
        try budget.check()
        Issue.record("expected Function parameter defaults to be instrumented")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func preservesLiteralInstrumentationMarkers() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)
    let script = #"""
    var text = "@@CHECK@@ @@THROW@@ @@LOCAL@@ @@LOCALTHROW@@";
    // @@CHECK@@ @@THROW@@ @@LOCAL@@ @@LOCALTHROW@@
    text
    """#
    let prepared = try budget.prepare(script)
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(value?.toString() == "@@CHECK@@ @@THROW@@ @@LOCAL@@ @@LOCALTHROW@@")
}

@Test func rejectsOversizedDynamicSource() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare(
        """
        var source = "/*" + "x".repeat(2 * 1024 * 1024) + "*/";
        try { new Function(source); } catch (error) {}
        14
        """
    )
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(value?.toInt32() == 14)
}

@Test func instrumentsFunctionConstructorObjectArguments() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000)
    let prepared = try budget.prepare(
        "new Function({toString: function () { return 'while (true) {}' }})(); 15"
    )
    let value = context.evaluateScript(prepared)

    #expect(value?.toInt32() == 15)
    do {
        try budget.check()
        Issue.record("expected object argument source to be instrumented")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func supportsOriginalSourceLoginEvalPattern() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)
    let prepared = try budget.prepare("var loginUrl = '1 + 2'; (0, eval)(String(loginUrl))")
    let value = context.evaluateScript(prepared)
    try budget.check()

    #expect(value?.toInt32() == 3)
}

@Test func reportsMalformedInputAsRuleError() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context)

    do {
        _ = try budget.prepare("function (")
        Issue.record("expected malformed JavaScript to be rejected")
    } catch {
        #expect((error as? RuleEngineError)?.diagnostic.code == "rule.malformed")
    }
}

@Test func rejectsNonPositiveLimits() throws {
    let context = try makeContext()

    do {
        _ = try JavaScriptExecutionBudget(context: context, cancellationCheck: {}, maximumSteps: 0)
        Issue.record("expected a zero step limit to be rejected")
    } catch {
        #expect((error as? RuleEngineError)?.diagnostic.code == "rule.invalid_input")
    }
    do {
        _ = try JavaScriptExecutionBudget(context: context, cancellationCheck: {}, maximumDuration: 0)
        Issue.record("expected a zero duration to be rejected")
    } catch {
        #expect((error as? RuleEngineError)?.diagnostic.code == "rule.invalid_input")
    }
}

@Test func reusesInstrumentationForRepeatedSource() throws {
    let first = try makeBudget(context: try makeContext())
    let second = try makeBudget(context: try makeContext())
    let source = "var total = 0; for (var i = 0; i < 4; i++) total += i; total"

    let preparedFirst = try first.prepare(source)
    let preparedSecond = try second.prepare(source)

    func normalize(_ source: String) -> String {
        source.replacingOccurrences(
            of: #"__legado_budget_[0-9a-f]+"#,
            with: "NAME",
            options: .regularExpression
        )
    }
    #expect(normalize(preparedFirst) == normalize(preparedSecond))
    #expect(preparedFirst.contains("()&&("))
}

@Test func reportsCancellationExplicitly() throws {
    let context = try makeContext()
    final class Flag: @unchecked Sendable {
        var value = false
    }
    let flag = Flag()
    let budget = try JavaScriptExecutionBudget(
        context: context,
        cancellationCheck: {
            if flag.value { throw CancellationError() }
        },
        maximumDuration: 10,
        maximumSteps: 10_000
    )
    let prepared = try budget.prepare("1 + 1")
    #expect(context.evaluateScript(prepared)?.toInt32() == 2)
    flag.value = true

    do {
        try budget.check()
        Issue.record("expected cancellation to surface as a resource limit")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
    }
}

@Test func ignoresTimeWaitedOutsideTheScript() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000_000, duration: 0.2)

    // A loaded machine or a native bridge can hold the thread far longer than
    // the budget without the script burning any CPU.
    Thread.sleep(forTimeInterval: 0.35)

    let prepared = try budget.prepare("1 + 1")
    try budget.check()
    #expect(context.evaluateScript(prepared)?.toInt32() == 2)
}

@Test func stopsScriptsThatBurnPastTheDeadline() throws {
    let context = try makeContext()
    let budget = try makeBudget(context: context, steps: 1_000_000_000, duration: 0.2)
    let prepared = try budget.prepare("for (;;) {}")

    _ = context.evaluateScript(prepared)

    do {
        try budget.check()
        Issue.record("expected a CPU-burning script to trip the deadline")
    } catch {
        #expect(resourceLimitCode(error) == "rule.resource_limit")
        #expect((error as? RuleEngineError)?.diagnostic.message.contains("JavaScript 执行超时") == true)
    }
}
