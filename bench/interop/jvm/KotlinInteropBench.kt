package io.jsbay.interop

import io.jsbay.Engine
import io.jsbay.TurnScope
import io.jsbay.ValueKind

private const val WARMUP = 100
private const val ITERATIONS = 1000
private const val PAYLOAD_BYTES = 4096

private fun elapsed(
    count: Int = ITERATIONS,
    operation: () -> Unit,
): Long {
    repeat(WARMUP) { operation() }
    val started = System.nanoTime()
    repeat(count) { operation() }
    return System.nanoTime() - started
}

private fun lifecycle(): Long {
    repeat(WARMUP) { index ->
        Engine(2_100_000 + index).use { engine ->
            engine.withTurn { scope -> check(scope.numberValue(scope.evaluate("42", "interop.js")) == 42.0) }
        }
    }
    val started = System.nanoTime()
    repeat(100) { index ->
        Engine(2_100_100 + index).use { engine ->
            engine.withTurn { scope -> check(scope.numberValue(scope.evaluate("42", "interop.js")) == 42.0) }
        }
    }
    return System.nanoTime() - started
}

fun main() {
    Engine(2_000_001).use { engine ->
        engine.bindLocal("benchCallback") { _, _, _ -> TurnScope.int32(42) }.use { callback ->
            val eval =
                engine.withTurn { scope ->
                    elapsed {
                        val mark = scope.mark()
                        val v = scope.evaluate("var n=0; for(var i=0;i<64;i++)n+=i; 42", "interop.js")
                        check(scope.numberValue(v) == 42.0) { "unexpected benchmark result" }
                        scope.rewind(mark)
                    }
                }
            val hostCallback =
                engine.withTurn { scope ->
                    val fn = scope.get(scope.global(), "benchCallback")
                    elapsed {
                        val v = scope.call(fn)
                        check(scope.numberValue(v) == 42.0) { "unexpected callback result" }
                    }
                }
            val textJson =
                engine.withTurn { scope ->
                    elapsed {
                        val mark = scope.mark()
                        val value = scope.evaluate("({text:'public interop',count:42})", "text-json.js")
                        check(scope.jsonString(value) == "{\"text\":\"public interop\",\"count\":42}") {
                            "unexpected JSON"
                        }
                        scope.rewind(mark)
                    }
                }
            val input = ByteArray(PAYLOAD_BYTES) { 7 }
            val bufferCopy =
                engine.withTurn { scope ->
                    elapsed {
                        val mark = scope.mark()
                        val value = scope.arrayBuffer(input)
                        check(scope.copyBuffer(value).contentEquals(input)) { "buffer mismatch" }
                        scope.rewind(mark)
                    }
                }
            val life = lifecycle()
            check(callback.kind() == ValueKind.FUNCTION) { "callback closed unexpectedly" }
            println("$eval $hostCallback $textJson $bufferCopy $life")
        }
    }
}
