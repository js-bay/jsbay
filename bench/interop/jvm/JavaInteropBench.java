package io.jsbay.interop;

import io.jsbay.Engine;
import io.jsbay.TurnScope;
import io.jsbay.Value;
import io.jsbay.ValueKind;

public final class JavaInteropBench {
  private static final int WARMUP = 100;
  private static final int ITERATIONS = 1000;
  private static final int PAYLOAD_BYTES = 4096;

  private static long elapsed(Runnable action, int count) {
    for (int index = 0; index < WARMUP; ++index) action.run();
    long started = System.nanoTime();
    for (int index = 0; index < count; ++index) action.run();
    return System.nanoTime() - started;
  }

  private static long lifecycle() {
    for (int index = 0; index < WARMUP; ++index) {
      try (Engine engine = new Engine(2_300_000 + index)) {
        engine.withTurn(
            scope -> {
              if (scope.numberValue(scope.evaluate("42", "interop.js")) != 42.0)
                throw new IllegalStateException("unexpected benchmark result");
              return null;
            });
      }
    }
    long started = System.nanoTime();
    for (int index = 0; index < 100; ++index) {
      try (Engine engine = new Engine(2_310_000 + index)) {
        engine.withTurn(
            scope -> {
              if (scope.numberValue(scope.evaluate("42", "interop.js")) != 42.0)
                throw new IllegalStateException("unexpected benchmark result");
              return null;
            });
      }
    }
    return System.nanoTime() - started;
  }

  public static void main(String[] args) {
    try (Engine engine = new Engine(2_200_001);
        Value callback = engine.bindLocal("benchCallback", (s, self, a) -> TurnScope.int32(42))) {
      long eval =
          engine.withTurn(
              scope ->
                  elapsed(
                      () -> {
                        long mark = scope.mark();
                        long v =
                            scope.evaluate(
                                "var n=0; for(var i=0;i<64;i++)n+=i; 42", "interop.js");
                        if (scope.numberValue(v) != 42.0)
                          throw new IllegalStateException("unexpected benchmark result");
                        scope.rewind(mark);
                      },
                      ITERATIONS));
      long hostCallback =
          engine.withTurn(
              scope -> {
                long fn = scope.get(scope.global(), "benchCallback");
                return elapsed(
                    () -> {
                      if (scope.numberValue(scope.call(fn)) != 42.0)
                        throw new IllegalStateException("unexpected callback result");
                    },
                    ITERATIONS);
              });
      long textJson =
          engine.withTurn(
              scope ->
                  elapsed(
                      () -> {
                        long mark = scope.mark();
                        long value =
                            scope.evaluate("({text:'public interop',count:42})", "text-json.js");
                        if (!scope
                            .jsonString(value)
                            .equals("{\"text\":\"public interop\",\"count\":42}"))
                          throw new IllegalStateException("unexpected JSON");
                        scope.rewind(mark);
                      },
                      ITERATIONS));
      byte[] input = new byte[PAYLOAD_BYTES];
      java.util.Arrays.fill(input, (byte) 7);
      long bufferCopy =
          engine.withTurn(
              scope ->
                  elapsed(
                      () -> {
                        long mark = scope.mark();
                        long value = scope.arrayBuffer(input);
                        if (!java.util.Arrays.equals(scope.copyBuffer(value), input)) {
                          throw new IllegalStateException("buffer mismatch");
                        }
                        scope.rewind(mark);
                      },
                      ITERATIONS));
      long life = lifecycle();
      if (callback.kind() != ValueKind.FUNCTION) {
        throw new IllegalStateException("callback closed unexpectedly");
      }
      System.out.printf("%d %d %d %d %d%n", eval, hostCallback, textJson, bufferCopy, life);
    }
  }
}
