import { Engine, JsBayStatus, JsBayStatusError, JsException, JsExceptionDetails, PropertyKey, TurnScope, Value } from '../../sdk/harmony';

declare const value: Value;
const jsError: JsException = new JsException(value);
const statusError: JsBayStatusError = new JsBayStatusError(JsBayStatus.InvalidArgument);
const codedError: JsBayStatusError = new JsBayStatusError(JsBayStatus.StaleValue, 'JSBAY_STALE_VALUE');
declare const details: JsExceptionDetails;
void [jsError, statusError, codedError, details];

// @ts-expect-error Engine instances are created with Engine.create.
new Engine();
// @ts-expect-error Values are returned by an Engine or a callback.
new Value();
// @ts-expect-error JavaScript exceptions require an owned Value.
new JsException('message');

declare const engine: Engine;
const byteSource = new Uint8Array([52, 50]);
engine.evaluate(byteSource, 'bytes.js');
engine.evaluate(byteSource.buffer, 'buffer.js', 'cache', 'v1');
engine.evaluate(new DataView(byteSource.buffer), 'view.js');
engine.postScript(byteSource, 'posted.js');
// @ts-expect-error Script sources exclude arbitrary objects.
engine.evaluate({}, 'invalid.js');
const jsonText: string = value.jsonString();
const syncEngine: Engine = Engine.createSynchronous();
const key: PropertyKey = syncEngine.createKey('x');
syncEngine.withTurn((scope: TurnScope): number => {
  const fn = scope.evaluate('(function(a) { return a.x; })');
  const g = scope.global();
  const called = scope.callWithDefaultThis(fn, g);
  const rec = scope.recordCallNumber(fn, g, [key], [1]);
  const recMany = scope.recordCallManyNumber(fn, g, [key], [1], 1, 1);
  const many = scope.callManyNumber(fn, g, [1], 1);
  return called + rec + recMany + many;
});
syncEngine.releaseKey(key);
syncEngine.close();
void jsonText;
