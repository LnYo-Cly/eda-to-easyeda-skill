const test = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const run = new AsyncFunction('eda', '__CLI__', 'File',
  readFileSync(join(__dirname, '../scripts/convert_one.js'), 'utf8'));

test('only full online mode requires a mode change', async () => {
  for (const [online, half, expected] of [
    [true, false, true], [false, false, false], [true, true, false], [null, false, false],
  ]) {
    const sys_Environment = {
      getEditorCurrentVersion: () => 'test', isClient: () => true,
      isHalfOfflineMode: () => half,
      isOnlineMode: online === null ? undefined : () => online,
    };
    const result = await run({sys_Environment}, {args: {action: 'env'}});
    assert.equal(result.needsOfflineMode, expected);
  }
});

async function audit(detail, schematic = [], legacy = false) {
  const eda = {
    sys_FileSystem: {readFileFromFileSystem: async () => ({arrayBuffer: () => new ArrayBuffer(1)})},
    sys_FileManager: {
      extractProjectInfo: async () => ({}),
      importProjectByProjectFile: async () => ({uuid: 'project'}),
    },
    dmt_Project: {openProject: async () => {}, waitForReady: async () => true},
    dmt_Board: {getAllBoardsInfo: async () => [{
      pcb: {uuid: 'pcb'}, schematic: {page: [{uuid: 'sch'}]},
    }]},
    dmt_EditorControl: {openDocument: async id => id, waitForDocumentReady: async () => true},
    sch_Drc: {check: async () => schematic},
    pcb_Drc: legacy ? {check: async () => detail} : {checkDetailed: async opts => {
      assert.equal(opts.maxViolations, undefined);
      return detail;
    }},
  };
  const args = {action: 'verify_cbb', reimpFolder: 'scratch', runDrc: true};
  return (await run(eda, {args}, class File {})).drc;
}

const clean = {state: 'passed', totalCount: 0, failedItems: 0, violations: []};

test('counts all violations beyond 500 independently of group counts', async () => {
  const violations = Array(501).fill({errorType: 'Clearance'});
  const {pcb} = await audit({state: 'failed', totalCount: 501, failedItems: 1,
    violations, groups: [{name: 'Spacing', count: 1}]});
  assert.equal(pcb.value.violationTypes.Clearance, 501);
  assert.equal(pcb.value.passed, false);
  assert.equal(pcb.value.topGroups[0].count, 1);
});

test('rejects partial checks instead of treating them as clean', async () => {
  const {pcb, sch} = await audit({...clean, totalCount: 1}, null);
  assert.equal(pcb.ok, false);
  assert.match(pcb.error, /Incomplete PCB DRC violation list/);
  assert.equal(sch.ok, false);
  assert.equal((await audit({})).pcb.ok, false);
  assert.equal((await audit(null, [], true)).pcb.ok, false);
});

test('requires both a passed state and clean counts', async () => {
  assert.equal((await audit(clean)).pcb.value.passed, true);
  assert.equal((await audit({...clean, state: 'failed'})).pcb.value.passed, false);
  assert.equal((await audit({...clean, failedItems: 1})).pcb.value.passed, false);
});
