export const meta = {
    name: 'jarvis-review-workflow',
    description: 'Reviews the current change with the selected security, code and database reviewers in parallel and returns one merged, ordered, reviewer-labelled report',
    whenToUse: 'Review the working-tree change (or a change against a named base) without a coder; the review-routing probe decides which reviewers run',
    phases: [
        {title: 'Probe', detail: 'the review-routing probe selects the reviewers and the base'},
        {title: 'Review', detail: 'selected reviewers run in parallel; their findings are merged'},
    ],
}

// Input: a task string, or {task?, base?}. Output: text only, no file. Same
// script and args resume from saved results, so resuming after the diff changed
// can replay a stale probe and stale reviews: review a changed diff as a new run.
// This script never calls another workflow by name: a project workflow with the
// same name would shadow it. Nest only with workflow({scriptPath: <absolute path>}).

// A base is passed to a shell, single-quoted: keep it to revision syntax.
const BASE_PATTERN = /^[A-Za-z0-9._/@{}~^-]+$/

function resolveInput(input) {
    if (input === undefined) return {task: '', base: ''}
    if (typeof input === 'string') return {task: input.trim(), base: ''}
    if (!input || typeof input !== 'object' || Array.isArray(input)) {
        return {error: 'args must be a task string or {task, base}'}
    }
    const {task = '', base = ''} = input
    if (typeof task !== 'string') return {error: 'task must be a string'}
    if (typeof base !== 'string') return {error: 'base must be a string'}
    if (base && (base.startsWith('-') || !BASE_PATTERN.test(base))) return {error: 'base is not a valid revision'}
    return {task: task.trim(), base}
}

// Owner order: also the tie-break order when merging findings.
const REVIEWERS = {
    security: {agentType: 'jarvis-security-reviewer', rank: 0},
    database: {agentType: 'jarvis-database-reviewer', rank: 1},
    code: {agentType: 'jarvis-code-reviewer', rank: 2},
}

const APPROVED_REPORT = 'No actionable issues found.'

// The routing rules live in the review-routing skill's probe.sh and nowhere
// else. The script has no shell, so a cheap agent runs it and transcribes its
// records.
const PROBE_COMMAND = 'bash "$HOME/.claude/skills/review-routing/probe.sh"'

const PROBE_SCHEMA = {
    type: 'object',
    additionalProperties: false,
    required: ['exitCode', 'base', 'route', 'reviewers', 'reasons', 'notices', 'files', 'containerPaths', 'error'],
    properties: {
        exitCode: {type: 'integer', description: 'the exit status of the command'},
        base: {type: 'string', description: 'the text after "BASE ", verbatim; empty when there is none'},
        route: {type: 'string', description: 'the text after "ROUTE ", verbatim; empty when there is none'},
        reviewers: {
            type: 'array',
            items: {type: 'string'},
            description: 'the words after "REVIEWERS ", verbatim; empty when the line says none or is absent',
        },
        reasons: {type: 'array', items: {type: 'string'}, description: 'the text after each "REASON ", verbatim'},
        notices: {type: 'array', items: {type: 'string'}, description: 'the text after each "NOTICE ", verbatim'},
        files: {type: 'array', items: {type: 'string'}, description: 'the text after each "FILE ", verbatim'},
        containerPaths: {type: 'array', items: {type: 'string'}, description: 'the text after each "CONTAINER ", verbatim'},
        error: {type: 'string', description: 'the text after "ERROR ", verbatim; empty when there is none'},
    },
}

const MAX_PROMPT_FILES = 100

const SEVERITY_RANK = {CRITICAL: 0, HIGH: 1, MEDIUM: 2, LOW: 3}

const REVIEW_SCHEMA = {
    type: 'object',
    additionalProperties: false,
    required: ['approved', 'verdict', 'findings'],
    properties: {
        approved: {type: 'boolean'},
        verdict: {
            type: 'string',
            description: 'One line stating the merge decision and, when rejecting, the whole-change reason.',
        },
        findings: {
            type: 'array',
            items: {
                type: 'object',
                additionalProperties: false,
                required: ['severity', 'file', 'category', 'issue', 'impact', 'fix'],
                properties: {
                    severity: {type: 'string', enum: ['CRITICAL', 'HIGH', 'MEDIUM', 'LOW']},
                    file: {type: 'string'},
                    line: {type: 'integer', minimum: 1, description: 'First line of the affected range, if known.'},
                    category: {type: 'string', description: 'Defect class, e.g. sql-injection, missing-index, error-handling.'},
                    issue: {type: 'string', description: 'What is wrong.'},
                    impact: {type: 'string', description: 'What can go wrong and the credible trigger.'},
                    fix: {type: 'string', description: 'The smallest specific change required.'},
                },
            },
        },
    },
}

function normalizeText(value) {
    return String(value == null ? '' : value).toLowerCase().replace(/\s+/g, ' ').trim()
}

function normalizePath(value) {
    return String(value == null ? '' : value).trim().replace(/^\.\//, '')
}

// The probe output a model copies carries text from the change under review
// (file names), so a skip route is accepted only when the copied file list
// agrees with it: docs-only needs a non-empty list of docs-shaped paths with
// no instruction-shaped path (any dot-directory included), no-changes needs
// an empty one. Otherwise the route is ignored and every
// reviewer runs. The probe stays the owner of the full routing rules; this
// is only the cheap cross-check that makes the skip fail closed.
const DOCS_FILE_SHAPE = /^docs\/|\.md$/
const INSTRUCTION_FILE_SHAPE = /(^|\/)\.[^/]+\/|(^|\/)(shared|agents|skills)\/|(^|\/)(CLAUDE|AGENTS|ROLE|SKILL)\.md$/

function verifiedSkipRoute(probe) {
    const files = (probe.files || []).map(normalizePath)
    if (probe.route === 'no-changes') return files.length === 0 ? 'no-changes' : null
    if (probe.route === 'docs-only') return files.length > 0 && files.every(f => DOCS_FILE_SHAPE.test(f) && !INSTRUCTION_FILE_SHAPE.test(f)) ? 'docs-only' : null
    return null
}

// The reviewers the probe selected, in owner order, or null when its answer
// cannot be trusted (not a review route, a reviewer this script does not know,
// or security or code missing: probe.sh always selects both, and only database
// is optional).
function selectedReviewers(probe) {
    if (probe.route !== 'review') return null
    const names = probe.reviewers || []
    if (!names.every(name => name in REVIEWERS)) return null
    if (!names.includes('security') || !names.includes('code')) return null
    return Object.keys(REVIEWERS).filter(key => names.includes(key))
}

// The base the probe reported goes into the reviewer prompt as `git diff <base>`,
// so it is accepted only as HEAD or a full object id (probe.sh prints nothing
// else), or null when the copied text is anything else.
const PROBE_BASE_SHAPE = /^(HEAD|[0-9a-f]{40}|[0-9a-f]{64})$/

function probeBase(probe) {
    const base = String(probe.base == null ? '' : probe.base).trim()
    return PROBE_BASE_SHAPE.test(base) ? base : null
}

function positiveLine(line) {
    return typeof line === 'number' && Number.isInteger(line) && line > 0 ? line : null
}

// Findings from one reviewer are never merged with each other. Across
// reviewers, findings merge on file + start line + defect class; without a
// line, the normalized issue text must match too. The wording of the reviewer
// first in owner order (security, database, code) is kept, at the highest
// severity given; the others ride along as alsoReportedBy. `results` arrive in
// owner order. Same merge as jarvis-coder-workflow.js: change both together.
function mergeFindings(results) {
    const merged = []
    for (const {key, review} of results) {
        if (!review) continue
        for (const f of review.findings || []) {
            const line = positiveLine(f.line)
            const dedupeKey =
                line == null
                    ? `${normalizePath(f.file)}::-::${normalizeText(f.category)}::${normalizeText(f.issue)}`
                    : `${normalizePath(f.file)}::${line}::${normalizeText(f.category)}`
            const kept = merged.find(m => m.dedupeKey === dedupeKey && !m.reviewers.includes(key))
            if (!kept) {
                merged.push({dedupeKey, reviewers: [key], finding: {...f, line: line == null ? undefined : line, reviewer: key, alsoReportedBy: []}})
                continue
            }
            kept.reviewers.push(key)
            kept.finding.alsoReportedBy.push({reviewer: key, severity: f.severity, issue: f.issue, fix: f.fix})
            if (SEVERITY_RANK[f.severity] < SEVERITY_RANK[kept.finding.severity]) kept.finding.severity = f.severity
        }
    }
    return merged
        .map(m => m.finding)
        .sort(
            (a, b) =>
                SEVERITY_RANK[a.severity] - SEVERITY_RANK[b.severity] ||
                REVIEWERS[a.reviewer].rank - REVIEWERS[b.reviewer].rank,
        )
}

// One block per finding in the code-review finding format; the reviewer that
// owns it (and any that also reported it) is the label on the severity line.
function renderFinding(f) {
    const label = [f.reviewer, ...(f.alsoReportedBy || []).map(o => o.reviewer)]
    const reviewers = label.length > 1 ? `${label[0]}; also: ${label.slice(1).join(', ')}` : label[0]
    const line = positiveLine(f.line)
    return [
        `Severity: ${f.severity} (${reviewers})`,
        `Location: ${line == null ? f.file : `${f.file}:${line}`}`,
        `Problem: ${f.issue}`,
        `Impact: ${f.impact}`,
        `Recommendation: ${f.fix}`,
    ].join('\n')
}

function outcome(status, fields = {}) {
    return {
        status,
        base: '',
        route: '',
        reviewers: [],
        reasons: [],
        findings: [],
        missing: [],
        notices: [],
        report: '',
        ...fields,
    }
}

const input = resolveInput(args)
if (input.error) return outcome('failed', {reason: input.error})

phase('Probe')

const probeCommand = input.base ? `${PROBE_COMMAND} '${input.base}'` : PROBE_COMMAND
let probe = null
try {
    probe = await agent(
        `Run this command from the repository root, exactly as written, and report its output.
Do not interpret, edit or extend it.

\`\`\`sh
${probeCommand}
\`\`\`

exitCode is the command's exit status. Transcribe its records: base is the text after "BASE ", route the text after "ROUTE ", reviewers the words after "REVIEWERS " (none for "none"), reasons, notices, files and containerPaths the texts after each "REASON ", "NOTICE ", "FILE " and "CONTAINER " line, error the text after "ERROR ".`,
        {
            agentType: 'general-purpose',
            model: 'haiku',
            label: 'probe',
            phase: 'Probe',
            schema: PROBE_SCHEMA,
            effort: 'low',
        },
    )
} catch (e) {
    log(`probe failed (${String(e)})`)
}

// Exit 2 and 3 are the probe's own ERROR records: not a git work tree, bad base.
if (probe && (probe.exitCode === 2 || probe.exitCode === 3)) {
    return outcome('failed', {reason: `review-routing probe: ${probe.error || `exited ${probe.exitCode}`}`})
}

const notices = []
// Any other non-zero exit proves nothing about the change.
if (probe && probe.exitCode !== 0) {
    log(`probe exited ${probe.exitCode}; falling back to all reviewers`)
}
const usable = Boolean(probe) && probe.exitCode === 0
let selected = usable ? selectedReviewers(probe) : null
const trustedBase = usable ? probeBase(probe) : null

const skipRoute = usable ? verifiedSkipRoute(probe) : null
if (skipRoute) {
    log(`${skipRoute}: no reviewer run`)
    return outcome(skipRoute, {
        base: trustedBase || '',
        route: skipRoute,
        reasons: probe.reasons || [],
        notices: (probe.notices || []).includes('base-head') ? ['base is HEAD: committed changes are not reviewed'] : [],
    })
}
if (usable && (probe.route === 'docs-only' || probe.route === 'no-changes')) {
    log(`probe reported ${probe.route} but file list contradicted it; falling back to all reviewers`)
}

let base = ''
let reasons = []
let containerPaths = []
let databaseReason = ''
if (selected && trustedBase) {
    base = trustedBase
    reasons = probe.reasons || []
    if ((probe.notices || []).includes('base-head')) {
        notices.push('base is HEAD: no merge-base or upstream found, so committed changes are not reviewed')
        log('base: HEAD (no merge-base or upstream found; committed changes not reviewed)')
    }
    const databaseLine = reasons.find(reason => reason.startsWith('database:')) || ''
    databaseReason = selected.includes('database') ? databaseLine.replace(/^database:\s*/, '') : ''
    // CONTAINER records are a flag for the security reviewer; only paths git also listed as changed are kept.
    const changed = new Set((probe.files || []).map(normalizePath))
    containerPaths = (probe.containerPaths || []).map(normalizePath).filter(p => changed.has(p))
} else {
    // Without a usable probe answer neither docs-only nor "no SQL" can be shown.
    selected = Object.keys(REVIEWERS)
    notices.push('probe returned no usable result; every reviewer ran')
    log('probe returned no usable result; running all reviewers')
}

const runLine = selected.map(key => REVIEWERS[key].agentType).join(', ')
log(
    `reviewers: ${runLine}. database: ${
        databaseReason || (selected.includes('database') ? 'fallback (all reviewers)' : 'no SQL path or content match, skipped')
    }. container surface: ${containerPaths.join(', ') || 'none'}`,
)

const baseBlock = base
    ? `Review \`git diff ${base}\` plus untracked files (\`git ls-files --others --exclude-standard\`).`
    : `Run \`${probeCommand}\`, take the text after its "BASE " record as the base (or fall back to \`HEAD\` if the probe fails), then review \`git diff <base>\` plus untracked files (\`git ls-files --others --exclude-standard\`).`

const taskBlock = input.task ? `TASK:\n<task>\n${input.task}\n</task>` : ''

let filesBlock = ''
if (usable && probe.files && probe.files.length) {
    const shown = probe.files.slice(0, MAX_PROMPT_FILES)
    const omitted = probe.files.length - shown.length
    if (omitted > 0) {
        log(`FILES list capped at ${MAX_PROMPT_FILES}; ${omitted} file(s) omitted from prompt`)
    }
    const fileLines = omitted > 0 ? [...shown, `... (${omitted} more file(s) omitted; inspect git diff for the full list)`] : shown
    filesBlock = `FILES:\n\`\`\`\n${fileLines.join('\n')}\n\`\`\``
}

phase('Review')

const results = await parallel(
    selected.map(key => () => {
        const containerBlock =
            key === 'security' && containerPaths.length ? `Container surface:\n\`\`\`\n${containerPaths.join('\n')}\n\`\`\`` : ''
        const prompt = [
            'Review the change within your scope. Approve only if you would merge it as-is.',
            taskBlock,
            `BASE:\n${baseBlock}`,
            filesBlock,
            containerBlock,
            `Reviewers in this run: ${runLine}`,
            'Inspect the actual diff/files.',
        ]
            .filter(Boolean)
            .join('\n\n')
        return agent(prompt, {
            agentType: REVIEWERS[key].agentType,
            label: `${key}-reviewer`,
            phase: 'Review',
            schema: REVIEW_SCHEMA,
            effort: 'high',
        })
    }),
)

// parallel() resolves a dead or skipped agent to null. That is never an
// approval: the reviewer's domain went unreviewed.
const reviews = selected.map((key, i) => ({key, review: results[i] || null}))
const missing = reviews.filter(r => !r.review).map(r => r.key)
for (const key of missing) {
    notices.push(`${REVIEWERS[key].agentType} returned no result; its scope was not reviewed`)
}
for (const r of reviews) {
    if (!r.review) continue
    const hasFindings = (r.review.findings || []).length > 0
    if (r.review.approved === true && hasFindings) {
        notices.push(`${REVIEWERS[r.key].agentType} approved with findings; counted as findings`)
    }
    if (r.review.approved !== true && !hasFindings) {
        notices.push(`${REVIEWERS[r.key].agentType} did not approve and reported no findings; not an approval`)
    }
}

const findings = mergeFindings(reviews)
const approved = reviews.every(r => r.review && r.review.approved === true && !(r.review.findings || []).length)
const status = findings.length ? 'findings' : approved ? 'approved' : 'incomplete'

log(`${status}: ${findings.length} finding(s) after merge, ${missing.length} reviewer(s) without result`)

return outcome(status, {
    base,
    route: 'review',
    reviewers: selected,
    reasons,
    findings,
    missing,
    notices,
    report: status === 'approved' ? APPROVED_REPORT : findings.map(renderFinding).join('\n\n'),
})
