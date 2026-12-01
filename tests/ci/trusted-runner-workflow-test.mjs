import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

const loadWorkflow = () => JSON.parse(execFileSync('ruby', ['-rjson', '-ryaml', '-e', 'puts JSON.generate(YAML.load_file(ARGV.fetch(0)))', '.github/workflows/trusted-macos-runner.yml'], { encoding: 'utf8' }))

test('pull requests require the approval environment before entering the runner group', () => {
  const jobs = loadWorkflow().jobs
  assert.equal(jobs.pull_request.if, "vars.JSBAY_TRUSTED_RUNNER_ENABLED == 'true' && github.repository_id == '1438639108' && github.event_name == 'pull_request' && github.base_ref == 'main' && github.event.pull_request.head.sha != ''")
  assert.equal(jobs.pull_request.name, 'PR #${{ github.event.pull_request.number }} ${{ github.event.pull_request.head.sha }}')
  assert.equal(jobs.pull_request.environment, 'jsbay-runner-approval')
  assert.equal(jobs.pull_request['runs-on'].group, 'jsbay-trusted-macos-arm64')
  assert.equal(jobs.pull_request.steps[0].with.ref, '${{ github.event.pull_request.head.sha }}')
  assert.equal(jobs.pull_request.steps[0].with['persist-credentials'], false)
  assert.equal(jobs.pull_request.steps[0].with['allow-unsafe-pr-checkout'], undefined)
})

test('automatic execution is restricted to main push events', () => {
  const workflow = loadWorkflow()
  const job = workflow.jobs.main
  assert.equal(job.if, "vars.JSBAY_TRUSTED_RUNNER_ENABLED == 'true' && github.repository_id == '1438639108' && github.event_name == 'push' && github.ref == 'refs/heads/main'")
  assert.equal(job['runs-on'].group, 'jsbay-trusted-macos-arm64')
  assert.equal(job.steps[0].with['allow-unsafe-pr-checkout'], undefined)
  assert.equal(job.steps[0].with.ref, '${{ github.sha }}')
  assert.deepEqual(Object.keys(workflow.jobs).sort(), ['main', 'pull_request'])
  assert.deepEqual(Object.keys(workflow.true), ['workflow_call'])
  assert.deepEqual(workflow.permissions, { contents: 'read' })
})

test('the caller is opt-in and pins the reusable workflow to a commit', () => {
  const workflow = JSON.parse(execFileSync('ruby', ['-rjson', '-ryaml', '-e', 'puts JSON.generate(YAML.load_file(ARGV.fetch(0)))', '.github/workflows/trusted-macos-dispatch.yml'], { encoding: 'utf8' }))
  const job = workflow.jobs.trusted_macos
  assert.equal(job.if, "vars.JSBAY_TRUSTED_RUNNER_ENABLED == 'true'")
  assert.match(job.uses, /^js-bay\/jsbay\/\.github\/workflows\/trusted-macos-runner\.yml@[a-f0-9]{40}$/)
  const pinned = job.uses.split('@')[1]
  const file = '.github/workflows/trusted-macos-runner.yml'
  const committed = execFileSync('git', ['show', `${pinned}:${file}`], { encoding: 'utf8' })
  const current = readFileSync(file, 'utf8')
  assert.equal(committed, current)
  assert.deepEqual(workflow.permissions, { contents: 'read' })
})
