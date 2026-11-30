export const meta = {
    name: 'implement-review-loop',
    description: 'Coder implements a task, specialized reviewers (security, code, database when SQL is touched) approve or send it back, until all approve',
    whenToUse: 'Implement a task with a coder/reviewers loop until every selected reviewer signs off',
    phases: [
        {title: 'Implement', detail: 'coder writes the change'},
        {title: 'Route', detail: 'the review-routing probe selects the reviewers'},
        {title: 'Review', detail: 'selected reviewers run in parallel; all must approve'},
    ],
}

function resolveTask(input) {
    if (typeof input === 'string' && input.trim()) return input.trim()
    if (input && typeof input === 'object' && !Array.isArray(input) && typeof input.task === 'string' && input.task.trim()) {
        return input.task.trim()
    }
    return ''
}

const task = resolveTask(args)

if (!task) {
    return {status: 'failed', reason: 'no task provided'}
}

const MAX_ROUNDS = 5
const DRY_STOP = 2

// Owner order: also the tie-break order when merging findings.
const REVIEWERS = {
    security: {agentType: 'jarvis-security-reviewer', rank: 0},
    database: {agentType: 'jarvis-database-reviewer', rank: 1},
    code: {agentType: 'jarvis-code-reviewer', rank: 2},
}

// The routing rules (docs-only, instruction files, SQL triggers, base) live in
// the review-routing skill's probe.sh and nowhere else. The script has no
// shell, so a cheap agent runs it and transcribes its records.
const PROBE_COMMAND = 'bash "$HOME/.claude/skills/review-routing/probe.sh"'

const PROBE_SCHEMA = {
    type: 'object',
    required: ['exitCode', 'base', 'route', 'reviewers', 'reasons', 'notices', 'files', 'containerPaths'],
    properties: {
        exitCode: {type: 'integer', description: 'the exit status of the command'},
        base: {type: 'string', description: 'the text after "BASE ", verbatim'},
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
    },
}

const SEVERITY_RANK = {CRITICAL: 0, HIGH: 1, MEDIUM: 2, LOW: 3}

const REVIEW_SCHEMA = {
    type: 'object',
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
                required: ['severity', 'file', 'category', 'issue', 'fix'],
                properties: {
                    severity: {type: 'string', enum: ['CRITICAL', 'HIGH', 'MEDIUM', 'LOW']},
                    file: {type: 'string'},
                    line: {type: 'integer', description: 'First line of the affected range, if known.'},
                    category: {type: 'string', description: 'Defect class, e.g. sql-injection, missing-index, error-handling.'},
                    issue: {type: 'string'},
                    fix: {type: 'string'},
                },
            },
        },
    },
}

const IMPLEMENT_SCHEMA = {
    type: 'object',
    required: ['summary', 'files', 'verification'],
    properties: {
        summary: {type: 'string'},
        files: {type: 'array', items: {type: 'string'}},
        verification: {
            type: 'string',
            description: 'Commands run and their result: tests, linters, formatters, static analysis.',
        },
    },
}

function formatFindings(findings) {
    if (!findings || !findings.length) return '(no findings)'
    return findings
        .map((f, i) => {
            const where = f.line ? `${f.file}:${f.line}` : f.file
            const who = f.reviewer ? `${f.reviewer} ` : ''
            const also = (f.alsoReportedBy || [])
                .map(o => `\n   Also reported by ${o.reviewer} [${o.severity}]: ${o.issue}\n   Fix: ${o.fix}`)
                .join('')
            return `${i + 1}. [${f.severity}] ${who}${where}: ${f.issue}\n   Fix: ${f.fix}${also}`
        })
        .join('\n')
}

function normalizeText(value) {
    return String(value == null ? '' : value).toLowerCase().replace(/\s+/g, ' ').trim()
}

function normalizePath(value) {
    return String(value == null ? '' : value).trim().replace(/^\.\//, '')
}

// A reviewer that returned nothing is part of the signature, so a reviewer
// that keeps dying still ends the loop as stuck instead of spinning.
function findingsSignature(findings, missing) {
    const lines = (findings || []).map(f => `${normalizeText(f.file)}::${normalizeText(f.issue)}`)
    for (const key of missing || []) lines.push(`missing::${key}`)
    if (!lines.length) return '(no findings)'
    return lines.sort().join('\n')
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

// Findings from one reviewer are never merged with each other. Across
// reviewers, findings merge on file + start line, whatever each reviewer calls
// the defect class; without a line, file + category + normalized issue text
// must match. The wording of the reviewer
// first in owner order (security, database, code) is kept, at the highest
// severity given; the others ride along as alsoReportedBy so the coder sees
// every finding. `results` arrive in owner order.
function mergeFindings(results) {
    const merged = []
    for (const {key, review} of results) {
        if (!review) continue
        for (const f of review.findings || []) {
            const dedupeKey =
                f.line == null
                    ? `${normalizePath(f.file)}::-::${normalizeText(f.category)}::${normalizeText(f.issue)}`
                    : `${normalizePath(f.file)}::${f.line}`
            const kept = merged.find(m => m.dedupeKey === dedupeKey && !m.reviewers.includes(key))
            if (!kept) {
                merged.push({dedupeKey, reviewers: [key], finding: {...f, reviewer: key, alsoReportedBy: []}})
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

let lastSummary = ''
let lastSignature = null
let dry = 0
const history = []
const changedFiles = []

for (let round = 1; round <= MAX_ROUNDS; round++) {
    const previous = history.length ? history[history.length - 1] : null
    const coderPrompt = previous
        ? `
            The reviewers REJECTED the previous implementation of this task:

            TASK:
            ${task}

            PREVIOUS IMPLEMENTATION:
            ${lastSummary}

            REVIEWER VERDICTS:
            ${previous.verdict}

            REVIEW FINDINGS:
            ${formatFindings(previous.findings)}

            Address every finding, of every severity: approval requires zero findings.
            If a finding is genuinely wrong, say so in your summary with its finding number and the cause,
            so the reviewer can drop it.

            Apply only the requested fixes. Do not expand scope. Return the files you changed.`
        : `
            Implement this task completely.

            TASK:
            ${task}

            Make the smallest correct change. Return the files you changed.
        `

    phase('Implement')
    log(`Round ${round}/${MAX_ROUNDS}: coder`)

    let implemented
    try {
        implemented = await agent(coderPrompt, {
            agentType: 'jarvis-coder',
            label: `coder-r${round}`,
            phase: 'Implement',
            schema: IMPLEMENT_SCHEMA,
            effort: 'high',
        })
    } catch (e) {
        return {status: 'failed', reason: String(e), rounds: round, history}
    }

    if (!implemented) {
        return {
            status: 'failed',
            reason: `coder did not return a result on round ${round}`,
            rounds: round,
            history,
        }
    }

    lastSummary = implemented.summary
    for (const file of implemented.files || []) {
        if (!changedFiles.includes(file)) changedFiles.push(file)
    }

    // The trigger is re-evaluated every round over everything changed so far:
    // a fix can move the change into another reviewer's domain.
    phase('Route')
    let probe = null
    try {
        probe = await agent(
            `Run this command from the repository root, exactly as written, and report its output.
Do not interpret, edit or extend it.

\`\`\`sh
${PROBE_COMMAND}
\`\`\`

exitCode is the command's exit status. Transcribe its records: base is the text after "BASE ", route the text after "ROUTE ", reviewers the words after "REVIEWERS " (none for "none"), reasons, notices, files and containerPaths the texts after each "REASON ", "NOTICE ", "FILE " and "CONTAINER " line.`,
            {
                agentType: 'general-purpose',
                label: `probe-r${round}`,
                phase: 'Route',
                schema: PROBE_SCHEMA,
                effort: 'low',
            },
        )
    } catch (e) {
        log(`Round ${round}: probe failed (${String(e)})`)
    }
    // A non-zero exit (e.g. not a git repository) proves nothing about the change.
    if (probe && probe.exitCode !== 0) {
        log(`Round ${round}: probe exited ${probe.exitCode}; treated as failed`)
        probe = null
    }

    let selected = null
    let base = null
    let databaseReason = ''
    let containerPaths = []
    const skipRoute = probe ? verifiedSkipRoute(probe) : null
    if (skipRoute === 'no-changes') {
        // A coder that reports done without changing anything is a fault, not an approval.
        return {
            status: 'failed',
            reason: 'no changes after the coder round',
            rounds: round,
            summary: implemented.summary,
            files: changedFiles,
            history,
        }
    }
    if (skipRoute === 'docs-only') {
        log(`Round ${round}: docs-only change; no reviewer run`)
        history.push({round, files: implemented.files, coder: implemented.summary, reviewers: [], verdict: 'docs-only'})
        return {
            status: 'docs-only',
            reason: 'every changed path is docs (docs/ or *.md, no instruction file); no reviewer was run',
            rounds: round,
            summary: implemented.summary,
            files: changedFiles,
            history,
        }
    }
    if (probe) selected = selectedReviewers(probe)
    const trustedBase = probe ? probeBase(probe) : null
    if (!selected || !trustedBase) {
        // Without a usable probe answer neither docs-only nor "no SQL" can be shown.
        selected = Object.keys(REVIEWERS)
        databaseReason = 'probe returned no usable result; every reviewer runs'
    } else {
        base = trustedBase
        if ((probe.notices || []).includes('base-head')) {
            log(`Round ${round}: base: HEAD (no upstream found; committed changes not reviewed)`)
        }
        const databaseLine = (probe.reasons || []).find(reason => reason.startsWith('database:')) || ''
        databaseReason = selected.includes('database') ? databaseLine.replace(/^database:\s*/, '') : ''
        // CONTAINER records are a flag for the security reviewer; only paths git also listed as changed are kept.
        const changed = new Set((probe.files || []).map(normalizePath))
        containerPaths = (probe.containerPaths || []).map(normalizePath).filter(p => changed.has(p))
    }

    const runLine = selected.map(key => REVIEWERS[key].agentType).join(', ')
    log(
        `Round ${round}: reviewers ${runLine}. security and code: non-docs change. database: ${
            databaseReason || 'no SQL path or content match, skipped'
        }. container surface: ${containerPaths.join(', ') || 'none'}`,
    )

    const baseBlock = base
        ? `Review \`git diff ${base}\` plus untracked files (\`git ls-files --others --exclude-standard\`).`
        : `Run \`${PROBE_COMMAND}\`, take the text after its "BASE " record as the base, then review \`git diff <base>\` plus untracked files (\`git ls-files --others --exclude-standard\`).`

    phase('Review')

    const results = await parallel(
        selected.map(key => () => {
            const containerBlock =
                key === 'security' && containerPaths.length ? `\n        Container surface: ${containerPaths.join(' ')}\n` : ''
            const prior = previous ? (previous.findings || []).filter(f => f.reviewer === key) : []
            const priorBlock = prior.length
                ? `
        YOUR FINDINGS FROM THE PREVIOUS ROUND:
        ${formatFindings(prior)}

        For each of those findings, state in your verdict whether it is now resolved, and re-report
        any that are not as findings.
        `
                : ''
            return agent(
                `
        Review the coder's work for this task within your scope. Approve only if you would merge it as-is.

        TASK:
        ${task}

        BASE:
        ${baseBlock}

        CODER SUMMARY:
        ${implemented.summary}

        CODER VERIFICATION:
        ${implemented.verification}

        FILES:
        ${changedFiles.join(', ')}

        Reviewers in this run: ${runLine}
        ${containerBlock}${priorBlock}
        Inspect the actual diff/files, not just the summary.

        Your answer is the structured schema. Empty \`findings\` with approved=true is the equivalent of
        "No actionable issues found."; any finding means approved=false.
        `,
                {
                    agentType: REVIEWERS[key].agentType,
                    label: `${key}-reviewer-r${round}`,
                    phase: 'Review',
                    schema: REVIEW_SCHEMA,
                    effort: 'high',
                },
            )
        }),
    )

    // parallel() resolves a dead or skipped agent to null. That is never an
    // approval: the reviewer's domain went unreviewed.
    const reviews = selected.map((key, i) => ({key, review: results[i] || null}))
    const missing = reviews.filter(r => !r.review).map(r => r.key)
    for (const key of missing) {
        log(`Round ${round}: ${REVIEWERS[key].agentType} returned no result; counted as not approved`)
    }

    // Approval means approved === true with no findings, the same rule the
    // orchestrator applies to "No actionable issues found.".
    for (const r of reviews) {
        if (r.review && r.review.approved === true && (r.review.findings || []).length) {
            log(`Round ${round}: ${REVIEWERS[r.key].agentType} approved with findings; counted as not approved`)
        }
    }
    const approved = reviews.every(
        r => r.review && r.review.approved === true && !(r.review.findings || []).length,
    )
    const findings = mergeFindings(reviews)
    const verdict = reviews
        .map(r => `${r.key}: ${r.review ? r.review.verdict : 'no result (counted as not approved)'}`)
        .join('\n')

    history.push({
        round,
        files: implemented.files,
        coder: implemented.summary,
        verification: implemented.verification,
        reviewers: selected,
        databaseReason,
        approved,
        verdict,
        findings,
        missing,
    })

    if (approved) {
        log(`All reviewers approved on round ${round}`)
        return {
            status: 'approved',
            rounds: round,
            summary: implemented.summary,
            files: changedFiles,
            reviewers: selected,
            review: verdict,
            history,
        }
    }

    const signature = findingsSignature(findings, missing)
    if (lastSignature !== null && signature === lastSignature) {
        dry += 1
    } else {
        dry = 0
    }
    lastSignature = signature

    log(`Rejected on round ${round}: ${findings.length} finding(s) after merge, ${missing.length} reviewer(s) without result. dry=${dry}`)

    if (dry >= DRY_STOP) {
        return {
            status: 'stuck',
            reason: `${DRY_STOP + 1} consecutive rounds with the same findings`,
            rounds: round,
            files: changedFiles,
            history,
        }
    }
}

return {
    status: 'max-rounds',
    reason: `Reviewers did not all approve within ${MAX_ROUNDS} rounds`,
    rounds: MAX_ROUNDS,
    files: changedFiles,
    history,
}
