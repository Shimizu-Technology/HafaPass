// Guarded `gt translate` for builds and shared parsed catalog parity engine
// (see translate-safe.mjs, src/locales/parity.test.js, and docs/TRANSLATIONS.md).
// Committed translation files and gt-lock.json are snapshotted first; if the CLI
// fails, times out, or writes anything that fails strict JSON/YAML parity against
// the English source, every snapshotted file is restored exactly as it was.
import { execSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { parse as parseYaml } from 'yaml'

export const TRANSLATE_TIMEOUT_MS = 120_000
export const SUPPORTED_TARGET_LOCALES = ['ko', 'ja', 'zh-Hant', 'zh', 'tl', 'pt']
export const MANIFEST_RELATIVE_PATH = 'config/translation_catalog_manifest.json'
const SHA256_HEX_PATTERN = /^[0-9a-f]{64}$/
const YAML_PARSE_OPTIONS = { uniqueKeys: true, version: '1.1', maxAliasCount: 0 }

const JSON_PLACEHOLDER = /\{\{\s*([^}]+?)\s*\}\}/g
const YAML_PLACEHOLDER_OR_ESCAPE = /%%|%\{(\w+)\}/g
const DOCUMENT_YAML_PLACEHOLDER_OR_ESCAPE = /%%|%\{(\w+)\}|(%@)/g
const TRADITIONAL_CHINESE_REGIONS = ['tw', 'hk', 'mo']
export const RELEASE_GATE_LOCALES = []
const UNSAFE_TAG_NAMES = new Set(['script', 'iframe', 'object', 'embed', 'style', 'svg', 'math'])
const VOID_HTML_TAGS = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr'])
const UNSAFE_SCHEME = /^\s*(?:javascript|data|vbscript)\s*:/i
const BARE_UNSAFE_URL = /(?:^|[\s(<"'`])(?:(?:javascript|vbscript):\S|data:(?:[a-z][a-z0-9.+-]*\/[a-z0-9.+-]+(?:;[^,\s]*)*|;base64),)/i
const ICU_TYPES = new Set(['plural', 'select', 'selectordinal', 'number', 'date', 'time', 'spellout', 'ordinal', 'duration'])
const BRANCHED_ICU_TYPES = new Set(['plural', 'select', 'selectordinal'])
const EXPLICIT_NUMERIC_SELECTOR = /^=[+-]?\d+(?:\.\d+)?$/
const ICU_OFFSET_PREFIX = /^offset\s*:\s*([+-]?\d+(?:\.\d+)?)(?=\s|$)/
const LOCK_TOP_LEVEL_KEYS = new Set(['version', 'branchId', 'entries'])
const LOCK_ENTRY_KEYS = new Set(['fileId', 'versionId', 'fileName', 'staged', 'translations'])
const LOCK_TRANSLATION_KEYS = new Set(['updatedAt', 'postProcessHash', 'fileName'])

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function valueKind(value) {
  if (value === null) return 'null'
  if (Array.isArray(value)) return 'array'
  return typeof value
}

export function extractPlaceholders(text, kind = 'json') {
  const source = String(text)
  if (kind === 'document-yaml') {
    const found = []
    for (const match of source.matchAll(DOCUMENT_YAML_PLACEHOLDER_OR_ESCAPE)) {
      if (match[1] !== undefined) found.push(`%{${match[1]}}`)
      else if (match[2] !== undefined) found.push(match[2])
    }
    return found.sort()
  }
  if (kind === 'yaml') {
    const found = []
    for (const match of source.matchAll(YAML_PLACEHOLDER_OR_ESCAPE)) {
      if (match[1] !== undefined) found.push(match[1])
    }
    return found.sort()
  }
  return [...source.matchAll(JSON_PLACEHOLDER)].map(match => match[1].trim()).sort()
}

function malformedPlaceholderProblems(text, kind) {
  const source = String(text)
  const problems = []
  if (kind === 'json') {
    const stripped = source.replace(JSON_PLACEHOLDER, '')
    if (stripped.includes('{{') || stripped.includes('}}')) {
      problems.push('has malformed {{placeholder}} syntax')
    }
  } else {
    const stripped = source.replace(YAML_PLACEHOLDER_OR_ESCAPE, '')
    if (stripped.includes('%{')) {
      problems.push('has malformed %{placeholder} syntax')
    }
  }
  return problems
}

function arraysEqual(a, b) {
  return a.length === b.length && a.every((value, index) => value === b[index])
}

function parseTagAttributes(attrs) {
  const parsed = []
  let cursor = 0
  while (cursor < attrs.length) {
    while (cursor < attrs.length && /\s/.test(attrs[cursor])) cursor += 1
    if (cursor >= attrs.length) break
    const nameStart = cursor
    while (cursor < attrs.length && !/[\s=/>"'`]/.test(attrs[cursor])) cursor += 1
    const rawName = attrs.slice(nameStart, cursor)
    if (!rawName) {
      cursor += 1
      continue
    }
    const name = rawName.toLowerCase()
    while (cursor < attrs.length && /\s/.test(attrs[cursor])) cursor += 1
    let value = null
    if (attrs[cursor] === '=') {
      cursor += 1
      while (cursor < attrs.length && /\s/.test(attrs[cursor])) cursor += 1
      if (cursor < attrs.length && (attrs[cursor] === '"' || attrs[cursor] === "'")) {
        const quote = attrs[cursor]
        cursor += 1
        const valueStart = cursor
        const closeIndex = attrs.indexOf(quote, cursor)
        if (closeIndex === -1) {
          value = attrs.slice(valueStart)
          cursor = attrs.length
        } else {
          value = attrs.slice(valueStart, closeIndex)
          cursor = closeIndex + 1
        }
      } else {
        const valueStart = cursor
        while (cursor < attrs.length && !/[\s>]/.test(attrs[cursor])) cursor += 1
        value = attrs.slice(valueStart, cursor)
      }
    }
    parsed.push({ name, value })
  }
  return parsed
}

function extractTextLinks(segment, contextPrefix, recordLink, errors) {
  const source = String(segment)
  const markdownLinkPattern = /(!?)\[([^\]]+)\]\(\s*(?:<([^>]+)>|([^)\s]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)/g
  for (const match of source.matchAll(markdownLinkPattern)) {
    const isImage = match[1] === '!'
    const target = (match[3] || match[4]).trim()
    if (UNSAFE_SCHEME.test(target)) {
      errors.push('contains disallowed URL scheme')
    }
    recordLink(`${contextPrefix}${isImage ? 'md-image' : 'md-link'}`, `:${target}`)
  }

  const withoutMarkdownLinks = source.replace(markdownLinkPattern, ' ')
  if (BARE_UNSAFE_URL.test(withoutMarkdownLinks)) {
    errors.push('contains disallowed URL scheme')
  }
  for (const match of withoutMarkdownLinks.matchAll(/https?:\/\/[^\s<>()[\]"']+/gi)) {
    recordLink(`${contextPrefix}bare`, `:${match[0].replace(/[.,;:!?]+$/, '')}`)
  }
}

function parseMarkupTags(text) {
  const source = String(text)
  const tags = []
  const links = []
  const stack = []
  const errors = []
  const slotCounts = new Map()
  const recordLink = (slotKey, detail) => {
    const seq = slotCounts.get(slotKey) || 0
    slotCounts.set(slotKey, seq + 1)
    links.push(`${slotKey}#${seq}${detail}`)
  }
  const tagPattern = /<(\/?)((?:[A-Za-z][A-Za-z0-9:_-]*|\d+))(\s[^<>]*?)?(\/?)>/g
  let lastIndex = 0

  for (const match of source.matchAll(tagPattern)) {
    const [raw, closingSlash, tagName, attrs = '', selfClosingSlash] = match
    const before = source.slice(lastIndex, match.index)
    if (/<[A-Za-z/]/.test(before)) {
      errors.push('contains malformed or unclosed markup tag')
    }
    const contextPrefix = stack.length > 0 ? `${stack.join('>')}>` : ''
    extractTextLinks(before, contextPrefix, recordLink, errors)
    lastIndex = match.index + raw.length

    const lower = tagName.toLowerCase()
    if (UNSAFE_TAG_NAMES.has(lower)) {
      errors.push(`contains disallowed markup tag <${tagName}>`)
    }

    const parsedAttrs = parseTagAttributes(attrs)
    const tagLinkAttrs = []
    for (const { name, value } of parsedAttrs) {
      if (value !== null && /^on[a-z]+$/i.test(name)) {
        errors.push(`contains disallowed inline event handler on <${tagName}>`)
      }
      if ((name === 'href' || name === 'src') && value !== null) {
        const target = value.trim()
        if (UNSAFE_SCHEME.test(target)) {
          errors.push(`contains disallowed URL scheme in <${tagName}>`)
        }
        tagLinkAttrs.push(`${name}=${target}`)
      }
    }
    tagLinkAttrs.sort()

    const isClosing = closingSlash === '/'
    const isSelfClosing = selfClosingSlash === '/' || (!isClosing && VOID_HTML_TAGS.has(lower))
    if (isClosing && selfClosingSlash === '/') {
      errors.push(`contains malformed closing tag ${raw}`)
      continue
    }
    if (isClosing && attrs.trim()) {
      errors.push(`contains attributes on closing tag ${raw}`)
    }

    if (isSelfClosing) {
      tags.push(`${tagName}/`)
      recordLink(`${contextPrefix}tag:${tagName}/`, `[${tagLinkAttrs.join(',')}]`)
    } else if (isClosing) {
      if (stack.length === 0 || stack[stack.length - 1] !== tagName) {
        errors.push(`contains unbalanced closing tag </${tagName}>`)
      } else {
        stack.pop()
      }
    } else {
      tags.push(tagName)
      recordLink(`${contextPrefix}tag:${tagName}`, `[${tagLinkAttrs.join(',')}]`)
      stack.push(tagName)
    }
  }

  const tail = source.slice(lastIndex)
  if (/<[A-Za-z/]/.test(tail)) {
    errors.push('contains malformed or unclosed markup tag')
  }
  const tailContextPrefix = stack.length > 0 ? `${stack.join('>')}>` : ''
  extractTextLinks(tail, tailContextPrefix, recordLink, errors)
  if (stack.length > 0) {
    errors.push(`has unclosed markup tag <${stack[stack.length - 1]}>`)
  }

  return { tags: tags.sort(), links: links.sort(), errors }
}

export function validateSafeMarkupAndLinks(englishText, translatedText) {
  const problems = []
  const english = String(englishText)
  const translated = String(translatedText)

  const enMarkup = parseMarkupTags(english)
  const trMarkup = parseMarkupTags(translated)
  for (const error of trMarkup.errors) {
    problems.push(error)
  }
  if (!arraysEqual(enMarkup.tags, trMarkup.tags)) {
    problems.push(`changed markup tags (expected [${enMarkup.tags.join(', ')}], got [${trMarkup.tags.join(', ')}])`)
  }
  if (!arraysEqual(enMarkup.links, trMarkup.links)) {
    problems.push(`changed link URLs (expected [${enMarkup.links.join(', ')}], got [${trMarkup.links.join(', ')}])`)
  }

  return problems
}

function validPluralCategoriesFor(locale, type) {
  const ruleType = type === 'selectordinal' ? 'ordinal' : 'cardinal'
  try {
    return new Set(new Intl.PluralRules(locale || 'en', { type: ruleType }).resolvedOptions().pluralCategories)
  } catch {
    return new Set(['other'])
  }
}

function skipWhitespace(text, index) {
  let cursor = index
  while (cursor < text.length && /\s/.test(text[cursor])) cursor += 1
  return cursor
}

function readBracedBlock(text, openIndex) {
  let depth = 0
  let inQuotes = false
  for (let i = openIndex; i < text.length; i += 1) {
    const ch = text[i]
    if (ch === "'") {
      if (text[i + 1] === "'") {
        i += 1
        continue
      }
      if (inQuotes) {
        inQuotes = false
        continue
      }
      const next = text[i + 1]
      if (next === '{' || next === '}' || next === '#') {
        inQuotes = true
        continue
      }
    }
    if (inQuotes) continue
    if (ch === '{') depth += 1
    else if (ch === '}') {
      depth -= 1
      if (depth === 0) return { content: text.slice(openIndex + 1, i), endIndex: i + 1 }
    }
  }
  return { error: 'unclosed ICU brace' }
}

function parseIcuBranches(body, type) {
  const branches = {}
  const errors = []
  let offset = 0
  let cursor = skipWhitespace(body, 0)

  if (type === 'plural' || type === 'selectordinal') {
    const offsetMatch = body.slice(cursor).match(ICU_OFFSET_PREFIX)
    if (offsetMatch) {
      offset = Number(offsetMatch[1])
      cursor = skipWhitespace(body, cursor + offsetMatch[0].length)
    } else if (/^offset\s*:/.test(body.slice(cursor))) {
      errors.push('invalid ICU offset value')
      return { branches, offset, errors }
    }
  }

  while (cursor < body.length) {
    const selectorStart = cursor
    while (cursor < body.length && !/[\s{}]/.test(body[cursor])) cursor += 1
    const selector = body.slice(selectorStart, cursor)
    if (!selector) {
      errors.push('expected ICU branch selector')
      break
    }
    cursor = skipWhitespace(body, cursor)
    if (body[cursor] !== '{') {
      errors.push(`expected '{' after ICU selector '${selector}'`)
      break
    }
    const block = readBracedBlock(body, cursor)
    if (block.error) {
      errors.push(block.error)
      break
    }
    if (Object.prototype.hasOwnProperty.call(branches, selector)) {
      errors.push(`duplicate ICU branch '${selector}'`)
    }
    branches[selector] = block.content
    cursor = skipWhitespace(body, block.endIndex)
  }

  return { branches, offset, errors }
}

export function parseIcuBlocks(text) {
  const source = String(text)
  const blocks = []
  const simpleArgs = []
  const errors = []
  const outsideParts = []
  let inQuotes = false
  let i = 0

  while (i < source.length) {
    const ch = source[i]
    if (ch === "'") {
      if (source[i + 1] === "'") {
        outsideParts.push("''")
        i += 2
        continue
      }
      if (inQuotes) {
        inQuotes = false
        outsideParts.push(ch)
        i += 1
        continue
      }
      const next = source[i + 1]
      if (next === '{' || next === '}' || next === '#') {
        inQuotes = true
        outsideParts.push(ch)
        i += 1
        continue
      }
    }

    if (!inQuotes && ch === '{' && source[i + 1] === '{') {
      const close = source.indexOf('}}', i + 2)
      if (close !== -1) {
        outsideParts.push(source.slice(i, close + 2))
        i = close + 2
        continue
      }
      outsideParts.push('{{')
      i += 2
      continue
    }

    if (!inQuotes && ch === '%' && source[i + 1] === '{') {
      const close = source.indexOf('}', i + 2)
      if (close !== -1) {
        outsideParts.push(source.slice(i, close + 1))
        i = close + 1
        continue
      }
      outsideParts.push('%{')
      i += 2
      continue
    }

    if (!inQuotes && ch === '{') {
      const lookahead = source.slice(i + 1)
      const headerMatch = lookahead.match(/^\s*([\w.]+)\s*,\s*([a-zA-Z]+)\s*(?:,|\})/)
      if (headerMatch && ICU_TYPES.has(headerMatch[2])) {
        const block = readBracedBlock(source, i)
        if (block.error) {
          errors.push(block.error)
          break
        }
        const innerMatch = block.content.match(/^\s*([\w.]+)\s*,\s*([a-zA-Z]+)\s*(?:,([\s\S]*))?$/)
        const name = innerMatch[1]
        const type = innerMatch[2]
        const rest = innerMatch[3] ?? ''
        if (BRANCHED_ICU_TYPES.has(type)) {
          const parsedBranches = parseIcuBranches(rest, type)
          errors.push(...parsedBranches.errors)
          const nested = {}
          for (const [selector, branchText] of Object.entries(parsedBranches.branches)) {
            const sub = parseIcuBlocks(branchText)
            errors.push(...sub.errors)
            nested[selector] = { text: branchText, ...sub }
          }
          blocks.push({ name, type, offset: parsedBranches.offset, branches: nested })
        } else {
          blocks.push({ name, type, format: rest.trim() })
        }
        i = block.endIndex
        continue
      }

      const simpleMatch = lookahead.match(/^\s*([\w.]+)\s*\}/)
      if (simpleMatch) {
        simpleArgs.push(simpleMatch[1])
        i += 1 + simpleMatch[0].length
        continue
      }
    }

    outsideParts.push(ch)
    i += 1
  }

  return {
    blocks,
    simpleArgs: simpleArgs.sort(),
    errors,
    outsideText: outsideParts.join(''),
    hasIcu: blocks.length > 0 || simpleArgs.length > 0 || errors.length > 0,
  }
}

function validateIcuNode(enParsed, trParsed, { locale, kind }) {
  const problems = []
  for (const error of trParsed.errors) {
    problems.push(`invalid ICU syntax: ${error}`)
  }

  const enSig = enParsed.blocks.map(block => `${block.name}:${block.type}`).sort()
  const trSig = trParsed.blocks.map(block => `${block.name}:${block.type}`).sort()
  if (!arraysEqual(enSig, trSig)) {
    problems.push(`ICU arguments mismatch (expected [${enSig.join(', ')}], got [${trSig.join(', ')}])`)
    return problems
  }

  if (!arraysEqual(extractPlaceholders(enParsed.outsideText, kind), extractPlaceholders(trParsed.outsideText, kind))) {
    problems.push(kind === 'json' ? 'changed its {{placeholders}}' : 'changed its %{placeholders}')
  }
  problems.push(...malformedPlaceholderProblems(trParsed.outsideText, kind))
  if (!arraysEqual(enParsed.simpleArgs, trParsed.simpleArgs)) {
    problems.push('changed its ICU {placeholders}')
  }

  const enByKey = new Map()
  for (const block of enParsed.blocks) {
    const key = `${block.name}:${block.type}`
    if (!enByKey.has(key)) enByKey.set(key, [])
    enByKey.get(key).push(block)
  }

  const usedIndices = new Map()
  for (const trBlock of trParsed.blocks) {
    const key = `${trBlock.name}:${trBlock.type}`
    const index = usedIndices.get(key) || 0
    usedIndices.set(key, index + 1)
    const enBlock = enByKey.get(key)?.[index]
    if (!enBlock || !BRANCHED_ICU_TYPES.has(trBlock.type)) continue

    const trSelectors = Object.keys(trBlock.branches)
    if (!trSelectors.includes('other')) {
      problems.push(`ICU ${trBlock.type} '${trBlock.name}' is missing required 'other' branch`)
    }

    if (trBlock.type === 'select') {
      const enSelectors = Object.keys(enBlock.branches).sort()
      const sortedTr = [...trSelectors].sort()
      if (!arraysEqual(enSelectors, sortedTr)) {
        problems.push(`ICU select '${trBlock.name}' branches mismatch (expected [${enSelectors.join(', ')}], got [${sortedTr.join(', ')}])`)
      }
      for (const selector of trSelectors) {
        const enBranch = enBlock.branches[selector]
        const trBranch = trBlock.branches[selector]
        if (!enBranch) continue
        if (enBranch.text.trim() !== '' && trBranch.text.trim() === '') {
          problems.push(`ICU select '${trBlock.name}' branch '${selector}' must not be blank`)
        }
        problems.push(...validateIcuNode(enBranch, trBranch, { locale, kind }))
      }
    } else {
      if ((enBlock.offset || 0) !== (trBlock.offset || 0)) {
        problems.push(`ICU ${trBlock.type} '${trBlock.name}' offset mismatch (expected ${enBlock.offset || 0}, got ${trBlock.offset || 0})`)
      }
      const enExactSelectors = new Set(
        Object.keys(enBlock.branches).filter(selector => EXPLICIT_NUMERIC_SELECTOR.test(selector)),
      )
      const trExactSelectors = new Set(
        trSelectors.filter(selector => EXPLICIT_NUMERIC_SELECTOR.test(selector)),
      )
      for (const selector of [...enExactSelectors].sort()) {
        if (!trExactSelectors.has(selector)) {
          problems.push(`ICU ${trBlock.type} '${trBlock.name}' is missing explicit selector '${selector}'`)
        }
      }
      for (const selector of [...trExactSelectors].sort()) {
        if (!enExactSelectors.has(selector)) {
          problems.push(`ICU ${trBlock.type} '${trBlock.name}' has unexpected explicit selector '${selector}'`)
        }
      }
      const validCategories = validPluralCategoriesFor(locale, trBlock.type)
      for (const selector of trSelectors) {
        const isExact = EXPLICIT_NUMERIC_SELECTOR.test(selector)
        if (!isExact && !validCategories.has(selector)) {
          problems.push(`ICU ${trBlock.type} '${trBlock.name}' has invalid category '${selector}' for locale '${locale || 'en'}'`)
        }
        const trBranch = trBlock.branches[selector]
        const enBranch = enBlock.branches[selector] || enBlock.branches.other
        if (!enBranch) continue
        if (enBranch.text.trim() !== '' && trBranch.text.trim() === '') {
          problems.push(`ICU ${trBlock.type} '${trBlock.name}' branch '${selector}' must not be blank`)
        }
        problems.push(...validateIcuNode(enBranch, trBranch, { locale, kind }))
      }
    }
  }

  return problems
}

export function validateMessageString(englishText, translatedText, { kind = 'json', locale = 'en' } = {}) {
  const problems = []
  const english = String(englishText)
  const translated = String(translatedText)

  if (english.trim() !== '' && translated.trim() === '') {
    problems.push('must not be blank')
    return problems
  }
  if (english === '' && translated !== '') {
    problems.push('must stay empty to match English')
    return problems
  }

  const enIcu = parseIcuBlocks(english)
  const trIcu = parseIcuBlocks(translated)
  if (enIcu.hasIcu || trIcu.hasIcu) {
    problems.push(...validateIcuNode(enIcu, trIcu, { locale, kind }))
  } else {
    problems.push(...malformedPlaceholderProblems(translated, kind))
    const enPlaceholders = extractPlaceholders(english, kind)
    const trPlaceholders = extractPlaceholders(translated, kind)
    if (!arraysEqual(enPlaceholders, trPlaceholders)) {
      problems.push(kind === 'json' ? 'changed its {{placeholders}}' : 'changed its %{placeholders}')
    }
  }

  problems.push(...validateSafeMarkupAndLinks(english, translated))
  return problems
}

export function flattenLeafStrings(value, prefix = '', out = {}) {
  if (isPlainObject(value)) {
    for (const [key, child] of Object.entries(value)) {
      flattenLeafStrings(child, prefix ? `${prefix}.${key}` : key, out)
    }
  } else if (Array.isArray(value)) {
    value.forEach((child, index) => {
      flattenLeafStrings(child, `${prefix}[${index}]`, out)
    })
  } else if (typeof value === 'string') {
    out[prefix] = value
  }
  return out
}

function validateTranslatedSafety(node, file, path = '', problems = []) {
  if (isPlainObject(node)) {
    for (const [key, child] of Object.entries(node)) {
      validateTranslatedSafety(child, file, path ? `${path}.${key}` : key, problems)
    }
  } else if (Array.isArray(node)) {
    node.forEach((child, index) => {
      validateTranslatedSafety(child, file, `${path}[${index}]`, problems)
    })
  } else if (typeof node === 'string') {
    const label = path || '<root>'
    const trMarkup = parseMarkupTags(node)
    for (const error of trMarkup.errors) {
      problems.push(`${file}: ${label} ${error}`)
    }
  }
  return problems
}

export function compareCatalog(english, translated, {
  file = '<catalog>',
  kind = 'json',
  locale = 'en',
  strictKeys = true,
  intentionalIdentical = null,
} = {}) {
  if (!strictKeys) {
    return validateTranslatedSafety(translated, file)
  }

  const problems = []
  const seenLeafPaths = new Set()

  function walk(enNode, trNode, path) {
    const label = path || '<root>'
    const enKind = valueKind(enNode)
    const trKind = valueKind(trNode)
    if (enKind !== trKind) {
      problems.push(`${file}: ${label} type mismatch (expected ${enKind}, got ${trKind})`)
      return
    }

    if (enKind === 'object') {
      const enKeys = Object.keys(enNode)
      const trKeys = Object.keys(trNode)
      const enKeySet = new Set(enKeys)
      const trKeySet = new Set(trKeys)

      if (strictKeys) {
        for (const key of enKeys) {
          if (!trKeySet.has(key)) {
            problems.push(`${file}: missing key ${path ? `${path}.${key}` : key}`)
          }
        }
        for (const key of trKeys) {
          if (!enKeySet.has(key)) {
            problems.push(`${file}: extra key ${path ? `${path}.${key}` : key}`)
          }
        }
      }

      for (const key of enKeys) {
        if (!trKeySet.has(key)) continue
        walk(enNode[key], trNode[key], path ? `${path}.${key}` : key)
      }
      return
    }

    if (enKind === 'array') {
      if (enNode.length !== trNode.length) {
        problems.push(`${file}: ${label} array length mismatch (expected ${enNode.length}, got ${trNode.length})`)
      }
      const count = Math.min(enNode.length, trNode.length)
      for (let i = 0; i < count; i += 1) {
        walk(enNode[i], trNode[i], `${label}[${i}]`)
      }
      return
    }

    if (enKind === 'string') {
      seenLeafPaths.add(label)
      for (const issue of validateMessageString(enNode, trNode, { kind, locale })) {
        problems.push(`${file}: ${label} ${issue}`)
      }
      if (intentionalIdentical && enNode.trim() !== '' && trNode === enNode) {
        const reason = intentionalIdentical[label]
        if (typeof reason !== 'string' || reason.trim().length < 15) {
          problems.push(`${file}: ${label} is identical to English without a documented reason in intentional-identical.json`)
        }
      }
    }
  }

  walk(english, translated, '')

  if (intentionalIdentical && strictKeys) {
    for (const [key, reason] of Object.entries(intentionalIdentical)) {
      if (!seenLeafPaths.has(key)) continue
      if (typeof reason !== 'string' || reason.trim().length < 15) {
        problems.push(`${file}: intentional-identical reason for ${key} must be at least 15 characters`)
      }
    }
  }

  return problems
}

// Problems in one generated JSON locale file compared with en.json.
export function jsonProblems(english, translatedText, file, options = {}) {
  let englishObj = english
  if (typeof english === 'string') {
    try { englishObj = JSON.parse(english) } catch { return [`${file}: English source is not valid JSON`] }
  }
  if (!isPlainObject(englishObj)) return [`${file}: English source root must be a JSON object`]

  let translated
  try { translated = JSON.parse(translatedText) } catch { return [`${file}: not valid JSON`] }
  if (!isPlainObject(translated)) return [`${file}: root must be a JSON object`]

  return compareCatalog(englishObj, translated, {
    file,
    kind: 'json',
    locale: options.locale || 'en',
    strictKeys: options.strictKeys ?? true,
    intentionalIdentical: options.intentionalIdentical || null,
  })
}

// Problems in one generated rootless YAML locale file compared with en.yml.
export function yamlProblems(englishSource, translatedSource, file, options = {}) {
  let englishObj = englishSource
  if (typeof englishSource === 'string') {
    try {
      englishObj = parseYaml(englishSource, YAML_PARSE_OPTIONS)
    } catch (error) {
      return [`${file}: English source is not valid YAML (${error.message.split('\n')[0]})`]
    }
  }
  if (!isPlainObject(englishObj)) return [`${file}: English source root must be a YAML mapping`]

  let translated
  try {
    translated = parseYaml(translatedSource, YAML_PARSE_OPTIONS)
  } catch (error) {
    return [`${file}: not valid YAML (${error.message.split('\n')[0]})`]
  }
  if (!isPlainObject(translated)) return [`${file}: root must be a YAML mapping`]

  const enTopKeys = Object.keys(englishObj)
  const requiredRoot = options.requiredRoot
    ?? (enTopKeys.length === 1 && enTopKeys[0] === 'emails' && isPlainObject(englishObj.emails)
      ? 'emails'
      : null)
  if (requiredRoot) {
    const trTopKeys = Object.keys(translated)
    if (trTopKeys.length !== 1 || trTopKeys[0] !== requiredRoot || !isPlainObject(translated[requiredRoot])) {
      return [`${file}: expected single top-level '${requiredRoot}' mapping, got [${trTopKeys.join(', ')}]`]
    }
  }

  return compareCatalog(englishObj, translated, {
    file,
    kind: 'yaml',
    locale: options.locale || 'en',
    strictKeys: options.strictKeys ?? true,
    intentionalIdentical: options.intentionalIdentical || null,
  })
}

export function documentYamlProblems(englishSource, translatedSource, file, options = {}) {
  const locale = options.locale || 'en'
  let englishObj = englishSource
  if (typeof englishSource === 'string') {
    try {
      englishObj = parseYaml(englishSource, YAML_PARSE_OPTIONS)
    } catch (error) {
      return [`${file}: English document source is not valid YAML (${error.message.split('\n')[0]})`]
    }
  }
  if (!isPlainObject(englishObj)) return [`${file}: English document source root must be a YAML mapping`]
  const enTopKeys = Object.keys(englishObj)
  if (enTopKeys.length !== 1 || enTopKeys[0] !== 'en' || !isPlainObject(englishObj.en)) {
    return [`${file}: English document source must have a single 'en' root mapping`]
  }
  const enBody = englishObj.en
  const enBodyKeys = Object.keys(enBody)
  if (enBodyKeys.length !== 1 || enBodyKeys[0] !== 'ticket_documents' || !isPlainObject(enBody.ticket_documents)) {
    return [`${file}: English document source must have a single 'ticket_documents' mapping under 'en', got [${enBodyKeys.join(', ')}]`]
  }

  let translated
  try {
    translated = parseYaml(translatedSource, YAML_PARSE_OPTIONS)
  } catch (error) {
    return [`${file}: not valid YAML (${error.message.split('\n')[0]})`]
  }
  if (!isPlainObject(translated)) return [`${file}: root must be a YAML mapping`]

  const trTopKeys = Object.keys(translated)
  if (trTopKeys.length !== 1 || trTopKeys[0] !== locale || !isPlainObject(translated[locale])) {
    return [`${file}: expected single top-level locale root '${locale}', got [${trTopKeys.join(', ')}]`]
  }
  const trBody = translated[locale]
  const trBodyKeys = Object.keys(trBody)
  if (trBodyKeys.length !== 1 || trBodyKeys[0] !== 'ticket_documents' || !isPlainObject(trBody.ticket_documents)) {
    return [`${file}: expected single 'ticket_documents' mapping under '${locale}', got [${trBodyKeys.join(', ')}]`]
  }

  return compareCatalog(enBody, trBody, {
    file,
    kind: 'document-yaml',
    locale,
    strictKeys: options.strictKeys ?? true,
    intentionalIdentical: options.intentionalIdentical || null,
  })
}

export function normalizeLocaleCode(tag) {
  const parts = String(tag || '').trim().replace(/_/g, '-').toLowerCase().split('-')
  switch (parts[0]) {
    case 'en':
    case 'ko':
    case 'ja':
    case 'pt':
      return parts[0]
    case 'tl':
    case 'fil':
      return 'tl'
    case 'zh': {
      const rest = parts.slice(1)
      if (rest.includes('hans')) return 'zh'
      if (rest.includes('hant') || rest.some(part => TRADITIONAL_CHINESE_REGIONS.includes(part))) return 'zh-Hant'
      return 'zh'
    }
    default:
      return null
  }
}

export function resolveEnabledReleaseLocales({
  env = process.env,
  baseLocales = RELEASE_GATE_LOCALES,
  explicitLocales = [],
} = {}) {
  const raw = [
    ...baseLocales,
    ...String(env.HAFAPASS_PARITY_ROLLOUT_LOCALES || '').split(','),
    ...String(env.VITE_ENABLED_LOCALES || '').split(','),
    ...String(env.HAFAPASS_ENABLED_LOCALES || '').split(','),
    ...(Array.isArray(explicitLocales) ? explicitLocales : String(explicitLocales || '').split(',')),
  ]
  const resolved = []
  const seen = new Set()
  for (const item of raw) {
    const code = normalizeLocaleCode(item)
    if (!code || code === 'en' || seen.has(code)) continue
    seen.add(code)
    resolved.push(code)
  }
  return resolved
}

export function sha256File(filePath) {
  if (!existsSync(filePath)) return null
  return createHash('sha256').update(readFileSync(filePath)).digest('hex')
}

export function computeLocaleManifestEntry({
  root,
  apiRoot = resolve(root, '../hafapass_api'),
  locale,
}) {
  return {
    sources: {
      frontend_en_json: sha256File(resolve(root, 'src/locales/en.json')),
      email_en_yml: sha256File(resolve(apiRoot, 'config/email_locales/en.yml')),
      documents_en_yml: sha256File(resolve(apiRoot, 'config/locales/ticket_documents.en.yml')),
    },
    targets: {
      frontend_json: sha256File(resolve(root, `src/locales/${locale}.json`)),
      email_yml: sha256File(resolve(apiRoot, `config/email_locales/${locale}.yml`)),
      documents_yml: sha256File(resolve(apiRoot, `config/locales/ticket_documents.${locale}.yml`)),
    },
  }
}

export function readCatalogManifest(apiRoot) {
  const manifestPath = resolve(apiRoot, MANIFEST_RELATIVE_PATH)
  if (!existsSync(manifestPath)) {
    return { path: manifestPath, exists: false, data: null, error: null }
  }
  let parsed
  try {
    parsed = JSON.parse(readFileSync(manifestPath, 'utf-8'))
  } catch (error) {
    return {
      path: manifestPath,
      exists: true,
      data: null,
      error: `${MANIFEST_RELATIVE_PATH}: not valid JSON (${error.message.split('\n')[0]})`,
    }
  }
  if (!isPlainObject(parsed) || parsed.version !== 1 || !isPlainObject(parsed.locales)) {
    return {
      path: manifestPath,
      exists: true,
      data: null,
      error: `${MANIFEST_RELATIVE_PATH}: expected JSON object with version 1 and 'locales' mapping`,
    }
  }
  return { path: manifestPath, exists: true, data: parsed, error: null }
}

export function writeCatalogManifest(apiRoot, manifestData) {
  const manifestPath = resolve(apiRoot, MANIFEST_RELATIVE_PATH)
  mkdirSync(dirname(manifestPath), { recursive: true })
  const sortedLocales = {}
  for (const locale of Object.keys(manifestData.locales || {}).sort()) {
    sortedLocales[locale] = manifestData.locales[locale]
  }
  const normalized = {
    version: 1,
    locales: sortedLocales,
  }
  writeFileSync(manifestPath, `${JSON.stringify(normalized, null, 2)}\n`, 'utf-8')
  return manifestPath
}

function validateManifestEntryForLocale(manifestData, { root, apiRoot, locale }) {
  const entry = manifestData?.locales?.[locale]
  if (!isPlainObject(entry)) {
    return [
      `${MANIFEST_RELATIVE_PATH}: missing approval manifest entry for enabled locale '${locale}' `
      + `(run Sync Translations or --approve-locales=${locale} after review)`,
    ]
  }
  if (!isPlainObject(entry.sources) || !isPlainObject(entry.targets)) {
    return [`${MANIFEST_RELATIVE_PATH}: locale '${locale}' entry must include 'sources' and 'targets' mappings`]
  }

  const actual = computeLocaleManifestEntry({ root, apiRoot, locale })
  const problems = []

  for (const [key, actualHash] of Object.entries(actual.sources)) {
    if (!actualHash) continue
    const expectedHash = entry.sources[key]
    if (typeof expectedHash !== 'string' || !SHA256_HEX_PATTERN.test(expectedHash)) {
      problems.push(`${MANIFEST_RELATIVE_PATH}: locale '${locale}' is missing valid SHA-256 hash for source '${key}'`)
    } else if (expectedHash !== actualHash) {
      problems.push(
        `${MANIFEST_RELATIVE_PATH}: locale '${locale}' is stale — English source '${key}' changed since last sync/approval `
        + `(run Sync Translations or --approve-locales=${locale} after review)`,
      )
    }
  }

  for (const [key, actualHash] of Object.entries(actual.targets)) {
    if (!actualHash) continue
    const expectedHash = entry.targets[key]
    if (typeof expectedHash !== 'string' || !SHA256_HEX_PATTERN.test(expectedHash)) {
      problems.push(`${MANIFEST_RELATIVE_PATH}: locale '${locale}' is missing valid SHA-256 hash for target '${key}'`)
    } else if (expectedHash !== actualHash) {
      problems.push(
        `${MANIFEST_RELATIVE_PATH}: locale '${locale}' target '${key}' was modified without updating the approval manifest `
        + `(re-sync or run --approve-locales=${locale} after review)`,
      )
    }
  }

  return problems
}

function collectCanonicalLocaleTargets({ root, apiRoot, locale, configuredFiles }) {
  const canonical = [
    {
      kind: 'json',
      locale,
      sourcePath: resolve(root, 'src/locales/en.json'),
      path: resolve(root, `src/locales/${locale}.json`),
    },
    {
      kind: 'yaml',
      locale,
      sourcePath: resolve(apiRoot, 'config/email_locales/en.yml'),
      path: resolve(apiRoot, `config/email_locales/${locale}.yml`),
    },
  ]
  const seenPaths = new Set(canonical.map(item => resolve(item.path)))
  for (const file of configuredFiles) {
    if (file.kind === 'lock' || file.locale !== locale) continue
    const resolvedPath = resolve(file.path)
    if (seenPaths.has(resolvedPath)) continue
    seenPaths.add(resolvedPath)
    canonical.push(file)
  }
  return canonical
}

export function verifyCommittedCatalogParity({
  root,
  apiRoot = resolve(root, '../hafapass_api'),
  env = process.env,
  baseLocales = RELEASE_GATE_LOCALES,
  explicitLocales = [],
  skipManifestCheck = false,
} = {}) {
  const problems = []
  let targets = { defaultLocale: 'en', locales: [], files: [], customMapping: {} }
  try {
    targets = translationTargets(root)
  } catch (error) {
    problems.push(`gt.config.json unreadable: ${error.message}`)
  }

  const knownLocales = new Set([...SUPPORTED_TARGET_LOCALES, ...targets.locales])

  const explicitRaw = [
    ...String(env.HAFAPASS_PARITY_ROLLOUT_LOCALES || '').split(','),
    ...(Array.isArray(explicitLocales) ? explicitLocales : String(explicitLocales || '').split(',')),
  ].map(item => item.trim()).filter(Boolean)

  for (const rawCode of explicitRaw) {
    const normalized = normalizeLocaleCode(rawCode)
    if (!normalized || (normalized !== 'en' && !knownLocales.has(normalized))) {
      problems.push(`unsupported locale '${rawCode}' requested for parity verification`)
    }
  }

  const releaseLocales = resolveEnabledReleaseLocales({ env, baseLocales, explicitLocales })

  const intentionalPath = resolve(root, 'src/locales/intentional-identical.json')
  let intentionalIdentical = {}
  if (existsSync(intentionalPath)) {
    try {
      const parsed = JSON.parse(readFileSync(intentionalPath, 'utf-8'))
      if (isPlainObject(parsed)) intentionalIdentical = parsed
      else problems.push(`${intentionalPath}: root must be a JSON object`)
    } catch {
      problems.push(`${intentionalPath}: not valid JSON`)
    }
  }

  const manifest = readCatalogManifest(apiRoot)
  if (manifest.error) {
    problems.push(manifest.error)
  } else if (!skipManifestCheck && releaseLocales.length > 0 && !manifest.exists) {
    problems.push(
      `${MANIFEST_RELATIVE_PATH}: missing translation catalog approval manifest for enabled locales (${releaseLocales.join(', ')})`,
    )
  }

  const enDocPath = resolve(apiRoot, 'config/locales/ticket_documents.en.yml')
  const hasEnDoc = existsSync(enDocPath)
  const enDocRaw = hasEnDoc ? readFileSync(enDocPath, 'utf-8') : null
  if (!hasEnDoc) {
    problems.push(`${enDocPath}: missing English ticket document source`)
  } else {
    const selfProblems = documentYamlProblems(enDocRaw, enDocRaw, enDocPath, { locale: 'en', strictKeys: true })
    problems.push(...selfProblems)
  }

  for (const locale of releaseLocales) {
    const localeTargets = collectCanonicalLocaleTargets({
      root,
      apiRoot,
      locale,
      configuredFiles: targets.files,
    })
    const allowlist = isPlainObject(intentionalIdentical[locale]) ? intentionalIdentical[locale] : {}
    const combinedEnglish = {}
    const combinedTranslated = {}

    for (const target of localeTargets) {
      if (!existsSync(target.sourcePath)) {
        problems.push(`${target.sourcePath}: missing English source catalog`)
        continue
      }
      if (!existsSync(target.path)) {
        problems.push(`${target.path}: missing required release locale catalog`)
        continue
      }
      const englishRaw = readFileSync(target.sourcePath, 'utf-8')
      const translatedRaw = readFileSync(target.path, 'utf-8')
      let englishParsed
      try {
        englishParsed = target.kind === 'json'
          ? JSON.parse(englishRaw)
          : parseYaml(englishRaw, YAML_PARSE_OPTIONS)
      } catch (error) {
        const format = target.kind === 'json' ? 'JSON' : 'YAML'
        problems.push(`${target.sourcePath}: English source is not valid ${format} (${error.message.split('\n')[0]})`)
        continue
      }
      if (!isPlainObject(englishParsed)) {
        const rootType = target.kind === 'json' ? 'JSON object' : 'YAML mapping'
        problems.push(`${target.sourcePath}: English source root must be a ${rootType}`)
        continue
      }
      const fileProblems = target.kind === 'json'
        ? jsonProblems(englishParsed, translatedRaw, target.path, { locale, strictKeys: true, intentionalIdentical: allowlist })
        : yamlProblems(englishParsed, translatedRaw, target.path, { locale, strictKeys: true, intentionalIdentical: allowlist, requiredRoot: 'emails' })
      problems.push(...fileProblems)

      Object.assign(combinedEnglish, flattenLeafStrings(englishParsed))
      try {
        const translatedParsed = target.kind === 'json'
          ? JSON.parse(translatedRaw)
          : parseYaml(translatedRaw, YAML_PARSE_OPTIONS)
        Object.assign(combinedTranslated, flattenLeafStrings(translatedParsed))
      } catch {
        // Parse errors are already reported above.
      }
    }

    const docPath = resolve(apiRoot, `config/locales/ticket_documents.${locale}.yml`)
    if (!existsSync(docPath)) {
      problems.push(`${docPath}: missing required release locale document catalog`)
    } else if (hasEnDoc) {
      problems.push(...documentYamlProblems(enDocRaw, readFileSync(docPath, 'utf-8'), docPath, { locale, strictKeys: true }))
    }

    if (!skipManifestCheck && manifest.data) {
      problems.push(...validateManifestEntryForLocale(manifest.data, { root, apiRoot, locale }))
    }

    for (const [key, reason] of Object.entries(allowlist)) {
      if (typeof reason !== 'string' || reason.trim().length < 15) {
        problems.push(`${locale}: intentional-identical reason for ${key} must be at least 15 characters`)
      }
      if (!(key in combinedEnglish)) {
        problems.push(`${locale}: stale intentional-identical key ${key} does not exist in English source`)
      } else if (combinedTranslated[key] !== combinedEnglish[key]) {
        problems.push(`${locale}: stale intentional-identical key ${key} is no longer identical to English`)
      }
    }
  }

  const allCheckedLocales = [...knownLocales]
  for (const locale of allCheckedLocales.filter(code => !releaseLocales.includes(code))) {
    const localeTargets = collectCanonicalLocaleTargets({
      root,
      apiRoot,
      locale,
      configuredFiles: targets.files,
    })
    for (const target of localeTargets) {
      if (!existsSync(target.sourcePath)) {
        problems.push(`${target.sourcePath}: missing English source catalog`)
        continue
      }
      if (!existsSync(target.path)) {
        problems.push(`${target.path}: missing committed locale catalog`)
        continue
      }
      const englishRaw = readFileSync(target.sourcePath, 'utf-8')
      const translatedRaw = readFileSync(target.path, 'utf-8')
      const fileProblems = target.kind === 'json'
        ? jsonProblems(englishRaw, translatedRaw, target.path, { locale, strictKeys: false })
        : yamlProblems(englishRaw, translatedRaw, target.path, { locale, strictKeys: false, requiredRoot: 'emails' })
      problems.push(...fileProblems)
    }

    const docPath = resolve(apiRoot, `config/locales/ticket_documents.${locale}.yml`)
    if (hasEnDoc && existsSync(docPath)) {
      problems.push(...documentYamlProblems(enDocRaw, readFileSync(docPath, 'utf-8'), docPath, { locale, strictKeys: false }))
    }
  }

  return {
    ok: problems.length === 0,
    releaseLocales,
    checkedLocales: allCheckedLocales,
    problems,
  }
}

export function translationTargets(root) {
  const config = JSON.parse(readFileSync(join(root, 'gt.config.json'), 'utf-8'))
  const defaultLocale = config.defaultLocale || 'en'
  const locales = Array.isArray(config.locales) ? config.locales : []
  const jsonPatterns = Array.isArray(config.files?.json?.include) ? config.files.json.include : []
  const yamlPatterns = Array.isArray(config.files?.yaml?.include) ? config.files.yaml.include : []
  const fill = (pattern, locale) => resolve(root, pattern.replaceAll('[locale]', locale))

  const jsonFiles = jsonPatterns.map(pattern => fill(pattern, defaultLocale))
  const yamlFiles = yamlPatterns.map(pattern => fill(pattern, defaultLocale))

  const files = []
  for (const locale of locales) {
    for (const pattern of jsonPatterns) {
      files.push({
        kind: 'json',
        locale,
        pattern,
        sourcePath: fill(pattern, defaultLocale),
        path: fill(pattern, locale),
      })
    }
    for (const pattern of yamlPatterns) {
      files.push({
        kind: 'yaml',
        locale,
        pattern,
        sourcePath: fill(pattern, defaultLocale),
        path: fill(pattern, locale),
      })
    }
  }
  files.push({ kind: 'lock', path: join(root, 'gt-lock.json') })

  return {
    root,
    defaultLocale,
    locales,
    customMapping: isPlainObject(config.customMapping) ? config.customMapping : {},
    english: {
      json: jsonFiles[0],
      yaml: yamlFiles[0],
      jsonFiles,
      yamlFiles,
    },
    files,
  }
}

export function snapshot(paths) {
  return new Map(paths.map(path => [path, existsSync(path) ? readFileSync(path) : null]))
}

export function restore(saved) {
  for (const [path, contents] of saved) {
    if (contents === null) rmSync(path, { force: true })
    else writeFileSync(path, contents)
  }
}

function validateLockFile(path, targets) {
  if (!existsSync(path)) return [`${path}: missing`]

  let parsed
  try {
    parsed = JSON.parse(readFileSync(path, 'utf-8'))
  } catch {
    return [`${path}: not valid JSON`]
  }

  if (!isPlainObject(parsed)) {
    return [`${path}: gt-lock.json root must be a JSON object`]
  }

  const problems = []
  for (const key of Object.keys(parsed)) {
    if (!LOCK_TOP_LEVEL_KEYS.has(key)) {
      problems.push(`${path}: gt-lock.json contains unsupported top-level field '${key}'`)
    }
  }
  if (parsed.version !== 2) {
    problems.push(`${path}: gt-lock.json must use version 2`)
  }
  if (typeof parsed.branchId !== 'string' || parsed.branchId.trim() === '') {
    problems.push(`${path}: gt-lock.json is missing a valid branchId`)
  }
  if (!Array.isArray(parsed.entries)) {
    problems.push(`${path}: gt-lock.json must include an entries array`)
    return problems
  }

  const lockRoot = targets.root || dirname(path)
  const catalogTargets = targets.files.filter(file => file.kind !== 'lock')
  if (catalogTargets.length > 0 && parsed.entries.length === 0) {
    problems.push(`${path}: gt-lock.json entries must not be empty`)
    return problems
  }

  const entriesBySource = new Map()
  const seenFileIds = new Set()
  for (let i = 0; i < parsed.entries.length; i += 1) {
    const entry = parsed.entries[i]
    if (!isPlainObject(entry)) {
      problems.push(`${path}: gt-lock.json entries[${i}] must be an object`)
      continue
    }
    const entryLabel = typeof entry.fileName === 'string' && entry.fileName.trim() !== ''
      ? `entry for ${entry.fileName}`
      : `entries[${i}]`
    for (const key of Object.keys(entry)) {
      if (!LOCK_ENTRY_KEYS.has(key)) {
        problems.push(`${path}: gt-lock.json ${entryLabel} contains unsupported field '${key}'`)
      }
    }
    if (typeof entry.fileId !== 'string' || entry.fileId.trim() === '') {
      problems.push(`${path}: gt-lock.json ${entryLabel} is missing fileId`)
    } else if (seenFileIds.has(entry.fileId)) {
      problems.push(`${path}: gt-lock.json has duplicate fileId ${entry.fileId}`)
    } else {
      seenFileIds.add(entry.fileId)
    }
    if (typeof entry.versionId !== 'string' || entry.versionId.trim() === '') {
      problems.push(`${path}: gt-lock.json ${entryLabel} is missing versionId`)
    }
    if (entry.staged !== undefined) {
      if (typeof entry.staged !== 'boolean') {
        problems.push(`${path}: gt-lock.json ${entryLabel} has invalid staged flag`)
      } else if (entry.staged) {
        problems.push(`${path}: gt-lock.json ${entryLabel} is still staged`)
      }
    }
    if (typeof entry.fileName !== 'string' || entry.fileName.trim() === '') {
      problems.push(`${path}: gt-lock.json entries[${i}] is missing fileName`)
      continue
    }
    if (!isPlainObject(entry.translations)) {
      problems.push(`${path}: gt-lock.json entry for ${entry.fileName} is missing translations object`)
      continue
    }
    for (const [trLocale, trRecord] of Object.entries(entry.translations)) {
      if (!isPlainObject(trRecord)) {
        problems.push(`${path}: gt-lock.json translation for ${entry.fileName} (${trLocale}) must be an object`)
        continue
      }
      for (const key of Object.keys(trRecord)) {
        if (!LOCK_TRANSLATION_KEYS.has(key)) {
          problems.push(`${path}: gt-lock.json translation for ${entry.fileName} (${trLocale}) contains unsupported field '${key}'`)
        }
      }
      for (const field of LOCK_TRANSLATION_KEYS) {
        if (trRecord[field] !== undefined && (typeof trRecord[field] !== 'string' || trRecord[field].trim() === '')) {
          problems.push(`${path}: gt-lock.json translation for ${entry.fileName} (${trLocale}) has invalid ${field}`)
        }
      }
    }
    const resolvedSource = resolve(lockRoot, entry.fileName)
    if (entriesBySource.has(resolvedSource)) {
      problems.push(`${path}: gt-lock.json has duplicate entry for ${entry.fileName}`)
      continue
    }
    entriesBySource.set(resolvedSource, entry)
  }

  const expectedBySource = new Map()
  for (const target of catalogTargets) {
    const resolvedSource = resolve(
      target.sourcePath || (target.kind === 'json' ? targets.english?.json : targets.english?.yaml) || '',
    )
    if (!expectedBySource.has(resolvedSource)) expectedBySource.set(resolvedSource, [])
    expectedBySource.get(resolvedSource).push(target)
  }

  for (const [resolvedSource, localeTargets] of expectedBySource) {
    const entry = entriesBySource.get(resolvedSource)
    if (!entry) {
      problems.push(`${path}: gt-lock.json is missing entry for source ${resolvedSource}`)
      continue
    }
    for (const target of localeTargets) {
      const mappedCode = targets.customMapping?.[target.locale]?.code
      const trRecord = entry.translations[target.locale] ?? (mappedCode ? entry.translations[mappedCode] : undefined)
      if (!isPlainObject(trRecord)) {
        problems.push(`${path}: gt-lock.json entry for ${entry.fileName} is missing translation for locale ${target.locale}`)
        continue
      }
      if (typeof trRecord.fileName !== 'string' || trRecord.fileName.trim() === '') {
        problems.push(`${path}: gt-lock.json translation for ${entry.fileName} (${target.locale}) is missing fileName`)
        continue
      }
      if (resolve(lockRoot, trRecord.fileName) !== resolve(target.path)) {
        problems.push(`${path}: gt-lock.json translation fileName mismatch for ${target.locale} (expected ${target.path}, got ${trRecord.fileName})`)
      }
    }
  }

  return problems
}

export function validate(targets) {
  const englishCache = new Map()
  const loadEnglish = (kind, sourcePath) => {
    const cacheKey = `${kind}:${sourcePath}`
    if (englishCache.has(cacheKey)) return englishCache.get(cacheKey)
    if (!sourcePath || !existsSync(sourcePath)) {
      const entry = { error: `${sourcePath || '<missing>'}: English source missing` }
      englishCache.set(cacheKey, entry)
      return entry
    }
    const raw = readFileSync(sourcePath, 'utf-8')
    try {
      const parsed = kind === 'json' ? JSON.parse(raw) : parseYaml(raw, YAML_PARSE_OPTIONS)
      const entry = isPlainObject(parsed)
        ? { data: parsed }
        : { error: `${sourcePath}: English source root must be an object` }
      englishCache.set(cacheKey, entry)
      return entry
    } catch (error) {
      const entry = { error: `${sourcePath}: English source could not be parsed (${error.message.split('\n')[0]})` }
      englishCache.set(cacheKey, entry)
      return entry
    }
  }

  return targets.files.flatMap(({ kind, locale, sourcePath, path }) => {
    if (kind === 'lock') {
      return validateLockFile(path, targets)
    }
    if (!existsSync(path)) return [`${path}: missing`]
    const resolvedSource = sourcePath || (kind === 'json' ? targets.english?.json : targets.english?.yaml)
    const english = loadEnglish(kind, resolvedSource)
    if (english.error) return [english.error]
    const text = readFileSync(path, 'utf-8')
    return kind === 'json'
      ? jsonProblems(english.data, text, path, { locale, strictKeys: true })
      : yamlProblems(english.data, text, path, { locale, strictKeys: true })
  })
}

// Returns 'skipped', 'translated' or 'restored'; never throws.
export function translateSafely({ root, env = process.env, run = execSync, log = console, timeout = TRANSLATE_TIMEOUT_MS }) {
  if (!env.GT_API_KEY || !env.GT_PROJECT_ID) {
    log.info('GT_API_KEY/GT_PROJECT_ID not set; building with the committed locale files.')
    return 'skipped'
  }
  let targets
  try { targets = translationTargets(root) } catch (error) {
    log.warn(`Translation config unreadable; building with the committed locale files. (${error.message})`)
    return 'skipped'
  }
  const saved = snapshot([resolve(root, 'gt.config.json'), ...targets.files.map(file => file.path)])
  try {
    run('npx gt translate', { stdio: 'inherit', cwd: root, timeout, env })
    const problems = validate(targets)
    if (problems.length === 0) return 'translated'
    log.warn(`Translations failed validation; restored the committed files.\n- ${problems.join('\n- ')}`)
  } catch (error) {
    log.warn(`Translation update failed; restored the committed locale files. (${error.message})`)
  }
  restore(saved)
  return 'restored'
}

export function readGtEnv(root, env = process.env) {
  for (const file of ['.env', '.env.local']) {
    const path = resolve(root, file)
    if (!existsSync(path)) continue
    for (const line of readFileSync(path, 'utf-8').split('\n')) {
      const trimmed = line.trim()
      if (!trimmed || trimmed.startsWith('#')) continue
      const eq = trimmed.indexOf('=')
      if (eq === -1) continue
      const key = trimmed.slice(0, eq).trim()
      if (!key.startsWith('GT_')) continue
      let value = trimmed.slice(eq + 1).trim()
      if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) value = value.slice(1, -1)
      if (!env[key]) env[key] = value
    }
  }
  return env
}
