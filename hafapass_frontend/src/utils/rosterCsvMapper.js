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

function normalizeHeader(value) {
  return String(value || '')
    .replace(/^\uFEFF/, '')
    .trim()
    .toLowerCase()
    .replace(/[\s_-]+/g, ' ')
}

// RFC-4180-compatible CSV parser that preserves Unicode, leading zeros, and quoted newlines.
export function parseCsvText(rawText) {
  const text = String(rawText || '').replace(/^\uFEFF/, '')
  const rows = []
  let row = []
  let field = ''
  let inQuotes = false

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
    } else if (ch === ',') {
      row.push(field)
      field = ''
    } else if (ch === '\r') {
      if (text[i + 1] === '\n') i += 1
      row.push(field)
      rows.push(row)
      row = []
      field = ''
    } else if (ch === '\n') {
      row.push(field)
      rows.push(row)
      row = []
      field = ''
    } else {
      field += ch
    }
  }

  if (field.length > 0 || row.length > 0) {
    row.push(field)
    rows.push(row)
  }

  const nonEmpty = rows.filter(r => r.some(cell => String(cell || '').trim() !== ''))
  if (nonEmpty.length === 0) {
    return { headers: [], dataRows: [], columnCount: 0 }
  }

  const headers = nonEmpty[0].map(h => String(h || '').trim())
  const dataRows = nonEmpty.slice(1)
  return {
    headers,
    dataRows,
    columnCount: headers.length,
  }
}

export function suggestColumnMapping(headers) {
  const normalized = headers.map(normalizeHeader)
  const findCol = fieldKey => {
    const candidates = ALIASES[fieldKey] || []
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
    const val = String(row[idx] ?? '').trim()
    if (!val) continue
    counts.set(val, (counts.get(val) || 0) + 1)
  }
  return Array.from(counts.entries())
    .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
    .map(([value, count]) => ({ value, count }))
}
