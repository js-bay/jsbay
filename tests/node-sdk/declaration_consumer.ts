import { Engine, type JsBayError, type AsyncHostCallback, type HostValue, type ScriptSource } from '../../sdk/node'

const engine = Engine.create()
const value: HostValue = engine.evaluate('1', 'types.js')
const eventual: Promise<HostValue> = engine.evaluateAsync('Promise.resolve(1)')
const callback: AsyncHostCallback = async value => value
engine.bindAsync('echo', callback)
engine.bind('log', value => { console.log(value) })
engine.bindAsync('done', async () => { await Promise.resolve() })
const error: JsBayError = new Error('native failure')
void [value, error, eventual]
// @ts-expect-error Engines are created by the factory.
new Engine()
// @ts-expect-error JsBayError is a type, not an exported constructor.
new JsBayError()
const byteSource = new Uint8Array([52, 50])
const scriptSource: ScriptSource = byteSource
engine.evaluate(scriptSource)
engine.evaluateValue(new DataView(byteSource.buffer)).close()
engine.evaluateAsync(byteSource.buffer)
engine.postScript(byteSource)
// @ts-expect-error Script sources exclude arbitrary objects.
engine.evaluate({ source: '42' })
engine.close()
