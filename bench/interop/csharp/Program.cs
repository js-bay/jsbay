using System.Diagnostics;
using JsBay;

const int Iterations = 1000;
const int Warmup = 100;
static long Measure(Action action, int n = Iterations) { for (var i = 0; i < Warmup; i++) action(); var timer = Stopwatch.StartNew(); for (var i = 0; i < n; i++) action(); return timer.ElapsedTicks * 1_000_000_000L / Stopwatch.Frequency; }
static void EvalNumber(TurnScope scope, string source)
{
    var mark = scope.Mark();
    try
    {
        var value = scope.Evaluate(source, "interop.js");
        if (!TurnScope.TryAsNumber(value, out var number))
        {
            number = scope.ToNumber(value);
        }
        if (number != 42) throw new InvalidOperationException("unexpected result");
    }
    finally
    {
        scope.Rewind(mark);
    }
}
using var engine = new Engine(810001);
using var binding = engine.BindLocal("benchCallback", (_, _, _) => TurnScope.Int32(42));
var eval = engine.WithTurn(scope => Measure(() => EvalNumber(scope, "var n=0; for(var i=0;i<64;i++)n+=i; 42")));
var callback = engine.WithTurn(scope => Measure(() => EvalNumber(scope, "benchCallback()")));
var textJson = engine.WithTurn(scope => Measure(() =>
{
    var mark = scope.Mark();
    try
    {
        var value = scope.Evaluate("({text:'public interop',count:42})", "text-json.js");
        if (scope.ToJson(value) != "{\"text\":\"public interop\",\"count\":42}") throw new InvalidOperationException("unexpected JSON");
    }
    finally
    {
        scope.Rewind(mark);
    }
}));
var bytes = Enumerable.Repeat((byte)7, 4096).ToArray();
var buffer = engine.WithTurn(scope => Measure(() =>
{
    var mark = scope.Mark();
    try
    {
        var value = scope.NewArrayBuffer(bytes);
        if (!scope.CopyBuffer(value).SequenceEqual(bytes)) throw new InvalidOperationException("buffer mismatch");
    }
    finally
    {
        scope.Rewind(mark);
    }
}));
engine.Close();
Action lifecycleOperation = () =>
{
    using var valueEngine = new Engine(820000 + Random.Shared.Next(100000));
    valueEngine.WithTurn(scope => EvalNumber(scope, "42"));
};
for (var i = 0; i < Warmup; i++) lifecycleOperation();
var lifecycleTimer = Stopwatch.StartNew();
for (var i = 0; i < 100; i++) lifecycleOperation();
var lifecycle = lifecycleTimer.ElapsedTicks * 1_000_000_000L / Stopwatch.Frequency;
Console.WriteLine($"{eval} {callback} {textJson} {buffer} {lifecycle}");
