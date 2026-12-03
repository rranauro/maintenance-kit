export const meta = {
  name: 'prune-read',
  description: 'Read a spec prune run\'s candidate files and return only the candidates worth proving',
  phases: [
    { title: 'Enumerate', detail: 'read back the candidate files the session listed' },
    { title: 'Assess', detail: 'one maintenance:spec-assessor per file' },
    { title: 'Fill', detail: 'misplaced, subsumed, over-stubbed — only while the band has room' },
  ],
}

// The reading half of /maintenance:prune-specs — its Step 2 says why it runs here, and
// Step 3 is the rule the ranking below follows.
//
// args: { listFile, count, digest, command, requestDir }
//   listFile    the candidate files, one path per line, written outside the repo
//   count       how many paths the session counted into it
//   digest      fnv1a() of those lines joined by newlines, as Step 1 computed it
//   command     the path of prune-specs.md; fill agents read their rule from it
//   requestDir  the project's request spec directory, or null where it has none

const CAP = 20
// The Workflow runtime aborts a run past this many agent() calls, so a fan-out
// that would cross it is reported as not reached rather than started.
const AGENT_LIMIT = 1000
const AXIS_ORDER = ['tautology', 'dead-code', 'contradiction']

const LIST = {
  type: 'object',
  properties: { files: { type: 'array', items: { type: 'string' } } },
  required: ['files'],
}

const ASSESSED = {
  type: 'object',
  properties: {
    assessed: { type: 'boolean', description: 'false if the file could not be assessed' },
    reason: { type: 'string', description: 'why not, when assessed is false' },
    lines: {
      type: 'array',
      description: 'one per line of the axis output contract; empty when nothing convicted',
      items: {
        type: 'object',
        properties: {
          line: { type: 'string', description: 'the contract line exactly as the axis writes it' },
          category: { type: 'string', enum: ['tautology', 'dead-code', 'contradiction', 'restated', 'unassessed'] },
          quoted: { type: 'string', description: 'for restated only: the declaration line and the assertion line, quoted' },
        },
        required: ['line', 'category'],
      },
    },
  },
  required: ['assessed', 'lines'],
}

const PROPOSED = {
  type: 'object',
  properties: {
    assessed: { type: 'boolean', description: 'false if the unit could not be read' },
    reason: { type: 'string' },
    candidates: { type: 'array', items: { type: 'string' }, description: 'one candidate line each, in the shape the rule names' },
  },
  required: ['assessed', 'candidates'],
}

phase('Enumerate')
const listed = await agent(
  `Read ${args.listFile} and return every non-empty line in it, in order, as files. Do not filter, normalise or add anything.`,
  { label: 'enumerate', phase: 'Enumerate', schema: LIST, effort: 'low' },
)
const files = listed ? listed.files : []

// The list passes through a model on its way here. A dropped, duplicated or
// altered path is a file nobody assessed and nothing reported, and a reorder
// changes which candidates make the band — so the order is checked too.
// 32-bit FNV-1a over code points; Step 1 computes the same in Python.
function fnv1a(text) {
  let h = 0x811c9dc5
  for (const ch of text) {
    h ^= ch.codePointAt(0)
    h = Math.imul(h, 0x01000193) >>> 0
  }
  return h.toString(16).padStart(8, '0')
}
if (files.length !== args.count || fnv1a(files.join('\n')) !== args.digest) {
  return { error: `the ${files.length} paths read back from ${args.listFile} are not the ${args.count} Step 1 listed` }
}
if (1 + files.length > AGENT_LIMIT) {
  return { error: `${files.length} candidate files would pass the workflow's ${AGENT_LIMIT}-agent limit; name a narrower scope` }
}
let spent = 1 + files.length

phase('Assess')
const assessed = await parallel(files.map(f => () =>
  agent(
    `Spec file: ${f}\n\nReturn each line of your output contract as one entry in lines, with its category. Set assessed to false, with the reason, if you could not assess the file.`,
    { label: `assess:${f}`, phase: 'Assess', agentType: 'maintenance:spec-assessor', schema: ASSESSED },
  )))

const unassessedUnits = { assess: [], misplaced: [], subsumed: [], 'over-stubbed': [] }
const failed = (unit, r) => `${unit} — ${r && r.reason ? r.reason : 'agent failed'}`
const axis = []
const restated = []
const unassessedExamples = []
assessed.forEach((r, i) => {
  if (!r || !r.assessed) {
    unassessedUnits.assess.push(failed(files[i], r))
    return
  }
  for (const l of r.lines) {
    if (l.category === 'restated') restated.push(l)
    else if (l.category === 'unassessed') unassessedExamples.push(l.line)
    else axis.push(l)
  }
})

axis.sort((a, b) => AXIS_ORDER.indexOf(a.category) - AXIS_ORDER.indexOf(b.category))
const band = axis.slice(0, CAP).map(l => ({ kind: l.category, line: l.line }))
let beyond = axis.length - band.length

const dirname = p => p.replace(/\/[^/]*$/, '')
const requestPrefix = args.requestDir ? args.requestDir.replace(/\/?$/, '/') : null
const FILL = [
  {
    kind: 'misplaced',
    heading: 'misplaced assertions',
    units: requestPrefix ? files.filter(f => f.startsWith(requestPrefix)) : [],
    unit: 'request spec file',
  },
  {
    kind: 'subsumed',
    heading: 'subsumption pairs',
    units: [...new Set(files.map(dirname))],
    unit: 'spec directory (the files directly in it, not its subdirectories; return no candidates if it holds fewer than two examples)',
  },
  {
    kind: 'over-stubbed',
    heading: 'over-stubbed examples',
    units: files,
    unit: 'spec file',
  },
]

const notReached = []
for (const k of FILL) {
  const room = CAP - band.length
  if (room <= 0) {
    notReached.push(`${k.heading}: the band filled before the fill order reached them`)
    continue
  }
  if (!k.units.length) {
    notReached.push(`${k.heading}: ${files.length ? 'the scope held no request specs to propose them from' : 'the scope held no spec files'}`)
    continue
  }
  if (spent + k.units.length > AGENT_LIMIT) {
    notReached.push(`${k.heading}: ${k.units.length} more agents would pass the workflow's ${AGENT_LIMIT}-agent limit; a narrower scope reaches them`)
    continue
  }
  spent += k.units.length
  phase('Fill')
  log(`${room} slots left; proposing ${k.heading} over ${k.units.length} units`)
  const proposed = await parallel(k.units.map(u => () =>
    agent(
      `Read Step 3 of ${args.command} — the paragraph on ${k.heading}, and the paragraph after them on what reading may and may not do — and apply it to this one ${k.unit}: ${u}\n\nPropose only; prove nothing and change no file. Return each candidate as one line in the shape that paragraph names. Set assessed to false, with the reason, if you could not read it.`,
      { label: `${k.kind}:${u}`, phase: 'Fill', schema: PROPOSED },
    )))
  const found = []
  proposed.forEach((r, i) => {
    if (!r || !r.assessed) {
      unassessedUnits[k.kind].push(failed(k.units[i], r))
      return
    }
    found.push(...r.candidates)
  })
  band.push(...found.slice(0, room).map(line => ({ kind: k.kind, line })))
  beyond += Math.max(0, found.length - room)
}

return { files: files.length, band, restated, beyond, unassessedExamples, unassessedUnits, notReached }
