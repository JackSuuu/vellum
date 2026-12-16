/// <reference types="vite/client" />
import { createRef } from 'react'
import { flushSync } from 'react-dom'
import { createRoot } from 'react-dom/client'
import { MuyaEditor, type MuyaEditorHandle } from '../../src/renderer/src/components/MuyaEditor'
import './editor.css'

type Doc = { key: string; body: string }
type Settings = { theme: string; fontSize: number; fontFamily: string }
type Message = { kind: 'ready' | 'escape' } | { kind: 'change'; key: string; body: string } | { kind: 'link'; url: string }
type EditorWindow = Window & { webkit?: { messageHandlers?: { vellum?: { postMessage: (message: Message) => void } } } }
const root = createRoot(document.getElementById('editor')!)
const view = createRef<MuyaEditorHandle>()
const post = (message: Message) => (window as EditorWindow).webkit?.messageHandlers?.vellum?.postMessage(message)
let doc: Doc | null = null
let baseline = ''
let lastPosted = ''
let mounting = false
let fade: Animation | undefined
let settings: Settings = { theme: 'system', fontSize: 14, fontFamily: 'sans' }
const apply = () => {
  const html = document.documentElement
  html.dataset.theme = settings.theme
  html.dataset.font = settings.fontFamily
}
function paint() {
  const current = doc
  flushSync(() => root.render(current ? <MuyaEditor cacheParsedNotes ref={view} noteKey={current.key}
    markdown={current.body} fontSize={settings.fontSize} onChange={(body) => {
      const raw = body === baseline ? current.body : body
      if (mounting || current !== doc || raw === lastPosted) return
      lastPosted = raw
      post({ kind: 'change', key: current.key, body: raw })
    }} /> : null))
}
const api = {
  load(next: Doc) {
    mounting = true
    try {
      const switching = doc !== null
      doc = next
      window.scrollTo(0, 0)
      paint()
      baseline = view.current?.flush() ?? ''
      lastPosted = next.body
      fade?.cancel()
      if (switching && !matchMedia('(prefers-reduced-motion: reduce)').matches) {
        // Animation is presentation only: the new editor is already mounted and editable.
        fade = document.querySelector('.editor-host')?.animate([
          { opacity: .72 },
          { opacity: 1 }
        ], { duration: 140, easing: 'cubic-bezier(.2,.65,.35,1)' })
      }
      return next.key
    } finally { mounting = false }
  },
  snapshot() {
    if (!doc || !view.current) return null
    const body = view.current.flush()
    return { key: doc.key, body: body === baseline ? doc.body : body }
  },
  focus: () => view.current?.focus(),
  configure(next: Settings) { settings = next; apply(); paint() }
}
Object.assign(window, { vellumEditor: api })
// Muya uses window.open for explicit link actions; forward only approved schemes.
window.open = (url) => {
  if (typeof url === 'string' && /^(https?:|mailto:)/i.test(url)) post({ kind: 'link', url })
  return null
}
window.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && !e.isComposing && !e.defaultPrevented && !document.querySelector('.mu-float.show')) {
    post({ kind: 'escape' })
  }
})
apply()
post({ kind: 'ready' })
