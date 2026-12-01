// Import effect-swiftui/runtime first: Effect constructs UTF-8 codecs during module evaluation.
import { TextDecoder, TextEncoder } from "text-encoding-utf-8/src/encoding.js"

globalThis.TextEncoder ??= TextEncoder
globalThis.TextDecoder ??= TextDecoder
