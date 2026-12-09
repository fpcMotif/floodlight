import { defineNativeContainer, defineNativeView } from "effect-swiftui"
import type { ClipEntry, PanelMode, ResultRow } from "./contract"
import type { Chip } from "./logic"

// Names, props and events match the Swift registrations listed in effect-app/README.md.

export type ListEvent = { readonly select: number } | { readonly open: number }

export const Panel = defineNativeContainer<{ mode: PanelMode; expanded: boolean }>("Panel")

export const SearchBar = defineNativeContainer<
  { mode: PanelMode; query: string; ghost: string; keyChip: string },
  "clear"
>("SearchBar")

export const FilterBar = defineNativeView<{ title: string; chips: readonly Chip[]; selected: string }, string>("FilterBar")

export const ResultList = defineNativeView<
  { rows: readonly ResultRow[]; selected: number; topHit: boolean; shortcuts: boolean },
  ListEvent
>("ResultList")

export const EmptyState = defineNativeView<{ title: string; detail: string }>("EmptyState")

export interface FooterChip {
  readonly label: string
  readonly key: string
  readonly enabled: boolean
}
export const Footer = defineNativeView<{ summary: string; chips: readonly FooterChip[] }, number>("Footer")

export const BoardList = defineNativeView<{ entries: readonly ClipEntry[]; selected: number }, ListEvent>("BoardList")

export const BoardInspector = defineNativeView<{ id: number | null }>("BoardInspector")
