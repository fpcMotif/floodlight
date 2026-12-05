import * as Cause from "effect/Cause"
import * as Effect from "effect/Effect"
import * as Queue from "effect/Queue"
import * as Stream from "effect/Stream"

interface ServiceBridge {
  __suServiceCall(name: string, method: string, input: string): string
  __suServiceListen(name: string, method: string, input: string, callback: (kind: "value" | "end" | "failure", data: string) => void): number
  __suServiceStop(id: number): void
}
const bridge = () => {
  const native = globalThis as typeof globalThis & Partial<ServiceBridge>
  if (!native.__suServiceCall) throw new Error("This surface has no native services installed")
  return native as ServiceBridge
}
const call = (name: string, method: string, input: unknown): unknown =>
  JSON.parse(bridge().__suServiceCall(name, method, JSON.stringify(input)))
const listen = (name: string, method: string, input: unknown, callback: Parameters<ServiceBridge["__suServiceListen"]>[3]) => {
  const native = bridge()
  const id = native.__suServiceListen(name, method, JSON.stringify(input), callback)
  return () => native.__suServiceStop(id)
}

export class NativeServiceError extends Error {
  readonly _tag = "NativeServiceError"
  constructor(readonly service: string, readonly method: string, cause: unknown) {
    super(`${service}.${method}: ${String(cause)}`, { cause })
  }
}

/** Native replies are untrusted data; use a Schema before consuming an app-defined payload. */
export const nativeCall = (name: string, method: string, input: unknown = null) => Effect.try({
  try: () => call(name, method, input), catch: cause => new NativeServiceError(name, method, cause)
})

/** A cold stream. Interruption detaches the JS callback and cancels the Swift operation. */
export const nativeStream = (name: string, method: string, input: unknown = null) =>
  Stream.callback<unknown, NativeServiceError>(queue => Effect.acquireRelease(Effect.try({
    try: () => listen(name, method, input, (kind, data) => {
      const fail = (cause: unknown) => Queue.failCauseUnsafe(queue, Cause.fail(new NativeServiceError(name, method, cause)))
      if (kind === "end") Queue.endUnsafe(queue)
      else if (kind === "failure") fail(data)
      else if (!Queue.offerUnsafe(queue, JSON.parse(data))) fail("consumer exceeded native stream buffer")
    }), catch: cause => new NativeServiceError(name, method, cause)
  }), stop => Effect.sync(stop)), { bufferSize: 64 })
