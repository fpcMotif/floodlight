import { nativeCall, nativeStream } from "effect-swiftui/services"
import * as Effect from "effect/Effect"
import * as Schema from "effect/Schema"
import * as Stream from "effect/Stream"

/** Calls a Swift service method and decodes its reply. */
export const call = <S extends Schema.Top>(service: string, method: string, input: unknown, reply: S) =>
  nativeCall(service, method, input).pipe(
    Effect.flatMap(value => Schema.decodeUnknownEffect(reply)(value)),
    Effect.mapError(error => String(error))
  )

/** Sends a call whose reply carries nothing. */
export const tell = (service: string, method: string, input: unknown = null) =>
  nativeCall(service, method, input).pipe(Effect.asVoid, Effect.mapError(error => String(error)))

/** A Swift stream whose elements are decoded with `item`; a bad element ends the stream with a defect. */
export const listen = <S extends Schema.Top>(service: string, method: string, input: unknown, item: S) =>
  nativeStream(service, method, input).pipe(
    Stream.mapEffect(value => Schema.decodeUnknownEffect(item)(value)),
    Stream.orDie
  )
