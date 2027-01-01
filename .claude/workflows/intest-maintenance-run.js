export const meta = {
  name: 'intest-maintenance-run', // not the command's name: a saved workflow is also `/<name>`
  description: 'Implement, review, at most one repair, re-review for one InTest maintenance mode',
  whenToUse: 'Launched by the /intest-maintenance command, which creates the worktree first',
  phases: [
    { title: 'Implement' },
    { title: 'Review' },
    { title: 'Repair' },
    { title: 'Re-review' },
  ],
}

// args: { mode, worktree, branch, procedure, findingKeys, releaseTag, pr }. `worktree` and
// `procedure` are absolute. `procedure` comes from the checkout the command runs in, not from the
// worktree, so that the skill and its procedure are never two different versions.
// Every agent() is awaited before the next: one writer at a time, and never a reviewer beside it.
const { mode, worktree, branch, procedure, findingKeys = [], releaseTag = null, pr = null } = args

// What the run was asked to do. Safe to show the reviewer, unlike anything the implementer says.
const inputs = [
  `Worktree: ${worktree}`,
  `Mode: ${mode}`,
  `Branch: ${branch}`,
  `Procedure: ${procedure}`,
  findingKeys.length ? `Finding keys: ${findingKeys.join(', ')}` : null,
  releaseTag ? `Release tag: ${releaseTag}` : null,
  pr ? `Pull request: #${pr}` : null,
].filter(Boolean).join('\n')

const VERDICT = {
  type: 'object',
  properties: {
    verdict: { type: 'string', enum: ['pass', 'fail'] },
    findings: {
      type: 'array',
      items: {
        type: 'object',
        properties: {
          file: { type: 'string' },
          problem: { type: 'string' },
          evidence: { type: 'string' },
        },
        required: ['file', 'problem', 'evidence'],
      },
    },
    resolvedKeys: { type: 'array', items: { type: 'string' } },
  },
  required: ['verdict', 'findings', 'resolvedKeys'],
}

const implement = (phase, task) =>
  agent(`${inputs}\n\n${task}`, { agentType: 'intest-maintainer', label: phase, phase })

const review = (phase) =>
  agent(`${inputs}\n\nReview the change in this worktree against your checklist for the mode. ` +
    'Return `resolvedKeys` as your instructions define it.',
    { agentType: 'intest-maintenance-reviewer', label: phase, phase, schema: VERDICT })

// agent() returns null when an agent is skipped or dies; that is never a pass.
const result = (verdictOf, summary) => ({
  mode,
  branch,
  verdict: verdictOf ? verdictOf.verdict : 'fail',
  findings: verdictOf ? verdictOf.findings
    : [{ file: '', problem: 'The review did not complete.', evidence: 'No verdict returned.' }],
  // From the reviewer, never from the implementer's report: these mark findings as answered.
  resolvedKeys: verdictOf ? verdictOf.resolvedKeys : [],
  summary,
})

// The line an implementer adds when it could not change the worktree at all. A blocked run is never
// reviewed or pushed as passing: the verdict is `fail`. On the first real run (2027-01-01) every
// write was refused, and Review, Repair and Re-review still ran on an empty branch.
const blockedLine = (text) => (typeof text === 'string' ? text.match(/^Blocked:.*$/m)?.[0] : undefined)

phase('Implement')
const report = await implement('Implement', `Carry out the procedure in ${procedure}.`)
if (!report) return result(null, 'Addresses: none\nOut of policy: none\n\nThe implementer did not finish.')
const blocked = blockedLine(report)
if (blocked) {
  return result({
    verdict: 'fail',
    findings: [{ file: '', problem: 'The implementer was blocked.', evidence: blocked }],
    resolvedKeys: [],
  }, report)
}

phase('Review')
const first = await review('Review')
if (!first || first.verdict === 'pass') return result(first, report)

phase('Repair')
log(`Review found ${first.findings.length} problem(s); one repair.`)
const repair = await implement('Repair',
  `The procedure was ${procedure}. A review of your branch found these problems:\n` +
  `${JSON.stringify(first.findings, null, 2)}\n\n` +
  'Fix them under your standing rules and commit. Report on the whole branch, not only this repair.')
if (!repair) return result(first, report)
// Both reports: on the second real run (2027-01-01) the repair's report alone dropped most of the
// first one's "not run" list. The repair's stays first, for its `Addresses:` and `Out of policy:`.
const reports = `${repair}\n\n---\n\nThe report before the repair:\n\n${report}`
if (blockedLine(repair)) return result(first, reports)

phase('Re-review')
return result(await review('Re-review'), reports)
