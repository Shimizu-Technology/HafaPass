// Browser-local UTF-8 CSV inspection and English/Japanese header suggestion helper.
// Keeps header inspection and status value discovery strictly local in the browser
// until the organizer explicitly submits the preview request.

export const ROSTER_LIMITS = {
  maxFileBytes: 5 * 1024 * 1024,
  maxDataRows: 5000,
  maxColumns: 60,
}

const ALIASES = {
  full_name: [
    'full name', 'fullname', 'name', 'athlete name', 'participant name', 'competitor', 'competitor name',
    '氏名', 'お名前', '名前', '選手名', 'フルネーム',
  ],
  given_name: [
    'first name', 'firstname', 'given name', 'givenname', '名', '下の名前', 'ファーストネーム',
  ],
  family_name: [
    'last name', 'lastname', 'family name', 'familyname', 'surname', '姓', '苗字', '名字', 'ラストネーム',
  ],
  email: [
    'email', 'e-mail', 'email address', 'e-mail address', 'mail', 'メール', 'メールアドレス', 'eメール',
  ],
  member_id: [
    'member id', 'memberid', 'asjjf id', 'athlete id', 'membership id', 'member number', 'member no',
    '会員id', '会員番号', 'メンバーid',
  ],
  registration_number: [
    'registration number', 'registration no', 'reg number', 'reg no', 'registration id', 'entry id', 'entry number',
    '登録番号', '申込番号', 'エントリーid', 'エントリー番号',
  ],
  status: [
    'status', 'registration status', 'eligibility', 'eligibility status', 'payment status', 'entry status',
    'ステータス', '状態', '登録状況', '承認状況',
  ],
}

// Matches Ruby String#strip (ASCII whitespace: \0, \t, \n, \v, \f, \r, space)
// so browser blank-row skipping and status discovery match PreviewBuilder exactly.
function isRailsWhitespaceCode(code) {
  return code === 0x00 || code === 0x20 || (code >= 0x09 && code <= 0x0d)
}

export function normalizeRosterCell(value) {
  const str = String(value ?? '')
  let start = 0
  let end = str.length
  while (start < end && isRailsWhitespaceCode(str.charCodeAt(start))) start += 1
  while (end > start && isRailsWhitespaceCode(str.charCodeAt(end - 1))) end -= 1
  return str.slice(start, end)
}

function normalizeHeader(value) {
  return normalizeRosterCell(value)
    .replace(/^\uFEFF/, '')
    .toLowerCase()
    .replace(/[\s_-]+/g, ' ')
    .trim()
}

// RFC-4180-compatible CSV parser that preserves Unicode, leading zeros, and quoted newlines.
// Uses the same leading logical record and blank data-row rules as Rails CSV in PreviewBuilder,
// while enforcing maxColumns and maxDataRows and skipping empty data records streaming during parsing.
export function parseCsvText(
  rawText,
  { maxColumns = ROSTER_LIMITS.maxColumns, maxDataRows = ROSTER_LIMITS.maxDataRows } = {}
) {
  const text = String(rawText || '').replace(/^\uFEFF/, '')
  let headers = null
  const dataRows = []
  let columnCount = 0
  let row = []
  let field = ''
  let fieldStarted = false
  let inQuotes = false

  const finalizeRecord = () => {
    if (headers === null) {
      if (row.length === 0 && field.length === 0 && !fieldStarted) {
        return {
          done: true,
          result: { headers: [], dataRows: [], columnCount: 0, exceededMaxColumns: false, exceededMaxRows: false },
        }
      }
      row.push(field)
      headers = row.map(h => normalizeRosterCell(h))
      columnCount = headers.length
    } else if (row.length > 0 || field.length > 0 || fieldStarted) {
      row.push(field)
      if (row.some(cell => normalizeRosterCell(cell) !== '')) {
        if (maxDataRows != null && dataRows.length >= maxDataRows) {
          return {
            done: true,
            result: {
              headers,
              dataRows: [],
              columnCount: Math.max(columnCount, row.length),
              exceededMaxColumns: false,
              exceededMaxRows: true,
            },
          }
        }
        dataRows.push(row)
        if (row.length > columnCount) columnCount = row.length
      }
    }
    row = []
    field = ''
    fieldStarted = false
    return { done: false }
  }

  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]
    if (inQuotes) {
      if (ch === '"') {
        if (text[i + 1] === '"') {
          field += '"'
          i += 1
        } else {
          inQuotes = false
        }
      } else {
        field += ch
      }
    } else if (ch === '"') {
      inQuotes = true
      fieldStarted = true
    } else if (ch === ',') {
      row.push(field)
      if (maxColumns != null && row.length >= maxColumns) {
        return {
          headers: headers || [],
          dataRows: [],
          columnCount: maxColumns + 1,
          exceededMaxColumns: true,
          exceededMaxRows: false,
        }
      }
      field = ''
      fieldStarted = false
    } else if (ch === '\r') {
      if (text[i + 1] === '\n') i += 1
      const step = finalizeRecord()
      if (step.done) return step.result
    } else if (ch === '\n') {
      const step = finalizeRecord()
      if (step.done) return step.result
    } else {
      field += ch
      fieldStarted = true
    }
  }

  if (field.length > 0 || row.length > 0 || fieldStarted) {
    const step = finalizeRecord()
    if (step.done) return step.result
  }

  if (!headers || headers.length === 0) {
    return { headers: [], dataRows: [], columnCount: 0, exceededMaxColumns: false, exceededMaxRows: false }
  }

  return {
    headers,
    dataRows,
    columnCount,
    exceededMaxColumns: false,
    exceededMaxRows: false,
  }
}

export function suggestColumnMapping(headers) {
  const normalized = headers.map(normalizeHeader)
  const findCol = fieldKey => {
    const candidates = (ALIASES[fieldKey] || []).map(normalizeHeader)
    const idx = normalized.findIndex(h => candidates.includes(h))
    return idx >= 0 ? String(idx) : ''
  }

  const fullNameCol = findCol('full_name')
  const givenNameCol = findCol('given_name')
  const familyNameCol = findCol('family_name')
  const useSplit = !fullNameCol && Boolean(givenNameCol && familyNameCol)

  return {
    name_mode: useSplit ? 'split' : 'full',
    name_order: 'given_first',
    full_name_column: useSplit ? '' : fullNameCol,
    given_name_column: useSplit ? givenNameCol : '',
    family_name_column: useSplit ? familyNameCol : '',
    email_column: findCol('email'),
    member_id_column: findCol('member_id'),
    registration_number_column: findCol('registration_number'),
    status_column: findCol('status'),
  }
}

export function extractDistinctStatusValues(dataRows, statusColumnIndex) {
  if (statusColumnIndex === '' || statusColumnIndex === null || statusColumnIndex === undefined) {
    return []
  }
  const idx = Number(statusColumnIndex)
  if (!Number.isInteger(idx) || idx < 0) return []

  const counts = new Map()
  for (const row of dataRows) {
    const val = normalizeRosterCell(row[idx])
    if (!val) continue
    counts.set(val, (counts.get(val) || 0) + 1)
  }
  return Array.from(counts.entries())
    .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
    .map(([value, count]) => ({ value, count }))
}
