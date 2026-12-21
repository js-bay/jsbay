package bench

import io.jsbay.Engine
import io.jsbay.TurnScope
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

object KotlinBatchBench {
    private inline fun measureNs(iters: Int, body: () -> Double): Pair<Long, Double> {
        var best = Long.MAX_VALUE
        var sum = 0.0
        for (sample in 0 until 5) {
            val t0 = System.nanoTime()
            var acc = 0.0
            for (it in 0 until iters) {
                acc += body()
            }
            val dt = System.nanoTime() - t0
            if (dt < best) best = dt
            sum += acc
        }
        return best to sum
    }

    @JvmStatic
    fun main(args: Array<String>) {
        val backend = if (args.isNotEmpty()) args[0] else "quickjs_ng"
        val sizes = intArrayOf(1, 16, 64, 65, 256, 1024)
        var checksum = 0.0
        Engine(1).use { engine ->
            engine.createKey("x").use { kx ->
                engine.createKey("y").use { ky ->
                    val keys = arrayOf(kx, ky)
                    val fullRows = DoubleArray(1024 * 2) { ((it % 97) + 1) * 0.25 }
                    val directBuf =
                        ByteBuffer.allocateDirect(1024 * 2 * 8).order(ByteOrder.nativeOrder())
                    directBuf.asDoubleBuffer().put(fullRows)
                    engine.withTurn { scope ->
                        scope.evaluate(
                            "globalThis.f2 = function(a, b) { return a + b; }; globalThis.r2 = function(o) { return o.x + o.y; }; true;",
                            "batch.js",
                        )
                        val g = scope.global()
                        val f2 = scope.get(g, "f2")
                        val r2 = scope.get(g, "r2")
                        val pair = DoubleArray(2)

                        for (n in sizes) {
                            val iters = if (n <= 16) 4000 else if (n <= 65) 1500 else if (n <= 256) 600 else 250
                            val warmup = iters / 5
                            val slice = fullRows.copyOf(n * 2)

                            for (w in 0 until warmup) {
                                for (i in 0 until n) {
                                    val m = scope.mark()
                                    val obj = scope.newObject()
                                    scope.setKey(obj, kx, TurnScope.number(slice[i * 2]))
                                    scope.setKey(obj, ky, TurnScope.number(slice[i * 2 + 1]))
                                    val out = scope.call(r2, g, obj)
                                    checksum += scope.numberValue(out)
                                    scope.rewind(m)
                                }
                            }
                            val (turnNs, turnAcc) =
                                measureNs(iters) {
                                    var acc = 0.0
                                    for (i in 0 until n) {
                                        val m = scope.mark()
                                        val obj = scope.newObject()
                                        scope.setKey(obj, kx, TurnScope.number(slice[i * 2]))
                                        scope.setKey(obj, ky, TurnScope.number(slice[i * 2 + 1]))
                                        val out = scope.call(r2, g, obj)
                                        acc += scope.numberValue(out)
                                        scope.rewind(m)
                                    }
                                    acc
                                }
                            checksum += turnAcc
                            println(
                                """{"runner":"jvm_kotlin","backend":"$backend","mode":"turn_loop","n":$n,"iters":$iters,"ns_per_row":${String.format(Locale.US, "%.3f", turnNs.toDouble() / (iters.toDouble() * n))}}""",
                            )

                            for (w in 0 until warmup) {
                                for (i in 0 until n) {
                                    pair[0] = slice[i * 2]
                                    pair[1] = slice[i * 2 + 1]
                                    checksum += scope.recordCallNumber(r2, g, keys, pair, true)
                                }
                            }
                            val (recNs, recAcc) =
                                measureNs(iters) {
                                    var acc = 0.0
                                    for (i in 0 until n) {
                                        pair[0] = slice[i * 2]
                                        pair[1] = slice[i * 2 + 1]
                                        acc += scope.recordCallNumber(r2, g, keys, pair, true)
                                    }
                                    acc
                                }
                            checksum += recAcc
                            println(
                                """{"runner":"jvm_kotlin","backend":"$backend","mode":"record_call_loop","n":$n,"iters":$iters,"ns_per_row":${String.format(Locale.US, "%.3f", recNs.toDouble() / (iters.toDouble() * n))}}""",
                            )

                            for (w in 0 until warmup) {
                                checksum += scope.recordCallManyNumber(r2, g, keys, slice, n, 2, true)
                            }
                            val (recManyNs, recManyAcc) =
                                measureNs(iters) {
                                    scope.recordCallManyNumber(r2, g, keys, slice, n, 2, true)
                                }
                            checksum += recManyAcc
                            println(
                                """{"runner":"jvm_kotlin","backend":"$backend","mode":"record_call_many","n":$n,"iters":$iters,"ns_per_row":${String.format(Locale.US, "%.3f", recManyNs.toDouble() / (iters.toDouble() * n))}}""",
                            )

                            for (w in 0 until warmup) {
                                checksum += scope.recordCallManyNumber(r2, g, keys, directBuf, n, 2, 0, true)
                            }
                            val (recBufNs, recBufAcc) =
                                measureNs(iters) {
                                    scope.recordCallManyNumber(r2, g, keys, directBuf, n, 2, 0, true)
                                }
                            checksum += recBufAcc
                            println(
                                """{"runner":"jvm_kotlin","backend":"$backend","mode":"record_call_many_buffer","n":$n,"iters":$iters,"ns_per_row":${String.format(Locale.US, "%.3f", recBufNs.toDouble() / (iters.toDouble() * n))}}""",
                            )

                            for (w in 0 until warmup) {
                                checksum += scope.callManyNumber(f2, g, slice, 2, true)
                            }
                            val (callManyNs, callManyAcc) =
                                measureNs(iters) {
                                    scope.callManyNumber(f2, g, slice, 2, true)
                                }
                            checksum += callManyAcc
                            println(
                                """{"runner":"jvm_kotlin","backend":"$backend","mode":"call_many","n":$n,"iters":$iters,"ns_per_row":${String.format(Locale.US, "%.3f", callManyNs.toDouble() / (iters.toDouble() * n))}}""",
                            )
                        }
                    }
                }
            }
        }
        System.err.println("jvm_kotlin checksum=$checksum")
    }
}
