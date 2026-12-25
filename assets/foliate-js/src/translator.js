// Translation modes
export const TranslationMode = {
  OFF: 'off',
  TRANSLATION_ONLY: 'translation-only', 
  ORIGINAL_ONLY: 'original-only',
  BILINGUAL: 'bilingual',
  INTERLINEAR: 'interlinear'
}

// Make TranslationMode globally available for debugging
if (typeof window !== 'undefined') {
  window.TranslationMode = TranslationMode
}

// Translation function that calls Flutter's translation service (single text, fallback)
const translate = async (text) => {
  try {
    const result = await window.flutter_inappwebview.callHandler('translateText', text)
    return result || `Translation failed: ${text}`
  } catch (error) {
    console.error('Translation failed:', error)
    return `Translation error: ${text}`
  }
}

// Batch translation function — sends array of texts in one request
const translateBatch = async (texts, level = 'full', pageInfo = '') => {
  try {
    const jsonStr = JSON.stringify(texts)
    const resultJson = await window.flutter_inappwebview.callHandler('translateBatch', jsonStr, level, pageInfo)
    const results = JSON.parse(resultJson)
    if (Array.isArray(results) && results.length === texts.length) {
      return results
    }
    // Do not fan out into N single requests after a failed batch:
    // it can create retry storms on provider/API errors.
    console.warn('Batch translate returned invalid result, skipping individual fallback')
    return Array(texts.length).fill('__ANX_ERROR__')
  } catch (error) {
    console.error('Batch translation failed, skipping individual fallback:', error)
    return Array(texts.length).fill('__ANX_ERROR__')
  }
}

export class Translator {
  #translationMode = TranslationMode.OFF
  #translationColorEnabled = false
  #translationLevelColors = {}
  #translationLevel = 'full'
  #vocabularyStatuses = {}
  #observedDocuments = new WeakSet()
  #aiBatchSize = 30
  #aiWorkers = 1
  observedElements = new Set()
  renderer = null // paginator that shows the observed documents
  #translatedElements = new WeakMap()
  #checkingElements = new WeakMap()
  #inFlightElements = new WeakMap()
  #wordLevels = {}
  #pendingLevelDisplay = new WeakSet()
  #mappingSource = false
  #pointer = null
  #observer = null
  #pendingQueue = new Map() // element -> text
  #batchTimer = null
  #batchDelayMs = 200
  #generationId = 0
  #scrollTimer = null
  #isScrolling = false
  #retryAttempts = new WeakMap()
  #rateLimitRetryAttempts = new WeakMap()
  #blockedUntilRelocation = new WeakSet()
  #maxImmediateRetryAttempts = 5
  
  constructor() {
    this.#initializeObserver()
  }

  #initializeObserver() {
    this.#observer = new IntersectionObserver(
      (entries) => {
        // console.log(`IntersectionObserver triggered with ${entries.length} entries`)
        entries.forEach(entry => {
          if (entry.isIntersecting) {
            // console.log('Element intersecting, translating:', entry.target.tagName, entry.target.textContent?.substring(0, 30))
            this.#translateElement(entry.target).catch(error => 
              console.warn('Translation failed in observer:', error)
            )
          }
        })
      },
      {
        rootMargin: '50%',
        threshold: 0
      }
    )
  }

  async setTranslationMode(mode) {
    if (!Object.values(TranslationMode).includes(mode)) {
      console.warn(`Invalid translation mode: ${mode}`)
      return
    }
    
    const oldMode = this.#translationMode
    this.#translationMode = mode
    
    if (oldMode !== mode) {
      // console.log(`Translation mode changed from ${oldMode} to ${mode}`)
      
      if (mode === TranslationMode.OFF) {
        // Turn off translation
        this.#updateTranslationDisplay()
      } else if (oldMode === TranslationMode.OFF) {
        // Turn on translation - force translate visible elements and wait for completion
        this.#updateTranslationDisplay()
        await this.#forceTranslateVisibleElements()
      } else {
        // Just update display mode
        this.#updateTranslationDisplay()
      }
    }

    // Re-render annotations after translation mode change (and after translation completion)
    if (window.reader && window.reader.annotationsByValue) {
      const existingAnnotations = Array.from(window.reader.annotationsByValue.values())
      if (existingAnnotations.length > 0) {
        // console.log('Re-rendering annotations after translation mode change:', existingAnnotations.length)
        window.renderAnnotations(existingAnnotations)
      }
    }
  }

  setTranslationColors(enabled, jsonColors) {
    let changed = false
    if (this.#translationColorEnabled !== enabled) {
      this.#translationColorEnabled = enabled
      changed = true
    }
    if (jsonColors) {
      try {
        const colors = JSON.parse(jsonColors)
        if (JSON.stringify(this.#translationLevelColors) !== JSON.stringify(colors)) {
          this.#translationLevelColors = colors
          changed = true
        }
      } catch (e) {
        console.error('Failed to parse translation colors', e)
      }
    }
    
    if (changed) {
      // Dynamically re-apply colors to existing elements
      this.observedElements.forEach(element => {
        const transWrappers = element.querySelectorAll('.translated-text')
        transWrappers.forEach(wrapper => {
          const rubys = wrapper.querySelectorAll('ruby.anx-wordwise')
          rubys.forEach(ruby => {
            const rt = ruby.querySelector('rt')
            if (rt) {
              const minLevel = rt.getAttribute('data-level')
              if (this.#translationColorEnabled && minLevel && this.#translationLevelColors[minLevel.toLowerCase()]) {
                rt.style.color = this.#translationLevelColors[minLevel.toLowerCase()]
                rt.style.fontWeight = 'bold'
              } else {
                rt.style.color = 'inherit'
                rt.style.fontWeight = 'normal'
              }
            }
          })
        })
      })
      this.#updateTranslationDisplay()
    }
  }

  getTranslationMode() {
    return this.#translationMode
  }

  setTranslationLevel(level) {
    const oldLevel = this.#translationLevel
    this.#translationLevel = level
    if (oldLevel !== level) {
      const isWordLevel = l => l && l !== 'full'
      
      if (isWordLevel(oldLevel) && isWordLevel(level)) {
        // Both are word levels. No need to clear queues or re-fetch.
        // Just re-render already translated elements to apply the new visibility filter.
        this.observedElements.forEach(element => {
          const data = this.#translatedElements.get(element)
          if (data && data.translatedText) {
            this.#applyTranslation(element, data.translatedText)
          }
        })
        // Update display according to translation mode
        this.#updateTranslationDisplay()
        return
      }

      // Soft reset: remove visual translations but keep observer alive
      if (this.#batchTimer) {
        clearTimeout(this.#batchTimer)
        this.#batchTimer = null
      }
      this.#pendingQueue.clear()
      
      // Remove visual translation elements and restore original text
      this.#removeOverlays()
      
      // Reset translated tracking (but keep observedElements & observer intact)
      this.#translatedElements = new WeakMap()
      
      // Re-translate with new level
      this.#generationId++ // Invalidate any flying batches
      if (this.#translationMode !== TranslationMode.OFF) {
        this.#forceTranslateVisibleElements()
      }
    }
  }

  setAiBatchSize(size) {
    if (typeof size === 'number' && size > 0) {
      this.#aiBatchSize = size
    }
  }

  setAiWorkers(n) {
    if (typeof n === 'number' && n >= 1) {
      this.#aiWorkers = Math.floor(n)
    }
  }


  onRelocated(reason = 'page') {
    if (!['page', 'snap', 'scroll'].includes(reason)) return
    if (this.#translationMode === TranslationMode.OFF) return
    
    // Invalidate any flying batches & clear current queue
    this.#generationId++
    this.#retryAttempts = new WeakMap()
    this.#rateLimitRetryAttempts = new WeakMap()
    this.#blockedUntilRelocation = new WeakSet()
    
    if (this.#batchTimer) {
      clearTimeout(this.#batchTimer)
      this.#batchTimer = null
    }
    this.#pendingQueue.clear()
    
    // Set scrolling flag and debounce
    this.#isScrolling = true
    if (this.#scrollTimer) clearTimeout(this.#scrollTimer)
    this.#scrollTimer = setTimeout(() => {
      this.#isScrolling = false
      // Retrigger check for observed visible elements
      this.#forceTranslateVisibleElements()
    }, reason === 'scroll' ? 150 : 0)
  }

  cancelAndClear() {
    this.#pendingQueue.clear()
    this.#generationId++ 
    if (this.#batchTimer) {
      clearTimeout(this.#batchTimer)
      this.#batchTimer = null
    }
  }

  getTranslationLevel() {
    return this.#translationLevel
  }

  #getElementGlobalRect(element) {
    const localRect = element.getBoundingClientRect()

    let globalRect = {
      top: localRect.top,
      bottom: localRect.bottom,
      left: localRect.left,
      right: localRect.right
    }

    // Account for iframe offset: element rect is local to iframe viewport.
    try {
      const frame = element.ownerDocument?.defaultView?.frameElement
      if (frame && typeof frame.getBoundingClientRect === 'function') {
        const frameRect = frame.getBoundingClientRect()
        globalRect = {
          top: localRect.top + frameRect.top,
          bottom: localRect.bottom + frameRect.top,
          left: localRect.left + frameRect.left,
          right: localRect.right + frameRect.left
        }
      }
    } catch (_) {}

    return globalRect
  }

  #getViewportSizeForElement(element) {
    let viewportWidth = window.innerWidth
    let viewportHeight = window.innerHeight
    try {
      const frame = element.ownerDocument?.defaultView?.frameElement
      if (frame) {
        viewportWidth = globalThis.top?.innerWidth ?? viewportWidth
        viewportHeight = globalThis.top?.innerHeight ?? viewportHeight
      }
    } catch (_) {}
    return { viewportWidth, viewportHeight }
  }

  #isCurrentlyVisible(element) {
    const globalRect = this.#getElementGlobalRect(element)
    const { viewportWidth, viewportHeight } = this.#getViewportSizeForElement(element)
    return (
      globalRect.top < viewportHeight &&
      globalRect.bottom > 0 &&
      globalRect.left < viewportWidth &&
      globalRect.right > 0
    )
  }

  #isWithinTranslateWindow(element) {
    const globalRect = this.#getElementGlobalRect(element)
    const { viewportWidth, viewportHeight } = this.#getViewportSizeForElement(element)

    const maxAheadX = viewportWidth
    const maxAheadY = viewportHeight
    const isRtl = (element.ownerDocument?.documentElement?.dir || '').toLowerCase() === 'rtl'

    // Vertical range: current viewport + one viewport ahead (down)
    const withinY =
      globalRect.top < viewportHeight + maxAheadY && globalRect.bottom > 0

    // Horizontal range: current page + next page (direction-aware)
    let withinX = false
    if (isRtl) {
      withinX = globalRect.left < viewportWidth && globalRect.right > -maxAheadX
    } else {
      withinX =
        globalRect.left < viewportWidth + maxAheadX && globalRect.right > 0
    }

    return withinX && withinY
  }

  #isWordLevelExpected() {
    return this.#translationMode === TranslationMode.INTERLINEAR &&
      this.#translationLevel !== 'full'
  }

  #hasWordLevelMarkers(text) {
    if (!text || typeof text !== 'string') return false
    const trimmed = text.trim()
    if (!trimmed) return false

    // JSON word-pairs format
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      try {
        const parsed = JSON.parse(trimmed)
        if (Array.isArray(parsed) && parsed.length > 0 && Array.isArray(parsed[0])) {
          return true
        }
      } catch (_) {}
    }

    // Marker format: [word|translation] or [word|translation|level]
    return trimmed.includes('[') && trimmed.includes('|') && trimmed.includes(']')
  }

  #markNoTranslation(element, originalText) {
    if (this.#translatedElements.has(element)) return
    this.#rememberOriginalText(element, originalText)
    this.#translatedElements.set(element, {
      originalText: originalText,
      translatedText: '',
      noTranslation: true
    })
  }

  updateWordLevels(levels) {
    if (this.renderer?.turning) return this.#pageSettled().then(() => this.updateWordLevels(levels))
    Object.assign(this.#wordLevels, levels)
    if (this.#translationMode !== TranslationMode.INTERLINEAR) return
    this.observedElements.forEach(element => {
      const data = this.#translatedElements.get(element)
      if (!data?.translatedText) return
      const selection = element.ownerDocument.getSelection()
      if (selection?.rangeCount && !selection.isCollapsed && selection.getRangeAt(0).intersectsNode(element)) {
        this.#pendingLevelDisplay.add(element)
        return
      }
      this.#applyTranslation(element, data.translatedText)
    })
  }

  setVocabularyStatuses(statuses) {
    this.#vocabularyStatuses = statuses || {}
    if (this.#translationMode !== TranslationMode.INTERLINEAR) return
    this.observedElements.forEach(element => {
      const data = this.#translatedElements.get(element)
      if (data?.translatedText) this.#applyTranslation(element, data.translatedText)
    })
  }

  #wrapperForNode(node) {
    return (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement)?.closest?.('.translated-text')
  }

  #offsetWithin(root, node, offset) {
    const prefix = root.ownerDocument.createRange()
    prefix.selectNodeContents(root)
    prefix.setEnd(node, offset)
    const copy = prefix.cloneContents()
    copy.querySelectorAll('rt, .translated-text').forEach(node => node.remove())
    return copy.textContent.length
  }

  #pointAt(root, offset, isStart = false) {
    const walker = root.ownerDocument.createTreeWalker(root, NodeFilter.SHOW_TEXT, node => {
      const overlay = this.#wrapperForNode(node)
      return node.parentElement?.closest('rt') || (overlay && overlay !== root)
        ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT
    })
    let node, last
    while ((node = walker.nextNode())) {
      last = node
      const { length } = node.textContent
      if (isStart ? offset < length : offset <= length) return { node, offset }
      offset -= node.textContent.length
    }
    return last ? { node: last, offset: last.textContent.length } : { node: root, offset: 0 }
  }

  #removeOverlays() {
    this.#keepAnchor(() => this.observedElements.forEach(element => {
      element.querySelectorAll('.translated-text').forEach(node => node.remove())
      this.#restoreOriginalText(element)
    }))
  }

  // Redrawing an overlay replaces the nodes the reading position points into.
  // Remember it as a source offset and move it into the redrawn text.
  #keepAnchor(callback) {
    const anchor = this.renderer?.anchor
    if (!anchor?.startContainer) return callback()
    const save = (node, offset) => {
      let element = node
      while (element && !this.observedElements.has(element)) element = element.parentElement
      return element ? { element, offset: this.#offsetWithin(this.#wrapperForNode(node) ?? element, node, offset) } : null
    }
    const start = save(anchor.startContainer, anchor.startOffset)
    const end = save(anchor.endContainer, anchor.endOffset)
    callback()
    const restore = ({ element, offset }, isStart) => {
      const overlay = element.hasAttribute('data-original-visibility') && element.querySelector('.translated-text')
      return this.#pointAt(overlay || element, offset, isStart)
    }
    const first = start && restore(start, true), last = end && restore(end)
    if (first) anchor.setStart(first.node, first.offset)
    if (last) anchor.setEnd(last.node, last.offset)
  }

  // Overlay changes reflow the page, so they wait until a page turn is over.
  async #pageSettled() {
    const deadline = performance.now() + 2000
    while (this.renderer?.turning && performance.now() < deadline)
      await new Promise(resolve => setTimeout(resolve, 50))
  }

  // CFI offsets belong to the source DOM, never to disposable ruby overlays.
  #withSourceDocument(doc, callback) {
    if (this.#mappingSource) return callback()
    const map = () => this.#mapSourceDocument(doc, callback)
    return this.renderer?.withTransientChange ? this.renderer.withTransientChange(map) : map()
  }

  #mapSourceDocument(doc, callback) {
    const selection = doc.getSelection()
    const selected = selection?.rangeCount && !selection.isCollapsed ? selection.getRangeAt(0) : null
    const endpoints = selected && { start: selected.startContainer, startOffset: selected.startOffset,
      end: selected.endContainer, endOffset: selected.endOffset }
    const wrappers = []
    this.#mappingSource = true
    try {
      for (const element of this.observedElements) {
        if (element.ownerDocument !== doc) continue
        const wrapper = element.querySelector('.translated-text')
        if (!wrapper) continue
        wrappers.push({ element, wrapper, hidden: element.hasAttribute('data-original-visibility') })
        wrapper.remove()
        this.#restoreOriginalText(element)
      }
      return callback()
    } finally {
      for (const { element, wrapper, hidden } of wrappers) {
        if (hidden) this.#hideOriginalText(element)
        element.insertBefore(wrapper, element.firstChild)
      }
      if (endpoints && endpoints.start.isConnected && endpoints.end.isConnected) {
        const restored = doc.createRange()
        restored.setStart(endpoints.start, endpoints.startOffset)
        restored.setEnd(endpoints.end, endpoints.endOffset)
        selection.removeAllRanges()
        selection.addRange(restored)
      }
      this.#mappingSource = false
    }
  }

  withSourceRange(range, callback) {
    if (this.#mappingSource || !range) return callback(range)
    const point = (node, offset) => {
      const wrapper = this.#wrapperForNode(node)
      if (wrapper) return { root: wrapper.parentElement, offset: this.#offsetWithin(wrapper, node, offset) }
      const overlayIndex = [...node.childNodes].findIndex(child => child.classList?.contains('translated-text'))
      return { node, offset: offset - (overlayIndex >= 0 && overlayIndex < offset ? 1 : 0) }
    }
    const start = point(range.startContainer, range.startOffset), end = point(range.endContainer, range.endOffset)
    return this.#withSourceDocument(range.startContainer.ownerDocument, () => {
      const first = start.root ? this.#pointAt(start.root, start.offset) : start
      const last = end.root ? this.#pointAt(end.root, end.offset) : end
      const source = first.node.ownerDocument.createRange()
      source.setStart(first.node, first.offset)
      source.setEnd(last.node, last.offset)
      return callback(source)
    })
  }

  transformSourceDocument(doc, callback) {
    const changed = this.#mapSourceDocument(doc, () => {
      const before = doc.body.textContent
      callback()
      return before !== doc.body.textContent
    })
    if (!changed) return
    for (const element of this.observedElements) {
      if (element.ownerDocument === doc) element.removeAttribute('data-anx-original-text')
    }
    // A script/quote conversion changes source offsets and translation cache keys.
    this.retranslateAll()
  }

  resolveSourceRange(doc, createRange) {
    if (this.#mappingSource) return createRange()
    const endpoint = (node, offset) => {
      for (const element of this.observedElements) {
        if (element.ownerDocument !== doc || !element.contains(node)) continue
        const data = this.#translatedElements.get(element)
        if (data?.translatedText && this.#translationMode === TranslationMode.INTERLINEAR) return { element, offset: this.#offsetWithin(element, node, offset) }
      }
      return { node, offset }
    }
    const points = this.#withSourceDocument(doc, () => {
      const range = createRange()
      return { start: endpoint(range.startContainer, range.startOffset), end: endpoint(range.endContainer, range.endOffset) }
    })
    const visible = point => {
      const wrapper = point.element?.querySelector('.translated-text')
      return wrapper ? this.#pointAt(wrapper, point.offset) : point
    }
    const first = visible(points.start), last = visible(points.end), range = doc.createRange()
    range.setStart(first.node, first.offset)
    range.setEnd(last.node, last.offset)
    return range
  }

  #wordKey(word) {
    return word.trim().toLowerCase().replace(/[‘’]/g, "'")
      .replace(/\s+/g, ' ').replace(/^[^\p{L}\p{N}\p{M}]+|[^\p{L}\p{N}\p{M}]+$/gu, '')
  }

  #listenForVocabulary(doc) {
    if (this.#observedDocuments.has(doc)) return
    this.#observedDocuments.add(doc)
    doc.addEventListener('selectionchange', () => {
      if (!doc.getSelection()?.isCollapsed) return
      for (const element of this.observedElements) {
        if (element.ownerDocument !== doc || !this.#pendingLevelDisplay.has(element)) continue
        this.#pendingLevelDisplay.delete(element)
        const data = this.#translatedElements.get(element)
        if (data?.translatedText && this.#translationMode === TranslationMode.INTERLINEAR) this.#applyTranslation(element, data.translatedText)
      }
    })
    doc.addEventListener('pointerdown', event => {
      this.#pointer = { x: event.clientX, y: event.clientY, time: Date.now() }
    }, true)
    doc.addEventListener('keydown', event => {
      if (!['Enter', ' '].includes(event.key)) return
      const word = this.vocabularyWordAt(event)
      if (!word) return
      event.preventDefault()
      event.stopPropagation()
      window.flutter_inappwebview?.callHandler('onVocabularyWordTap', word)
        .catch(error => console.warn('Vocabulary menu failed:', error))
    }, true)
  }

  // A click counts only on the hint above a word (its translation or brace).
  // Clicks on the original text belong to the page: turn it or show the menu.
  vocabularyWordAt(event) {
    if (this.#translationMode !== TranslationMode.INTERLINEAR || event.defaultPrevented) return null
    const word = event.target.closest?.('[data-vocabulary-word]')
    if (!word || word.closest('a[href]') || !word.ownerDocument.getSelection()?.isCollapsed) return null
    if (event.type === 'click' && (!event.target.closest('ruby.anx-wordwise') ||
        event.target.closest('ruby.anx-wordwise > span'))) return null
    const pointer = this.#pointer
    if (event.type === 'click' && event.detail && pointer &&
        (Date.now() - pointer.time > 500 || Math.hypot(event.clientX - pointer.x, event.clientY - pointer.y) > 10)) return null
    const element = word.closest('.translated-text')?.parentElement
    const data = this.#translatedElements.get(element)
    return data ? {
      word: word.dataset.vocabularyWord,
      base: word.dataset.vocabularyBase || '',
      translation: word.dataset.vocabularyTranslation,
      contextText: data.originalText,
      cfi: element.dataset.vocabularyCfi || '',
    } : null
  }

  observeDocument(doc, cfiForElement) {
    // console.log('Observing document for translation, doc:', doc)
    if (!doc) {
      console.warn('No document provided to observeDocument')
      return
    }
        
    // Forget closed chapters: every page turn walks this set.
    for (const element of this.observedElements) {
      if (element.ownerDocument.defaultView) continue
      this.#observer.unobserve(element)
      this.observedElements.delete(element)
    }
    this.#listenForVocabulary(doc)
    const textElements = this.#walkTextNodes(doc.body || doc.documentElement)
    // console.log(`Found ${textElements.length} text elements to observe`)
    
    textElements.forEach(element => {
      if (!this.observedElements.has(element)) {
        if (cfiForElement && !element.dataset.vocabularyCfi) {
          try { element.dataset.vocabularyCfi = cfiForElement(element) } catch (_) {}
        }
        this.#observer.observe(element)
        this.observedElements.add(element)
        // console.log('Added element to observer:', element.tagName, element.textContent?.substring(0, 50))
      }
    })
    
    // console.log(`Total observed elements: ${this.observedElements.size}`)
  }

  clearTranslations() {
    this.#generationId++
    this.#wordLevels = {}
    // Cancel any pending batch
    if (this.#batchTimer) {
      clearTimeout(this.#batchTimer)
      this.#batchTimer = null
    }
    this.#pendingQueue.clear()
    
    // Remove all translation elements and restore original content
    this.#removeOverlays()
    
    // Clear observer
    this.#observer.disconnect()
    this.observedElements.clear()
    this.#translatedElements = new WeakMap()
    
    // Reinitialize observer
    this.#initializeObserver()
  }

  retranslateAll() {
    this.#wordLevels = {}
    this.#generationId++
    if (this.#batchTimer) {
      clearTimeout(this.#batchTimer)
      this.#batchTimer = null
    }
    this.#pendingQueue.clear()

    // Remove stale translation overlays so cleared cache is reflected immediately.
    this.#removeOverlays()

    this.#translatedElements = new WeakMap()
    this.#retryAttempts = new WeakMap()
    this.#rateLimitRetryAttempts = new WeakMap()
    this.#blockedUntilRelocation = new WeakSet()

    if (this.#translationMode !== TranslationMode.OFF) {
      this.#forceTranslateVisibleElements().catch(error =>
        console.warn('Retranslate after cache clear failed:', error)
      )
    }
  }

  // Like retranslateAll but keeps existing visual translations visible while re-fetching.
  // Used after background AI level refinement so the current page doesn't flicker.
  softRetranslateAll() {
    this.#generationId++
    if (this.#batchTimer) {
      clearTimeout(this.#batchTimer)
      this.#batchTimer = null
    }
    this.#pendingQueue.clear()

    // Do NOT remove existing .translated-text nodes — they stay visible until
    // each element's new translation arrives and #applyTranslation swaps them in.
    this.#translatedElements = new WeakMap()
    this.#retryAttempts = new WeakMap()
    this.#rateLimitRetryAttempts = new WeakMap()
    this.#blockedUntilRelocation = new WeakSet()

    if (this.#translationMode !== TranslationMode.OFF) {
      this.#forceTranslateVisibleElements().catch(error =>
        console.warn('Soft retranslate after level refine failed:', error)
      )
    }
  }

  getVisibleOriginalTexts() {
    const texts = new Set()

    this.observedElements.forEach(element => {
      // "Current page" must use real top-level viewport coordinates.
      if (this.#isCurrentlyVisible(element)) {
        const text = this.#getElementOriginalText(element)
        if (text) texts.add(text)
      }
    })
    return Array.from(texts)
  }

  getChapterOriginalTexts() {
    const texts = new Set()
    this.observedElements.forEach(element => {
      const text = this.#getElementOriginalText(element)
      if (text) texts.add(text)
    })
    return Array.from(texts)
  }

  // Texts of a rendered chapter that is not being read, exactly as they would
  // be requested on the page, so translations made ahead match its cache keys.
  textsOf(doc, prepare) {
    const elements = this.#walkTextNodes(doc.body)
    prepare?.(doc)
    const texts = elements.map(element => element.innerText?.trim())
    return [...new Set(texts.filter(text => text && /[\p{L}\p{N}]/u.test(text)))]
  }

  #getElementOriginalText(element) {
    const data = this.#translatedElements.get(element)
    if (data && data.originalText) {
      return data.originalText
    }
    // Fallback to stashed attribute — needed after softRetranslateAll()
    // clears #translatedElements while .translated-text stays in the DOM:
    // reading innerText at that point would include the ruby translations.
    const stashed = element.getAttribute('data-anx-original-text')
    if (stashed) return stashed
    return element.innerText?.trim()
  }

  #rememberOriginalText(element, originalText) {
    if (!originalText) return
    if (element.getAttribute('data-anx-original-text') !== originalText) {
      element.setAttribute('data-anx-original-text', originalText)
    }
  }

  #walkTextNodes(root, rejectTags = ['pre', 'code', 'math', 'style', 'script']) {
    const elements = []
    
    const walk = (node, depth = 0) => {
      if (depth > 15) return
      
      const children = Array.from(node.children || [])
      for (const child of children) {
        if (rejectTags.includes(child.tagName.toLowerCase())) {
          continue
        }
        
        // Skip translation elements
        if (child.classList.contains('translated-text')) {
          continue
        }
        
        const hasDirectText = Array.from(child.childNodes).some(node => {
          if (node.nodeType === Node.TEXT_NODE && node.textContent?.trim()) {
            return true
          }
          if (node.nodeType === Node.ELEMENT_NODE && node.tagName === 'SPAN') {
            return true
          }
          return false
        })
        
        if (child.children.length === 0 && child.textContent?.trim()) {
          elements.push(child)
        } else if (hasDirectText) {
          elements.push(child)
        } else if (child.children.length > 0) {
          walk(child, depth + 1)
        }
      }
    }
    
    walk(root)
    return elements
  }

  #translateElement(element) {
    const generation = this.#generationId
    const existing = this.#checkingElements.get(element)
    if (existing?.generation === generation) return existing.promise
    const promise = this.#checkAndQueueElement(element).finally(() => {
      if (this.#checkingElements.get(element)?.promise === promise) this.#checkingElements.delete(element)
    })
    this.#checkingElements.set(element, { generation, promise })
    return promise
  }

  async #checkAndQueueElement(element) {
    const generation = this.#generationId
    if (this.renderer?.turning) {
      await this.#pageSettled()
      if (this.#generationId !== generation) return
    }
    if (this.#inFlightElements.get(element) === generation) return
    if (this.#translationMode === TranslationMode.OFF) return
    if (this.#translatedElements.has(element) && this.#translatedElements.get(element).complete !== false) return
    if (this.#blockedUntilRelocation.has(element)) return

    if (!this.#isWithinTranslateWindow(element)) return

    // Must use #getElementOriginalText (not element.innerText): after
    // softRetranslateAll() the DOM still contains .translated-text nodes,
    // so innerText would return a mix of original + ruby translations.
    const text = this.#getElementOriginalText(element)
    if (!text) return
    if (this.#isWordLevelExpected() && !/[\p{L}\p{N}]/u.test(text)) { this.#markNoTranslation(element, text); return }
    // Stash for later retrievals even on the first translation pass
    this.#rememberOriginalText(element, text)
    
    // Check local cache instantly first before adding to AI processing queue
    try {
      const cacheResultJson = await window.flutter_inappwebview.callHandler('checkTranslationCache', JSON.stringify([text]), this.#translationLevel)
      if (this.#generationId !== generation || this.#translationMode === TranslationMode.OFF) return
      if (this.renderer?.turning) {
        await this.#pageSettled()
        if (this.#generationId !== generation || this.#translationMode === TranslationMode.OFF) return
      }
      const cacheResult = JSON.parse(cacheResultJson || '{}')

      if (cacheResult && Object.prototype.hasOwnProperty.call(cacheResult, text)) {
        // Cache Hit: Render instantly without batch delays
        const cachedTranslation = (cacheResult[text] ?? '').toString()
        const trimmedCached = cachedTranslation.trim()

        // Empty cached value means "translation not needed" (intentional no-translation hit).
        if (!trimmedCached) throw new Error('Empty translation cache response')

        const isInvalidWordLevelCache =
          this.#isWordLevelExpected() &&
          (trimmedCached === text || !this.#hasWordLevelMarkers(trimmedCached))

        if (isInvalidWordLevelCache) {
          // Treat invalid/stale cache as miss so it can be repaired by AI.
          // Continue below to enqueue for fresh translation.
        } else {
          this.#rememberOriginalText(element, text)
          this.#translatedElements.set(element, {
            originalText: text,
            translatedText: trimmedCached
          })
          this.#applyTranslation(element, trimmedCached)
          return
        }
      }
    } catch (e) {
      console.warn('Cache check failed:', e)
    }

    if (this.#generationId !== generation || this.#translationMode === TranslationMode.OFF) return
    // Cache Miss: Add to batch queue for AI translation that waits for scroll stop
    this.#pendingQueue.set(element, text)
    this.#scheduleBatchFlush()
  }

  #scheduleRetry(element, text, { isRateLimit = false } = {}) {
    if (this.#translatedElements.has(element) && this.#translatedElements.get(element).complete !== false) return
    if (this.#blockedUntilRelocation.has(element)) return

    const currentAttempts = this.#retryAttempts.get(element) || 0
    const generationAtSchedule = this.#generationId

    const rateAttempts = this.#rateLimitRetryAttempts.get(element) || 0
    if (currentAttempts + rateAttempts >= this.#maxImmediateRetryAttempts) {
      // Stop retrying this element until user relocates (page turn/scroll settle).
      this.#blockedUntilRelocation.add(element)
      this.#emitRetryInfo({
        attempt: currentAttempts,
        delayMs: 0,
        isRateLimit: false,
        text,
        isBlocked: true
      })
      return
    }

    let attemptForLog = 0
    let nextAttempts = currentAttempts
    if (isRateLimit) {
      const currentRateLimitAttempts = this.#rateLimitRetryAttempts.get(element) || 0
      attemptForLog = currentRateLimitAttempts + 1
      this.#rateLimitRetryAttempts.set(element, attemptForLog)
    } else {
      nextAttempts = currentAttempts + 1
      this.#retryAttempts.set(element, nextAttempts)
      attemptForLog = nextAttempts
    }

    const delayMs = isRateLimit
      ? 60000
      : Math.min(5000, 600 * nextAttempts)

    this.#emitRetryInfo({
      attempt: attemptForLog,
      delayMs,
      isRateLimit,
      text,
      isBlocked: false
    })

    setTimeout(() => {
      if (this.#generationId !== generationAtSchedule) return
      if (this.#translationMode === TranslationMode.OFF) return
      if (this.#translatedElements.has(element) && this.#translatedElements.get(element).complete !== false) return
      if (this.#blockedUntilRelocation.has(element)) return
      this.#pendingQueue.set(element, text)
      this.#scheduleBatchFlush()
    }, delayMs)
  }

  #emitRetryInfo({ attempt, delayMs, isRateLimit, text, isBlocked = false }) {
    const maxAttempts = this.#maxImmediateRetryAttempts
    const summary = isBlocked
      ? `[ANX RETRY] stopped at ${attempt}/${maxAttempts} until relocate`
      : isRateLimit
        ? `[ANX RETRY] rate-limit retry #${attempt} in ${Math.round(delayMs / 1000)}s`
        : `[ANX RETRY] retry #${attempt}/${maxAttempts} in ${delayMs}ms`
    console.info(summary)

    try {
      const bridge = window.flutter_inappwebview
      if (!bridge || typeof bridge.callHandler !== 'function') return

      const promise = bridge.callHandler('onTranslationRetry', {
        attempt,
        maxAttempts,
        delayMs,
        isRateLimit,
        isBlocked,
        textPreview: typeof text === 'string' ? text.slice(0, 180) : ''
      })
      if (promise && typeof promise.catch === 'function') {
        promise.catch(() => {})
      }
    } catch (_) {}
  }

  #scheduleBatchFlush() {
    if (this.#isScrolling) return
    
    if (this.#batchTimer) return
    this.#batchTimer = setTimeout(() => {
      this.#flushBatchQueue()
    }, this.#batchDelayMs)
  }

  async #flushBatchQueue() {
    this.#batchTimer = null
    if (this.#pendingQueue.size === 0) return
    
    // Snapshot and clear the queue
    const batch = new Map([...this.#pendingQueue].filter(([element]) => this.#inFlightElements.get(element) !== this.#generationId))
    this.#pendingQueue.clear()
    const currentGen = this.#generationId
    
    const entries = [...batch]
    for (const [element] of entries) this.#inFlightElements.set(element, currentGen)
    try {
      // Finish the visible page before consuming slots for one page ahead.
      for (const visible of [true, false]) {
        const group = entries.filter(([element]) => this.#isCurrentlyVisible(element) === visible)
        const n = Math.max(1, this.#aiWorkers)
        const groupSize = Math.max(1, Math.ceil(group.length / n))
        const promises = []
        for (let i = 0; i < group.length; i += groupSize) {
          const chunk = group.slice(i, i + groupSize)
          promises.push(this.#processChunk(chunk.map(([, text]) => text), chunk.map(([element]) => element), currentGen, this.#aiBatchSize))
        }
        await Promise.all(promises)
        if (this.#generationId !== currentGen) return
      }
    } catch (error) {
      console.warn('Batch translation failed:', error)
    } finally {
      for (const [element] of entries) {
        if (this.#inFlightElements.get(element) === currentGen) this.#inFlightElements.delete(element)
      }
    }
  }

  // Process a single chunk of elements (sequential batches within the chunk)
  async #processChunk(texts, elements, currentGen, maxBatchSize) {
    try {
      for (let start = 0; start < texts.length; start += maxBatchSize) {
        if (this.#generationId !== currentGen) return // aborted by scroll/level change
        const chunkLength = Math.min(maxBatchSize, texts.length - start)
        const chunkTexts = texts.slice(start, start + chunkLength)
        const chunkElements = elements.slice(start, start + chunkLength)

        let pageTypes = new Set();
        for (let i = 0; i < chunkElements.length; i++) {
          const rect = chunkElements[i].getBoundingClientRect();
          if (rect.bottom < 0 || rect.right < 0) {
            pageTypes.add("Prev");
          } else if (rect.top >= window.innerHeight || rect.left >= window.innerWidth) {
            pageTypes.add("Next");
          } else {
            pageTypes.add("Current");
          }
        }
        const pageInfo = Array.from(pageTypes).join(", ");
        
        try {
          const chunkTranslations = await translateBatch(chunkTexts, this.#translationLevel, pageInfo)
          if (this.renderer?.turning) await this.#pageSettled()
          if (this.#generationId !== currentGen) return
          
          for (let i = 0; i < chunkElements.length; i++) {
            const element = chunkElements[i]
            const originalText = chunkTexts[i]
            let translatedText = chunkTranslations[i]
            const partial = translatedText?.startsWith('__ANX_PARTIAL__')
            if (partial) translatedText = translatedText.slice('__ANX_PARTIAL__'.length)
            
            // Skip if race condition happened
            if (this.#translatedElements.has(element) && this.#translatedElements.get(element).complete !== false) {
              continue
            }

            if (translatedText === '__ANX_RATE_LIMIT__') {
              this.#scheduleRetry(element, originalText, { isRateLimit: true })
              continue
            }

            if (translatedText === '__ANX_CONFIG_REQUIRED__') {
              this.#blockedUntilRelocation.add(element)
              continue
            }

            if (translatedText === '__ANX_ERROR__' || translatedText === '__ANX_RETRY__') {
              this.#scheduleRetry(element, originalText)
              continue
            }

            if (translatedText === '__ANX_CANCELLED__') {
              // Do not mark as translated; allow future queue rebuild after relocation.
              continue
            }

            if (!translatedText || translatedText.trim() === '') {
              this.#scheduleRetry(element, originalText)
              continue
            }

            if (!partial && translatedText.trim() === originalText) {
              this.#markNoTranslation(element, originalText)
              continue
            }

            if (!partial && this.#isWordLevelExpected() && !this.#hasWordLevelMarkers(translatedText)) {
              this.#scheduleRetry(element, originalText)
              continue
            }
            
            // Mark as translated
            this.#rememberOriginalText(element, originalText)
            this.#translatedElements.set(element, {
              originalText: originalText,
              translatedText: translatedText,
              complete: !partial
            })

            this.#applyTranslation(element, translatedText)
            if (partial) this.#scheduleRetry(element, originalText)
          }
        } catch (error) {
          console.error('Translation chunk failed:', error)
        }
      }
    } catch (error) {
      console.warn('processChunk failed:', error)
    }
  }

  #applyTranslation(element, translatedData) {
    this.#keepAnchor(() => this.#redrawTranslation(element, translatedData))
  }

  #redrawTranslation(element, translatedData) {
    // Remove existing translation if any
    Array.from(element.children).filter(node => node.classList.contains('translated-text'))
      .forEach(node => node.remove())
    this.#restoreOriginalText(element)
    
    // Interlinear mode: try ruby/marker rendering
    if (this.#translationMode === TranslationMode.INTERLINEAR) {
      // Try to parse as word pairs JSON
      let wordPairs = null
      try {
        const parsed = JSON.parse(translatedData)
        if (Array.isArray(parsed) && parsed.length > 0 && Array.isArray(parsed[0])) {
          wordPairs = parsed
        }
      } catch (_) {}
      
      if (wordPairs) {
        this.#applyRubyTranslation(element, wordPairs)
        return
      }
      
      // Check for marker format: text with [word|translation] or [word|translation|level] annotations
      if (translatedData.includes('[') && translatedData.includes('|')) {
        const markerPairs = this.#parseMarkerFormat(translatedData)
        if (markerPairs && markerPairs.length > 0) {
          // Apply level filtering for unified word_wise cache
          this.#applyRubyTranslation(element, markerPairs)
          return
        }
      }
      
      // A failed word-level response has no hints; keep one tappable source copy.
      // The same path is used on retries and local CEFR/vocabulary redraws.
      if (this.#isWordLevelExpected()) {
        this.#applyRubyTranslation(element, [])
        return
      }

      // Fallback for full-text interlinear: sentence translation above original.
      this.#applyRubyBlockTranslation(element, translatedData)
      return
    }
    
    // All other modes: plain block translation
    this.#applyBlockTranslation(element, translatedData)
  }

  // Parse "[word|translation|min_level|dictionary form]" markers (last two optional) into word pairs
  // Returns array of [original, translation, minLevel?, base?]
  #parseMarkerFormat(text) {
    const pairs = []
    // Refined regex handles:
    // 1. [word|trans] or [word|trans|level] - valid
    // 2. [word|trans} - wrong bracket
    // 3. [word|trans - missing bracket (stops at space/end)
    // 4. [word|] - empty translation (handles errors from AI like [um|])
    const regex = /\[([^\[\]|]+)\|([^\[\]|]*)(?:\|\s*([a-z0-9]*)\s*)?(?:\|([^\[\]|{}]*))?[\]\}]?/gi
    let lastIndex = 0
    let match
    
    while ((match = regex.exec(text)) !== null) {
      // Add unmarked text before this marker as individual words
      if (match.index > lastIndex) {
        const before = text.substring(lastIndex, match.index)
        before.split(/(\s+)/).forEach(part => {
          if (part.trim()) {
            pairs.push([part, '', null])
          } else if (part) {
            pairs.push([part, '', null])  // preserve whitespace
          }
        })
      }
      // match[1]=original, match[2]=translation, match[3]=minLevel (may be undefined)
      pairs.push([match[1], match[2], match[3] || null, match[4]?.trim() || null])
      lastIndex = match.index + match[0].length
    }
    
    // Add remaining text after last marker
    if (lastIndex < text.length) {
      const remaining = text.substring(lastIndex)
      remaining.split(/(\s+)/).forEach(part => {
        if (part.trim()) {
          pairs.push([part, '', null])
        } else if (part) {
          pairs.push([part, '', null])  // preserve whitespace
        }
      })
    }
    
    return pairs.length > 0 ? pairs : null
  }

  // Filter word pairs by current reader level:
  // show translation only for words the reader at currentLevel likely doesn't know
  #filterByLevel(pairs, currentLevel) {
    if (!currentLevel || currentLevel === 'full' || currentLevel === 'level0') return pairs
    const levelOrder = ['0', 'a1', 'a2', 'b1', 'b2', 'c1', 'c2']
    const currentIdx = levelOrder.indexOf(currentLevel.toLowerCase())
    if (currentIdx < 0) return pairs // unknown level — show everything
    return pairs.map(([word, trans, minLevel]) => {
      if (!minLevel) return [word, trans, null] // no level info — always show
      const minIdx = levelOrder.indexOf(minLevel.toLowerCase())
      if (minIdx < 0) return [word, trans, minLevel] // unknown minLevel — show
      // Show translation if reader's level <= min level at which this word is "easy"
      return minIdx >= currentIdx ? [word, trans, minLevel] : [word, '', minLevel]
    })
  }

  #injectWordWiseStyles(doc) {
    if (doc.getElementById('anx-wordwise-style')) return
    const style = doc.createElement('style')
    style.id = 'anx-wordwise-style'
    style.textContent = `
      /* 
       * Draw the Word Wise brace using SVG:
       * M0,4 - left endpoint (down)
       * Q0,0 4,0 - curve up to straight line
       * L46,0 - straight line to middle
       * Q49,0 50,-4 - curve up to the middle peak (up)
       * Q51,0 54,0 - curve down to straight line
       * L96,0 - straight line to right
       * Q100,0 100,4 - curve down to right endpoint (down)
       */
      ruby.anx-wordwise {
        position: relative;
        /* create some space above the text for the brace */
        padding-top: 6px; 
      }
      ruby.anx-wordwise::before {
        content: '';
        position: absolute;
        left: 0;
        right: 0;
        /* push it slightly down so it sits right above the base word and below the translation */
        top: 3px;
        height: 5px;
        /* Use SVG for the brace */
        background-image: url("data:image/svg+xml;charset=utf-8,%3Csvg xmlns='http://www.w3.org/2000/svg' width='100' height='5' viewBox='0 -4 100 8' preserveAspectRatio='none'%3E%3Cpath d='M0,4 Q0,0 4,0 L46,0 Q49,0 50,-4 Q51,0 54,0 L96,0 Q100,0 100,4' fill='none' stroke='%23a0a0a0' stroke-width='1' vector-effect='non-scaling-stroke'/%3E%3C/svg%3E");
        background-position: center top;
        background-repeat: no-repeat;
        background-size: 100% 100%;
        pointer-events: none;
      }

    `
    doc.head.appendChild(style)
  }

  #applyRubyTranslation(element, wordPairs) {
    const doc = element.ownerDocument
    this.#injectWordWiseStyles(doc)
    this.#restoreOriginalText(element)
    const wrapper = doc.createElement('span')
    wrapper.className = 'translated-text'
    wrapper.dataset.translationMark = '1'
    wrapper.style.display = 'inline'
    for (const node of element.childNodes) {
      if (!node.classList?.contains('translated-text')) wrapper.append(node.cloneNode(true))
    }
    wrapper.querySelectorAll('[id]').forEach(node => node.removeAttribute('id'))
    const source = wrapper.textContent
    const ranges = []
    let cursor = 0
    for (const [original, translation, level, base] of wordPairs) {
      if (typeof original !== 'string' || !original) continue
      const start = source.indexOf(original, cursor)
      if (start < 0) continue
      cursor = start + original.length
      if (this.#wordKey(original) && (translation || level)) ranges.push({ start, end: cursor, original, translation, level, base })
    }
    // Words omitted by a partial reply remain tappable without an invented hint.
    for (const match of source.matchAll(/[\p{L}\p{M}\p{N}]+(?:['‘’\-][\p{L}\p{M}\p{N}]+)*/gu)) {
      if (!ranges.some(range => match.index >= range.start && match.index < range.end)) {
        ranges.push({ start: match.index, end: match.index + match[0].length, original: match[0], translation: '', level: null })
      }
    }
    ranges.sort((a, b) => a.start - b.start)
    const walker = doc.createTreeWalker(wrapper, NodeFilter.SHOW_TEXT)
    const nodes = []
    let node, offset = 0
    while ((node = walker.nextNode())) { nodes.push({ node, start: offset }); offset += node.textContent.length }
    for (const { node, start } of nodes) {
      const text = node.textContent, end = start + text.length
      const fragment = doc.createDocumentFragment()
      let position = start
      for (const range of ranges.filter(range => range.end > start && range.start < end)) {
        const first = Math.max(start, range.start), last = Math.min(end, range.end)
        fragment.append(doc.createTextNode(text.slice(position - start, first - start)))
        const base = doc.createElement('span')
        base.textContent = text.slice(first - start, last - start)
        const key = this.#wordKey(range.original)
        // A mark on the dictionary form covers every form; marks on one exact form keep working.
        const status = this.#vocabularyStatuses[this.#wordKey(range.base || '')] ?? this.#vocabularyStatuses[key]
        const level = this.#wordLevels[key] || range.level
        const raw = range.translation || ''
        const translation = status === 'known' ? '' : status === 'learning' ? raw :
          this.#filterByLevel([[range.original, raw, level]], this.#translationLevel)[0][1]
        if (status === 'learning') base.style.textDecoration = 'underline dotted'
        let word = base
        if (first === range.start && translation.trim()) {
          word = doc.createElement('ruby')
          word.className = 'anx-wordwise'
          word.append(base)
          const rt = doc.createElement('rt')
          rt.textContent = translation
          rt.style.cssText = 'font-size:0.75em;padding-bottom:3px;opacity:0.85;font-style:normal'
          if (level) rt.dataset.level = level
          const color = this.#translationColorEnabled && level && this.#translationLevelColors[level.toLowerCase()]
          rt.style.color = color || 'inherit'
          rt.style.fontWeight = color ? 'bold' : 'normal'
          word.append(rt)
        }
        word.dataset.vocabularyWord = range.original
        if (range.base) word.dataset.vocabularyBase = range.base
        word.dataset.vocabularyTranslation = raw
        word.tabIndex = 0
        word.setAttribute('role', 'button')
        word.setAttribute('aria-label', `${range.original}: ${raw}`)
        fragment.append(word)
        position = last
      }
      fragment.append(doc.createTextNode(text.slice(position - start)))
      node.replaceWith(fragment)
    }
    this.#updateElementDisplay(element, wrapper)
    element.insertBefore(wrapper, element.firstChild)
  }

  // Plain block translation for bilingual/translation-only modes
  // Renders translated text as a separate block above/below original
  #applyBlockTranslation(element, translatedText) {
    const wrapper = document.createElement('div')
    wrapper.className = 'translated-text'
    wrapper.setAttribute('data-translation-mark', '1')
    wrapper.textContent = translatedText
    wrapper.style.fontSize = '0.85em'
    wrapper.style.color = 'var(--original-color, inherit)'
    wrapper.style.opacity = '0.85'
    wrapper.style.marginBottom = '0.25em'
    wrapper.style.fontStyle = 'italic'
    
    this.#updateElementDisplay(element, wrapper)
    element.insertBefore(wrapper, element.firstChild)
  }

  // Interlinear block translation: full sentence rendered as ruby above original
  #applyRubyBlockTranslation(element, translatedText) {
    const wrapper = document.createElement('span')
    wrapper.className = 'translated-text'
    wrapper.setAttribute('data-translation-mark', '1')
    wrapper.style.display = 'inline'
    
    const ruby = document.createElement('ruby')
    
    // Clone original content into ruby base
    Array.from(element.childNodes).forEach(node => {
      if (!node.classList || !node.classList.contains('translated-text')) {
        ruby.appendChild(node.cloneNode(true))
      }
    })
    
    // Translation annotation above
    const rt = document.createElement('rt')
    rt.textContent = translatedText
    rt.style.fontSize = '0.8em'
    rt.style.color = 'inherit'
    rt.style.opacity = '0.85'
    rt.style.fontWeight = 'normal'
    rt.style.fontStyle = 'italic'
    
    ruby.appendChild(rt)
    wrapper.appendChild(ruby)
    
    this.#updateElementDisplay(element, wrapper)
    element.insertBefore(wrapper, element.firstChild)
  }

  #updateElementDisplay(element, translationWrapper) {
    const data = this.#translatedElements.get(element)
    if (!data) return
    
    const isRuby = translationWrapper.querySelector('ruby') !== null
    
    switch (this.#translationMode) {
      case TranslationMode.TRANSLATION_ONLY:
        this.#hideOriginalText(element)
        translationWrapper.style.display = isRuby ? 'inline' : 'block'
        break
        
      case TranslationMode.ORIGINAL_ONLY:
        this.#restoreOriginalText(element)
        translationWrapper.style.display = 'none'
        break
        
      case TranslationMode.BILINGUAL:
        // Simple bilingual: show original + block translation above
        this.#restoreOriginalText(element)
        translationWrapper.style.display = 'block'
        break

      case TranslationMode.INTERLINEAR:
        // Ruby mode: wrapper contains original + annotations, hide raw original text
        this.#hideOriginalText(element)
        translationWrapper.style.display = 'inline'
        break
        
      case TranslationMode.OFF:
      default:
        this.#restoreOriginalText(element)
        translationWrapper.style.display = 'none'
        break
    }
  }

  #hideOriginalText(element) {
    // Use CSS to hide original content instead of removing DOM nodes
    if (!element.hasAttribute('data-original-visibility')) {
      element.setAttribute('data-original-visibility', 'hidden')
      
      // Hide all child nodes except translation elements using CSS
      Array.from(element.childNodes).forEach(node => {
        if (node.nodeType === Node.ELEMENT_NODE) {
          const el = node
          if (!el.classList || !el.classList.contains('translated-text')) {
            // Store and hide using CSS
            if (!el.hasAttribute('data-original-display')) {
              el.setAttribute('data-original-display', el.style.display || 'initial')
              el.style.display = 'none'
            }
          }
        } else if (node.nodeType === Node.TEXT_NODE) {
          // For text nodes, store content and make invisible
          if (!node.__originalContent) {
            node.__originalContent = node.textContent
            node.textContent = ''
          }
        }
      })
    }
    
    // Mark element as having hidden text
    element.classList.add('translation-source-hidden')
  }

  #restoreOriginalText(element) {
    // Restore visibility by reversing the hide operations
    if (element.hasAttribute('data-original-visibility')) {
      // Restore all child nodes
      Array.from(element.childNodes).forEach(node => {
        if (node.nodeType === Node.ELEMENT_NODE) {
          const el = node
          if (!el.classList || !el.classList.contains('translated-text')) {
            // Restore original display
            if (el.hasAttribute('data-original-display')) {
              const originalDisplay = el.getAttribute('data-original-display')
              el.style.display = originalDisplay === 'initial' ? '' : originalDisplay
              el.removeAttribute('data-original-display')
            }
          }
        } else if (node.nodeType === Node.TEXT_NODE) {
          // Restore text content
          if (node.__originalContent !== undefined) {
            node.textContent = node.__originalContent
            delete node.__originalContent
          }
        }
      })
      
      element.removeAttribute('data-original-visibility')
    }
    
    element.classList.remove('translation-source-hidden')
  }

  async #forceTranslateVisibleElements() {
    await Promise.all([...this.observedElements].filter(element => this.#isWithinTranslateWindow(element))
      .map(element => this.#translateElement(element)))
    if (this.#pendingQueue.size > 0 && !this.#isScrolling) {
      if (this.#batchTimer) { clearTimeout(this.#batchTimer); this.#batchTimer = null }
      await this.#flushBatchQueue()
    }
  }

  #updateTranslationDisplay() {
    // console.log('Updating translation display for mode:', this.#translationMode, 'Elements:', this.observedElements.size)
    this.#keepAnchor(() => this.observedElements.forEach(element => {
      const translationWrapper = element.querySelector('.translated-text')
      if (translationWrapper) {
        // console.log('Updating display for element with translation:', element)
        this.#updateElementDisplay(element, translationWrapper)
      } else {
        // console.log('No translation wrapper found for element:', element)
      }
    }))
  }

  destroy() {
    this.clearTranslations()
    this.#observer = null
  }
}
