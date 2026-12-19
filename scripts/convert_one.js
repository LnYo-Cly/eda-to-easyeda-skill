/**
 * Editor-side script executed inside EasyEDA Pro / JLCEDA Pro via:
 *   <lceda-pro|easyeda-pro> invoke --session <id> --code-file convert_one.js --args '<json>'
 *
 * 100% cross-platform (Windows / macOS / Linux).
 *
 * Supported actions (__CLI__.args.action):
 *   1. "env":
 *      Return editor runtime version, edition paths (edaPath, projectsPaths).
 *   2. "import_and_export":
 *      Import an external EDA project (single file/zip or paired SCH + PCB) into a local
 *      .eprj3 folder project, open it, wait for project tree ready, and export .epro2.
 *   3. "verify_cbb":
 *      Read a staged .epro2 file, verify extractProjectInfo(), and optionally re-import it
 *      into a temporary folder to verify paired Board (schematic + pcb) integrity.
 */
const args = __CLI__.args || {};
const action = args.action || 'import_and_export';

async function safeCall(fn) {
  try {
    return { ok: true, value: await fn() };
  } catch (e) {
    return { ok: false, error: String(e && e.message ? e.message : e) };
  }
}

async function readCleanFile(absPath, cleanName, mime) {
  const f = await eda.sys_FileSystem.readFileFromFileSystem(absPath);
  if (!f) {
    throw new Error(`readFileFromFileSystem returned undefined: ${absPath}`);
  }
  const buf = await f.arrayBuffer();
  return new File([buf], cleanName, { type: mime || 'application/octet-stream' });
}

if (action === 'env') {
  const isHalfOffline = eda.sys_Environment.isHalfOfflineMode();
  return {
    version: eda.sys_Environment.getEditorCurrentVersion(),
    isClient: eda.sys_Environment.isClient(),
    isHalfOffline,
    needsOfflineMode: !isHalfOffline && typeof eda.sys_Environment.isOnlineMode === 'function'
      && eda.sys_Environment.isOnlineMode(),
    edaPath: await safeCall(() => eda.sys_FileSystem.getEdaPath()),
    projectsPaths: await safeCall(() => eda.sys_FileSystem.getProjectsPaths()),
  };
}

if (action === 'import_and_export') {
  const out = { id: args.projectId, mode: args.importMode || 'paired' };
  const fileType = args.fileType || undefined;
  const isAltiumLike = fileType === 'Altium Designer' || fileType === 'Protel';

  const importOpts = isAltiumLike
    ? {
        importOption: 'ImportDocument',
        boardOutlineSource: 'keepout',
        viaSolderMaskExpansion: 'cover',
        schematicObjectStyle: 'system',
        associateFootprint: true,
        associate3DModel: true,
      }
    : {
        importOption: 'ImportDocument',
        associateFootprint: true,
        associate3DModel: true,
      };

  const saveToNew = {
    operation: 'Offline Client Local Path',
    folderPath: args.eprj3ParentFolder,
    fileFormat: 'eprj3',
  };

  let imported = null;

  if (args.importMode === 'single' && args.primaryPath && args.primaryName) {
    const mime = args.primaryName.toLowerCase().endsWith('.zip')
      ? 'application/zip'
      : 'application/octet-stream';
    const primaryFile = await readCleanFile(args.primaryPath, args.primaryName, mime);
    imported = await eda.sys_FileManager.importProjectByProjectFile(
      primaryFile,
      fileType,
      importOpts,
      saveToNew
    );
    if (!imported || !imported.uuid) {
      throw new Error(`Import returned empty for ${args.primaryName} (fileType=${fileType || 'auto'})`);
    }
    out.importedPrimary = imported;
  } else {
    // Paired mode: import all SCH sheets first (or PCB alone if SCH missing), then import PCB(s) into Existing Project
    const schList = Array.isArray(args.schFiles) && args.schFiles.length > 0
      ? args.schFiles.filter((x) => x && x.path && x.name)
      : (args.schPath && args.schName ? [{ path: args.schPath, name: args.schName }] : []);
    const pcbList = Array.isArray(args.pcbFiles) && args.pcbFiles.length > 0
      ? args.pcbFiles.filter((x) => x && x.path && x.name)
      : (args.pcbPath && args.pcbName ? [{ path: args.pcbPath, name: args.pcbName }] : []);

    if (schList.length > 0) {
      const sch0 = await readCleanFile(schList[0].path, schList[0].name);
      imported = await eda.sys_FileManager.importProjectByProjectFile(
        sch0,
        fileType,
        importOpts,
        saveToNew
      );
      if (!imported || !imported.uuid) {
        throw new Error(`SCH import returned empty for ${schList[0].name} (fileType=${fileType || 'auto'})`);
      }
      out.importedSch = imported;
      out.importedSchCount = 1;

      for (let i = 1; i < schList.length; i++) {
        const schExtra = await readCleanFile(schList[i].path, schList[i].name);
        const extraRes = await eda.sys_FileManager.importProjectByProjectFile(
          schExtra,
          fileType,
          importOpts,
          {
            operation: 'Existing Project',
            existingProjectUuid: imported.uuid,
          }
        );
        if (!extraRes || !extraRes.uuid) {
          throw new Error(`Additional SCH sheet import returned empty for ${schList[i].name} (sheet ${i + 1}/${schList.length})`);
        }
        out.importedSchCount++;
      }

      if (pcbList.length > 0) {
        const pcbType = args.pcbFileType || fileType;
        out.importedPcbCount = 0;
        for (const pItem of pcbList) {
          const pcbFile = await readCleanFile(pItem.path, pItem.name);
          const pcbRes = await eda.sys_FileManager.importProjectByProjectFile(
            pcbFile,
            pcbType,
            importOpts,
            {
              operation: 'Existing Project',
              existingProjectUuid: imported.uuid,
            }
          );
          if (!pcbRes || !pcbRes.uuid) {
            throw new Error(`PCB import returned empty for ${pItem.name} (fileType=${pcbType || 'auto'})`);
          }
          out.importedPcb = pcbRes;
          out.importedPcbCount++;
        }
      }
    } else if (pcbList.length > 0) {
      const pcbType = args.pcbFileType || fileType;
      const pcb0 = await readCleanFile(pcbList[0].path, pcbList[0].name);
      imported = await eda.sys_FileManager.importProjectByProjectFile(
        pcb0,
        pcbType,
        importOpts,
        saveToNew
      );
      if (!imported || !imported.uuid) {
        throw new Error(`PCB-only import returned empty for ${pcbList[0].name} (fileType=${pcbType || 'auto'})`);
      }
      out.importedPcb = imported;
      out.importedPcbCount = 1;
      for (let i = 1; i < pcbList.length; i++) {
        const pcbExtra = await readCleanFile(pcbList[i].path, pcbList[i].name);
        const extraRes = await eda.sys_FileManager.importProjectByProjectFile(
          pcbExtra,
          pcbType,
          importOpts,
          {
            operation: 'Existing Project',
            existingProjectUuid: imported.uuid,
          }
        );
        if (!extraRes || !extraRes.uuid) {
          throw new Error(`Additional PCB import returned empty for ${pcbList[i].name}`);
        }
        out.importedPcbCount++;
      }
    } else {
      throw new Error('Neither primaryPath, schFiles/schPath, nor pcbFiles/pcbPath was provided');
    }
  }

  // Open project, wait for ready, and export .epro2
  const opened = await eda.dmt_Project.openProject(imported.uuid);
  if (!opened) {
    throw new Error(`openProject returned false for uuid=${imported.uuid}`);
  }
  await eda.dmt_Project.waitForReady(imported.uuid, 60000);

  const epro2 = await eda.sys_FileManager.getProjectFile(args.projectId, undefined, 'epro2');
  if (!epro2) {
    throw new Error(`getProjectFile returned undefined for ${args.projectId}`);
  }
  const saved = await eda.sys_FileSystem.saveFileToFileSystem(args.outputEpro2, epro2);
  if (!saved) {
    throw new Error(`saveFileToFileSystem returned false for ${args.outputEpro2}`);
  }

  out.epro2 = {
    name: epro2.name,
    size: epro2.size,
    path: args.outputEpro2,
    info: await eda.sys_FileManager.extractProjectInfo(epro2),
  };
  return out;
}

if (action === 'verify_cbb') {
  const cbbFile = await readCleanFile(args.cbbPath, args.cbbName, 'application/zip');
  const info = await eda.sys_FileManager.extractProjectInfo(cbbFile);
  const res = { extractProjectInfo: info };

  if (args.reimpFolder) {
    const reimp = await eda.sys_FileManager.importProjectByProjectFile(
      cbbFile,
      args.proFileType || 'JLCEDA Pro',
      undefined,
      {
        operation: 'Offline Client Local Path',
        folderPath: args.reimpFolder,
        fileFormat: 'eprj3',
      }
    );
    res.reimported = reimp;
    if (reimp && reimp.uuid) {
      await eda.dmt_Project.openProject(reimp.uuid);
      await eda.dmt_Project.waitForReady(reimp.uuid, 60000);
      const boards = await eda.dmt_Board.getAllBoardsInfo();
      res.boards = (boards || []).map((b) => ({
        name: b.name,
        uuid: b.uuid,
        hasSchematic: Boolean(b.schematic),
        schPages: b.schematic && Array.isArray(b.schematic.page) ? b.schematic.page.length : 0,
        hasPcb: Boolean(b.pcb),
      }));

      // Optional SCH & PCB DRC audit on the verified Board-bound project
      if (args.runDrc && boards && boards.length > 0) {
        const b0 = boards[0];
        const drc = { sch: null, pcb: null };

        if (b0.schematic && Array.isArray(b0.schematic.page) && b0.schematic.page.length > 0) {
          drc.sch = await safeCall(async () => {
            const pageUuid = b0.schematic.page[0].uuid;
            const tabId = await eda.dmt_EditorControl.openDocument(pageUuid);
            if (!tabId) throw new Error('openDocument failed for schematic page');
            const docReady = await eda.dmt_EditorControl.waitForDocumentReady(tabId, 30000);
            if (!docReady) throw new Error('waitForDocumentReady timed out for schematic page');
            if (eda.sch_Document && typeof eda.sch_Document.waitForAllDocsConsistent === 'function') {
              await eda.sch_Document.waitForAllDocsConsistent({ timeoutMs: 30000 }).catch(() => null);
            }
            const raw = await eda.sch_Drc.check(true, false, true);
            if (!Array.isArray(raw)) throw new Error('Missing schematic DRC results');
            const list = raw;
            let fatal = 0, errors = 0, warnings = 0;
            const ruleCounts = {};
            for (const item of list) {
              const t = item && item.type ? String(item.type) : 'error';
              if (t === 'fatalError') fatal++;
              else if (t === 'warn') warnings++;
              else errors++;
              const r = item && item.rule ? String(item.rule) : 'UNKNOWN';
              ruleCounts[r] = (ruleCounts[r] || 0) + 1;
            }
            const topRules = Object.entries(ruleCounts)
              .sort((a, b) => b[1] - a[1])
              .slice(0, 8)
              .map(([rule, count]) => ({ rule, count }));
            return {
              passed: (fatal + errors) === 0,
              fatal,
              errors,
              warnings,
              total: list.length,
              topRules,
            };
          });
        }

        if (b0.pcb && b0.pcb.uuid) {
          drc.pcb = await safeCall(async () => {
            const tabId = await eda.dmt_EditorControl.openDocument(b0.pcb.uuid);
            if (!tabId) throw new Error('openDocument failed for PCB');
            const docReady = await eda.dmt_EditorControl.waitForDocumentReady(tabId, 45000);
            if (!docReady) throw new Error('waitForDocumentReady timed out for PCB');
            if (eda.pcb_Drc && typeof eda.pcb_Drc.checkDetailed === 'function') {
              // Count actual violations rather than nested groups or a capped sample.
              const det = await eda.pcb_Drc.checkDetailed({ includeGroups: true, includeViolations: true });
              if (!det || !['passed', 'failed'].includes(det.state) ||
                  !Number.isInteger(det.totalCount) || det.totalCount < 0 ||
                  !Number.isInteger(det.failedItems) || det.failedItems < 0) {
                throw new Error('Incomplete PCB DRC summary');
              }
              if (!Array.isArray(det.violations) || det.violations.length !== det.totalCount) {
                throw new Error('Incomplete PCB DRC violation list');
              }
              const groups = Array.isArray(det.groups)
                ? det.groups.slice().sort((a, b) => (b.count || 0) - (a.count || 0)).slice(0, 8)
                : [];
              const viols = det.violations;
              const violationTypes = Object.create(null);
              const bdMap = Object.create(null);
              for (const v of viols) {
                const type = v && v.errorType || 'Unknown';
                violationTypes[type] = (violationTypes[type] || 0) + 1;
                const rn = (v && v.ruleName) ? String(v.ruleName) : 'DRC';
                const t1 = (v && v.obj1Type) ? String(v.obj1Type) : '';
                const t2 = (v && v.obj2Type) ? String(v.obj2Type) : '';
                const key = (t1 && t2) ? `${rn}: ${t1} <-> ${t2}` : (t1 ? `${rn}: ${t1}` : rn);
                bdMap[key] = (bdMap[key] || 0) + 1;
              }
              const topBreakdown = Object.entries(bdMap)
                .sort((a, b) => b[1] - a[1])
                .slice(0, 8)
                .map(([category, count]) => ({ category, count }));
              return {
                state: det.state || 'unknown',
                passed: det.state === 'passed' && det.totalCount === 0 && det.failedItems === 0,
                violationTypes,
                totalCount: Number(det.totalCount || 0),
                failedItems: Number(det.failedItems || 0),
                sampledCount: viols.length,
                topGroups: groups,
                topBreakdown,
              };
            }
            const legacy = await eda.pcb_Drc.check(true, false, true);
            if (!Array.isArray(legacy)) throw new Error('Missing legacy PCB DRC results');
            const arr = legacy;
            return {
              state: arr.length === 0 ? 'passed' : 'failed',
              passed: arr.length === 0,
              totalCount: arr.length,
              failedItems: 0,
              topGroups: [],
            };
          });
        }

        res.drc = drc;
      }
    }
  }
  return res;
}

throw new Error(`Unsupported action: ${action}`);
